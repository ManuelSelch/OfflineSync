import Foundation
import SQLite
import Dependencies
import OfflineSyncCore

public final class TrackTable {
    @Dependency(\.database) private var database
    private let table = Table("track")
    private let id = Expression<Int>("id")
    private let type = Expression<Int>("type")
    private let recordID = Expression<Int>("recordID")
    private let tableName = Expression<String>("tableName")
    private let timestamp = Expression<String>("timestamp")

    public init() {}

    func prepare(on db: Connection) throws {
        try db.run(table.create(ifNotExists: true) { t in
            t.column(id, primaryKey: .default)
            t.column(type)
            t.column(recordID)
            t.column(tableName)
            t.column(timestamp)
        })
        try db.run(table.createIndex(tableName, recordID, ifNotExists: true))
    }

    func changes(_ name: String, on db: Connection) throws -> [DatabaseChange] {
        try db.prepare(table.filter(tableName == name).order(id)).map { row in
            guard let kind = DatabaseChangeType(rawValue: row[type]) else { throw ServiceError.invalidChange }
            return DatabaseChange(id: row[id], type: kind, recordID: row[recordID], tableName: row[tableName], timestamp: row[timestamp])
        }
    }

    func change(_ record: Int, _ name: String, on db: Connection) throws -> DatabaseChange? {
        guard let row = try db.pluck(table.filter(tableName == name && recordID == record)) else { return nil }
        guard let kind = DatabaseChangeType(rawValue: row[type]) else { throw ServiceError.invalidChange }
        return DatabaseChange(id: row[id], type: kind, recordID: row[recordID], tableName: row[tableName], timestamp: row[timestamp])
    }

    func clear(_ record: Int, _ name: String, on db: Connection) throws {
        try db.run(table.filter(tableName == name && recordID == record).delete())
    }

    // Always advances the revision, including an edit to a pending insert.
    func record(_ record: Int, _ name: String, _ kind: DatabaseChangeType, on db: Connection) throws {
        let old = try change(record, name, on: db)
        try clear(record, name, on: db)
        if kind == .delete && old?.type == .insert { return }
        let effective = kind == .update && old?.type == .insert ? .insert : kind
        try db.run(table.insert(type <- effective.rawValue, recordID <- record,
            tableName <- name, timestamp <- "\(Date().timeIntervalSince1970):\(UUID().uuidString)"))
    }

    public func getChanges(_ name: String) throws -> [DatabaseChange] {
        guard let db = database.connection else { throw ServiceError.databaseUnavailable }
        var result: [DatabaseChange] = []
        try db.transaction { try prepare(on: db); result = try changes(name, on: db) }
        return result
    }

    public func getChange(_ record: Int, _ name: String) throws -> DatabaseChange? {
        guard let db = database.connection else { throw ServiceError.databaseUnavailable }
        var result: DatabaseChange?
        try db.transaction { try prepare(on: db); result = try change(record, name, on: db) }
        return result
    }
}

struct TrackTableKey: DependencyKey {
    static var liveValue = TrackTable()
    static var mockValue = TrackTable()
}

public extension DependencyValues {
    var track: TrackTable {
        get { Self[TrackTableKey.self] }
        set { Self[TrackTableKey.self] = newValue }
    }
}
