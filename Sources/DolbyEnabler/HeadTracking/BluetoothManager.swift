import Foundation
import IOBluetooth

/// Monitors and assists Bluetooth pairing/connection for Sony WH-1000XM5 headphones.
@MainActor
public final class BluetoothManager: ObservableObject {
    public struct PairedHeadphone: Identifiable, Sendable {
        public let id: String
        public let name: String
        public let address: String
        public let isConnected: Bool
        public let isSonyXM: Bool
    }

    @Published public private(set) var pairedDevices: [PairedHeadphone] = []
    @Published public private(set) var sonyDevice: PairedHeadphone?

    public init() {
        refresh()
    }

    public func refresh() {
        guard let rawDevices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else {
            pairedDevices = []
            sonyDevice = nil
            return
        }

        let mapped = rawDevices.compactMap { dev -> PairedHeadphone? in
            let name = dev.name ?? "Unknown Bluetooth Device"
            let addr = dev.addressString ?? ""
            guard !addr.isEmpty else { return nil }
            let lower = name.lowercased()
            let isSony = lower.contains("wh-1000xm5") || lower.contains("wh-1000xm6") || lower.contains("wf-1000xm5") || lower.contains("ult wear") || lower.contains("sony")
            return PairedHeadphone(
                id: addr,
                name: name,
                address: addr,
                isConnected: dev.isConnected(),
                isSonyXM: isSony
            )
        }

        pairedDevices = mapped.sorted { ($0.isSonyXM ? 0 : 1, $0.isConnected ? 0 : 1) < ($1.isSonyXM ? 0 : 1, $1.isConnected ? 0 : 1) }
        sonyDevice = pairedDevices.first(where: { $0.isSonyXM && $0.isConnected }) ?? pairedDevices.first(where: { $0.isSonyXM })
    }

    public func connectSonyDevice() {
        guard let rawDevices = IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] else { return }
        if let target = rawDevices.first(where: {
            let n = ($0.name ?? "").lowercased()
            return n.contains("wh-1000xm5") || n.contains("wh-1000xm6") || n.contains("sony")
        }) {
            if !target.isConnected() {
                target.openConnection()
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.refresh()
        }
    }
}
