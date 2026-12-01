import Foundation
import CoreAudio
import AudioToolbox

public struct AudioDeviceInfo: Identifiable, Hashable, Sendable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String
    public let inputChannels: Int
    public let outputChannels: Int
    public let sampleRate: Double

    public var isDolbyEnablerVirtual: Bool {
        uid == "DolbyEnabler_714_Spatial_UID" || name.contains("DolbyEnabler")
    }

    public var isSonyHeadphone: Bool {
        let lower = name.lowercased()
        return lower.contains("wh-1000xm5") || lower.contains("wh-1000xm6") || lower.contains("wf-1000xm5") || lower.contains("ult wear") || lower.contains("sony")
    }
}

@MainActor
public final class AudioDeviceManager: ObservableObject {
    @Published public private(set) var inputDevices: [AudioDeviceInfo] = []
    @Published public private(set) var outputDevices: [AudioDeviceInfo] = []
    @Published public private(set) var defaultOutputDeviceID: AudioDeviceID = kAudioObjectUnknown
    @Published public private(set) var isDriverInstalled: Bool = false

    public static let driverInstallPath = "/Library/Audio/Plug-Ins/HAL/DolbyEnablerAudio.driver"

    public init() {
        refresh()
    }

    public func refresh() {
        isDriverInstalled = FileManager.default.fileExists(atPath: Self.driverInstallPath)
        defaultOutputDeviceID = getDefaultOutputDeviceID()

        let allIDs = getAllAudioDeviceIDs()
        var inputs: [AudioDeviceInfo] = []
        var outputs: [AudioDeviceInfo] = []

        for devID in allIDs {
            let name = getDeviceStringProperty(devID, selector: kAudioObjectPropertyName) ?? "Audio Device \(devID)"
            let uid = getDeviceStringProperty(devID, selector: kAudioDevicePropertyDeviceUID) ?? "\(devID)"
            let inCh = getChannelCount(devID, scope: kAudioDevicePropertyScopeInput)
            let outCh = getChannelCount(devID, scope: kAudioDevicePropertyScopeOutput)
            let sr = getSampleRate(devID)

            let info = AudioDeviceInfo(
                id: devID,
                uid: uid,
                name: name,
                inputChannels: inCh,
                outputChannels: outCh,
                sampleRate: sr
            )
            if inCh > 0 { inputs.append(info) }
            if outCh > 0 { outputs.append(info) }
        }

        inputDevices = inputs.sorted { ($0.isDolbyEnablerVirtual ? 0 : 1, $0.name) < ($1.isDolbyEnablerVirtual ? 0 : 1, $1.name) }
        outputDevices = outputs.sorted { ($0.isSonyHeadphone ? 0 : 1, $0.name) < ($1.isSonyHeadphone ? 0 : 1, $1.name) }
    }

    public func setDefaultOutputDevice(_ deviceID: AudioDeviceID) -> Bool {
        var devID = deviceID
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<AudioDeviceID>.size),
            &devID
        )
        if status == noErr {
            defaultOutputDeviceID = deviceID
            return true
        }
        return false
    }

    public func getDefaultOutputDeviceID() -> AudioDeviceID {
        var devID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID)
        return devID
    }

    @discardableResult
    public func setSampleRate(_ deviceID: AudioDeviceID, sampleRate: Double) -> Bool {
        var sr = Float64(sampleRate)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectSetPropertyData(
            deviceID,
            &addr,
            0,
            nil,
            UInt32(MemoryLayout<Float64>.size),
            &sr
        )
        return status == noErr
    }

    private func getAllAudioDeviceIDs() -> [AudioDeviceID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize) == noErr, dataSize > 0 else {
            return []
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: kAudioObjectUnknown, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &dataSize, &ids) == noErr else {
            return []
        }
        return ids
    }

    private func getDeviceStringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let value = cfStr?.takeRetainedValue() else { return nil }
        return value as String
    }

    private func getChannelCount(_ deviceID: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &dataSize) == noErr, dataSize > 0 else {
            return 0
        }
        let rawPtr = UnsafeMutableRawPointer.allocate(byteCount: Int(dataSize), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { rawPtr.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &dataSize, rawPtr) == noErr else {
            return 0
        }
        let bufferList = UnsafeMutableAudioBufferListPointer(rawPtr.assumingMemoryBound(to: AudioBufferList.self))
        return bufferList.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func getSampleRate(_ deviceID: AudioDeviceID) -> Double {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var sr: Float64 = 48000.0
        var size = UInt32(MemoryLayout<Float64>.size)
        AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &sr)
        return sr
    }
}
