import Foundation
import AVFoundation
import AVFAudio
import CoreAudio
import AudioToolbox

/// 7.1.4 Dolby Atmos channel layout & real-time HRTF spatialization engine.
/// Captures 12-channel audio from the virtual 7.1.4 driver, spatializes 11 channels
/// using AVAudioEnvironmentNode (.HRTF) with live WH-1000XM5 head tracking,
/// and outputs binaural stereo directly to the WH-1000XM5 headphones.
@MainActor
public final class SpatialAudioEngine: ObservableObject {
    public enum SpatialMode: String, CaseIterable, Identifiable, Sendable {
        case headTracked714 = "Head-Tracked 7.1.4"
        case fixed714 = "Fixed 7.1.4"
        case stereoBypass = "Stereo Bypass"

        public var id: String { rawValue }
    }

    public struct SpeakerChannel: Identifiable, Sendable {
        public let id: Int
        public let label: String
        public let azimuthDeg: Float
        public let elevationDeg: Float
        public let isLFE: Bool

        /// Position on a virtual sphere in Apple audio space (+X Right, +Y Up, -Z Forward).
        public func position3D(widthScale: Float = 1.25) -> AVAudio3DPoint {
            let r: Float = 2.0
            let scaledAz = max(-175.0, min(175.0, azimuthDeg * widthScale))
            let az = scaledAz * .pi / 180.0
            let el = elevationDeg * .pi / 180.0
            let x = r * cos(el) * sin(az)
            let y = r * sin(el)
            let z = -r * cos(el) * cos(az)
            return AVAudio3DPoint(x: x, y: y, z: z)
        }
    }

    /// Standard CoreAudio kAudioChannelLayoutTag_Atmos_7_1_4 channel order (12 channels).
    /// Mapped as Midrange ear-level speakers, Overhead/Upper Tweeters, and a single Rear Woofer (SUB).
    public static let atmos714Channels: [SpeakerChannel] = [
        SpeakerChannel(id: 0,  label: "L",   azimuthDeg: -40,  elevationDeg: 0,   isLFE: false),
        SpeakerChannel(id: 1,  label: "R",   azimuthDeg: 40,   elevationDeg: 0,   isLFE: false),
        SpeakerChannel(id: 2,  label: "C",   azimuthDeg: 0,    elevationDeg: 0,   isLFE: false),
        SpeakerChannel(id: 3,  label: "SUB", azimuthDeg: 180,  elevationDeg: -10, isLFE: true),
        SpeakerChannel(id: 4,  label: "Ls",  azimuthDeg: -105, elevationDeg: 0,   isLFE: false),
        SpeakerChannel(id: 5,  label: "Rs",  azimuthDeg: 105,  elevationDeg: 0,   isLFE: false),
        SpeakerChannel(id: 6,  label: "Lrs", azimuthDeg: -145, elevationDeg: 0,   isLFE: false),
        SpeakerChannel(id: 7,  label: "Rrs", azimuthDeg: 145,  elevationDeg: 0,   isLFE: false),
        SpeakerChannel(id: 8,  label: "Ltf", azimuthDeg: -50,  elevationDeg: 50,  isLFE: false),
        SpeakerChannel(id: 9,  label: "Rtf", azimuthDeg: 50,   elevationDeg: 50,  isLFE: false),
        SpeakerChannel(id: 10, label: "Ltb", azimuthDeg: -135, elevationDeg: 50,  isLFE: false),
        SpeakerChannel(id: 11, label: "Rtb", azimuthDeg: 135,  elevationDeg: 50,  isLFE: false)
    ]

    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var activeInputChannels: Int = 12
    @Published public private(set) var activeSampleRate: Double = 48000.0
    @Published public private(set) var isTestToneActive: Bool = false
    @Published public private(set) var testToneChannelLabel: String = ""
    @Published public private(set) var inputPeakDB: Float = -96.0
    @Published public private(set) var outputPeakDB: Float = -96.0
    @Published public private(set) var isDiscreteAtmosDetected: Bool = false
    @Published public private(set) var lastError: String?

    @Published public var spatialMode: SpatialMode = .headTracked714 {
        didSet {
            if spatialMode != .headTracked714 {
                environmentNode.listenerVectorOrientation = AVAudio3DVectorOrientation(
                    forward: AVAudio3DVector(x: 0, y: 0, z: -1),
                    up: AVAudio3DVector(x: 0, y: 1, z: 0)
                )
            }
        }
    }

    @Published public var yawSensitivity: Double = 1.0
    @Published public var pitchSensitivity: Double = 1.0
    @Published public var invertYaw: Bool = false
    @Published public var invertPitch: Bool = false

    @Published public var masterVolume: Float = 1.55 {
        didSet {
            audioEngine.mainMixerNode.outputVolume = isMuted ? 0.0 : masterVolume
        }
    }
    @Published public var isMuted: Bool = false {
        didSet {
            audioEngine.mainMixerNode.outputVolume = isMuted ? 0.0 : masterVolume
        }
    }
    @Published public var lfeBoost: Float = 1.15 {
        didSet {
            if sourceNodes.count > 3 {
                sourceNodes[3].volume = 0.85 * lfeBoost
            }
        }
    }
    @Published public var surroundBoost: Float = 1.15 {
        didSet {
            for idx in 4..<sourceNodes.count {
                sourceNodes[idx].volume = 1.35 * surroundBoost
            }
        }
    }
    @Published public var roomDepthDB: Float = -24.0 {
        didSet {
            environmentNode.reverbParameters.enable = roomDepthDB > -39.0
            environmentNode.reverbParameters.level = roomDepthDB
        }
    }
    @Published public var homeTheatreUpmixEnabled: Bool = true {
        didSet {
            renderState.upmixEnabled = homeTheatreUpmixEnabled
        }
    }
    @Published public var surround3DIntensity: Float = 0.75 {
        didSet {
            renderState.surround3DIntensity = surround3DIntensity
            applyClarityEQ()
        }
    }
    @Published public var soundstageWidth: Float = 1.25 {
        didSet {
            for (idx, chInfo) in Self.atmos714Channels.enumerated() where !chInfo.isLFE && idx < sourceNodes.count {
                sourceNodes[idx].position = chInfo.position3D(widthScale: soundstageWidth)
            }
        }
    }
    @Published public var clarityAmount: Float = 0.65 {
        didSet {
            applyClarityEQ()
        }
    }

    private var audioEngine = AVAudioEngine()
    private var environmentNode = AVAudioEnvironmentNode()
    private var clarityEQ = AVAudioUnitEQ(numberOfBands: 4)
    private var subwooferLPF = AVAudioUnitEQ(numberOfBands: 2)
    private var sourceNodes: [AVAudioSourceNode] = []

    private let ringBuffer = MultiChannelRingBuffer(maxChannels: 12, capacityFramesPowerOf2: 16384)
    private var inputDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var inputIOProcID: AudioDeviceIOProcID?
    private var previousSystemOutputID: AudioDeviceID?

    // Shared render state for the 12 source nodes within a single audio render cycle
    private let renderState = SharedRenderState()

    private var testTimer: Timer?
    private var currentTestChannelIndex: Int = 0

    public init() {}

    public func updateHeadOrientation(_ quaternion: Quaternion) {
        guard isRunning, spatialMode == .headTracked714 else { return }
        let yScale = invertYaw ? -yawSensitivity : yawSensitivity
        let pScale = invertPitch ? -pitchSensitivity : pitchSensitivity
        let orientation = quaternion.toAVAudioVectorOrientation(
            yawScale: yScale,
            pitchScale: pScale
        )
        environmentNode.listenerVectorOrientation = orientation
        renderState.updateDirectionalFocus(
            forwardX: orientation.forward.x,
            forwardZ: orientation.forward.z,
            widthScale: soundstageWidth
        )
    }

    public func start(
        inputDevice: AudioDeviceInfo,
        outputDevice: AudioDeviceInfo,
        switchSystemDefaultOutput: Bool,
        deviceManager: AudioDeviceManager
    ) {
        stop()
        lastError = nil

        // Ensure macOS Microphone / Audio Input TCC permission is granted BEFORE creating IOProc
        let micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
        if micStatus == .notDetermined {
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if granted {
                        self.start(
                            inputDevice: inputDevice,
                            outputDevice: outputDevice,
                            switchSystemDefaultOutput: switchSystemDefaultOutput,
                            deviceManager: deviceManager
                        )
                    } else {
                        self.lastError = "Audio Input permission denied. Enable DolbyEnabler in System Settings → Privacy & Security → Microphone."
                    }
                }
            }
            return
        } else if micStatus == .denied || micStatus == .restricted {
            lastError = "Audio Input permission denied. Enable DolbyEnabler in System Settings → Privacy & Security → Microphone."
            return
        }

        let sampleRate = outputDevice.sampleRate > 0 ? outputDevice.sampleRate : 48000.0
        if abs(inputDevice.sampleRate - sampleRate) > 1.0 {
            _ = deviceManager.setSampleRate(inputDevice.id, sampleRate: sampleRate)
        }
        activeSampleRate = sampleRate
        activeInputChannels = max(1, min(inputDevice.inputChannels, 12))
        ringBuffer.reset()
        renderState.reset(channelCount: activeInputChannels)

        // Switch macOS default output FIRST so AVAudioEngine doesn't get disrupted
        // by a default-device-change notification after it starts.
        if switchSystemDefaultOutput {
            let currentDefault = deviceManager.getDefaultOutputDeviceID()
            if currentDefault != inputDevice.id {
                previousSystemOutputID = currentDefault
                _ = deviceManager.setDefaultOutputDevice(inputDevice.id)
            }
        }

        // Rebuild AVAudioEngine graph
        audioEngine = AVAudioEngine()
        environmentNode = AVAudioEnvironmentNode()
        clarityEQ = AVAudioUnitEQ(numberOfBands: 4)
        subwooferLPF = AVAudioUnitEQ(numberOfBands: 2)
        sourceNodes.removeAll()

        // Route AVAudioEngine output directly to the selected headphones (WH-1000XM5)
        if let audioUnit = audioEngine.outputNode.audioUnit {
            var outID = outputDevice.id
            let status = AudioUnitSetProperty(
                audioUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &outID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                lastError = "Could not route output to \(outputDevice.name) (OSStatus \(status))."
                return
            }
        }

        audioEngine.attach(environmentNode)
        audioEngine.attach(clarityEQ)
        audioEngine.attach(subwooferLPF)
        environmentNode.listenerPosition = AVAudio3DPoint(x: 0, y: 0, z: 0)
        environmentNode.listenerVectorOrientation = AVAudio3DVectorOrientation(
            forward: AVAudio3DVector(x: 0, y: 0, z: -1),
            up: AVAudio3DVector(x: 0, y: 1, z: 0)
        )
        environmentNode.renderingAlgorithm = .HRTFHQ
        environmentNode.distanceAttenuationParameters.rolloffFactor = 0.0
        environmentNode.reverbParameters.loadFactoryReverbPreset(.smallRoom)
        environmentNode.reverbParameters.enable = roomDepthDB > -39.0
        environmentNode.reverbParameters.level = roomDepthDB
        applyClarityEQ()
        applySubwooferCrossover()
        renderState.upmixEnabled = homeTheatreUpmixEnabled
        renderState.surround3DIntensity = surround3DIntensity

        let monoFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
        let stereoFormat = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2)!

        let ring = self.ringBuffer
        let rState = self.renderState

        for chInfo in Self.atmos714Channels {
            let chIdx = chInfo.id
            let node = AVAudioSourceNode(format: monoFormat) { _, timestamp, frameCount, audioBufferList -> OSStatus in
                let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
                guard let dst = abl[0].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
                let count = Int(frameCount)

                // Whichever channel is pulled first for this audio render cycle (sampleTime)
                // coordinates the ring buffer read cursor for all 12 channels.
                let sampleTime = timestamp.pointee.mSampleTime
                if sampleTime != rState.lastSampleTime {
                    rState.lastSampleTime = sampleTime
                    if rState.isTestToneActive {
                        rState.advanceTestPhase(frameCount: count, sampleRate: sampleRate)
                    } else {
                        let start = ring.prepareRead(frameCount: count)
                        rState.currentReadStartFrame = start
                        ring.commitRead(newStartFrame: start, frameCount: count)
                    }
                }

                if rState.isTestToneActive {
                    if rState.testChannel == chIdx {
                        rState.fillPinkNoise(into: dst, frameCount: count)
                    } else {
                        dst.initialize(repeating: 0, count: count)
                    }
                    return noErr
                }

                let startFrame = rState.currentReadStartFrame
                if startFrame >= 0 && chIdx < rState.activeInputChannels {
                    rState.readHomeTheatreChannel(
                        chIdx,
                        ring: ring,
                        startFrame: startFrame,
                        frameCount: count,
                        into: dst
                    )
                } else {
                    dst.initialize(repeating: 0, count: count)
                }
                return noErr
            }

            audioEngine.attach(node)
            sourceNodes.append(node)

            if chInfo.isLFE {
                // Route single rear Subwoofer through an 85 Hz low-pass crossover for smooth, soft-punched sub-bass
                audioEngine.connect(node, to: subwooferLPF, format: monoFormat)
                audioEngine.connect(subwooferLPF, to: audioEngine.mainMixerNode, format: monoFormat)
                node.volume = 0.85 * lfeBoost
            } else {
                audioEngine.connect(node, to: environmentNode, format: monoFormat)
                node.renderingAlgorithm = .HRTFHQ
                node.position = chInfo.position3D(widthScale: soundstageWidth)
                node.volume = (chIdx >= 4) ? (1.35 * surroundBoost) : 1.35
            }
        }

        audioEngine.connect(environmentNode, to: clarityEQ, format: stereoFormat)
        audioEngine.connect(clarityEQ, to: audioEngine.mainMixerNode, format: stereoFormat)
        audioEngine.mainMixerNode.outputVolume = isMuted ? 0.0 : masterVolume

        // Monitor live output peak from mainMixerNode
        audioEngine.mainMixerNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buf, _ in
            guard let ch0 = buf.floatChannelData?[0] else { return }
            var peak: Float = 0
            let len = Int(buf.frameLength)
            var i = 0
            while i < len {
                let v = abs(ch0[i])
                if v > peak { peak = v }
                i += 2
            }
            let db: Float = peak > 1e-6 ? 20.0 * log10f(peak) : -96.0
            Task { @MainActor [weak self] in
                self?.outputPeakDB = db
            }
        }

        do {
            audioEngine.prepare()
            try audioEngine.start()
        } catch {
            lastError = "Failed to start AVAudioEngine: \(error.localizedDescription)"
            return
        }

        // Start CoreAudio input capture from the virtual 7.1.4 device
        if !startInputCapture(deviceID: inputDevice.id) {
            audioEngine.stop()
            return
        }

        isRunning = true
    }

    public func stop(restoreSystemOutput: Bool = true, deviceManager: AudioDeviceManager? = nil) {
        stopSpeakerSweepTest()

        if let procID = inputIOProcID, inputDeviceID != kAudioObjectUnknown {
            AudioDeviceStop(inputDeviceID, procID)
            AudioDeviceDestroyIOProcID(inputDeviceID, procID)
            inputIOProcID = nil
            inputDeviceID = kAudioObjectUnknown
        }

        if audioEngine.isRunning {
            audioEngine.stop()
        }
        audioEngine.reset()
        sourceNodes.removeAll()

        if restoreSystemOutput, let prevID = previousSystemOutputID, let dm = deviceManager {
            _ = dm.setDefaultOutputDevice(prevID)
            previousSystemOutputID = nil
        }

        isRunning = false
    }

    /// Plays a spatialized pink-noise sweep through all 12 channels (7.1.4) so the user can
    /// verify surround positioning, overhead height channels, and head tracking immediately.
    public func toggleSpeakerSweepTest() {
        if isTestToneActive {
            stopSpeakerSweepTest()
            return
        }
        guard isRunning else { return }
        currentTestChannelIndex = 0
        renderState.testChannel = 0
        renderState.isTestToneActive = true
        isTestToneActive = true
        testToneChannelLabel = Self.atmos714Channels[0].label

        testTimer = Timer.scheduledTimer(withTimeInterval: 1.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.isTestToneActive else { return }
                self.currentTestChannelIndex = (self.currentTestChannelIndex + 1) % Self.atmos714Channels.count
                self.renderState.testChannel = self.currentTestChannelIndex
                self.testToneChannelLabel = Self.atmos714Channels[self.currentTestChannelIndex].label
            }
        }
    }

    public func stopSpeakerSweepTest() {
        testTimer?.invalidate()
        testTimer = nil
        renderState.isTestToneActive = false
        isTestToneActive = false
        testToneChannelLabel = ""
    }

    private func startInputCapture(deviceID: AudioDeviceID) -> Bool {
        var procID: AudioDeviceIOProcID?
        let ring = self.ringBuffer
        let chCount = self.activeInputChannels

        let status = AudioDeviceCreateIOProcIDWithBlock(&procID, deviceID, nil) { [weak self] _, inInputData, _, _, _ in
            let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            guard let firstBuf = abl.first,
                  let dataPtr = firstBuf.mData?.assumingMemoryBound(to: Float.self) else { return }
            let channels = Int(firstBuf.mNumberChannels)
            guard channels > 0 else { return }
            let frames = Int(firstBuf.mDataByteSize) / (MemoryLayout<Float>.size * channels)
            ring.write(interleavedSamples: dataPtr, frameCount: frames, sourceChannels: min(channels, chCount))

            var peak: Float = 0
            var surroundPeak: Float = 0
            var f = 0
            while f < frames {
                let base = f * channels
                for c in 0..<channels {
                    let v = abs(dataPtr[base + c])
                    if v > peak { peak = v }
                    if c >= 4 && v > surroundPeak { surroundPeak = v }
                }
                f += 4
            }
            let db: Float = peak > 1e-6 ? 20.0 * log10f(peak) : -96.0
            let hasDiscreteSurround = surroundPeak > 1e-4
            self?.renderState.hasDiscreteSurround = hasDiscreteSurround
            Task { @MainActor [weak self] in
                self?.inputPeakDB = db
                self?.isDiscreteAtmosDetected = hasDiscreteSurround
            }
        }

        guard status == noErr, let createdProcID = procID else {
            lastError = "Failed to create CoreAudio input IOProc (OSStatus \(status))."
            return false
        }

        let startStatus = AudioDeviceStart(deviceID, createdProcID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(deviceID, createdProcID)
            lastError = "Failed to start CoreAudio input capture (OSStatus \(startStatus))."
            return false
        }

        self.inputDeviceID = deviceID
        self.inputIOProcID = createdProcID
        return true
    }

    private func applySubwooferCrossover() {
        guard subwooferLPF.bands.count >= 2 else { return }
        // Band 0: 85 Hz smooth low-pass crossover so the woofer only outputs deep sub-bass
        let lp = subwooferLPF.bands[0]
        lp.filterType = .lowPass
        lp.frequency = 85
        lp.bandwidth = 0.7
        lp.bypass = false

        // Band 1: Gentle 48 Hz sub-woofer warmth (soft-punched, non-boomy)
        let sub = subwooferLPF.bands[1]
        sub.filterType = .parametric
        sub.frequency = 48
        sub.bandwidth = 0.9
        sub.gain = 3.5
        sub.bypass = false
    }

    private func applyClarityEQ() {
        guard clarityEQ.bands.count >= 4 else { return }
        let s = surround3DIntensity

        // Band 0: Soft sub-bass warmth (55 Hz)
        let b0 = clarityEQ.bands[0]
        b0.filterType = .lowShelf
        b0.frequency = 55
        b0.gain = 1.8 * clarityAmount
        b0.bypass = false

        // Band 1: Cut punchy/boxy upper-bass (190 Hz) so bass stays soft & subwoofer-like
        let b1 = clarityEQ.bands[1]
        b1.filterType = .parametric
        b1.frequency = 190
        b1.bandwidth = 1.1
        b1.gain = -2.2
        b1.bypass = false

        // Band 2: Upper-mid instrument/vocal presence (3.5 kHz)
        let b2 = clarityEQ.bands[2]
        b2.filterType = .parametric
        b2.frequency = 3500
        b2.bandwidth = 1.1
        b2.gain = 3.2 * clarityAmount + 1.0 * s
        b2.bypass = false

        // Band 3: Air & 3D sparkle (10.5 kHz)
        let b3 = clarityEQ.bands[3]
        b3.filterType = .highShelf
        b3.frequency = 10500
        b3.gain = 3.5 * clarityAmount + 1.5 * s
        b3.bypass = false
    }
}

private final class SharedRenderState: @unchecked Sendable {
    var lastSampleTime: Float64 = -1
    var currentReadStartFrame: Int64 = -1
    var activeInputChannels: Int = 12
    var isTestToneActive: Bool = false
    var testChannel: Int = 0
    var upmixEnabled: Bool = true
    var hasDiscreteSurround: Bool = false
    var surround3DIntensity: Float = 0.75

    // Directional head-gaze focus state (updated from head tracker)
    var focusGain: [Float] = [Float](repeating: 1.0, count: 12)
    var leftVocalFocus: Float = 0.0   // 0 at center, up to 0.55 when looking left
    var rightVocalFocus: Float = 0.0  // 0 at center, up to 0.55 when looking right
    var rearVocalFocus: Float = 0.0   // 0 at center, up to 0.50 when looking rear

    private var lcgState: UInt32 = 0x12345678
    private var envelopePhase: Double = 0

    // Pre-allocated scratch buffers for stereo -> 7.1.4 Mid/Side + Haas home-theatre separation
    private let scratchCapacity = 4096
    private let scratchL = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    private let scratchR = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    private let scratchCh = UnsafeMutablePointer<Float>.allocate(capacity: 4096)

    deinit {
        scratchL.deallocate()
        scratchR.deallocate()
        scratchCh.deallocate()
    }

    func reset(channelCount: Int) {
        lastSampleTime = -1
        currentReadStartFrame = -1
        activeInputChannels = channelCount
        isTestToneActive = false
        testChannel = 0
        hasDiscreteSurround = false
        envelopePhase = 0
        focusGain = [Float](repeating: 1.0, count: 12)
        leftVocalFocus = 0.0
        rightVocalFocus = 0.0
        rearVocalFocus = 0.0
    }

    @MainActor
    func updateDirectionalFocus(forwardX: Float, forwardZ: Float, widthScale: Float) {
        let len = sqrt(forwardX * forwardX + forwardZ * forwardZ)
        guard len > 1e-4 else { return }
        let fx = forwardX / len
        let fz = forwardZ / len

        // Turn amount: fx > 0 means looking Right, fx < 0 means looking Left, fz > 0 means looking Rear
        rightVocalFocus = max(0.0, fx) * 0.55
        leftVocalFocus = max(0.0, -fx) * 0.55
        rearVocalFocus = max(0.0, fz) * 0.50

        for (idx, ch) in SpatialAudioEngine.atmos714Channels.enumerated() where idx < 12 {
            if ch.isLFE {
                focusGain[idx] = 1.0
                continue
            }
            let az = max(-175.0, min(175.0, ch.azimuthDeg * widthScale)) * .pi / 180.0
            let sx = sin(az)
            let sz = -cos(az)
            let alignment = fx * sx + fz * sz // -1 (behind gaze) .. +1 (directly gazed at)
            // When looking straight ahead (fx=0, fz=-1), keep L/R/C balanced around ~1.0;
            // when turning toward a side or rear, boost gazed channels up to 1.38x and ease opposite side to 0.62x.
            let turnAmount = max(abs(fx), max(0.0, fz))
            let targetGain = 1.0 + 0.38 * alignment
            focusGain[idx] = (1.0 - turnAmount) * 1.0 + turnAmount * max(0.62, min(1.38, targetGain))
        }
    }

    func readHomeTheatreChannel(
        _ chIdx: Int,
        ring: MultiChannelRingBuffer,
        startFrame: Int64,
        frameCount: Int,
        into dst: UnsafeMutablePointer<Float>
    ) {
        guard frameCount <= scratchCapacity else {
            ring.readChannel(chIdx, fromStartFrame: startFrame, frameCount: frameCount, into: dst)
            return
        }

        let s3d = surround3DIntensity

        // When discrete 7.1.4 Dolby Atmos is active, preserve all 12 discrete channels and
        // apply smooth directional head-gaze focus + vocal presence.
        if hasDiscreteSurround || !upmixEnabled {
            ring.readChannel(chIdx, fromStartFrame: startFrame, frameCount: frameCount, into: dst)
            let g = (chIdx < 12 ? focusGain[chIdx] : 1.0)
            if hasDiscreteSurround && s3d > 0.05 {
                let extra: Float = (chIdx == 2) ? 1.15 : (chIdx >= 4 ? (1.0 + 0.45 * s3d) : 1.0)
                let totalGain = g * extra
                for i in 0..<frameCount { dst[i] *= totalGain }
            } else if abs(g - 1.0) > 0.01 {
                for i in 0..<frameCount { dst[i] *= g }
            }
            return
        }

        // Boom-style 3D Surround + 7.1.4 Home Theatre Matrix Separation with Head-Gaze Focus:
        // - Looking Center: C carries majority of vocals; L & R carry wide instruments.
        // - Looking Left/Right/Rear: Focuses the song & vocal presence toward the gazed side/rear.
        ring.readChannel(0, fromStartFrame: startFrame, frameCount: frameCount, into: scratchL)
        ring.readChannel(1, fromStartFrame: startFrame, frameCount: frameCount, into: scratchR)

        let baseCancel = 0.55 + 0.35 * s3d
        let cancelL = max(0.05, baseCancel - leftVocalFocus)   // looking left lets vocals into L
        let cancelR = max(0.05, baseCancel - rightVocalFocus)  // looking right lets vocals into R
        let centerGain = (0.55 + 0.20 * s3d) * focusGain[2]
        let surrGain = 0.55 + 0.55 * s3d

        switch chIdx {
        case 0: // L: Instruments left (+ vocals when looking left)
            let g = focusGain[0]
            for i in 0..<frameCount { dst[i] = g * (scratchL[i] - cancelL * scratchR[i]) }
        case 1: // R: Instruments right (+ vocals when looking right)
            let g = focusGain[1]
            for i in 0..<frameCount { dst[i] = g * (scratchR[i] - cancelR * scratchL[i]) }
        case 2: // C: Majority of vocals when looking center
            for i in 0..<frameCount { dst[i] = centerGain * (scratchL[i] + scratchR[i]) }
        case 3: // LFE: Punchy mono sub-bass
            for i in 0..<frameCount { dst[i] = 0.52 * (scratchL[i] + scratchR[i]) }
        case 4: // Ls: Side Left (+ vocal focus when looking left)
            let g = focusGain[4] * surrGain
            let d = max(Int64(0), startFrame - 350)
            ring.readChannel(0, fromStartFrame: d, frameCount: frameCount, into: scratchCh)
            for i in 0..<frameCount {
                let side = 0.70 * (scratchL[i] - scratchR[i]) + 0.35 * scratchCh[i]
                let voc = leftVocalFocus * 0.45 * (scratchL[i] + scratchR[i])
                dst[i] = g * (side + voc)
            }
        case 5: // Rs: Side Right (+ vocal focus when looking right)
            let g = focusGain[5] * surrGain
            let d = max(Int64(0), startFrame - 350)
            ring.readChannel(1, fromStartFrame: d, frameCount: frameCount, into: scratchCh)
            for i in 0..<frameCount {
                let side = 0.70 * (scratchR[i] - scratchL[i]) + 0.35 * scratchCh[i]
                let voc = rightVocalFocus * 0.45 * (scratchL[i] + scratchR[i])
                dst[i] = g * (side + voc)
            }
        case 6: // Lrs: Rear Left (+ vocal focus when looking rear/left)
            let g = focusGain[6] * surrGain
            let d = max(Int64(0), startFrame - 660)
            ring.readChannel(0, fromStartFrame: d, frameCount: frameCount, into: scratchL)
            ring.readChannel(1, fromStartFrame: d, frameCount: frameCount, into: scratchR)
            let vMix = max(rearVocalFocus, leftVocalFocus * 0.7) * 0.45
            for i in 0..<frameCount { dst[i] = g * (0.60 * (scratchL[i] - 0.75 * scratchR[i]) + vMix * (scratchL[i] + scratchR[i])) }
        case 7: // Rrs: Rear Right (+ vocal focus when looking rear/right)
            let g = focusGain[7] * surrGain
            let d = max(Int64(0), startFrame - 660)
            ring.readChannel(0, fromStartFrame: d, frameCount: frameCount, into: scratchL)
            ring.readChannel(1, fromStartFrame: d, frameCount: frameCount, into: scratchR)
            let vMix = max(rearVocalFocus, rightVocalFocus * 0.7) * 0.45
            for i in 0..<frameCount { dst[i] = g * (0.60 * (scratchR[i] - 0.75 * scratchL[i]) + vMix * (scratchL[i] + scratchR[i])) }
        case 8: // Ltf: Top Front Left height (11ms Haas delay)
            let d = max(Int64(0), startFrame - 485)
            ring.readChannel(0, fromStartFrame: d, frameCount: frameCount, into: scratchL)
            ring.readChannel(1, fromStartFrame: d, frameCount: frameCount, into: scratchR)
            for i in 0..<frameCount { dst[i] = surrGain * 0.48 * (scratchL[i] - 0.55 * scratchR[i]) }
        case 9: // Rtf: Top Front Right height (11ms Haas delay)
            let d = max(Int64(0), startFrame - 485)
            ring.readChannel(0, fromStartFrame: d, frameCount: frameCount, into: scratchL)
            ring.readChannel(1, fromStartFrame: d, frameCount: frameCount, into: scratchR)
            for i in 0..<frameCount { dst[i] = surrGain * 0.48 * (scratchR[i] - 0.55 * scratchL[i]) }
        case 10: // Ltb: Top Rear Left height (23ms Haas delay)
            let d = max(Int64(0), startFrame - 1015)
            ring.readChannel(0, fromStartFrame: d, frameCount: frameCount, into: scratchL)
            ring.readChannel(1, fromStartFrame: d, frameCount: frameCount, into: scratchR)
            for i in 0..<frameCount { dst[i] = surrGain * 0.42 * (scratchL[i] - scratchR[i]) }
        case 11: // Rtb: Top Rear Right height (23ms Haas delay)
            let d = max(Int64(0), startFrame - 1015)
            ring.readChannel(0, fromStartFrame: d, frameCount: frameCount, into: scratchL)
            ring.readChannel(1, fromStartFrame: d, frameCount: frameCount, into: scratchR)
            for i in 0..<frameCount { dst[i] = surrGain * 0.42 * (scratchR[i] - scratchL[i]) }
        default:
            dst.initialize(repeating: 0, count: frameCount)
        }
    }

    func advanceTestPhase(frameCount: Int, sampleRate: Double) {
        envelopePhase += Double(frameCount) / sampleRate
    }

    func fillPinkNoise(into dest: UnsafeMutablePointer<Float>, frameCount: Int) {
        // Gentle pulsed white/filtered noise at -18 dBFS for comfortable speaker testing
        var b0: Float = 0, b1: Float = 0, b2: Float = 0
        for i in 0..<frameCount {
            lcgState = lcgState &* 1664525 &+ 1013904223
            let white = (Float(Int32(bitPattern: lcgState)) / Float(Int32.max)) * 0.12
            b0 = 0.997 * b0 + white * 0.029
            b1 = 0.985 * b1 + white * 0.032
            b2 = 0.950 * b2 + white * 0.048
            dest[i] = (b0 + b1 + b2 + white * 0.18)
        }
    }
}
