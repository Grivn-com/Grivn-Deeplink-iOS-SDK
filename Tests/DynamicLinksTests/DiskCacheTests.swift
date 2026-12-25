import Testing
import Foundation
@testable import DynamicLinks

/// GRIVN-489: the SDK's requests and responses hold the API key, links and
/// their destinations, so none of them may reach a cache on disk.
@Suite final class DiskCacheTests {

    private let base = "https://api.example"
    private let oldPaths = [
        "/api/v1/deeplinks",
        "/api/v1/deeplinks/exchangeShortLink",
        "/api/v1/analytics/deferred",
        "/api/v1/analytics/confirm-install",
        "/api/v1/events",
    ]

    private let suiteName: String
    private let defaults: UserDefaults
    private let cache: URLCache

    init() {
        suiteName = "DiskCacheTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        // Not deleted afterwards: the system keeps the database open.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        cache = URLCache(memoryCapacity: 1_000_000, diskCapacity: 10_000_000, directory: directory)
    }

    deinit {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func request(_ path: String, method: String = "POST") -> URLRequest {
        var request = URLRequest(url: URL(string: base + path)!)
        request.httpMethod = method
        return request
    }

    private func store(_ request: URLRequest) async {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        cache.storeCachedResponse(CachedURLResponse(response: response, data: Data("{}".utf8)), for: request)
        #expect(await becomes(true, request))
    }

    private func isCached(_ request: URLRequest) -> Bool { cache.cachedResponse(for: request) != nil }

    /// Whether `isCached` turns into `expected` within 5 s: the cache stores
    /// and deletes in the background.
    private func becomes(_ expected: Bool, _ request: URLRequest) async -> Bool {
        for _ in 0..<250 {
            if isCached(request) == expected { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return false
    }

    /// What one launch of this version does.
    private func launch() {
        ApiService(baseUrl: base, secretKey: "grivn_pk_test")
            .removeResponsesCachedByOldVersions(from: cache, defaults: defaults)
    }

    @Test func theDefaultSessionHasNoDiskCache() {
        let configuration = ApiService(baseUrl: base, secretKey: "grivn_pk_test").session.configuration
        #expect(configuration.urlCache !== URLCache.shared)
        #expect((configuration.urlCache?.diskCapacity ?? 0) == 0)
    }

    @Test func removesWhatOldVersionsCachedAndNothingElse() async {
        let appsOwn = [request("/api/v1/other"), request("/logo.png", method: "GET")]
        let old = oldPaths.map { request($0) }
        for request in appsOwn + old { await store(request) }

        launch()
        for request in old { #expect(await becomes(false, request)) }
        #expect(appsOwn.allSatisfy(isCached))
    }

    /// An app killed before the system has deleted from disk finds the entries
    /// again at its next launch, which must delete them again.
    @Test func removesAgainUntilALaunchFindsNothing() async {
        let old = request(oldPaths[1])
        await store(old)
        launch()
        #expect(await becomes(false, old))

        await store(old) // the entry is back at the next launch
        launch()
        #expect(await becomes(false, old))

        launch() // finds nothing: the clean-up is over
        await store(old)
        launch()
        try? await Task.sleep(nanoseconds: 500_000_000)
        #expect(isCached(old))
    }
}
