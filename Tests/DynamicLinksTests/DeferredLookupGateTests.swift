import Testing
import Foundation
@testable import DynamicLinks

/// GRIVN-392: the deferred lookup is asked again until the backend has
/// answered, for at most 48 hours, one lookup at a time.
@Suite final class DeferredLookupGateTests {

    private let found = DeferredDeeplinkData(found: true, linkData: ["deeplink_id": "AbCd1234"])

    private let suiteName: String
    private let defaults: UserDefaults
    private let clock: TestClock
    private let gate: DeferredLookupGate
    private let asked = Counter()

    init() {
        let suiteName = "DeferredLookupGateTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let clock = TestClock()
        self.suiteName = suiteName
        self.defaults = defaults
        self.clock = clock
        gate = DeferredLookupGate(defaults: defaults, now: { clock.now })
    }

    deinit {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// A lookup through ApiService, as the SDK makes it; counts its calls.
    private func lookupThrough(_ backend: StubBackend) -> () async -> DeferredDeeplinkData? {
        let api = backend.apiService()
        return { [asked] in
            asked.add()
            guard let response = await DeferredLookupGate.answer({
                try await api.getDeferredDeeplink(userAgent: "ua", language: "en")
            }) else { return nil }
            return DeferredDeeplinkData(found: response.found, linkData: response.link_data?.mapValues { $0.value })
        }
    }

    /// A lookup that answers `answer` (nil: no answer); counts its calls.
    private func lookupAnswering(_ answer: DeferredDeeplinkData?) -> () async -> DeferredDeeplinkData? {
        { [asked] in asked.add(); return answer }
    }

    // MARK: - What counts as an answer

    @Test func noAnswerIsAskedAgain_noNetwork() async {
        let backend = StubBackend([.fail(.notConnectedToInternet), .reply(200, StubBackend.deferredBody(found: true))])
        #expect(await gate.run(force: false, lookup: lookupThrough(backend)).found == false)
        #expect(backend.errorsSent == [URLError.Code.notConnectedToInternet])
        let second = await gate.run(force: false, lookup: lookupThrough(backend))
        #expect(second.found)
        #expect(second.deeplinkId == "AbCd1234")
        #expect(asked.count == 2)
    }

    @Test func noAnswerIsAskedAgain_timeout() async {
        let backend = StubBackend([.fail(.timedOut), .reply(200, StubBackend.deferredBody(found: true))])
        #expect(await gate.run(force: false, lookup: lookupThrough(backend)).found == false)
        #expect(backend.errorsSent == [URLError.Code.timedOut])
        #expect(await gate.run(force: false, lookup: lookupThrough(backend)).found)
        #expect(asked.count == 2)
    }

    @Test func noAnswerIsAskedAgain_serverErrorsAndRateLimit() async {
        let backend = StubBackend([
            .reply(500, "{}"), .reply(502, "<html>"), .reply(503, "{}"), .reply(429, "{}"),
            .reply(200, StubBackend.deferredBody(found: true)),
        ])
        for _ in 0..<4 {
            #expect(await gate.run(force: false, lookup: lookupThrough(backend)).found == false)
        }
        #expect(await gate.run(force: false, lookup: lookupThrough(backend)).found)
        #expect(asked.count == 5)
    }

    @Test func noAnswerIsAskedAgain_unreadableBody() async {
        let backend = StubBackend([.reply(200, "not json"), .reply(200, StubBackend.deferredBody(found: true))])
        #expect(await gate.run(force: false, lookup: lookupThrough(backend)).found == false)
        #expect(await gate.run(force: false, lookup: lookupThrough(backend)).found)
        #expect(asked.count == 2)
    }

    @Test func anAnswerStopsAsking_found() async {
        let backend = StubBackend([.reply(200, StubBackend.deferredBody(found: true))])
        #expect(await gate.run(force: false, lookup: lookupThrough(backend)).found)
        #expect(await gate.run(force: false, lookup: lookupAnswering(found)).found == false)
        #expect(asked.count == 1)
    }

    @Test func anAnswerStopsAsking_notFound() async {
        let backend = StubBackend([.reply(200, StubBackend.deferredBody(found: false))])
        #expect(await gate.run(force: false, lookup: lookupThrough(backend)).found == false)
        #expect(await gate.run(force: false, lookup: lookupAnswering(found)).found == false)
        #expect(asked.count == 1)
    }

    @Test(arguments: [400, 401, 403, 404, 422])
    func anAnswerStopsAsking_refusedRequest(status: Int) async {
        let backend = StubBackend([.reply(status, "{}")])
        #expect(await gate.run(force: false, lookup: lookupThrough(backend)).found == false)
        #expect(await gate.run(force: false, lookup: lookupAnswering(found)).found == false)
        #expect(asked.count == 1)
    }

    // MARK: - How long asking goes on

    @Test func askingStopsAfterTheMatchWindow() async {
        #expect(await gate.run(force: false, lookup: lookupAnswering(nil)).found == false)
        clock.advance(DeferredLookupGate.matchWindow - 1)
        #expect(await gate.run(force: false, lookup: lookupAnswering(nil)).found == false)
        #expect(asked.count == 2)

        clock.advance(1)
        #expect(await gate.run(force: false, lookup: lookupAnswering(found)).found == false)
        #expect(asked.count == 2)
        // stopped for good: the clock going back doesn't restart it
        clock.advance(-DeferredLookupGate.matchWindow)
        #expect(await gate.run(force: false, lookup: lookupAnswering(found)).found == false)
        #expect(asked.count == 2)
    }

    @Test func aClockTurnedBackRestartsTheWindowFromThere() async {
        _ = await gate.run(force: false, lookup: lookupAnswering(nil))
        clock.advance(-24 * 60 * 60)
        _ = await gate.run(force: false, lookup: lookupAnswering(nil))
        clock.advance(DeferredLookupGate.matchWindow - 1)
        _ = await gate.run(force: false, lookup: lookupAnswering(nil))
        clock.advance(1)
        _ = await gate.run(force: false, lookup: lookupAnswering(nil))
        #expect(asked.count == 3)
    }

    @Test func theFirstTryIsNotedOnlyOnce() async {
        _ = await gate.run(force: false, lookup: lookupAnswering(nil))
        let firstTry = defaults.double(forKey: "grivn_deferred_deeplink.first_lookup_at")
        #expect(firstTry == clock.now.timeIntervalSince1970)
        clock.advance(1000)
        _ = await gate.run(force: false, lookup: lookupAnswering(nil))
        #expect(defaults.double(forKey: "grivn_deferred_deeplink.first_lookup_at") == firstTry)
    }

    // MARK: - One lookup at a time

    @Test func twoCallsAtOnceSendOneRequest() async {
        let entered = Latch(), release = Latch()
        let gate = gate, asked = asked, found = found
        async let first = gate.run(force: false) {
            asked.add()
            await entered.open()
            await release.wait()
            return found
        }
        await entered.wait()
        let second = await gate.run(force: false, lookup: lookupAnswering(found))
        await release.open()

        #expect(await first === found)
        #expect(second.found == false)
        #expect(asked.count == 1)
    }

    @Test func aCallAfterARunWithoutAnAnswerAsksAgain() async {
        let entered = Latch(), release = Latch()
        let gate = gate, asked = asked
        async let first = gate.run(force: false) {
            asked.add()
            await entered.open()
            await release.wait()
            return nil
        }
        await entered.wait()
        #expect(await gate.run(force: false, lookup: lookupAnswering(found)).found == false)
        await release.open()
        #expect(await first.found == false)

        #expect(await gate.run(force: false, lookup: lookupAnswering(found)) === found)
        #expect(asked.count == 2)
    }

    // MARK: - Testing hooks and older installs

    @Test func forceAsksEvenAfterTheAnswer() async {
        _ = await gate.run(force: false) { self.found }
        #expect(await gate.run(force: false, lookup: lookupAnswering(found)).found == false)
        #expect(await gate.run(force: true, lookup: lookupAnswering(found)) === found)
        #expect(asked.count == 1)
    }

    @Test func resetAsksAgain() async {
        _ = await gate.run(force: false) { self.found }
        gate.reset()
        #expect(await gate.run(force: false, lookup: lookupAnswering(found)) === found)
        #expect(asked.count == 1)
    }

    @Test func anInstallThatRanAnOlderSdkDoesNotAskAgain() async {
        // SDKs before this version set it before their one request
        defaults.set(true, forKey: "grivn_deferred_deeplink.first_launch_checked")
        #expect(await gate.run(force: false, lookup: lookupAnswering(found)).found == false)
        #expect(asked.count == 0)
    }
}

// MARK: - Test helpers

/// A settable clock for the gate.
private final class TestClock: @unchecked Sendable {
    private let lock = UnfairLock()
    private var time = Date(timeIntervalSince1970: 1_000_000_000)
    var now: Date { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}

private final class Counter: @unchecked Sendable {
    private let lock = UnfairLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}

/// Lets a test hold a lookup open until it says so.
private actor Latch {
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting.removeAll()
    }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiting.append($0) }
    }
}

/// Answers ApiService's requests in order, at the URL-loading layer: each
/// reply is an HTTP response or a URLError, as URLSession hands them over.
/// Each backend has its own host, so tests running at once don't share replies.
private final class StubBackend: @unchecked Sendable {
    enum Reply {
        case reply(Int, String)
        case fail(URLError.Code)
    }

    let host = "stub-\(UUID().uuidString.lowercased()).invalid"
    private let lock = UnfairLock()
    private var replies: [Reply]
    private var failures: [URLError.Code] = []

    /// The URLErrors handed to URLSession so far.
    var errorsSent: [URLError.Code] { lock.withLock { failures } }

    init(_ replies: [Reply]) {
        self.replies = replies
        StubURLProtocol.register(self)
    }

    func apiService() -> ApiService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        return ApiService(baseUrl: "https://\(host)", secretKey: "grivn_pk_test", configuration: configuration)
    }

    fileprivate func next() -> Reply {
        lock.withLock {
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
        switch backend.next() {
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
}
