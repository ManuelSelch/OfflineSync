import XCTest
import Foundation
import SQLite
import Moya
import Dependencies
import OfflineSyncCore
@testable import OfflineSyncServices

final class OfflineSyncTests: XCTestCase {
    private var sync: SyncDriver!

    override func setUpWithError() throws { sync = try SyncDriver() }
    override func tearDownWithError() throws { try sync?.close(); sync = nil }

    func testFailedFetchRetainsPendingEdit() async throws {
        try sync.cache("cached")
        try sync.edit("offline")
        sync.failFetch()

        await sync.shouldRejectSync()

        sync.shouldHaveLocal("offline")
        sync.shouldHavePending(.update)
    }

    func testMissingRemoteRecordPreservesPendingEditAsConflict() async throws {
        try sync.cache("cached")
        try sync.edit("offline")
        sync.omitRemoteRecords()

        await sync.shouldRejectSync()

        sync.shouldHaveLocal("offline")
        sync.shouldHavePending(.update)
        sync.shouldHaveSentUpdates(0)
    }

    func testRemoteEditAfterOfflineEditIsPreservedAsConflict() async throws {
        try sync.cache("original")
        try sync.edit("offline")
        sync.changeRemoteName("other device")

        await sync.shouldRejectSync()

        sync.shouldHaveLocal("offline")
        sync.shouldHavePending(.update)
        sync.shouldHaveRemote("other device")
        sync.shouldHaveSentUpdates(0)
    }

    func testRemoteEditAfterLocalDeleteIsPreservedAsConflict() async throws {
        try sync.cache("original")
        try sync.deleteCachedRecord()
        sync.changeRemoteName("other device")

        await sync.shouldRejectSync()

        sync.shouldHavePending(.delete)
        sync.shouldHaveRemote("other device")
    }

    func testNextSyncCanUploadEditMadeDuringPreviousUpload() async throws {
        try sync.cache("original")
        try sync.edit("first")
        sync.editDuringUpdate("latest")
        try await sync.run()
        sync.stopEditingDuringUpdate()

        try await sync.run()

        sync.shouldHaveLocal("latest")
        sync.shouldHaveRemote("latest")
        sync.shouldHaveNoPendingChanges()
    }

    func testOmittedCleanRecordIsNotProofOfDeletion() async throws {
        try sync.cache("cached")
        sync.omitRemoteRecords()

        try await sync.run()

        sync.shouldHaveLocal("cached")
    }

    func testNewerEditIsNotAcknowledgedByOlderUpdate() async throws {
        try sync.cache("cached")
        try sync.edit("first")
        sync.editDuringUpdate("latest")

        try await sync.run()

        sync.shouldHaveLocal("latest")
        sync.shouldHavePending(.update)
    }

    func testDeleteDuringUpdateIsNotResurrected() async throws {
        try sync.cache("cached")
        try sync.edit("first")
        sync.deleteDuringUpdate()

        try await sync.run()

        sync.shouldHaveNoLocalRecords()
        sync.shouldHavePending(.delete)
    }

    func testEditUsingPreUploadIdentityTargetsAcknowledgedServerRecord() async throws {
        try sync.create("first")
        try sync.rememberLocalIdentity()
        try await sync.run()

        try sync.editUsingRememberedIdentity("edited after upload")

        sync.shouldHaveLocal("edited after upload", id: 100)
        sync.shouldHavePending(.update)
    }

    func testDeleteUsingPreUploadIdentityTargetsAcknowledgedServerRecord() async throws {
        try sync.create("first")
        try sync.rememberLocalIdentity()
        try await sync.run()

        try sync.deleteUsingRememberedIdentity()
        try await sync.run()

        sync.shouldHaveNoLocalRecords()
        sync.shouldHaveNoRemoteRecords()
        sync.shouldHaveNoPendingChanges()
    }

    func testEditDuringCreateMovesNewerEditToServerIdentity() async throws {
        try sync.create("first")
        sync.editDuringCreate("latest")

        try await sync.run()

        sync.shouldHaveLocal("latest", id: 100)
        sync.shouldHavePending(.update)
        sync.shouldHaveSentCreates(1)
    }

    func testDeleteDuringCreateQueuesServerDelete() async throws {
        try sync.create("first")
        sync.deleteDuringCreate()

        try await sync.run()

        sync.shouldHaveNoLocalRecords()
        sync.shouldHavePending(.delete)
        try await sync.run()
        sync.shouldHaveNoPendingChanges()
        sync.shouldHaveNoRemoteRecords()
    }

    func testCanceledCreateIdentityCannotBeReusedByNewCreate() async throws {
        try sync.create("first")
        sync.replaceDuringCreate("replacement")

        try await sync.run()

        sync.shouldHaveLocal("replacement")
        sync.shouldHavePending(.insert)
        sync.shouldHavePending(.delete)
    }

    func testLostCreateResponseNeverBlindlyRepeatsPOST() async throws {
        try sync.create("first")
        sync.loseCreateResponse()

        await sync.shouldRejectSync()
        try sync.reopen()
        await sync.shouldRejectSync()

        sync.shouldHaveSentCreates(1)
        sync.shouldHavePending(.insert)
        sync.shouldHaveLocal("first")
    }

    func testConfirmedAmbiguousCreateCanBeRecoveredWithoutRepeatingPOST() async throws {
        try sync.create("first")
        sync.loseCreateResponse()
        await sync.shouldRejectSync()
        try sync.reopen()

        try sync.confirmServerAcceptedCreate()
        try await sync.run()

        sync.shouldHaveSentCreates(1)
        sync.shouldHaveLocal("first", id: 100)
        sync.shouldHaveNoPendingChanges()
    }

    func testReceiptSurvivesFailedLocalCommitAndReopen() async throws {
        try sync.create("first")
        try sync.rejectServerRecordInserts()

        await sync.shouldRejectSync()
        try sync.allowServerRecordInserts()
        try sync.reopen()
        try await sync.run()

        sync.shouldHaveSentCreates(1)
        sync.shouldHaveLocal("first", id: 100)
        sync.shouldHaveNoPendingChanges()
    }

    func testFailedTrackingWriteRollsBackRecordAndIdentityAllocation() throws {
        try sync.rejectTrackingWrites()

        sync.shouldRejectCreate("first")

        sync.shouldHaveNoLocalRecords()
        sync.shouldHaveNoPendingChanges()
    }

    func testUnchangedSyncDoesNotRewriteRecords() async throws {
        try sync.cache("cached")
        try sync.rejectRecordUpdates()

        try await sync.run()

        sync.shouldHaveLocal("cached")
    }

    func testDuplicateRemoteIDsRejectBeforeUploading() async throws {
        try sync.cache("cached")
        try sync.edit("offline")
        sync.duplicateRemoteRecord()

        await sync.shouldRejectSync()

        sync.shouldHaveLocal("offline")
        sync.shouldHaveSentUpdates(0)
    }

    func testPendingUpdateCanUploadWhenDeltaContainsNoChangedRemoteRows() async throws {
        try sync.cache("original")
        try sync.edit("offline")

        try await sync.runEmptyDelta()

        sync.shouldHaveRemote("offline")
        sync.shouldHaveNoPendingChanges()
    }

    func testDeltaRevalidatesPendingWriteAgainstCurrentRemoteState() async throws {
        try sync.cache("original")
        try sync.edit("offline")
        sync.changeRemoteName("other device")

        await sync.shouldRejectEmptyDelta()

        sync.shouldHaveRemote("other device")
        sync.shouldHaveLocal("offline")
        sync.shouldHavePending(.update)
    }

    func testPendingDeleteCanUploadWhenDeltaContainsNoChangedRemoteRows() async throws {
        try sync.cache("original")
        try sync.deleteCachedRecord()

        try await sync.runEmptyDelta()

        sync.shouldHaveNoRemoteRecords()
        sync.shouldHaveNoPendingChanges()
    }

    func testOverlappingSyncIsRejectedWithoutSecondUpload() async throws {
        try sync.create("first")
        try await sync.runOverlappingSyncs()

        sync.shouldHaveSentCreates(1)
        sync.shouldHaveNoPendingChanges()
    }
}

private struct Item: TableProtocol {
    var id = -1
    var name = ""
    init() {}
    init(_ id: Int, _ name: String) { self.id = id; self.name = name }
}

private enum InjectedFailure: Error { case unavailable, responseLost }

private final class Remote: RequestServiceProtocol {
    var records: [Item] = []
    var creates = 0
    var updates = 0
    var fetchFails = false
    var responseLost = false
    var onInsert: (() throws -> Void)?
    var onUpdate: (() throws -> Void)?
    var onFetch: (() async throws -> Void)?
    func setPlugins(_ plugins: [Moya.PluginType]) {}
    func fetch() async throws -> [Item] {
        try await onFetch?()
        if fetchFails { throw InjectedFailure.unavailable }
        return records
    }
    func insert(_ item: Item) async throws -> Item {
        creates += 1
        try onInsert?()
        var result = item
        result.id = 99 + creates
        records.append(result)
        if responseLost { throw InjectedFailure.responseLost }
        return result
    }
    func update(_ item: Item) async throws -> Item {
        updates += 1
        try onUpdate?()
        records = [item]
        return item
    }
    func delete(_ id: Int) async throws { records.removeAll { $0.id == id } }
}

private final class SyncDriver {
    private let directory: URL
    private var db: Connection!
    private let previousMode: DependencyValues.Mode
    private let previousDB: Database
    private let remote = Remote()
    private var repository: DatabaseRepository<Item>!
    private var service: RecordService<Item>!
    private var rememberedIdentity: Int?

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("offlinesync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do { db = try Connection(directory.appendingPathComponent("test.sqlite").path) }
        catch { try? FileManager.default.removeItem(at: directory); throw error }
        previousMode = DependencyValues.mode
        DependencyValues.mode = .mock
        previousDB = DependencyValues[\.database]
        var database = Database.mock
        database.getConnection = { [unowned self] in self.db }
        database.deleteDB = { _ in XCTFail("No real reset is allowed") }
        database.deleteAllDBs = { _ in XCTFail("No real reset is allowed") }
        database.switchDB = { _ in XCTFail("No real account switch is allowed") }
        DependencyValues[\.database] = database
        makeService()
        _ = try repository.get()
    }

    func close() throws {
        service = nil
        repository = nil
        db = nil
        DependencyValues[\.database] = previousDB
        DependencyValues.mode = previousMode
        try FileManager.default.removeItem(at: directory)
    }
    private func makeService() {
        repository = DatabaseRepository("items")
        service = RecordService(repository: repository, requestService: remote)
    }
    func reopen() throws {
        service = nil; repository = nil; db = nil
        db = try Connection(directory.appendingPathComponent("test.sqlite").path)
        makeService()
    }
    func cache(_ name: String) throws {
        try repository.insert(Item(1, name), isTrack: false)
        remote.records = [Item(1, name)]
    }
    func create(_ name: String) throws { try service.create(Item(-1, name)) }
    func edit(_ name: String) throws { try service.update(Item(1, name)) }
    func rememberLocalIdentity() throws { rememberedIdentity = try repository.get().first!.id }
    func editUsingRememberedIdentity(_ name: String) throws { try service.update(Item(rememberedIdentity!, name)) }
    func deleteUsingRememberedIdentity() throws { try service.delete(rememberedIdentity!) }
    func deleteCachedRecord() throws { try service.delete(1) }
    func changeRemoteName(_ name: String) { remote.records = [Item(1, name)] }
    func stopEditingDuringUpdate() { remote.onUpdate = nil }
    func failFetch() { remote.fetchFails = true }
    func omitRemoteRecords() { remote.records = [] }
    func duplicateRemoteRecord() { remote.records += remote.records }
    func loseCreateResponse() { remote.responseLost = true }
    func confirmServerAcceptedCreate() throws {
        let local = try repository.get().first!
        try service.confirmCreatedRecord(local.id, record: remote.records.first!)
    }
    func editDuringUpdate(_ name: String) { remote.onUpdate = { [unowned self] in try edit(name) } }
    func deleteDuringUpdate() { remote.onUpdate = { [unowned self] in try service.delete(1) } }
    func editDuringCreate(_ name: String) {
        remote.onInsert = { [unowned self] in
            var latest = try repository.get().first!
            latest.name = name
            try service.update(latest)
        }
    }
    func deleteDuringCreate() {
        remote.onInsert = { [unowned self] in try service.delete(repository.get().first!.id) }
    }
    func replaceDuringCreate(_ name: String) {
        remote.onInsert = { [unowned self] in
            try service.delete(repository.get().first!.id)
            try create(name)
        }
    }
    func rejectTrackingWrites() throws {
        try db.execute("CREATE TRIGGER fail_track BEFORE INSERT ON track BEGIN SELECT RAISE(ABORT, 'track failure'); END")
    }
    func rejectRecordUpdates() throws {
        try db.execute("CREATE TRIGGER fail_update BEFORE UPDATE ON items BEGIN SELECT RAISE(ABORT, 'update failure'); END")
    }
    func rejectServerRecordInserts() throws {
        try db.execute("CREATE TRIGGER fail_insert BEFORE INSERT ON items WHEN NEW.id >= 0 BEGIN SELECT RAISE(ABORT, 'insert failure'); END")
    }
    func allowServerRecordInserts() throws { try db.execute("DROP TRIGGER fail_insert") }
    func run() async throws { _ = try await service.sync() }
    func runEmptyDelta() async throws {
        let session = try SyncSession(connection: repository.connection())
        _ = try await service.synchronize([], session: session, incremental: true,
            remoteLookup: { [remote] id in remote.records.first { $0.id == id } })
    }
    func runOverlappingSyncs() async throws {
        // The first fetch keeps its lease while a second sync attempts to acquire it.
        remote.onFetch = { [unowned self] in
            remote.onFetch = nil
            await shouldRejectSync()
            await shouldRejectSync()
        }
        try await run()
    }
    func shouldRejectSync(file: StaticString = #filePath, line: UInt = #line) async {
        do { try await run(); XCTFail("Expected rejected sync", file: file, line: line) } catch {}
    }
    func shouldRejectEmptyDelta(file: StaticString = #filePath, line: UInt = #line) async {
        do { try await runEmptyDelta(); XCTFail("Expected conflict from current remote state", file: file, line: line) } catch {}
    }
    func shouldRejectCreate(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertThrowsError(try create(name), file: file, line: line)
    }
    func shouldHaveLocal(_ name: String, id: Int? = nil, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(try repository.get().contains { $0.name == name && (id == nil || $0.id == id) }, file: file, line: line)
    }
    func shouldHaveNoLocalRecords(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(try repository.get().count, 0, file: file, line: line)
    }
    func shouldHavePending(_ type: DatabaseChangeType, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(try repository.getChanges().contains { $0.type == type }, file: file, line: line)
    }
    func shouldHaveNoPendingChanges(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(try repository.getChanges().count, 0, file: file, line: line)
    }
    func shouldHaveSentCreates(_ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(remote.creates, count, file: file, line: line)
    }
    func shouldHaveSentUpdates(_ count: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(remote.updates, count, file: file, line: line)
    }
    func shouldHaveRemote(_ name: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(remote.records.map(\.name), [name], file: file, line: line)
    }
    func shouldHaveNoRemoteRecords(file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(remote.records.isEmpty, file: file, line: line)
    }
}
