import Testing
import Foundation
@testable import DynamicLinks

/// GRIVN-491: iOS backups copy UserDefaults. A new device restored from one
/// does the deferred lookup and the pasteboard check once more; an app that
/// was only updated doesn't.
@Suite final class RestoredStateTests {

    private let keyAnswered = "grivn_deferred_deeplink.first_launch_checked"
    private let keyFirstTry = "grivn_deferred_deeplink.first_lookup_at"
    private let keyPasteboard = "hasCheckedPasteboardForDynamicLink"

    private let oldPhone = UUID(), newPhone = UUID()
    private let suiteName = "RestoredStateTests.\(UUID().uuidString)"
    private let defaults: UserDefaults

    init() { defaults = UserDefaults(suiteName: suiteName)! }

    deinit { defaults.removePersistentDomain(forName: suiteName) }

    /// What a launch on this device does first, then whether the lookup asks;
    /// it gets an answer, and the pasteboard is checked.
    private func launchAsks(on vendorID: UUID?) async -> Bool {
        RestoredState.forgetIfFromAnotherDevice(vendorID: vendorID, defaults: defaults)
        var asked = false
        _ = await DeferredLookupGate(defaults: defaults).run(force: false) {
            asked = true
            return DeferredDeeplinkData(found: false, linkData: nil)
        }
        #expect(defaults.bool(forKey: keyPasteboard) != asked, "both are forgotten, or neither")
        defaults.set(true, forKey: keyPasteboard)
        return asked
    }

    @Test func aNewDeviceAsksOnce() async {
        #expect(await launchAsks(on: oldPhone))
        #expect(await launchAsks(on: oldPhone) == false)
        #expect(await launchAsks(on: newPhone))
        #expect(await launchAsks(on: newPhone) == false)
    }

    @Test func aNewDeviceHasItsOwn48Hours() async {
        RestoredState.forgetIfFromAnotherDevice(vendorID: oldPhone, defaults: defaults)
        let start = Date(timeIntervalSince1970: 1_000_000_000)
        _ = await DeferredLookupGate(defaults: defaults, now: { start }).run(force: false) { nil }
        #expect(defaults.object(forKey: keyFirstTry) != nil)

        RestoredState.forgetIfFromAnotherDevice(vendorID: newPhone, defaults: defaults)
        #expect(defaults.object(forKey: keyFirstTry) == nil)
    }

    @Test func anUpdateFromAnOlderSdkDoesNotAsk_andALaterNewDeviceDoes() async {
        defaults.set(true, forKey: keyAnswered)
        defaults.set(true, forKey: keyPasteboard)
        #expect(await launchAsks(on: oldPhone) == false)
        #expect(await launchAsks(on: newPhone))
    }

    @Test func withoutAnIdentifierTheNextLaunchDecides() async {
        #expect(await launchAsks(on: oldPhone))
        #expect(await launchAsks(on: nil) == false)
        #expect(await launchAsks(on: oldPhone) == false)
        #expect(await launchAsks(on: nil) == false)
        #expect(await launchAsks(on: newPhone))
    }

    @Test func aFirstLaunchWithoutAnIdentifierDoesNotAskAgain() async {
        #expect(await launchAsks(on: nil))
        #expect(await launchAsks(on: oldPhone) == false)
    }

    @Test func onlyAHashOfTheIdentifierIsKept() throws {
        RestoredState.forgetIfFromAnotherDevice(vendorID: oldPhone, defaults: defaults)
        let stored = try #require(defaults.persistentDomain(forName: suiteName))
        #expect(stored.count == 1)
        #expect("\(stored)".range(of: oldPhone.uuidString, options: .caseInsensitive) == nil)
    }

    /// The SDK sends what the README's table lists, and nothing it keeps on the device.
    @Test func requestsCarryOnlyWhatTheReadmeLists() async throws {
        let backend = StubBackend([.reply(200, StubBackend.deferredBody(found: false)),
                                   .reply(200, #"{"code":0,"data":{"accepted":1}}"#)])
        let api = backend.apiService()
        _ = try await api.getDeferredDeeplink(userAgent: "ua", language: "en")
        let tracker = EventTracker(apiService: api, projectId: "p", deviceId: oldPhone.uuidString, deviceType: "ios",
                                   osVersion: "18.0", appVersion: "1.0", sdkVersion: "1.0")
        await tracker.trackEvent(name: "purchase")
        await tracker.flush()

        let bodies = backend.bodies
        try #require(bodies.count == 2)
        #expect(Set(bodies[0].keys) == ["user_agent", "language"])
        #expect(Set(bodies[1].keys) == ["project_id", "device_id", "device_type", "os_version", "app_version", "sdk_version", "events"])
        let event = try #require((bodies[1]["events"] as? [[String: Any]])?.first)
        #expect(Set(event.keys) == ["event_name", "timestamp", "deeplink_id", "user_id"])
    }
}
