import Foundation
@testable import DynamicLinks

/// Answers ApiService's requests in order, at the URL-loading layer: each
/// reply is an HTTP response or a URLError, as URLSession hands them over.
/// Each backend has its own host, so tests running at once don't share replies.
final class StubBackend: @unchecked Sendable {
    enum Reply {
        case reply(Int, String)
        case fail(URLError.Code)
    }

    let host = "stub-\(UUID().uuidString.lowercased()).invalid"
    private let lock = UnfairLock()
    private var replies: [Reply]
    private var failures: [URLError.Code] = []
    private var received: [Data] = []

    /// The URLErrors handed to URLSession so far.
    var errorsSent: [URLError.Code] { lock.withLock { failures } }

    /// The bodies of the requests received so far, as JSON objects.
    var bodies: [[String: Any]] {
        lock.withLock { received }.map { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] ?? [:] }
    }

    init(_ replies: [Reply]) {
        self.replies = replies
        StubURLProtocol.register(self)
    }

    func apiService() -> ApiService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return ApiService(baseUrl: "https://\(host)", secretKey: "grivn_pk_test", configuration: configuration)
    }

    fileprivate func next(body: Data) -> Reply {
        lock.withLock {
            received.append(body)
            // An unexpected request fails the way an unreachable server does.
            let reply: Reply = replies.isEmpty ? .fail(.cannotConnectToHost) : replies.removeFirst()
            if case .fail(let code) = reply { failures.append(code) }
            return reply
        }
    }

    static func deferredBody(found: Bool) -> String {
        found
            ? #"{"code":0,"data":{"found":true,"link_data":{"deeplink_id":"AbCd1234"},"match_tier":"exact"}}"#
            : #"{"code":0,"data":{"found":false}}"#
    }
}

private final class StubURLProtocol: URLProtocol {
    private static let lock = UnfairLock()
    nonisolated(unsafe) private static var backends: [String: StubBackend] = [:]

    static func register(_ backend: StubBackend) { lock.withLock { backends[backend.host] = backend } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host,
              let backend = Self.lock.withLock({ Self.backends[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        switch backend.next(body: request.httpBodyStream.map(Self.read) ?? Data()) {
        case .fail(let code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case .reply(let status, let body):
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    /// URLSession hands a URLProtocol the body as a stream.
    private static func read(_ stream: InputStream) -> Data {
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
            data.append(buffer, count: count)
        }
        return data
    }
}
