import Foundation
import Combine
import Moya
import Dependencies

import OfflineSyncCore

public protocol RequestServiceProtocol<Model> {
    associatedtype Model: TableProtocol
    
    func setPlugins(_ plugins: [PluginType])
    
    func fetch() async throws -> [Model]
    func insert(_ model: Model) async throws -> Model
    func update(_ model: Model) async throws -> Model
    func delete(_ id: Int) async throws
}

open class RequestService<Model: TableProtocol, API: TargetType>: RequestServiceProtocol {
    public var fetchMethod:  (() -> API)? = nil
    public var insertMethod: ((Model) -> API)? = nil
    public var updateMethod: ((Model) -> API)? = nil
    public var deleteMethod: ((Int) -> API)? = nil
    
    public var provider: MoyaProvider<API>
    
    public var _setPlugins: ([PluginType]) -> (MoyaProvider<API>)
    
    public init(
        fetchMethod:  (() -> API)? = nil,
        insertMethod: ((Model) -> API)? = nil,
        updateMethod: ((Model) -> API)? = nil,
        deleteMethod: ((Int) -> API)? = nil,
        
        provider: MoyaProvider<API>,
        _setPlugins: @escaping ([PluginType]) -> MoyaProvider<API>
    ) {
        self.fetchMethod = fetchMethod
        self.insertMethod = insertMethod
        self.updateMethod = updateMethod
        self.deleteMethod = deleteMethod
        self.provider = provider
        self._setPlugins = _setPlugins
    }
    
    public func setPlugins(_ plugins: [PluginType]) {
        self.provider = _setPlugins(plugins)
    }
    
    open func fetch() async throws -> [Model] {
        guard let fetchMethod = fetchMethod else {
            throw ServiceError.remoteMethodNotDefined
        }
        
        if let response: [Model] = try await request(provider, fetchMethod()) {
            return response
        }
        throw ServiceError.decodeFailed
    }
    
    public func insert(_ model: Model) async throws -> Model {
        guard let insertMethod = insertMethod else {
            throw ServiceError.remoteMethodNotDefined
        }
        
        if let response: Model = try await request(provider, insertMethod(model)) {
            return response
        }
        throw ServiceError.decodeFailed
    }
    
    public func update(_ model: Model) async throws -> Model {
        guard let updateMethod = updateMethod else {
            throw ServiceError.remoteMethodNotDefined
        }
        
        if let response: Model = try await request(provider, updateMethod(model)) {
            return response
        }
        throw ServiceError.decodeFailed
    }
    
    public func delete(_ id: Int) async throws {
        guard let deleteMethod = deleteMethod else {
            throw ServiceError.remoteMethodNotDefined
        }
        
        let _: Model? = try await request(provider, deleteMethod(id))
    }
    
    public func request<Response: Decodable, Target: TargetType>(_ provider: MoyaProvider<Target>, _ method: Target) async throws -> Response? {
        let response = try await requestResponse(provider, method)
        if response.statusCode == 204 { return nil }
        return try JSONDecoder().decode(Response.self, from: response.data)
    }

    public func requestResponse<Target: TargetType>(_ provider: MoyaProvider<Target>, _ method: Target) async throws -> Moya.Response {
        let operation = CancellableRequest()
        let response = try await withTaskCancellationHandler(operation: {
            try await withCheckedThrowingContinuation { continuation in
                operation.start(continuation, provider: provider, target: method)
            }
        }, onCancel: { operation.cancel() })
        try _Concurrency.Task.checkCancellation()
        guard (200..<300).contains(response.statusCode) else { throw ServiceError.httpStatus(response.statusCode) }
        return response
    }
}

// Cancellation resumes the continuation exactly once, even before provider.request
// returns its token or when an immediately stubbed request calls back synchronously.
private final class CancellableRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Moya.Response, Error>?
    private var token: Moya.Cancellable?
    private var cancelled = false

    func start<T: TargetType>(_ continuation: CheckedContinuation<Moya.Response, Error>, provider: MoyaProvider<T>, target: T) {
        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        lock.unlock()
        let token = provider.request(target) { [self] result in
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(with: result.mapError { $0 as Error })
        }
        lock.lock()
        self.token = token
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { token.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let continuation = self.continuation
        self.continuation = nil
        let token = self.token
        lock.unlock()
        token?.cancel()
        continuation?.resume(throwing: CancellationError())
    }
}

extension RequestService {
    public static func live(
        fetchMethod:  @escaping () -> API,
        insertMethod: ((Model) -> API)? = nil,
        updateMethod: ((Model) -> API)? = nil,
        deleteMethod: ((Int) -> API)? = nil
    ) -> RequestService
    {
        return .init(
            fetchMethod: fetchMethod,
            insertMethod: insertMethod,
            updateMethod: updateMethod,
            deleteMethod: deleteMethod,
            provider: MoyaProvider<API>(),
            _setPlugins: { plugins in
                return MoyaProvider<API>(plugins: plugins)
            }
        )
    }
    
    public static func mock(
        fetchMethod:  @escaping () -> API,
        insertMethod: ((Model) -> API)? = nil,
        updateMethod: ((Model) -> API)? = nil,
        deleteMethod: ((Int) -> API)? = nil
    ) -> RequestService
    {
        return .init(
            fetchMethod: fetchMethod,
            insertMethod: insertMethod,
            updateMethod: updateMethod,
            deleteMethod: deleteMethod,
            provider: MoyaProvider<API>(stubClosure: MoyaProvider.immediatelyStub),
            _setPlugins: { plugins in
                return MoyaProvider<API>(stubClosure: MoyaProvider.immediatelyStub, plugins: plugins)
            }
        )
    }
}
