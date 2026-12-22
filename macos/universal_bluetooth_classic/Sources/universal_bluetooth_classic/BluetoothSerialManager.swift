import FlutterMacOS
import Foundation
import IOBluetooth

/// Generic serial (SPP/RFCOMM) transport.
///
/// Opens an `IOBluetoothRFCOMMChannel` to a remote device for a service UUID
/// and forwards the byte stream to Flutter. This is a host/client-role
/// transport: it is unrelated to the HID service registration in
/// `UniversalBluetoothPlugin`.
public class BluetoothSerialManager: NSObject, BluetoothSerialPlatformChannel {
    private static let instances = NSHashTable<BluetoothSerialManager>.weakObjects()

    private let callbackChannel: BluetoothSerialCallbackChannel

    /// Serial queue for RFCOMM writes. `writeSync` blocks until the peer accepts
    /// the bytes, and a serial queue keeps the bytes of overlapping `send` calls
    /// in order instead of letting them interleave on the channel.
    private let writeQueue = DispatchQueue(
        label: "com.navideck.universal_bluetooth_classic.serial.write"
    )

    /// Pending connect requests, keyed by canonical device address. The RFCOMM
    /// channel can only be opened once the SDP query for the service UUID has
    /// completed.
    private var pendingConnects: [String: PendingConnect] = [:]
    /// Open RFCOMM channels, keyed by canonical device address.
    private var rfcommChannels: [String: IOBluetoothRFCOMMChannel] = [:]

    init(callbackChannel: BluetoothSerialCallbackChannel) {
        self.callbackChannel = callbackChannel
        super.init()
        Self.instances.add(self)
    }

    /// Whether a serial connection to [address] is open or being opened, so the
    /// HID transport must not close the link they share. Main thread only.
    static func isUsingLink(_ address: String) -> Bool {
        instances.allObjects.contains {
            $0.pendingConnects[address] != nil || $0.rfcommChannels[address] != nil
        }
    }

    public static func register(with registrar: FlutterPluginRegistrar) {
        let messenger: FlutterBinaryMessenger = registrar.messenger
        let callbackChannel = BluetoothSerialCallbackChannel(binaryMessenger: messenger)
        let instance = BluetoothSerialManager(callbackChannel: callbackChannel)
        BluetoothSerialPlatformChannelSetup.setUp(binaryMessenger: messenger, api: instance)
    }

    func connect(deviceId: String, serviceUuid: String, completion: @escaping (Result<Void, Error>) -> Void) {
        // Resolve the device up front so every map is keyed by IOBluetooth's
        // canonical address. The caller's string may differ in case or separator
        // style, and `sdpQueryComplete` reports the canonical `addressString`;
        // keying on the same value is what stops a pending connect from being
        // looked up under a different string and left hanging forever.
        guard let device = IOBluetoothDevice(addressString: deviceId),
              let address = device.addressString else {
            completion(.failure(PigeonError(code: "Failed", message: "Device not found", details: nil)))
            return
        }

        if rfcommChannels[address] != nil {
            onConnectionUpdate(deviceId: address, connected: true)
            completion(.success(()))
            return
        }
        // A second connect while the SDP query is still running would overwrite
        // the pending completion and leave the first caller waiting forever.
        if pendingConnects[address] != nil {
            completion(.failure(PigeonError(
                code: "InProgress",
                message: "A connection to \(address) is already in progress",
                details: nil
            )))
            return
        }

        // Reserve the slot before the async work so a concurrent connect is
        // rejected rather than replacing this one.
        pendingConnects[address] = PendingConnect(
            deviceId: address,
            serviceUuid: serviceUuid,
            completion: completion
        )

        DispatchQueue.global(qos: .userInitiated).async {
            if !device.isConnected() {
                let ioReturn = device.openConnection(
                    nil,
                    withPageTimeout: UInt16(round(2.0 * 1600)),
                    authenticationRequired: true
                )
                if ioReturn != kIOReturnSuccess {
                    let errorString = String(cString: mach_error_string(Int32(ioReturn)))
                    self.failPending(address, PigeonError(code: "Failed", message: errorString, details: nil))
                    return
                }
            }

            DispatchQueue.main.async {
                let status = device.performSDPQuery(self)
                if status != kIOReturnSuccess {
                    self.failPending(address, PigeonError(
                        code: "SDPFailed",
                        message: "Failed to start SDP query",
                        details: nil
                    ))
                }
            }
        }
    }

    func disconnect(deviceId: String, completion: @escaping (Result<Void, Error>) -> Void) {
        let address = canonicalAddress(deviceId)
        guard let channel = rfcommChannels.removeValue(forKey: address) else {
            completion(.success(()))
            return
        }
        channel.close()
        onConnectionUpdate(deviceId: address, connected: false)
        completion(.success(()))
    }

    func send(deviceId: String, data: FlutterStandardTypedData, completion: @escaping (Result<Void, Error>) -> Void) {
        guard let channel = rfcommChannels[canonicalAddress(deviceId)] else {
            completion(.failure(PigeonError(code: "NotFound", message: "No serial connection for \(deviceId)", details: nil)))
            return
        }
        let bytes = [UInt8](data.data)
        // writeSync blocks until the peer accepts the bytes, so keep it off the
        // platform thread. The serial writeQueue also keeps concurrent sends in
        // order.
        writeQueue.async {
            do {
                try Self.write(bytes, to: channel)
                completion(.success(()))
            } catch {
                completion(.failure(error))
            }
        }
    }

    /// Maps a caller-supplied identifier to the canonical address IOBluetooth
    /// uses for `addressString`, so `connect` / `disconnect` / `send` and the SDP
    /// and stream callbacks all agree on the dictionary key.
    private func canonicalAddress(_ deviceId: String) -> String {
        IOBluetoothDevice(addressString: deviceId)?.addressString ?? deviceId
    }

    /// Fails the pending connect for [deviceId], if one is still registered.
    private func failPending(_ deviceId: String, _ error: Error) {
        DispatchQueue.main.async {
            self.pendingConnects.removeValue(forKey: deviceId)?.completion(.failure(error))
        }
    }

    /// Writes [bytes] to [channel] in `UInt16`-sized chunks, since `writeSync`
    /// takes its length as a `UInt16` and a larger count would be truncated.
    private static func write(_ bytes: [UInt8], to channel: IOBluetoothRFCOMMChannel) throws {
        var offset = 0
        while offset < bytes.count {
            let chunkSize = min(bytes.count - offset, Int(UInt16.max))
            let result: IOReturn = bytes.withUnsafeBytes { bufferPointer in
                guard let baseAddress = bufferPointer.baseAddress else {
                    return kIOReturnError
                }
                return channel.writeSync(
                    UnsafeMutableRawPointer(mutating: baseAddress).advanced(by: offset),
                    length: UInt16(chunkSize)
                )
            }
            if result != kIOReturnSuccess {
                throw PigeonError(code: "Failed", message: "Failed to write to RFCOMM channel", details: nil)
            }
            offset += chunkSize
        }
    }

    /// Opens the RFCOMM channel once the SDP query for the service has completed.
    private func openRFCOMMChannel(device: IOBluetoothDevice, pending: PendingConnect) {
        guard let uuid = Self.sdpUUID(from: pending.serviceUuid) else {
            pending.completion(.failure(PigeonError(
                code: "InvalidUUID",
                message: "Invalid service UUID \(pending.serviceUuid)",
                details: nil
            )))
            return
        }

        guard let record = device.getServiceRecord(for: uuid) else {
            pending.completion(.failure(PigeonError(
                code: "ServiceNotFound",
                message: "Service \(pending.serviceUuid) not found on \(pending.deviceId)",
                details: nil
            )))
            return
        }

        var channelId: BluetoothRFCOMMChannelID = 0
        guard record.getRFCOMMChannelID(&channelId) == kIOReturnSuccess else {
            pending.completion(.failure(PigeonError(
                code: "SDPFailed",
                message: "Service \(pending.serviceUuid) has no RFCOMM channel",
                details: nil
            )))
            return
        }

        var channel: IOBluetoothRFCOMMChannel?
        let result = device.openRFCOMMChannelSync(&channel, withChannelID: channelId, delegate: self)
        guard result == kIOReturnSuccess, let openedChannel = channel else {
            let errorString = String(cString: mach_error_string(Int32(result)))
            pending.completion(.failure(PigeonError(
                code: "Failed",
                message: "Failed to open RFCOMM channel \(errorString)",
                details: nil
            )))
            return
        }

        rfcommChannels[pending.deviceId] = openedChannel
        onConnectionUpdate(deviceId: pending.deviceId, connected: true)
        pending.completion(.success(()))
    }

    private func onConnectionUpdate(deviceId: String, connected: Bool) {
        callbackChannel.onConnectionStateChanged(deviceId: deviceId, connected: connected) { _ in }
    }

    /// Builds an SDP UUID from a canonical UUID string. Common Bluetooth base
    /// UUIDs are collapsed to their 16-bit form so they match the service records
    /// that advertise the short UUID.
    private static func sdpUUID(from uuidString: String) -> IOBluetoothSDPUUID? {
        let hex = uuidString.replacingOccurrences(of: "-", with: "").uppercased()
        guard hex.count == 32 else { return nil }

        let baseUUID = "00001000800000805F9B34FB"
        if hex.hasPrefix("0000") && hex.hasSuffix(baseUUID) {
            let start = hex.index(hex.startIndex, offsetBy: 4)
            let end = hex.index(start, offsetBy: 4)
            if let uuid16 = UInt16(hex[start..<end], radix: 16) {
                return IOBluetoothSDPUUID(uuid16: uuid16)
            }
        }

        var bytes = [UInt8]()
        var index = hex.startIndex
        for _ in 0..<16 {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return IOBluetoothSDPUUID(data: Data(bytes))
    }
}

/// A serial connect request waiting for the SDP query to finish.
private struct PendingConnect {
    let deviceId: String
    let serviceUuid: String
    let completion: (Result<Void, Error>) -> Void
}

extension BluetoothSerialManager: IOBluetoothDeviceAsyncCallbacks {
    public func remoteNameRequestComplete(_ device: IOBluetoothDevice, status: IOReturn) {
        print("Serial remoteNameRequestComplete \(String(describing: device.addressString)) \(status)")
    }

    public func connectionComplete(_ device: IOBluetoothDevice, status: IOReturn) {
        print("Serial connectionComplete \(String(describing: device.addressString)) \(status)")
    }

    public func sdpQueryComplete(_ device: IOBluetoothDevice, status: IOReturn) {
        guard let pending = pendingConnects.removeValue(forKey: device.addressString) else { return }
        guard status == kIOReturnSuccess else {
            pending.completion(.failure(PigeonError(
                code: "SDPFailed",
                message: "SDP query failed with status \(status)",
                details: nil
            )))
            return
        }
        openRFCOMMChannel(device: device, pending: pending)
    }
}

extension BluetoothSerialManager: IOBluetoothRFCOMMChannelDelegate {
    public func rfcommChannelData(
        _ rfcommChannel: IOBluetoothRFCOMMChannel,
        data dataPointer: UnsafeMutableRawPointer,
        length dataLength: Int
    ) {
        guard dataLength > 0, let deviceId = rfcommChannel.getDevice()?.addressString else { return }
        let data = Data(bytes: dataPointer, count: dataLength)
        callbackChannel.onData(deviceId: deviceId, data: FlutterStandardTypedData(bytes: data)) { _ in }
    }

    public func rfcommChannelClosed(_ rfcommChannel: IOBluetoothRFCOMMChannel) {
        guard let deviceId = rfcommChannel.getDevice()?.addressString else { return }
        // Ignore the close of a channel that a newer connection has replaced, so
        // an old channel cannot tear down the current one.
        guard let current = rfcommChannels[deviceId], current === rfcommChannel else { return }
        rfcommChannels.removeValue(forKey: deviceId)
        onConnectionUpdate(deviceId: deviceId, connected: false)
    }
}
