import XCTest
import Foundation
import Moya
import OfflineSyncCore
import OfflineSyncServices

private struct RequestRecord: TableProtocol {
    var id = 1
    var name = "fixture"
    init() {}
}

private enum RequestAPI: TargetType {
    case fetch
    var baseURL: URL { URL(string: "https://request-fixture.invalid")! }
    var path: String { "/records" }
    var method: Moya.Method { .get }
    var task: Moya.Task { .requestPlain }
    var headers: [String: String]? { nil }
}

final class RequestServiceTests: XCTestCase {
    func testHTTPErrorIsNotDecodedAsSuccessfulData() async throws {
        let service = makeService(status: 401)

        do {
            _ = try await service.fetch()
            XCTFail("A decodable error body must still reject the request")
        } catch ServiceError.httpStatus(401) {}
    }

    func testNoContentIsNotAnAuthoritativeEmptyCollection() async throws {
        let service = makeService(status: 204)

        do {
            _ = try await service.fetch()
            XCTFail("A missing collection body must not become an empty snapshot")
        } catch ServiceError.decodeFailed {}
    }

    func testTaskCancellationCancelsAndResumesPendingRequest() async throws {
        let started = expectation(description: "stub request started")
        let finished = expectation(description: "cancellation completed promptly")
        let service = makeService(status: 200, delay: 10, onStart: { started.fulfill() })
        let task = _Concurrency.Task {
            defer { finished.fulfill() }
            do {
                _ = try await service.fetch()
                XCTFail("Cancelled fetch must not return records")
            } catch is CancellationError {}
        }
        await fulfillment(of: [started], timeout: 2)

        task.cancel()

        await fulfillment(of: [finished], timeout: 2)
        try await task.value
    }

    private func makeService(status: Int, delay: TimeInterval = 0, onStart: (() -> Void)? = nil) -> RequestService<RequestRecord, RequestAPI> {
        let provider = MoyaProvider<RequestAPI>(endpointClosure: { target in
            onStart?()
            return Endpoint(url: target.baseURL.appendingPathComponent("records").absoluteString,
                sampleResponseClosure: { .networkResponse(status, try! JSONEncoder().encode([RequestRecord()])) },
                method: .get, task: .requestPlain, httpHeaderFields: nil)
        }, stubClosure: { _ in delay == 0 ? .immediate : .delayed(seconds: delay) })
        return RequestService(fetchMethod: { .fetch }, provider: provider,
            _setPlugins: { _ in XCTFail("No fixture transport replacement"); return provider })
    }
}
