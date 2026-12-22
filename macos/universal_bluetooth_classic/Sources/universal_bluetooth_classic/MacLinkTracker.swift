import Foundation
import IOBluetooth

/// One `pair` or `connect` call. Cancelling stops its retries; macOS cannot be
/// stopped from still opening the link afterwards.
final class MacLinkAttempt {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        defer { lock.unlock() }
        cancelled = true
    }
}

/// Remembers which baseband links the plugin asked macOS for, so that none is
/// left open with nothing using it. Must be used from the main thread, with
/// addresses in the `addressString` format.
final class MacLinkTracker: NSObject {
    /// An open that returns sooner than this found the link already up.
    private static let alreadyOpenThreshold: TimeInterval = 0.1

    /// The latest attempt of each device. Older ones no longer own its link.
    private var attempts: [String: MacLinkAttempt] = [:]
    private var runningAttempts: [String: MacLinkAttempt] = [:]
    private var openLinks: [String: IOBluetoothUserNotification?] = [:]
    /// Devices whose link cannot be older than this process.
    private var freshDevices: Set<String> = []

    /// Every device with a link that is open or being opened for the plugin.
    var devices: Set<String> {
        Set(openLinks.keys).union(runningAttempts.keys)
    }

    var hasOpenLinks: Bool { !openLinks.isEmpty }

    func begin(_ address: String) -> MacLinkAttempt {
        let attempt = MacLinkAttempt()
        attempts[address]?.cancel()
        attempts[address] = attempt
        runningAttempts[address] = attempt
        return attempt
    }

    func end(_ attempt: MacLinkAttempt, _ address: String) {
        if runningAttempts[address] === attempt {
            runningAttempts.removeValue(forKey: address)
        }
    }

    func cancelAttempt(_ address: String) {
        attempts[address]?.cancel()
    }

    func isLatest(_ attempt: MacLinkAttempt, _ address: String) -> Bool {
        attempts[address] === attempt
    }

    func isFresh(_ address: String) -> Bool {
        freshDevices.contains(address)
    }

    func isOpen(_ address: String) -> Bool {
        openLinks[address] != nil
    }

    /// Records the result of an `openConnection` that took [duration].
    func openFinished(_ device: IOBluetoothDevice, _ address: String, status: IOReturn, duration: TimeInterval) {
        // Having to wait means that there was no link, even if the call failed:
        // macOS can still open one afterwards.
        if duration >= Self.alreadyOpenThreshold {
            freshDevices.insert(address)
        }
        if status == kIOReturnSuccess {
            linkOpened(device, address)
        }
    }

    /// Records an open link.
    func linkOpened(_ device: IOBluetoothDevice, _ address: String) {
        guard openLinks[address] == nil else { return }
        openLinks[address] = .some(device.register(
            forDisconnectNotification: self,
            selector: #selector(linkClosed(_:device:))
        ))
    }

    /// Forgets a link the plugin has asked macOS to close.
    func linkReleased(_ address: String) {
        if let notification = openLinks.removeValue(forKey: address) {
            notification?.unregister()
        }
    }

    @objc private func linkClosed(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        notification.unregister()
        guard let address = device.addressString else { return }
        openLinks.removeValue(forKey: address)
        // Whatever link comes next is opened during this process.
        freshDevices.insert(address)
    }
}
