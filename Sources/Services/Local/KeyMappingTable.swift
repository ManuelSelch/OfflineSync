import Foundation
import SQLite
import OfflineSyncCore

// Metadata lives in the same SQLite database as the records and acknowledgements.
// Registering child tables also makes remapping independent of service construction order.
enum ForeignKeyMapping {
    static func prepare(on db: Connection) throws {
        try db.execute("""
            CREATE TABLE IF NOT EXISTS sync_relationships (
                child TEXT NOT NULL, field TEXT NOT NULL, parent TEXT NOT NULL,
                PRIMARY KEY (child, field));
            CREATE TABLE IF NOT EXISTS sync_id_mapping (
                parent TEXT NOT NULL, localID INTEGER NOT NULL, remoteID INTEGER NOT NULL,
                PRIMARY KEY (parent, localID));
            """)
    }

    static func register(_ table: String, fields: [String: String], on db: Connection) throws {
        for (field, parent) in fields {
            try db.run("INSERT OR REPLACE INTO sync_relationships (child, field, parent) VALUES (?, ?, ?)", table, field, parent)
        }
    }

    static func normalize(_ record: Int, table: String, fields: [String: String], on db: Connection) throws {
        for (field, parent) in fields {
            try db.run("""
                UPDATE \(quote(table)) SET \(quote(field)) = (
                    SELECT remoteID FROM sync_id_mapping WHERE parent = ? AND localID = \(quote(field))
                ) WHERE id = ? AND EXISTS (
                    SELECT 1 FROM sync_id_mapping WHERE parent = ? AND localID = \(quote(field))
                )
                """, parent, record, parent)
        }
    }

    static func remap(table: String, local: Int, remote: Int, on db: Connection) throws {
        guard local != remote else { return }
        try db.run("INSERT INTO sync_id_mapping (parent, localID, remoteID) VALUES (?, ?, ?)", table, local, remote)
        let relationships = try db.prepare("SELECT child, field FROM sync_relationships WHERE parent = ?", table).map { $0 }
        let tracker = TrackTable()
        for row in relationships {
            guard let child = row[0] as? String, let field = row[1] as? String else { throw ServiceError.invalidChange }
            let records = try db.prepare("SELECT id FROM \(quote(child)) WHERE \(quote(field)) = ?", local).map { $0 }
            try db.run("UPDATE \(quote(child)) SET \(quote(field)) = ? WHERE \(quote(field)) = ?", remote, local)
            for record in records {
                guard let id = record[0] as? Int64 else { throw ServiceError.invalidChange }
                try tracker.record(Int(id), child, .update, on: db)
            }
        }
    }

    private static func quote(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
}
