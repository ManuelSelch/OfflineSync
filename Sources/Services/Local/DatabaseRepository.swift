import Foundation
import Dependencies
import SQLite
import OfflineSyncCore

public final class DatabaseRepository<Model: TableProtocol> {
    @Dependency(\.database) private var database
    private let table: Table
    private let tableName: String
    private let id = Expression<Int>("id")
    private let tracker = TrackTable()
    private weak var schemaConnection: Connection?
    private let schemaLock = NSLock()

    public init(_ tableName: String) {
        self.tableName = tableName
        table = Table(tableName)
    }

    public func connection() throws -> Connection {
        guard let db = database.connection else { throw ServiceError.databaseUnavailable }
        return db
    }

    // SQLite serializes the entire transaction on its connection queue. Internal
    // write primitives never nest transactions; none span an await or network request.
    @discardableResult
    public func transaction<T>(on db: Connection? = nil, _ body: (Connection) throws -> T) throws -> T {
        let db = try db ?? connection()
        var result: T!
        do {
            try db.transaction {
                try prepare(on: db)
                result = try body(db)
            }
        } catch {
            schemaLock.lock()
            schemaConnection = nil
            schemaLock.unlock()
            throw error
        }
        return result
    }

    private func prepare(on db: Connection) throws {
        schemaLock.lock()
        defer { schemaLock.unlock() }
        guard schemaConnection !== db else { return }
        try tracker.prepare(on: db)
        try ForeignKeyMapping.prepare(on: db)
        try db.run(table.create(ifNotExists: true) { t in
            for (label, value) in Mirror(reflecting: Model()).children {
                guard let name = label else { continue }
                if name == "id" { t.column(id, primaryKey: .default); continue }
                switch Swift.type(of: value) {
                case is String.Type: t.column(Expression<String>(name))
                case is Int.Type: t.column(Expression<Int>(name))
                case is Bool.Type: t.column(Expression<Bool>(name))
                case is Double.Type: t.column(Expression<Double>(name))
                case is String?.Type: t.column(Expression<String?>(name))
                case is Int?.Type: t.column(Expression<Int?>(name))
                case is Bool?.Type: t.column(Expression<Bool?>(name))
                case is Double?.Type: t.column(Expression<Double?>(name))
                default: t.column(Expression<String>(name))
                }
            }
        })
        try db.execute("""
            CREATE TABLE IF NOT EXISTS sync_local_ids (tableName TEXT PRIMARY KEY NOT NULL, lastID INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS sync_baselines (
                tableName TEXT NOT NULL, recordID INTEGER NOT NULL, payload TEXT NOT NULL,
                PRIMARY KEY (tableName, recordID));
            """)
        try ForeignKeyMapping.register(tableName, fields: Model.foreignKeys, on: db)
        schemaConnection = db
    }

    public func getName() -> String { tableName }

    public func get() throws -> [Model] {
        try transaction { try readAll(on: $0) }
    }

    public func get(by record: Int) throws -> Model? {
        try transaction { try read(resolveIdentity(record, on: $0), on: $0) }
    }

    func readAll(on db: Connection) throws -> [Model] {
        try db.prepare(table).map { try $0.decode() }
    }

    func read(_ record: Int, on db: Connection) throws -> Model? {
        guard let row = try db.pluck(table.filter(id == record)) else { return nil }
        let record: Model = try row.decode()
        return record
    }

    func changes(on db: Connection) throws -> [DatabaseChange] { try tracker.changes(tableName, on: db) }
    func change(_ record: Int, on db: Connection) throws -> DatabaseChange? { try tracker.change(record, tableName, on: db) }
    func clearChange(_ record: Int, on db: Connection) throws { try tracker.clear(record, tableName, on: db) }
    func track(_ record: Int, _ kind: DatabaseChangeType, on db: Connection) throws { try tracker.record(record, tableName, kind, on: db) }

    func writeInsert(_ item: Model, on db: Connection) throws {
        try db.run(table.insert(or: .abort, encodable: item))
        try ForeignKeyMapping.normalize(item.id, table: tableName, fields: Model.foreignKeys, on: db)
    }
    func writeUpdate(_ item: Model, on db: Connection) throws {
        guard try db.run(table.filter(id == item.id).update(item)) == 1 else { throw ServiceError.recordMissing }
        try ForeignKeyMapping.normalize(item.id, table: tableName, fields: Model.foreignKeys, on: db)
    }
    func writeDelete(_ record: Int, on db: Connection) throws { try db.run(table.filter(id == record).delete()) }

    public func create(_ item: Model) throws {
        try transaction { db in
            var item = item
            // -1 is the app's unsaved sentinel. Server IDs are nonnegative.
            let minimum = try db.scalar(table.select(id.min)) ?? -1
            let last = try db.scalar("SELECT lastID FROM sync_local_ids WHERE tableName = ?", tableName) as? Int64
            let previous = min(-1, minimum, last.map(Int.init) ?? -1)
            guard previous > Int.min else { throw ServiceError.invalidIdentity }
            item.id = previous - 1
            try db.run("INSERT OR REPLACE INTO sync_local_ids (tableName, lastID) VALUES (?, ?)", tableName, item.id)
            try writeInsert(item, on: db)
            try track(item.id, .insert, on: db)
        }
    }

    func baseline(_ record: Int, on db: Connection) throws -> Model? {
        guard let payload = try db.scalar("SELECT payload FROM sync_baselines WHERE tableName = ? AND recordID = ?", tableName, record) as? String else { return nil }
        return try JSONDecoder().decode(Model.self, from: Data(payload.utf8))
    }

    func setBaseline(_ item: Model, on db: Connection) throws {
        try db.run("INSERT OR REPLACE INTO sync_baselines (tableName, recordID, payload) VALUES (?, ?, ?)",
            tableName, item.id, String(decoding: try JSONEncoder().encode(item), as: UTF8.self))
    }

    private func captureBaseline(_ record: Int, on db: Connection) throws {
        if try change(record, on: db) == nil, let original = try read(record, on: db) {
            try setBaseline(original, on: db)
        }
    }

    func clearBaseline(_ record: Int, on db: Connection) throws {
        try db.run("DELETE FROM sync_baselines WHERE tableName = ? AND recordID = ?", tableName, record)
    }

    public func insert(_ item: Model, isTrack: Bool) throws {
        try transaction { db in
            try writeInsert(item, on: db)
            if isTrack { try track(item.id, .insert, on: db) }
            else { try clearBaseline(item.id, on: db) }
        }
    }

    private func resolveIdentity(_ record: Int, on db: Connection) throws -> Int {
        let mapped = try db.scalar("SELECT remoteID FROM sync_id_mapping WHERE parent = ? AND localID = ?", tableName, record) as? Int64
        return mapped.map(Int.init) ?? record
    }

    public func update(_ item: Model, isTrack: Bool) throws {
        try transaction { db in
            var item = item
            item.id = try resolveIdentity(item.id, on: db)
            if isTrack { try captureBaseline(item.id, on: db) }
            try writeUpdate(item, on: db)
            if isTrack { try track(item.id, .update, on: db) }
            else { try clearBaseline(item.id, on: db) }
        }
    }

    public func delete(_ record: Int, isTrack: Bool) throws {
        try transaction { db in
            let record = try resolveIdentity(record, on: db)
            if isTrack, try read(record, on: db) == nil {
                if try change(record, on: db)?.type == .delete { return }
                throw ServiceError.recordMissing
            }
            if isTrack { try captureBaseline(record, on: db) }
            try writeDelete(record, on: db)
            if isTrack { try track(record, .delete, on: db) }
            else { try clearBaseline(record, on: db) }
        }
    }

    public func getChanges() throws -> [DatabaseChange] { try transaction { try changes(on: $0) } }

    public func replaceSnapshot(_ records: [Model], on db: Connection) throws {
        try transaction(on: db) { db in
            try db.run(table.delete())
            for record in records { try writeInsert(record, on: db) }
        }
    }
}
