import Testing
import Foundation
import os.log
@testable import DynamicLinks

/// The record of opened links behind deeplink_first_open / deeplink_reopen: it
/// keeps hashes only, converts entries written by older versions, and stays
/// empty when there is no event tracker to report to (GRIVN-383).
@Suite final class OpenedLinkStoreTests {

    private let link = "https://example.grivn.com/AbCd1234?utm_source=newsletter"
    private let suiteName: String
    private let defaults: UserDefaults

    init() {
        let suiteName = "OpenedLinkStoreTests.\(UUID().uuidString)"
        self.suiteName = suiteName
        defaults = UserDefaults(suiteName: suiteName)!
    }

    deinit {
        defaults.removePersistentDomain(forName: suiteName)
    }

    /// The keys this test's suite holds (without the global domain's).
    private var keys: [String] {
        defaults.persistentDomain(forName: suiteName).map { Array($0.keys) } ?? []
    }

    @Test func firstOpenThenReopen() {
        let store = OpenedLinkStore(defaults: defaults)
        #expect(store.markOpened(link))
        #expect(!store.markOpened(link))
        #expect(store.markOpened("https://example.grivn.com/other"))
    }

    @Test func storesAHashNotTheLink() {
        _ = OpenedLinkStore(defaults: defaults).markOpened(link)
        #expect(keys.contains("grivn_opened_sha256_" + OpenedLinkStore.sha256Hex(link)))
        #expect(!keys.contains { $0.contains("example.grivn.com") })
    }

    @Test func sha256HexMatchesTheStandardVector() {
        // Same value on Android, so both SDKs name an entry the same way.
        #expect(OpenedLinkStore.sha256Hex("abc") == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func linkOpenedBeforeUpgradeIsStillAReopen() {
        defaults.set(true, forKey: "grivn_deeplink_opened_\(link)")

        #expect(!OpenedLinkStore(defaults: defaults).markOpened(link))
        #expect(!keys.contains { $0.hasPrefix("grivn_deeplink_opened_") })
        #expect(!keys.contains { $0.contains("example.grivn.com") })
    }

    @Test func conversionLeavesOtherEntriesAlone() {
        defaults.set(true, forKey: "grivn_deeplink_opened_\(link)")
        defaults.set("kept", forKey: "app_value")

        OpenedLinkStore(defaults: defaults).convertLegacyEntries()

        #expect(defaults.string(forKey: "app_value") == "kept")
        #expect(defaults.bool(forKey: "grivn_opened_sha256_" + OpenedLinkStore.sha256Hex(link)))
    }

    @Test func withoutATrackerNothingIsRecorded() {
        DynamicLinksSDK.reportOpen(link, tracker: nil, store: OpenedLinkStore(defaults: defaults))
        #expect(keys.isEmpty)
    }

    @Test func withATrackerTheHashIsRecorded() {
        let tracker = EventTracker(
            apiService: ApiService(baseUrl: "https://api.invalid", secretKey: "grivn_pk_test", timeout: 1),
            projectId: "p",
            deviceId: "d",
            deviceType: "ios",
            osVersion: "18",
            appVersion: "1",
            sdkVersion: "test"
        )
        DynamicLinksSDK.reportOpen(link, tracker: tracker, store: OpenedLinkStore(defaults: defaults))
        #expect(defaults.bool(forKey: "grivn_opened_sha256_" + OpenedLinkStore.sha256Hex(link)))
    }
}

/// What the SDK writes to the log (GRIVN-383).
@Suite struct LoggingTests {

    @Test func warningsAreWrittenAsDefaultNotFault() {
        #expect(DefaultLogHandler.osLogType(for: .debug) == .debug)
        #expect(DefaultLogHandler.osLogType(for: .info) == .info)
        #expect(DefaultLogHandler.osLogType(for: .warn) == .default)
        #expect(DefaultLogHandler.osLogType(for: .error) == .error)
        #expect(DefaultLogHandler.osLogType(for: .none) == nil)
    }

    /// A rejected link's warning names its host, not the link: the path and
    /// query can carry a token.
    @MainActor
    @Test func aRejectedLinkIsLoggedByHostOnly() async throws {
        let captured = CapturingLogHandler()
        let previousLevel = SDKLogger.shared.logLevel
        let previousHandler = SDKLogger.shared.handler
        defer {
            SDKLogger.shared.logLevel = previousLevel
            SDKLogger.shared.handler = previousHandler
        }
        DynamicLinksSDK.setLogLevel(.warn).setLogger(captured)

        // Analytics off, and left off: the deferred lookup that initialize
        // starts finds it off whenever it runs, so no request goes out.
        DynamicLinksSDK.setAnalyticsEnabled(false)
        let sdk = DynamicLinksSDK.initialize(
            baseUrl: "https://api.invalid", secretKey: "grivn_pk_test", projectId: nil, onDeferredDeeplink: nil
        )

        let rejected = URL(string: "https://other.example.com/AbCd1234?token=s3cret")!
        for allowed in [["links.example.com"], []] {
            DynamicLinksSDK.configure(allowedHosts: allowed)
            await #expect(throws: DynamicLinksSDKError.self) { try await sdk.handleDynamicLink(rejected) }
        }

        // The handler is global, so it also gets what tests running at the
        // same time log; the two about this link name allowedHosts.
        let warningsAndErrors = captured.messages(at: .warn) + captured.messages(at: .error)
        let aboutTheLink = warningsAndErrors.filter { $0.contains("allowedHosts") }
        #expect(aboutTheLink.count == 2)
        #expect(aboutTheLink.allSatisfy { $0.contains("other.example.com") })
        #expect(!warningsAndErrors.contains { $0.contains("/AbCd1234") || $0.contains("s3cret") })
    }
}

private final class CapturingLogHandler: DynamicLinksLogHandler, @unchecked Sendable {
    private let lock = UnfairLock()
    private var entries: [(LogLevel, String)] = []

    func log(level: LogLevel, tag: String, message: String, error: Error?) {
        lock.withLock { entries.append((level, message)) }
    }

    func messages(at level: LogLevel) -> [String] {
        lock.withLock { entries.filter { $0.0 == level }.map { $0.1 } }
    }
}
