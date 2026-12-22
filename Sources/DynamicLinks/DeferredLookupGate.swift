//
//  DeferredLookupGate.swift
//  DynamicLinks
//

import Foundation

/// Decides when the deferred lookup asks the backend (GRIVN-392).
///
/// A lookup that gets no answer (no network, a timeout, a 5xx or 429) is
/// asked again at the next call, so an install whose first launch was offline
/// still gets its link. Asking stops for good once the backend has answered,
/// or `matchWindow` after the first try. One lookup runs at a time: a call
/// made while one is running gets not-found, as a call after the answer does,
/// so a link is handed out once.
internal final class DeferredLookupGate: @unchecked Sendable {

    /// How long after the first try asking goes on. The backend matches a
    /// click for 48 hours at most (docs/features/analytics.md), and the click
    /// came before the first launch, so after this nothing can match. Change
    /// it together with the backend's window.
    static let matchWindow: TimeInterval = 48 * 60 * 60

    /// The gate the SDK uses, on the app's standard defaults.
    static let shared = DeferredLookupGate(defaults: .standard)

    /// Set once asking has stopped. SDKs before this version set it before
    /// their one request, so an install that has run one of them never asks again.
    private static let keyStopped = "grivn_deferred_deeplink.first_launch_checked"
    private static let keyFirstTryAt = "grivn_deferred_deeplink.first_lookup_at"

    private let defaults: UserDefaults
    private let now: @Sendable () -> Date
    private let lock = UnfairLock()
    private var running = false // guarded by lock

    init(defaults: UserDefaults, now: @escaping @Sendable () -> Date = { Date() }) {
        self.defaults = defaults
        self.now = now
    }

    /// Runs `lookup` unless asking has stopped (with `force` it runs anyway),
    /// and returns its answer; not-found when it didn't run or got no answer.
    ///
    /// - Parameter lookup: asks the backend, and returns nil when there was no answer.
    func run(force: Bool, lookup: () async -> DeferredDeeplinkData?) async -> DeferredDeeplinkData {
        let started = lock.withLock { () -> Bool in
            if running { return false }
            running = true
            return true
        }
        guard started else { return Self.notFound() }
        defer { lock.withLock { running = false } }

        if !force && askingHasStopped() { return Self.notFound() }
        guard let answer = await lookup() else { return Self.notFound() }
        stopAsking()
        return answer
    }

    /// Forgets everything, so the next call asks as a first launch does (for testing).
    func reset() {
        defaults.removeObject(forKey: Self.keyStopped)
        defaults.removeObject(forKey: Self.keyFirstTryAt)
    }

    /// Whether asking has stopped; past the window it stops now. Notes the first try's time.
    private func askingHasStopped() -> Bool {
        if defaults.bool(forKey: Self.keyStopped) { return true }
        let time = self.now().timeIntervalSince1970
        let firstTry = defaults.object(forKey: Self.keyFirstTryAt) as? Double
        // Not tried yet, or the clock was turned back: the window starts now.
        guard let firstTry, time >= firstTry else {
            defaults.set(time, forKey: Self.keyFirstTryAt)
            return false
        }
        if time - firstTry < Self.matchWindow { return false }
        stopAsking()
        return true
    }

    private func stopAsking() {
        defaults.set(true, forKey: Self.keyStopped)
    }

    private static func notFound() -> DeferredDeeplinkData {
        DeferredDeeplinkData(found: false, linkData: nil)
    }

    /// The backend's answer to a deferred lookup: what `ask` returned;
    /// not-found for a request the backend refused (a 4xx other than 429); or
    /// nil when the lookup got no answer (no network, a timeout, a 5xx, a 429,
    /// a body that can't be read).
    static func answer(_ ask: () async throws -> DeferredDeeplinkResponse) async -> DeferredDeeplinkResponse? {
        do {
            return try await ask()
        } catch DynamicLinksSDKError.serverError(_, let code) where (400..<500).contains(code) && code != 429 {
            SDKLogger.warn("Deferred lookup refused (HTTP \(code))")
            return DeferredDeeplinkResponse(found: false, link_data: nil, match_tier: nil)
        } catch {
            SDKLogger.warn("Deferred lookup got no answer", error)
            return nil
        }
    }
}
