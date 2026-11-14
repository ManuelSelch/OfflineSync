import XCTest
import Foundation
import OfflineSyncServices

final class DatabaseIsolationTests: XCTestCase {
    private var accounts: DatabaseDriver!
    override func setUpWithError() throws { accounts = try DatabaseDriver() }
    override func tearDownWithError() throws { try accounts?.close(); accounts = nil }

    func testDeletingInactiveAccountDoesNotDeleteActiveAccount() throws {
        accounts.deleteAccountB()

        accounts.shouldKeepAccountA()
        accounts.shouldRemoveAccountB()
        accounts.shouldKeepUnrelatedFiles()
    }

    func testResetDeletesOnlyExplicitAccountFiles() throws {
        accounts.resetAccounts()

        accounts.shouldRemoveAccountA()
        accounts.shouldRemoveAccountB()
        accounts.shouldKeepUnrelatedFiles()
    }

    func testPathTraversalCannotDeleteActiveOrUnrelatedFiles() throws {
        accounts.attemptPathTraversal()

        accounts.shouldKeepAccountA()
        accounts.shouldKeepUnrelatedFiles()
    }

    func testFailedSwitchCannotReusePreviousAccountConnection() throws {
        accounts.switchToInvalidAccount()

        accounts.shouldHaveNoConnection()
        accounts.shouldKeepAccountAFile()
    }
}

private final class DatabaseDriver {
    private let directory: URL
    private var database: Database!
    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("database-isolation-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            try Data("sentinel".utf8).write(to: directory.appendingPathComponent("unrelated.sqlite"))
            try Data("notes".utf8).write(to: directory.appendingPathComponent("notes.txt"))
            database = .live(name: "b.sqlite", directory: directory)
            database.switchDB("a.sqlite")
        } catch { try? FileManager.default.removeItem(at: directory); throw error }
    }
    func close() throws { database = nil; try FileManager.default.removeItem(at: directory) }
    func deleteAccountB() { database.deleteDB("b.sqlite") }
    func resetAccounts() { database.deleteAllDBs(["a.sqlite", "b.sqlite"]) }
    func attemptPathTraversal() { database.deleteDB("../a.sqlite"); database.deleteDB("../unrelated.sqlite") }
    func switchToInvalidAccount() { database.switchDB("../invalid.sqlite") }
    func shouldKeepAccountA(file: StaticString = #filePath, line: UInt = #line) {
        shouldKeepAccountAFile(file: file, line: line)
        XCTAssertNotNil(database.connection, file: file, line: line)
    }
    func shouldKeepAccountAFile(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("a.sqlite").path), file: file, line: line)
    }
    func shouldRemoveAccountA(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("a.sqlite").path), file: file, line: line)
        shouldHaveNoConnection(file: file, line: line)
    }
    func shouldRemoveAccountB(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("b.sqlite").path), file: file, line: line)
    }
    func shouldHaveNoConnection(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(database.connection, file: file, line: line)
    }
    func shouldKeepUnrelatedFiles(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("unrelated.sqlite")), Data("sentinel".utf8), file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("notes.txt")), Data("notes".utf8), file: file, line: line)
    }
}
