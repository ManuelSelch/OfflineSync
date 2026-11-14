import Foundation
import SQLite
import Dependencies

public struct Database {
    public var connection: Connection? { getConnection() }
    public var getConnection: () -> Connection?
    public var deleteDB: (String) -> Void
    // Reset is explicit: never enumerate Documents or infer ownership from extensions.
    public var deleteAllDBs: ([String]) -> Void
    public var switchDB: (String) -> Void

    public static let liveValue = Database.live(name: nil)
    public static let testValue: Database = .mock
}

extension Database {
    public static func live(name: String?, directory: URL? = nil) -> Self {
        let directory = directory ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let lock = NSRecursiveLock()
        var activeURL: URL?
        var connection: Connection?

        func file(_ name: String) -> URL? {
            guard !name.isEmpty, name != ".", name != "..",
                  (name as NSString).lastPathComponent == name,
                  !name.contains("/"), !name.contains("\\") else { return nil }
            return directory.appendingPathComponent(name)
        }

        func open(_ name: String?) {
            lock.lock()
            defer { lock.unlock() }
            connection = nil
            activeURL = nil
            guard let name = name, let url = file(name) else { return }
            do {
                connection = try Connection(url.path)
                activeURL = url
            } catch {
                // No stale connection may survive a failed account switch. Repository
                // reads/writes report databaseUnavailable rather than using the old account.
                connection = nil
            }
        }

        func remove(_ name: String) {
            lock.lock()
            defer { lock.unlock() }
            guard let url = file(name) else { return }
            if activeURL == url { connection = nil; activeURL = nil }
            for suffix in ["", "-wal", "-shm"] {
                let target = URL(fileURLWithPath: url.path + suffix)
                if FileManager.default.fileExists(atPath: target.path) {
                    do { try FileManager.default.removeItem(at: target) }
                    catch { print("Unable to delete requested database: \(error.localizedDescription)") }
                }
            }
        }

        open(name)
        return Self(getConnection: {
            lock.lock()
            defer { lock.unlock() }
            return connection
        }, deleteDB: remove,
            deleteAllDBs: { names in for name in Set(names) { remove(name) } }, switchDB: open)
    }

    public static var mock: Self {
        let lock = NSRecursiveLock()
        var connection = try? Connection(.inMemory)
        func set(_ next: Connection?) {
            lock.lock()
            connection = next
            lock.unlock()
        }
        return Self(getConnection: {
            lock.lock()
            defer { lock.unlock() }
            return connection
        }, deleteDB: { _ in set(nil) },
            deleteAllDBs: { _ in set(nil) }, switchDB: { _ in set(try? Connection(.inMemory)) })
    }
}

struct DatabaseKey: DependencyKey {
    static var liveValue = Database.live(name: nil)
    static var mockValue = Database.mock
}

public extension DependencyValues {
    var database: Database {
        get { Self[DatabaseKey.self] }
        set { Self[DatabaseKey.self] = newValue }
    }
}
