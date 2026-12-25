//
//  RestoredState.swift
//  DynamicLinks
//

import Foundation

/// Keeps first-launch state from following a backup to a new device (GRIVN-491).
///
/// Once the deferred lookup has been answered, or the pasteboard checked, the
/// SDK notes it in UserDefaults and doesn't do it again. Backups copy
/// UserDefaults, so on a new iPhone restored from one the first launch would
/// skip both.
internal enum RestoredState {

    /// SHA-256 of `identifierForVendor` on the device that wrote the state;
    /// since 1.5.2. It never leaves the device, except in the device's backups.
    private static let keyDevice = "grivn_state_device_sha256"

    /// Forgets the deferred lookup's and the pasteboard check's state if
    /// another device wrote it, and notes this device as its writer from now
    /// on. Call it before either is read.
    ///
    /// State that names no device counts as this device's: SDKs before 1.5.2
    /// didn't note one, so it can't be told from an update of the app, and
    /// asking again after an update could get someone else's click.
    ///
    /// - Parameter vendorID: `identifierForVendor`. It differs between devices
    ///   and stays the same while the app is installed. It also changes when
    ///   the app moves to another developer account. When it is nil (the
    ///   device hasn't been unlocked since it restarted) nothing is forgotten
    ///   or noted, and the next launch decides.
    static func forgetIfFromAnotherDevice(vendorID: UUID?, defaults: UserDefaults) {
        guard let vendorID else { return }
        let device = OpenedLinkStore.sha256Hex(vendorID.uuidString)
        let writer = defaults.string(forKey: keyDevice)
        if writer == device { return }
        if writer != nil {
            DeferredLookupGate(defaults: defaults).reset()
            defaults.removeObject(forKey: DynamicLinksSDK.pasteboardCheckedKey)
        }
        defaults.set(device, forKey: keyDevice)
    }
}
