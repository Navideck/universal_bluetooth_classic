import Foundation
import IOBluetooth

/// Opens baseband links one at a time.
///
/// macOS opens links one at a time as well, but keeps calling a device that does
/// not answer for about 15 seconds, and calls it again first when it is asked to
/// meanwhile. Queueing here gives every other device its turn before a device is
/// tried again.
enum MacLinkOpener {
    private static let queue = DispatchQueue(
        label: "com.navideck.universal_bluetooth_classic.link",
        qos: .userInitiated
    )

    /// Opens the link to [device], bonding when necessary, and reports the result
    /// and how long it took on the main thread. [skipQueue] is for a link that is
    /// already up, where the call returns at once.
    static func open(
        _ device: IOBluetoothDevice,
        pageTimeoutSeconds: Double,
        attempt: MacLinkAttempt,
        skipQueue: Bool = false,
        completion: @escaping (IOReturn, TimeInterval) -> Void
    ) {
        let target = skipQueue ? DispatchQueue.global(qos: .userInitiated) : queue
        target.async {
            var result: IOReturn = kIOReturnAborted
            let start = ProcessInfo.processInfo.systemUptime
            if !attempt.isCancelled {
                result = device.openConnection(
                    nil,
                    withPageTimeout: UInt16(round(pageTimeoutSeconds * 1600)),
                    authenticationRequired: true
                )
            }
            let duration = ProcessInfo.processInfo.systemUptime - start
            DispatchQueue.main.async { completion(result, duration) }
        }
    }
}

/// Opens a classic connection (and bonds when necessary) with a discovered
/// device. Must be used from the main thread.
///
/// The first page right after discovery can time out, especially when a device
/// has just switched from BLE to classic discoverable mode, so the page uses a
/// generous timeout and a timeout is retried. Other failures (a rejected
/// pairing, an unreachable device) are reported immediately, since retrying
/// them only re-prompts the user or delays the error.
enum MacPairer {
    static let maxAttempts = 3
    static let pageTimeoutSeconds = 10.0
    static let retryDelay: TimeInterval = 1

    /// [onOpenResult] receives every open that was made and how long it took.
    static func pair(
        device: IOBluetoothDevice,
        attempt: MacLinkAttempt,
        number: Int = 1,
        onOpenResult: @escaping (IOReturn, TimeInterval) -> Void,
        completion: @escaping (Result<Bool, Error>) -> Void
    ) {
        if device.isConnected() {
            onOpenResult(kIOReturnSuccess, 0)
            completion(.success(true))
            return
        }
        MacLinkOpener.open(device, pageTimeoutSeconds: pageTimeoutSeconds, attempt: attempt) { result, duration in
            onOpenResult(result, duration)
            if result == kIOReturnSuccess {
                completion(.success(true))
                return
            }
            let error = MacPairError.connectionFailed(result, String(cString: mach_error_string(Int32(result))))
            print("Pair attempt \(number) for \(device.addressString ?? "") failed: \(error)")
            guard isRetryable(result), number < maxAttempts, !attempt.isCancelled else {
                completion(.failure(error))
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + retryDelay) {
                guard !attempt.isCancelled else {
                    completion(.failure(error))
                    return
                }
                pair(
                    device: device,
                    attempt: attempt,
                    number: number + 1,
                    onOpenResult: onOpenResult,
                    completion: completion
                )
            }
        }
    }

    /// Only a page timeout or a busy controller are worth another attempt.
    private static func isRetryable(_ result: IOReturn) -> Bool {
        result == kIOReturnTimeout || result == kIOReturnBusy
    }
}

enum MacPairError: Error, CustomStringConvertible {
    case deviceNotFound(String)
    case connectionFailed(IOReturn, String)

    var description: String {
        switch self {
        case .deviceNotFound(let address):
            return "Device not found: \(address)"
        case .connectionFailed(let code, let message):
            return "\(message) (\(code))"
        }
    }
}
