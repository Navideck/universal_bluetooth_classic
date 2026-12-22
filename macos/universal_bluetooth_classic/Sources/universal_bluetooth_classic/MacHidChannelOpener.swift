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
/// bonding. `openL2CAPChannelAsync` has the same follow-up in that state, so
/// channels are only requested while `isConnected()` is true.
final class MacHidChannelOpener: NSObject {
    /// What the opener asks and tells its owner about the baseband link.
    struct LinkHandler {
        /// Whether the link can be older than this process.
        let canBeStale: () -> Bool
        /// Whether something else uses the link, so that it must not be closed.
        let isShared: () -> Bool
        /// A link opened by this opener is up and in use.
        let onOpened: () -> Void
        /// A link came up after the opener had finished.
        let onOpenedLate: () -> Void
    }

    private enum Phase {
        /// The link is thought to be up; the channels are being requested.
        case channels
        /// The link was asked to close, so that a new one can be opened.
        case closingLink
        /// A new link is needed or is being opened.
        case openingLink
    }

    static let defaultTimeout: TimeInterval = 15
    private static let pollInterval: TimeInterval = 0.05
    private static let retryDelay: TimeInterval = 0.5
    /// How long one request may stay unanswered before it is sent again.
    private static let requestTimeout: TimeInterval = 3
    /// The same for a link that cannot be stale, where only a slow device is
    /// left as an explanation.
    private static let slowRequestTimeout: TimeInterval = 6
    /// How long the device may look disconnected before its link is reopened.
    private static let linkLossDelay: TimeInterval = 1
    /// Fallback for when the disconnect notification does not arrive: macOS does
    /// not post it when the link closes with an error.
    private static let linkCloseTimeout: TimeInterval = 4
    /// macOS reopens links one at a time, at up to several seconds each, so a
    /// phone can wait for all the others when several reconnect together.
    private static let relinkTimeout: TimeInterval = 40

    private let device: IOBluetoothDevice
    private let delegate: AnyObject
    private let timeout: TimeInterval
    private let link: LinkHandler
    private let isOpen: (BluetoothL2CAPPSM) -> Bool
    private var deadline: Date
    private var completion: ((Error?) -> Void)?

    private var phase = Phase.channels
    private var requestedPsm: BluetoothL2CAPPSM?
    private var requestedChannel: IOBluetoothL2CAPChannel?
    private var requestExpiresAt = Date.distantFuture
    private var retryAt = Date.distantPast
    private var disconnectedSince: Date?
    private var hasReopened = false
    private var hasRelinked = false
    /// An `openConnection` has not been answered. This outlives `finish`, so a
    /// link that opens too late is still noticed.
    private var isOpeningLink = false
    private var linkCloseDeadline = Date.distantPast
    private var disconnectNotification: IOBluetoothUserNotification?
    private var lastStatus: IOReturn = kIOReturnTimeout

    init(
        device: IOBluetoothDevice,
        delegate: AnyObject,
        timeout: TimeInterval,
        link: LinkHandler,
        isOpen: @escaping (BluetoothL2CAPPSM) -> Bool
    ) {
        self.device = device
        self.delegate = delegate
        self.timeout = timeout
        self.link = link
        self.isOpen = isOpen
        deadline = Date(timeIntervalSinceNow: timeout)
    }

    func start(completion: @escaping (Error?) -> Void) {
        self.completion = completion
        observeLink()
        step()
    }

    func cancel() {
        finish(PigeonError(code: "Cancelled", message: "HID connection cancelled", details: nil))
    }

    /// A requested channel failed to open, or closed before its open was
    /// reported. Ignores channels of earlier requests.
    func channelFailed(_ channel: IOBluetoothL2CAPChannel, status: IOReturn) {
        guard let requestedPsm, requestedPsm == channel.psm,
              requestedChannel == nil || requestedChannel === channel else { return }
        requestFailed(status)
    }

    /// Whether a successful open belongs to the request this opener is waiting
    /// for. Ignores channels of earlier or abandoned requests.
    func channelOpened(_ channel: IOBluetoothL2CAPChannel) -> Bool {
        guard completion != nil,
              let requestedPsm, requestedPsm == channel.psm,
              requestedChannel == nil || requestedChannel === channel else { return false }
        return true
    }

    private func requestFailed(_ status: IOReturn) {
        lastStatus = status
        requestedPsm = nil
        requestedChannel = nil
        retryAt = Date(timeIntervalSinceNow: Self.retryDelay)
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
            fail(psm)
            return
        }
        switch phase {
        case .channels:
            stepChannels(psm, now: now)
        case .closingLink:
            // Without the notification the link can still be closing, so wait
            // until it also looks closed.
            if now >= linkCloseDeadline, !device.isConnected() {
                openLink()
            }
        case .openingLink:
            if !isOpeningLink, now >= retryAt {
                openLink()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.pollInterval) { [self] in step() }
    }

    private func stepChannels(_ psm: BluetoothL2CAPPSM, now: Date) {
        if requestedPsm == psm, now >= requestExpiresAt {
            // macOS can drop a channel it just opened without calling the
            // delegate, so an unanswered request is replaced.
            let unanswered = requestedChannel
            requestFailed(kIOReturnTimeout)
            unanswered?.close()
            if psm == BTChannels.Control, link.canBeStale(), canRelink {
                relink()
                return
            }
        }
        guard requestedPsm != psm else { return }
        if device.isConnected() {
            disconnectedSince = nil
            if now >= retryAt {
                request(psm)
            }
            return
        }
        let since = disconnectedSince ?? now
        disconnectedSince = since
        // An unpaired device is left alone: opening a link shows a pairing prompt.
        guard now.timeIntervalSince(since) >= Self.linkLossDelay, device.isPaired() else { return }
        if hasReopened, canRelink {
            // The classic link is up without the BLE one, for example after a
            // reconnect that overtook a disconnect. No channel opens like that.
            relink()
        } else {
            hasReopened = true
            openLink()
        }
    }

    private var canRelink: Bool {
        !hasRelinked && device.isPaired() && !link.isShared()
    }

    /// When the baseband link is older than this process, macOS reports the
    /// device as connected and skips its own connect step, then closes every
    /// channel opened on that link. Only a link opened from here can be used.
    private func relink() {
        hasRelinked = true
        disconnectedSince = nil
        phase = .closingLink
        deadline = Date(timeIntervalSinceNow: Self.relinkTimeout)
        linkCloseDeadline = Date(timeIntervalSinceNow: Self.linkCloseTimeout)
        device.closeConnection()
    }

    private func openLink() {
        phase = .openingLink
        disconnectedSince = nil
        isOpeningLink = true
        // Reports to `connectionComplete` on the main queue, also when the link
        // turns out to be up already.
        let status = device.openConnection(self)
        if status != kIOReturnSuccess {
            linkFailed(status)
        }
    }

    private func linkFailed(_ status: IOReturn) {
        isOpeningLink = false
        lastStatus = status
        retryAt = Date(timeIntervalSinceNow: Self.retryDelay)
    }

    @objc func connectionComplete(_: IOBluetoothDevice, status: IOReturn) {
        let wasOpeningLink = isOpeningLink
        if status == kIOReturnSuccess {
            // IOBluetooth keeps this object as the target of the device, so
            // links opened later by something else are reported here as well.
            guard wasOpeningLink else { return }
            isOpeningLink = false
            guard completion != nil else {
                link.onOpenedLate()
                return
            }
            link.onOpened()
            if hasRelinked {
                deadline = max(deadline, Date(timeIntervalSinceNow: timeout))
            }
            phase = .channels
            retryAt = Date.distantPast
        } else {
            guard completion != nil else {
                isOpeningLink = false
                return
            }
            if wasOpeningLink {
                linkFailed(status)
            } else {
                linkLost(status)
            }
        }
    }

    private func observeLink() {
        stopObservingLink()
        disconnectNotification = device.register(
            forDisconnectNotification: self,
            selector: #selector(linkClosed(_:device:))
        )
    }

    private func stopObservingLink() {
        disconnectNotification?.unregister()
        disconnectNotification = nil
    }

    @objc private func linkClosed(_: IOBluetoothUserNotification, device _: IOBluetoothDevice) {
        guard completion != nil else { return }
        observeLink()
        linkLost(kIOReturnNotOpen)
    }

    private func linkLost(_ status: IOReturn) {
        requestFailed(status)
        isOpeningLink = false
        // The user can have rejected the pairing: do not ask again.
        guard device.isPaired() else {
            fail(BTChannels.Control)
            return
        }
        if phase == .closingLink {
            retryAt = Date.distantPast
        }
        phase = .openingLink
    }

    private func request(_ psm: BluetoothL2CAPPSM) {
        requestedPsm = psm
        let isStaleCandidate = link.canBeStale() && canRelink
        requestExpiresAt = Date(
            timeIntervalSinceNow: isStaleCandidate ? Self.requestTimeout : Self.slowRequestTimeout
        )
        var channel: IOBluetoothL2CAPChannel?
        let status = device.openL2CAPChannelAsync(&channel, withPSM: psm, delegate: delegate)
        if status == kIOReturnSuccess {
            requestedChannel = channel
        } else {
            requestFailed(status)
        }
    }

    private func fail(_ psm: BluetoothL2CAPPSM) {
        let name = psm == BTChannels.Control ? "ControlChannel" : "Interrupt"
        let reason = String(cString: mach_error_string(Int32(lastStatus)))
        finish(PigeonError(code: "Failed", message: "Failed to open \(name) \(lastStatus) \(reason)", details: nil))
    }

    private func finish(_ error: Error?) {
        guard let completion else { return }
        self.completion = nil
        requestedPsm = nil
        requestedChannel = nil
        stopObservingLink()
        completion(error)
    }
}
