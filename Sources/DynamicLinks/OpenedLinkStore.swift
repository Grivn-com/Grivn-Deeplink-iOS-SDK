//
//  OpenedLinkStore.swift
//  DynamicLinks
//

import CryptoKit
import Foundation

/// Remembers which links this install has opened, so that an open can be
/// reported as `deeplink_first_open` or `deeplink_reopen`.
///
/// Only a SHA-256 of each link is kept, never the link itself: UserDefaults is
/// copied into device backups. Older versions stored the full link; those
/// entries are converted to hashes the first time the store is used.
internal final class OpenedLinkStore: @unchecked Sendable {

    /// The store the SDK uses, on the app's standard defaults.
    static let shared = OpenedLinkStore(defaults: .standard)

    private static let keyPrefix = "grivn_opened_sha256_"
    private static let legacyPrefix = "grivn_deeplink_opened_"
    private static let convertedKey = "grivn_opened_legacy_converted"

    private let defaults: UserDefaults
    private let lock = UnfairLock()

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    /// Records `link` as opened and returns true if this install had not
    /// opened it before. The link must be spelled the same way each time (the
    /// SDK passes the incoming URL's `absoluteString`, as Android passes its
    /// URI's string form, so both name an entry the same way).
    func markOpened(_ link: String) -> Bool {
        lock.withLock {
            convertLegacyEntriesLocked()
            let key = Self.keyPrefix + Self.sha256Hex(link)
            if defaults.bool(forKey: key) { return false }
            defaults.set(true, forKey: key)
            return true
        }
    }

    /// Replaces entries keyed by the full link, written by older versions,
    /// with hashed ones. Runs once per install; later calls return at once.
    /// `markOpened` calls it too, so an open that arrives before this finishes
    /// is still classified right.
    func convertLegacyEntries() {
        lock.withLock { convertLegacyEntriesLocked() }
    }

    private func convertLegacyEntriesLocked() {
        if defaults.bool(forKey: Self.convertedKey) { return }
        for (key, value) in defaults.dictionaryRepresentation() where key.hasPrefix(Self.legacyPrefix) {
            if (value as? Bool) == true {
                let link = String(key.dropFirst(Self.legacyPrefix.count))
                defaults.set(true, forKey: Self.keyPrefix + Self.sha256Hex(link))
            }
            defaults.removeObject(forKey: key)
        }
        defaults.set(true, forKey: Self.convertedKey)
    }

    static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
