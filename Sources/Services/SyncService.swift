import Foundation
import SQLite
import Dependencies
import OfflineSyncCore

/// A connection-bound, single-flight lease. Never follows global DI across an await.
public final class SyncSession {
    public let connection: Connection
    @Dependency(\.database) private var database
    private static let lock = NSLock()
    private static var active: Set<ObjectIdentifier> = []
    private var ownsLease = false

    public init(connection: Connection) throws {
        self.connection = connection
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard Self.active.insert(ObjectIdentifier(connection)).inserted else { throw ServiceError.syncInProgress }
        ownsLease = true
    }

    deinit {
        guard ownsLease else { return }
        Self.lock.lock()
        Self.active.remove(ObjectIdentifier(connection))
        Self.lock.unlock()
    }

    public func check() throws {
        try Task.checkCancellation()
        guard database.connection === connection else { throw ServiceError.accountChanged }
    }
}

public struct SyncService<Model: TableProtocol> {
    private let repository: DatabaseRepository<Model>
    private let remoteInsert: (Model) async throws -> Model
    private let remoteUpdate: ((Model) async throws -> Model)?
    private let remoteDelete: ((Int) async throws -> Void)?

    public init(repository: DatabaseRepository<Model>, remoteInsert: @escaping (Model) async throws -> Model,
                remoteUpdate: ((Model) async throws -> Model)?, remoteDelete: ((Int) async throws -> Void)?) {
        self.repository = repository
        self.remoteInsert = remoteInsert
        self.remoteUpdate = remoteUpdate
        self.remoteDelete = remoteDelete
    }

    // Snapshot is complete for refreshing returned rows, but absence is NOT proof of
    // deletion (permissions, visibility and server filters can all hide records).
    public func sync(remoteRecords: [Model], session: SyncSession, incremental: Bool = false,
                     remoteLookup: ((Int) async throws -> Model?)? = nil) async throws -> [Model] {
        let db = session.connection
        try session.check()
        var remoteByID: [Int: Model] = [:]
        for row in remoteRecords {
            guard row.id >= 0, remoteByID.updateValue(row, forKey: row.id) == nil else { throw ServiceError.invalidIdentity }
        }
        let changes = try repository.transaction(on: db) { db -> [DatabaseChange] in
            try prepareJournal(on: db)
            try recoverReceipts(on: db)
            return try repository.changes(on: db)
        }
        // Prevent an older, pre-upload fetch from undoing acknowledgements or resurrecting deletes.
        var touched: Set<Int> = []
        for queued in changes {
            try session.check()
            let current = try repository.transaction(on: db) { db -> (DatabaseChange, Model?)? in
                guard let revision = try repository.change(queued.recordID, on: db) else { return nil }
                return (revision, try repository.read(queued.recordID, on: db))
            }
            guard let (change, record) = current else { continue }
            touched.insert(change.recordID)
            switch change.type {
            case .insert:
                guard let record = record else { throw ServiceError.recordMissing }
                // Persist intent BEFORE POST. A lost response is ambiguous, never an automatic duplicate POST.
                try repository.transaction(on: db) { db in
                    try db.run("INSERT INTO sync_uploads (tableName, recordID, revision, changeData) VALUES (?, ?, ?, ?)",
                        repository.getName(), change.recordID, change.timestamp, String(decoding: try JSONEncoder().encode(change), as: UTF8.self))
                }
                let result: Model
                do { result = try await remoteInsert(record) }
                catch {
                    // A definite HTTP rejection did not create a record. Transport errors,
                    // cancellation and 5xx may hide a committed POST and retain the intent.
                    if case let ServiceError.httpStatus(status) = error, (400..<500).contains(status) {
                        try repository.transaction(on: db) { try removeReceipt(change.recordID, on: $0) }
                    }
                    throw error
                }
                guard result.id >= 0 else { throw ServiceError.invalidIdentity }
                // Receipt can be persisted to the ORIGINAL connection even after switching
                // accounts. Never apply records into the newly selected account.
                try repository.transaction(on: db) { db in
                    try db.run("UPDATE sync_uploads SET resultData = ? WHERE tableName = ? AND recordID = ?",
                        String(decoding: try JSONEncoder().encode(result), as: UTF8.self), repository.getName(), change.recordID)
                }
                try session.check()
                try repository.transaction(on: db) { db in
                    try acknowledge(change, result: result, on: db)
                    try removeReceipt(change.recordID, on: db)
                }
                touched.insert(result.id)
            case .update:
                guard let record = record else { throw ServiceError.recordMissing }
                let baseline = try repository.transaction(on: db) { try repository.baseline(record.id, on: $0) }
                var currentRemote = remoteByID[record.id]
                if incremental {
                    guard let lookup = remoteLookup else { throw ServiceError.remoteMethodNotDefined }
                    currentRemote = try await lookup(record.id)
                    try session.check()
                }
                guard let remote = currentRemote, let baseline = baseline,
                      remote == baseline || remote == record else { throw ServiceError.conflict(record.id) }
                guard let update = remoteUpdate else { throw ServiceError.remoteMethodNotDefined }
                let result = try await update(record)
                try session.check()
                guard result.id == record.id else { throw ServiceError.invalidIdentity }
                try repository.transaction(on: db) { try acknowledge(change, result: result, on: $0) }
            case .delete:
                guard let delete = remoteDelete else { throw ServiceError.remoteMethodNotDefined }
                // Repeating a delete after a lost response is safe if the row is already absent.
                let baseline = try repository.transaction(on: db) { try repository.baseline(change.recordID, on: $0) }
                var currentRemote = remoteByID[change.recordID]
                if incremental {
                    guard let lookup = remoteLookup else { throw ServiceError.remoteMethodNotDefined }
                    currentRemote = try await lookup(change.recordID)
                    try session.check()
                }
                if let remote = currentRemote {
                    guard baseline == remote else { throw ServiceError.conflict(change.recordID) }
                    do { try await delete(change.recordID) }
                    catch ServiceError.httpStatus(404) { /* Already deleted is idempotent success. */ }
                }
                try session.check()
                try repository.transaction(on: db) { db in
                    if try repository.change(change.recordID, on: db) == change {
                        try repository.clearChange(change.recordID, on: db)
                        try repository.clearBaseline(change.recordID, on: db)
                    }
                }
            }
        }
        try session.check()
        return try repository.transaction(on: db) { db in
            let pending = Set(try repository.changes(on: db).map(\.recordID))
            let local = Dictionary(uniqueKeysWithValues: try repository.readAll(on: db).map { ($0.id, $0) })
            for row in remoteRecords where !pending.contains(row.id) && !touched.contains(row.id) {
                if let existing = local[row.id] {
                    if existing != row { try repository.writeUpdate(row, on: db) }
                } else { try repository.writeInsert(row, on: db) }
            }
            return try repository.readAll(on: db)
        }
    }

    /// Caller must independently verify that this server record belongs to the
    /// ambiguous create. Never infer identity by name or silently retry a POST.
    public func confirmCreatedRecord(_ localID: Int, record: Model) throws {
        guard record.id >= 0 else { throw ServiceError.invalidIdentity }
        let session = try SyncSession(connection: repository.connection())
        try session.check()
        let db = session.connection
        let change = try repository.transaction(on: db) { db -> DatabaseChange in
            try prepareJournal(on: db)
            guard let data = try db.scalar("SELECT changeData FROM sync_uploads WHERE tableName = ? AND recordID = ?", repository.getName(), localID) as? String else {
                throw ServiceError.invalidChange
            }
            if let previous = try db.scalar("SELECT resultData FROM sync_uploads WHERE tableName = ? AND recordID = ?", repository.getName(), localID) as? String {
                guard try JSONDecoder().decode(Model.self, from: Data(previous.utf8)) == record else { throw ServiceError.invalidIdentity }
            }
            let change = try JSONDecoder().decode(DatabaseChange.self, from: Data(data.utf8))
            guard change.type == .insert, change.recordID == localID else { throw ServiceError.invalidChange }
            try db.run("UPDATE sync_uploads SET resultData = ? WHERE tableName = ? AND recordID = ?",
                String(decoding: try JSONEncoder().encode(record), as: UTF8.self), repository.getName(), localID)
            return change
        }
        try repository.transaction(on: db) { db in
            try acknowledge(change, result: record, on: db)
            try removeReceipt(localID, on: db)
        }
    }

    private func acknowledge(_ change: DatabaseChange, result: Model, on db: Connection) throws {
        let latest = try repository.change(change.recordID, on: db)
        if change.type == .insert && result.id != change.recordID {
            guard try repository.read(result.id, on: db) == nil else { throw ServiceError.invalidIdentity }
            // Preserve edits/deletes made while the POST was in flight, but move their
            // identity and foreign keys to the newly assigned server ID atomically.
            let current = try repository.read(change.recordID, on: db)
            try repository.writeDelete(change.recordID, on: db)
            try repository.clearChange(change.recordID, on: db)
            if let current = current {
                var saved = latest == change ? result : current
                saved.id = result.id
                try repository.writeInsert(saved, on: db)
                if latest != change { try repository.track(result.id, .update, on: db) }
            } else {
                // A local delete canceled the queued insert after the request started.
                try repository.track(result.id, .delete, on: db)
            }
            try repository.clearBaseline(change.recordID, on: db)
            if try repository.change(result.id, on: db) != nil { try repository.setBaseline(result, on: db) }
            try ForeignKeyMapping.remap(table: repository.getName(), local: change.recordID, remote: result.id, on: db)
        } else if latest == change {
            try repository.writeUpdate(result, on: db)
            try repository.clearChange(change.recordID, on: db)
            try repository.clearBaseline(change.recordID, on: db)
        } else {
            // A newer local edit/delete must compare against OUR acknowledged write,
            // not the older pre-upload server baseline, on the next retry.
            try repository.setBaseline(result, on: db)
        }
    }

    private func prepareJournal(on db: Connection) throws {
        try db.execute("""
            CREATE TABLE IF NOT EXISTS sync_uploads (
                tableName TEXT NOT NULL, recordID INTEGER NOT NULL, revision TEXT NOT NULL,
                changeData TEXT NOT NULL, resultData TEXT,
                PRIMARY KEY (tableName, recordID));
            """)
    }

    private func recoverReceipts(on db: Connection) throws {
        let rows = try db.prepare("SELECT recordID, changeData, resultData FROM sync_uploads WHERE tableName = ?", repository.getName()).map { $0 }
        for row in rows {
            guard let id = row[0] as? Int64, let change = row[1] as? String else { throw ServiceError.invalidChange }
            guard let result = row[2] as? String else { throw ServiceError.ambiguousUpload }
            try acknowledge(JSONDecoder().decode(DatabaseChange.self, from: Data(change.utf8)),
                result: JSONDecoder().decode(Model.self, from: Data(result.utf8)), on: db)
            try removeReceipt(Int(id), on: db)
        }
    }

    private func removeReceipt(_ record: Int, on db: Connection) throws {
        try db.run("DELETE FROM sync_uploads WHERE tableName = ? AND recordID = ?", repository.getName(), record)
    }
}
