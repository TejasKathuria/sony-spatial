import Foundation
import IOKit
import IOKit.hid

/// Discovers and reads real-time head orientation from Sony WH-1000XM5 (and compatible
/// Android Head Tracker HID protocol headphones) over macOS IOHIDManager.
@MainActor
public final class HeadTrackerHID: ObservableObject {
    public enum ConnectionState: String, Sendable {
        case disconnected = "Not Detected"
        case waitingForAudio = "Connected (Waiting for A2DP stream)"
        case streaming = "Tracking Active"
        case error = "HID Error"
    }

    @Published public private(set) var state: ConnectionState = .disconnected
    @Published public private(set) var deviceName: String = "None"
    @Published public private(set) var protocolIdentifier: String = ""
    @Published public private(set) var packetCount: UInt64 = 0
    @Published public private(set) var sampleRateHz: Double = 0.0
    @Published public private(set) var yawDegrees: Double = 0.0
    @Published public private(set) var pitchDegrees: Double = 0.0
    @Published public private(set) var rollDegrees: Double = 0.0
    @Published public private(set) var statusMessage: String = "Pair & connect your Sony WH-1000XM5 via Bluetooth."

    /// Callback invoked on main actor / audio update whenever a new smoothed quaternion is ready.
    public var onOrientationUpdate: (@Sendable (Quaternion) -> Void)?

    public var smoothingFactor: Double = 0.35 // 0 = no smoothing, higher = snappier

    private var hidManager: IOHIDManager?
    private var activeDevice: IOHIDDevice?
    private let reportBufferCapacity = 64
    private let reportBufferPtr = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)

    private var rawQuaternion: Quaternion = .identity
    private var referenceQuaternion: Quaternion? = nil
    private var smoothedQuaternion: Quaternion = .identity

    private var lastRateCheckTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private var packetsSinceLastRateCheck: UInt64 = 0
    private var lastDiscontinuity: UInt8 = 0

    // Android Head Tracker HID Usage Page (0x20 = Sensors) & Usage (0xE1 = Other: Custom)
    private let kSensorUsagePage: Int = 0x20
    private let kCustomSensorUsage: Int = 0xE1

    public init() {
        reportBufferPtr.initialize(repeating: 0, count: reportBufferCapacity)
    }

    isolated deinit {
        reportBufferPtr.deallocate()
    }

    public func startMonitoring() {
        guard hidManager == nil else { return }

        // Request macOS Input Monitoring permission if not yet granted
        let access = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        if access != kIOHIDAccessTypeGranted {
            IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }

        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        hidManager = manager

        // Match Sensors Page (0x20) Custom Sensor (0xE1), or any Sony (0x054C) HID device
        let matching: [[String: Any]] = [
            [
                kIOHIDDeviceUsagePageKey: kSensorUsagePage,
                kIOHIDDeviceUsageKey: kCustomSensorUsage
            ],
            [
                kIOHIDVendorIDKey: 0x054C
            ]
        ]
        IOHIDManagerSetDeviceMatchingMultiple(manager, matching as CFArray)

        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { ctx, _, _, device in
            guard let ctx else { return }
            let tracker = Unmanaged<HeadTrackerHID>.fromOpaque(ctx).takeUnretainedValue()
            Task { @MainActor in
                tracker.handleDeviceMatched(device)
            }
        }, context)

        IOHIDManagerRegisterDeviceRemovalCallback(manager, { ctx, _, _, device in
            guard let ctx else { return }
            let tracker = Unmanaged<HeadTrackerHID>.fromOpaque(ctx).takeUnretainedValue()
            Task { @MainActor in
                tracker.handleDeviceRemoved(device)
            }
        }, context)

        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        let openResult = IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
        if openResult != kIOReturnSuccess {
            state = .error
            statusMessage = "Failed to open IOHIDManager (IOReturn \(openResult)). Grant Input Monitoring in System Settings → Privacy & Security."
        } else if activeDevice == nil {
            statusMessage = "No Sony HID sensor exposed by macOS yet. Disconnect phone Multipoint or Forget & re-pair XM5 in Bluetooth Settings."
        }
    }

    public func stopMonitoring() {
        if let device = activeDevice {
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
            activeDevice = nil
        }
        if let manager = hidManager {
            IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
            hidManager = nil
        }
        state = .disconnected
        deviceName = "None"
        sampleRateHz = 0
    }

    /// Sets the current head pose as forward (0, 0, 0).
    public func recenter() {
        referenceQuaternion = rawQuaternion
        smoothedQuaternion = .identity
        yawDegrees = 0
        pitchDegrees = 0
        rollDegrees = 0
        onOrientationUpdate?(.identity)
    }

    private func handleDeviceMatched(_ device: IOHIDDevice) {
        let product = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String) ?? "Head Tracker HID"
        let vendorID = (IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? Int) ?? 0

        // Open the HID device
        let openRet = IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone))
        guard openRet == kIOReturnSuccess else {
            state = .error
            statusMessage = "Found \(product) but could not open HID interface (\(openRet))."
            return
        }

        activeDevice = device
        deviceName = product
        state = .waitingForAudio
        statusMessage = "Found \(product) (VID 0x\(String(vendorID, radix: 16))). Enabling head-tracking sensor..."

        // Read Feature Report 2 to check #AndroidHeadTracker# identifier if supported
        var idReport = [UInt8](repeating: 0, count: 64)
        var idLen = idReport.count
        if IOHIDDeviceGetReport(device, kIOHIDReportTypeFeature, 2, &idReport, &idLen) == kIOReturnSuccess, idLen > 1 {
            let bytes = idReport[1..<idLen].prefix { $0 != 0 }
            if let str = String(bytes: bytes, encoding: .utf8), !str.isEmpty {
                protocolIdentifier = str
            }
        }

        // Write Feature Report 1: [0x01, 0x03] -> Enable full-power head tracking reporting
        let enableBytes: [UInt8] = [0x01, 0x03]
        let setRet = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 1, enableBytes, enableBytes.count)
        if setRet != kIOReturnSuccess {
            // Some firmwares use 1-byte payload without report ID prefix in SetReport
            let fallback: [UInt8] = [0x03]
            _ = IOHIDDeviceSetReport(device, kIOHIDReportTypeFeature, 1, fallback, fallback.count)
        }

        // Register Input Report callback using persistent heap buffer
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(
            device,
            reportBufferPtr,
            reportBufferCapacity,
            { ctx, _, _, _, reportID, report, reportLength in
                guard let ctx else { return }
                let tracker = Unmanaged<HeadTrackerHID>.fromOpaque(ctx).takeUnretainedValue()
                let data = Data(bytes: report, count: reportLength)
                Task { @MainActor in
                    tracker.handleInputReport(reportID: reportID, data: data)
                }
            },
            context
        )
    }

    private func handleDeviceRemoved(_ device: IOHIDDevice) {
        guard activeDevice == device else { return }
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        activeDevice = nil
        state = .disconnected
        deviceName = "None"
        protocolIdentifier = ""
        sampleRateHz = 0
        statusMessage = "Head tracker disconnected."
    }

    private func handleInputReport(reportID: UInt32, data: Data) {
        // Android Head Tracker Input Report:
        // Byte 0: Report ID (optional depending on whether IOKit includes it)
        // 6 bytes: rx, ry, rz (int16 LE, +-32767 = +-pi rad)
        // 6 bytes: gx, gy, gz (int16 LE, +-32767 = +-32 rad/s)
        // 1 byte: discontinuity counter (uint8)
        let offset: Int
        if data.count >= 14 && (data[0] == 0x01 || UInt32(data[0]) == reportID) {
            offset = 1
        } else if data.count >= 12 {
            offset = 0
        } else {
            return
        }

        func readInt16LE(_ idx: Int) -> Int16 {
            let lo = UInt16(data[idx])
            let hi = UInt16(data[idx + 1]) << 8
            return Int16(bitPattern: lo | hi)
        }

        let rxRaw = Double(readInt16LE(offset))
        let ryRaw = Double(readInt16LE(offset + 2))
        let rzRaw = Double(readInt16LE(offset + 4))

        let scale = Double.pi / 32767.0
        let q = Quaternion.fromAndroidAxisAngle(rx: rxRaw * scale, ry: ryRaw * scale, rz: rzRaw * scale)
        rawQuaternion = q

        if data.count > offset + 12 {
            let disc = data[offset + 12]
            if packetCount > 0 && disc != lastDiscontinuity {
                // Firmware reset its reference frame; re-anchor smoothly
                referenceQuaternion = q
            }
            lastDiscontinuity = disc
        }

        if referenceQuaternion == nil {
            referenceQuaternion = q
        }

        let rel = (referenceQuaternion!.conjugate * q).normalized
        smoothedQuaternion = Quaternion.slerp(smoothedQuaternion, rel, t: smoothingFactor)

        let euler = smoothedQuaternion.toEulerDegrees()
        yawDegrees = euler.yaw
        pitchDegrees = euler.pitch
        rollDegrees = euler.roll

        packetCount += 1
        packetsSinceLastRateCheck += 1
        let now = CFAbsoluteTimeGetCurrent()
        let dt = now - lastRateCheckTime
        if dt >= 0.5 {
            sampleRateHz = Double(packetsSinceLastRateCheck) / dt
            packetsSinceLastRateCheck = 0
            lastRateCheckTime = now
        }

        if state != .streaming {
            state = .streaming
            statusMessage = "Receiving live gyroscope & head-tracking data from \(deviceName)."
        }

        onOrientationUpdate?(smoothedQuaternion)
    }
}
