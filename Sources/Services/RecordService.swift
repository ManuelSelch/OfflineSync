import OfflineSyncCore
import Moya

public protocol IRecordService<Model> {
    associatedtype Model: TableProtocol
    func get() throws -> [Model]
    func create(_ model: Model) throws
    func update(_ model: Model) throws
    func delete(_ id: Int) throws
    func fetch() async throws -> [Model]
    func sync() async throws -> [Model]
    func getChanges() throws -> [DatabaseChange]
    func setPlugins(_ plugins: [PluginType])
}

open class RecordService<Model: TableProtocol>: IRecordService {
    public let repository: DatabaseRepository<Model>
    public var requestService: any RequestServiceProtocol<Model>

    public init(repository: DatabaseRepository<Model>, requestService: any RequestServiceProtocol<Model>) {
        self.repository = repository
        self.requestService = requestService
    }

    public func get() throws -> [Model] { try repository.get() }
    public func getRecord(_ id: Int) throws -> Model? { try repository.get(by: id) }
    public func create(_ model: Model) throws { try repository.create(model) }
    public func update(_ model: Model) throws { try repository.update(model, isTrack: true) }
    public func delete(_ id: Int) throws { try repository.delete(id, isTrack: true) }
    public func fetch() async throws -> [Model] { try await requestService.fetch() }
    public func getChanges() throws -> [DatabaseChange] { try repository.getChanges() }
    public func setPlugins(_ plugins: [PluginType]) { requestService.setPlugins(plugins) }

    public func confirmCreatedRecord(_ localID: Int, record: Model) throws {
        let requests = requestService
        let sync = SyncService(repository: repository,
            remoteInsert: { try await requests.insert($0) },
            remoteUpdate: { try await requests.update($0) },
            remoteDelete: { try await requests.delete($0) })
        try sync.confirmCreatedRecord(localID, record: record)
    }

    open func sync() async throws -> [Model] {
        let session = try SyncSession(connection: repository.connection())
        try session.check()
        // Hold this immutable service reference for the entire operation.
        let requests = requestService
        let remote = try await requests.fetch()
        try session.check()
        return try await synchronize(remote, session: session)
    }

    public func synchronize(_ remote: [Model], session: SyncSession, incremental: Bool = false,
                            remoteLookup: ((Int) async throws -> Model?)? = nil) async throws -> [Model] {
        let requests = requestService
        let sync = SyncService(repository: repository,
            remoteInsert: { try await requests.insert($0) },
            remoteUpdate: { try await requests.update($0) },
            remoteDelete: { try await requests.delete($0) })
        return try await sync.sync(remoteRecords: remote, session: session, incremental: incremental, remoteLookup: remoteLookup)
    }
}
