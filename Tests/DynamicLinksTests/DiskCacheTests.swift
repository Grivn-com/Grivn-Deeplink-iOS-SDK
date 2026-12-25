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
    /// The cache the app sets later in its launch code.
    private let replacement: URLCache

    init() {
        suiteName = "DiskCacheTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        // No memory: what an older version stored is found on disk, where the lookup is stricter.
        // The folders aren't deleted afterwards: the system keeps the databases open.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        cache = URLCache(memoryCapacity: 0, diskCapacity: 10_000_000, directory: directory)
        replacement = URLCache(memoryCapacity: 0, diskCapacity: 10_000_000,
                               directory: directory.appendingPathComponent("replacement"))
    }

    deinit {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func request(_ path: String, method: String = "POST") -> URLRequest {
        var request = URLRequest(url: URL(string: base + path)!)
        request.httpMethod = method
        return request
    }

    private func store(_ request: URLRequest, in cache: URLCache) async {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        cache.storeCachedResponse(CachedURLResponse(response: response, data: Data("{}".utf8)), for: request)
        for _ in 0..<250 where !isCached(request, in: cache) { // stored in the background
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        #expect(isCached(request, in: cache))
    }

    private func isCached(_ request: URLRequest, in cache: URLCache) -> Bool { cache.cachedResponse(for: request) != nil }

    /// What one launch of this version does, once the system has deleted from disk.
    /// Don't look sooner: that reads an entry being deleted back into memory.
    private func launch() async {
        ApiService(baseUrl: base, secretKey: "grivn_pk_test")
            .removeResponsesCachedByOldVersions(from: [cache, replacement], defaults: defaults)
        try? await Task.sleep(nanoseconds: 1_000_000_000)
    }

    @Test func theDefaultSessionHasNoDiskCache() {
        let configuration = ApiService(baseUrl: base, secretKey: "grivn_pk_test").session.configuration
        #expect(configuration.urlCache !== URLCache.shared)
        #expect((configuration.urlCache?.diskCapacity ?? 0) == 0)
    }

    @Test func removesWhatOldVersionsCachedAndNothingElse() async {
        let appsOwn = [request("/api/v1/other"), request("/logo.png", method: "GET")]
        let old = oldPaths.map { request($0) }
        for cache in [cache, replacement] {
            for request in appsOwn + old { await store(request, in: cache) }
        }

        await launch()
        for cache in [cache, replacement] {
            #expect(!old.contains { isCached($0, in: cache) })
            #expect(appsOwn.allSatisfy { isCached($0, in: cache) })
        }
    }

    /// An app killed before the system has deleted from disk finds the entries
    /// again at its next launch, which must delete them again.
    @Test func removesAgainUntilALaunchFindsNothing() async {
        let old = request(oldPaths[1])
        for cache in [cache, replacement] { // the second launch finds the entry in only one of them
            await store(old, in: cache)
            await launch()
            #expect(!isCached(old, in: cache))
        }

        await launch() // finds nothing: the clean-up is over
        await store(old, in: cache)
        await launch()
        #expect(isCached(old, in: cache))
    }
}
