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
        public let distance: Float
        public let isLFE: Bool

        /// Position on a virtual sphere in Apple audio space (+X Right, +Y Up, -Z Forward).
        public func position3D(widthScale: Float = 1.0) -> AVAudio3DPoint {
            let r: Float = distance
            let scaledAz = max(-175.0, min(175.0, azimuthDeg * widthScale))
            let az = scaledAz * .pi / 180.0
            let el = elevationDeg * .pi / 180.0
            let x = r * cos(el) * sin(az)
            let y = r * sin(el)
            let z = -r * cos(el) * cos(az)
            return AVAudio3DPoint(x: x, y: y, z: z)
        }
    }

    /// Clean 3.1 speaker layout: L (-90°), R (+90°), closer C (0°, 1.2m) + 1 Woofer (SUB, 180°) behind.
    public static let atmos714Channels: [SpeakerChannel] = [
        SpeakerChannel(id: 0, label: "L",   azimuthDeg: -90, elevationDeg: 0,   distance: 2.0, isLFE: false),
        SpeakerChannel(id: 1, label: "R",   azimuthDeg: 90,  elevationDeg: 0,   distance: 2.0, isLFE: false),
        SpeakerChannel(id: 2, label: "C",   azimuthDeg: 0,   elevationDeg: 0,   distance: 1.2, isLFE: false),
        SpeakerChannel(id: 3, label: "SUB", azimuthDeg: 180, elevationDeg: -10, distance: 2.0, isLFE: true)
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

    @Published public var masterVolume: Float = 1.0 {
        didSet {
            // Keep internal DSP at unity gain (1.0) so it never clips; hardware volume is set on XM5
            audioEngine.mainMixerNode.outputVolume = isMuted ? 0.0 : 1.0
        }
    }
    @Published public var isMuted: Bool = false {
        didSet {
            audioEngine.mainMixerNode.outputVolume = isMuted ? 0.0 : 1.0
        }
    }
    @Published public var lfeBoost: Float = 1.42 {
        didSet {
            if sourceNodes.count > 3 {
                sourceNodes[3].volume = 0.85 * lfeBoost
            }
        }
    }
    @Published public var surroundBoost: Float = 1.72 {
        didSet {
            for idx in 4..<sourceNodes.count {
                sourceNodes[idx].volume = 1.35 * surroundBoost
            }
        }
    }
    @Published public var roomDepthDB: Float = -12.0 {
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
    @Published public var surround3DIntensity: Float = 0.83 {
        didSet {
            renderState.surround3DIntensity = surround3DIntensity
            applyClarityEQ()
        }
    }
    @Published public var soundstageWidth: Float = 1.16 {
        didSet {
            for (idx, chInfo) in Self.atmos714Channels.enumerated() where !chInfo.isLFE && idx < sourceNodes.count {
                sourceNodes[idx].position = chInfo.position3D(widthScale: soundstageWidth)
            }
        }
    }
    @Published public var clarityAmount: Float = 0.82 {
        didSet {
            applyClarityEQ()
        }
    }

    private var audioEngine = AVAudioEngine()
    private var environmentNode = AVAudioEnvironmentNode()
    private var clarityEQ = AVAudioUnitEQ(numberOfBands: 4)
    private var subwooferLPF = AVAudioUnitEQ(numberOfBands: 2)
    private var vocalEQ = AVAudioUnitEQ(numberOfBands: 2)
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
        environmentNode.listenerVectorOrientation = quaternion.toAVAudioVectorOrientation(
            yawScale: yScale,
            pitchScale: pScale
        )

        if sourceNodes.count >= 4 {
            let rawYaw = quaternion.toEulerDegrees().yaw * yScale
            let turn = Float(min(1.0, abs(rawYaw) / 50.0))
            let instGain: Float = 1.0 + 0.40 * turn
            let vocalGain: Float = max(0.08, 1.20 - 1.12 * turn)
            sourceNodes[0].volume = instGain
            sourceNodes[1].volume = instGain
            sourceNodes[2].volume = vocalGain
        }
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
        vocalEQ = AVAudioUnitEQ(numberOfBands: 2)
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
        audioEngine.attach(vocalEQ)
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
        applyVocalFilter()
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
                // Route single rear Subwoofer through an 85 Hz low-pass crossover into environmentNode
                // positioned behind the listener (180°) so bass genuinely comes from the back.
                audioEngine.connect(node, to: subwooferLPF, format: monoFormat)
                audioEngine.connect(subwooferLPF, to: environmentNode, format: monoFormat)
                node.volume = 1.25 * lfeBoost
            } else if chIdx == 2 {
                // Route Center (Vocal) through clean vocal-band EQ (180 Hz - 7.5 kHz) into environmentNode
                audioEngine.connect(node, to: vocalEQ, format: monoFormat)
                audioEngine.connect(vocalEQ, to: environmentNode, format: monoFormat)
                node.renderingAlgorithm = .HRTFHQ
                node.position = chInfo.position3D(widthScale: soundstageWidth)
                node.volume = 1.0
            } else {
                audioEngine.connect(node, to: environmentNode, format: monoFormat)
                node.renderingAlgorithm = .HRTFHQ
                node.position = chInfo.position3D(widthScale: soundstageWidth)
                node.volume = 1.0
            }
        }

        audioEngine.connect(environmentNode, to: clarityEQ, format: stereoFormat)
        audioEngine.connect(clarityEQ, to: audioEngine.mainMixerNode, format: stereoFormat)
        audioEngine.mainMixerNode.outputVolume = isMuted ? 0.0 : 1.0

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

    private func applyVocalFilter() {
        guard vocalEQ.bands.count >= 2 else { return }
        let hp = vocalEQ.bands[0]
        hp.filterType = .highPass
        hp.frequency = 180
        hp.bandwidth = 0.7
        hp.bypass = false

        let lp = vocalEQ.bands[1]
        lp.filterType = .lowPass
        lp.frequency = 7500
        lp.bandwidth = 0.7
        lp.bypass = false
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
    var turnAmount: Float = 0.0

    private var lcgState: UInt32 = 0x12345678
    private var envelopePhase: Double = 0

    // Pre-allocated scratch buffers for stereo -> 7.1.4 Mid/Side + Haas home-theatre separation
    private let scratchCapacity = 4096
    private let scratchL = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    private let scratchR = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    private let scratchCh = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    private let scratchVocal = UnsafeMutablePointer<Float>.allocate(capacity: 4096)
    private var lastPreparedSampleTime: Float64 = -1
    private var hpZ1: Float = 0, hpZ2: Float = 0
    private var lpZ1: Float = 0, lpZ2: Float = 0

    deinit {
        scratchL.deallocate()
        scratchR.deallocate()
        scratchCh.deallocate()
        scratchVocal.deallocate()
    }

    func reset(channelCount: Int) {
        lastSampleTime = -1
        lastPreparedSampleTime = -1
        currentReadStartFrame = -1
        activeInputChannels = channelCount
        isTestToneActive = false
        testChannel = 0
        hasDiscreteSurround = false
        turnAmount = 0.0
        envelopePhase = 0
        hpZ1 = 0; hpZ2 = 0
        lpZ1 = 0; lpZ2 = 0
    }

    func readHomeTheatreChannel(
        _ chIdx: Int,
        ring: MultiChannelRingBuffer,
        startFrame: Int64,
        frameCount: Int,
        into dst: UnsafeMutablePointer<Float>
    ) {
        guard frameCount <= scratchCapacity, chIdx < 4 else {
            dst.initialize(repeating: 0, count: frameCount)
            return
        }

        let s3d = surround3DIntensity

        // When discrete 7.1.4 Dolby Atmos is active, fold surround/height instruments into L and R,
        // keep C for vocals, and keep LFE (3) for the rear woofer.
        if hasDiscreteSurround || !upmixEnabled {
            ring.readChannel(chIdx, fromStartFrame: startFrame, frameCount: frameCount, into: dst)
            if hasDiscreteSurround && (chIdx == 0 || chIdx == 1) {
                let extraChannels = (chIdx == 0) ? [4, 6, 8, 10] : [5, 7, 9, 11]
                for extra in extraChannels where extra < activeInputChannels {
                    ring.readChannel(extra, fromStartFrame: startFrame, frameCount: frameCount, into: scratchCh)
                    let foldGain: Float = 0.45
                    for i in 0..<frameCount { dst[i] += foldGain * scratchCh[i] }
                }
            }
            return
        }

        // Clean, natural 3.1 separation (zero phase-comb distortion):
        // - L (-90°) & R (+90°): clean stereo instruments
        // - C (0°): clean center vocals
        // - SUB (180°): rear subwoofer bass
        ring.readChannel(0, fromStartFrame: startFrame, frameCount: frameCount, into: scratchL)
        ring.readChannel(1, fromStartFrame: startFrame, frameCount: frameCount, into: scratchR)

        let vocalCancel: Float = 0.95 // removes ~100% of center vocals from L & R

        switch chIdx {
        case 0: // L: Left instruments only (0 vocals)
            for i in 0..<frameCount { dst[i] = scratchL[i] - vocalCancel * scratchR[i] }
        case 1: // R: Right instruments only (0 vocals)
            for i in 0..<frameCount { dst[i] = scratchR[i] - vocalCancel * scratchL[i] }
        case 2: // C: Clean center vocals (shaped 180 Hz - 7.5 kHz by vocalEQ)
            for i in 0..<frameCount { dst[i] = 0.52 * (scratchL[i] + scratchR[i]) }
        case 3: // SUB: Rear woofer bass (< 85 Hz by subwooferLPF)
            for i in 0..<frameCount { dst[i] = 0.60 * (scratchL[i] + scratchR[i]) }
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
