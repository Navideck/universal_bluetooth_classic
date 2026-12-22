import Foundation
import IOBluetooth

/// Opens the HID control and interrupt channels, in that order, without
/// blocking the main thread. Must be used from the main thread.
///
/// `openL2CAPChannelSync` is not safe here. When `isConnected()` is false,
/// IOBluetooth postpones the open to a callback on the main queue, which cannot
/// run while a main-queue block is waiting for the channel, so the open always
/// times out. `isConnected()` can be false on a live classic connection: for a
/// dual-mode device it follows the BLE link, which comes and goes right after
/// bonding.
final class MacHidChannelOpener: NSObject {
    static let defaultTimeout: TimeInterval = 15
    private static let pollInterval: TimeInterval = 0.05
    private static let retryDelay: TimeInterval = 0.5
    /// How long one request may stay unanswered before it is sent again.
    private static let requestTimeout: TimeInterval = 3
    /// Fallback for when the disconnect notification does not arrive.
    private static let linkCloseTimeout: TimeInterval = 4
    /// macOS reopens links one at a time, at up to several seconds each, so a
    /// phone can wait for all the others when several reconnect together.
    private static let relinkTimeout: TimeInterval = 40

    private let device: IOBluetoothDevice
    private let delegate: AnyObject
    private let timeout: TimeInterval
    private var deadline: Date
    private let isOpen: (BluetoothL2CAPPSM) -> Bool
    private var completion: ((Error?) -> Void)?

    private var requestedPsm: BluetoothL2CAPPSM?
    private var requestedChannel: IOBluetoothL2CAPChannel?
    private var requestExpiresAt = Date.distantFuture
    private var retryAt = Date.distantPast
    private var hasRelinked = false
    private var isRelinking = false
    private var isOpeningLink = false
    private var isLinkClosed = false
    private var linkCloseDeadline = Date.distantPast
    private var disconnectNotification: IOBluetoothUserNotification?
    private var lastStatus: IOReturn = kIOReturnTimeout

    init(
        device: IOBluetoothDevice,
        delegate: AnyObject,
        timeout: TimeInterval,
        isOpen: @escaping (BluetoothL2CAPPSM) -> Bool
    ) {
        self.device = device
        self.delegate = delegate
        self.isOpen = isOpen
        self.timeout = timeout
        deadline = Date(timeIntervalSinceNow: timeout)
    }

    func start(completion: @escaping (Error?) -> Void) {
        self.completion = completion
        step()
    }

    func cancel() {
        finish(PigeonError(code: "Cancelled", message: "HID connection cancelled", details: nil))
    }

    func openFailed(psm: BluetoothL2CAPPSM, status: IOReturn) {
        guard requestedPsm == psm else { return }
        lastStatus = status
        requestedPsm = nil
        requestedChannel = nil
        retryAt = Date(timeIntervalSinceNow: Self.retryDelay)
    }

    /// A requested channel can close before its open is reported.
    func channelClosed(_ channel: IOBluetoothL2CAPChannel) {
        guard let requestedPsm, requestedChannel === channel else { return }
        openFailed(psm: requestedPsm, status: kIOReturnNotOpen)
    }

    private func step() {
        guard completion != nil else { return }
        // A channel the peer opened itself counts as well.
        guard let psm = [BTChannels.Control, BTChannels.Interrupt].first(where: { !isOpen($0) }) else {
            finish(nil)
            return
        }
        let now = Date()
        if now >= deadline {
            let name = psm == BTChannels.Control ? "ControlChannel" : "Interrupt"
            let reason = String(cString: mach_error_string(Int32(lastStatus)))
            finish(PigeonError(code: "Failed", message: "Failed to open \(name) \(lastStatus) \(reason)", details: nil))
            return
        }
        if requestedPsm == psm, now >= requestExpiresAt {
            // macOS can drop a channel it just opened without calling the
            // delegate, so an unanswered request is replaced.
            let unanswered = requestedChannel
            openFailed(psm: psm, status: kIOReturnTimeout)
            unanswered?.close()
            relinkIfStale(psm)
        }
        if isRelinking {
            relink()
        }
        if !isRelinking, requestedPsm != psm, now >= retryAt, device.isConnected() {
            request(psm)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pollInterval) { [self] in step() }
    }

    /// When the baseband link is older than this process, macOS reports the
    /// device as connected and skips its own connect step, then closes every
    /// channel opened on that link. Only a link opened from here can be used.
    /// An unpaired device is left alone: it may be showing a pairing prompt.
    private func relinkIfStale(_ psm: BluetoothL2CAPPSM) {
        guard !hasRelinked, psm == BTChannels.Control, device.isPaired() else { return }
        hasRelinked = true
        isRelinking = true
        deadline = Date(timeIntervalSinceNow: Self.relinkTimeout)
        linkCloseDeadline = Date(timeIntervalSinceNow: Self.linkCloseTimeout)
        disconnectNotification = device.register(
            forDisconnectNotification: self,
            selector: #selector(linkClosed(_:device:))
        )
        device.closeConnection()
    }

    @objc private func linkClosed(_: IOBluetoothUserNotification, device _: IOBluetoothDevice) {
        isLinkClosed = true
        stopObservingLink()
    }

    private func stopObservingLink() {
        disconnectNotification?.unregister()
        disconnectNotification = nil
    }

    private func relink() {
        // The BLE side of a phone drops first, which briefly makes
        // `isConnected()` false while the Classic link is still closing.
        guard !isOpeningLink, isLinkClosed || Date() >= linkCloseDeadline, !device.isConnected() else { return }
        isOpeningLink = true
        if device.openConnection(self) != kIOReturnSuccess {
            connectionComplete(device, status: kIOReturnError)
        }
    }

    @objc func connectionComplete(_: IOBluetoothDevice, status: IOReturn) {
        isOpeningLink = false
        if status == kIOReturnSuccess {
            isRelinking = false
            deadline = Date(timeIntervalSinceNow: timeout)
        } else {
            lastStatus = status
        }
    }

    private func request(_ psm: BluetoothL2CAPPSM) {
        requestedPsm = psm
        requestExpiresAt = Date(timeIntervalSinceNow: Self.requestTimeout)
        var channel: IOBluetoothL2CAPChannel?
        let status = device.openL2CAPChannelAsync(&channel, withPSM: psm, delegate: delegate)
        if status == kIOReturnSuccess {
            requestedChannel = channel
        } else {
            openFailed(psm: psm, status: status)
        }
    }

    private func finish(_ error: Error?) {
        guard let completion else { return }
        self.completion = nil
        requestedChannel = nil
        stopObservingLink()
        completion(error)
    }
}
