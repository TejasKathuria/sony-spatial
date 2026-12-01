import AppKit
import Combine

@MainActor
public final class SettingsWindowController: NSWindowController {
    private let bluetoothManager: BluetoothManager
    private let headTracker: HeadTrackerHID
    private let deviceManager: AudioDeviceManager
    private let spatialEngine: SpatialAudioEngine
    private let onShowSetupGuide: () -> Void

    private var cancellables = Set<AnyCancellable>()

    // Devices & Driver
    private let btStatusLabel = NSTextField(labelWithString: "Checking Bluetooth…")
    private let btConnectButton = NSButton(title: "Connect", target: nil, action: nil)
    public let outputPopup = NSPopUpButton()
    public let inputPopup = NSPopUpButton()
    private let driverStatusLabel = NSTextField(labelWithString: "Checking driver…")
    private let installDriverButton = NSButton(title: "Install / Reinstall Driver…", target: nil, action: nil)
    public let autoSwitchCheckbox = NSButton(checkboxWithTitle: "Auto-switch macOS output to 7.1.4 while active", target: nil, action: nil)
    private let levelLabel = NSTextField(labelWithString: "Input: -∞ dB | Output: -∞ dB")

    // Sound & 3D Dials
    private let modeSegmented = NSSegmentedControl(labels: ["Head-Tracked 7.1.4", "Fixed 7.1.4", "Stereo Bypass"], trackingMode: .selectOne, target: nil, action: nil)
    private let lfeSlider = NSSlider(value: 1.15, minValue: 0.0, maxValue: 2.0, target: nil, action: nil)
    private let surroundSlider = NSSlider(value: 1.15, minValue: 0.5, maxValue: 2.0, target: nil, action: nil)
    private let widthSlider = NSSlider(value: 1.25, minValue: 0.8, maxValue: 1.6, target: nil, action: nil)
    private let claritySlider = NSSlider(value: 0.65, minValue: 0.0, maxValue: 1.0, target: nil, action: nil)
    private let surround3DSlider = NSSlider(value: 0.75, minValue: 0.0, maxValue: 1.0, target: nil, action: nil)
    private let roomSlider = NSSlider(value: -24.0, minValue: -40.0, maxValue: -6.0, target: nil, action: nil)
    private let upmixCheckbox = NSButton(checkboxWithTitle: "Home Theatre 7.1.4 Upmix (for Stereo tracks)", target: nil, action: nil)

    // Head Tracking
    private let smoothingSlider = NSSlider(value: 0.35, minValue: 0.1, maxValue: 0.95, target: nil, action: nil)
    private let yawScaleSlider = NSSlider(value: 1.0, minValue: 0.5, maxValue: 2.0, target: nil, action: nil)
    private let invertYawCheckbox = NSButton(checkboxWithTitle: "Invert Yaw", target: nil, action: nil)
    private let invertPitchCheckbox = NSButton(checkboxWithTitle: "Invert Pitch", target: nil, action: nil)
    private let hidTelemetryLabel = NSTextField(labelWithString: "HID: None (0.0 Hz)")
    private let anglesLabel = NSTextField(labelWithString: "Yaw: +0.0°  Pitch: +0.0°  Roll: +0.0°")
    private let errorLabel = NSTextField(wrappingLabelWithString: "")

    public private(set) var inputDeviceUIDs: [String] = []
    public private(set) var outputDeviceUIDs: [String] = []

    public init(
        bluetoothManager: BluetoothManager,
        headTracker: HeadTrackerHID,
        deviceManager: AudioDeviceManager,
        spatialEngine: SpatialAudioEngine,
        onShowSetupGuide: @escaping () -> Void
    ) {
        self.bluetoothManager = bluetoothManager
        self.headTracker = headTracker
        self.deviceManager = deviceManager
        self.spatialEngine = spatialEngine
        self.onShowSetupGuide = onShowSetupGuide

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 610),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Sony Spatial — Settings"
        window.center()

        super.init(window: window)
        buildUI()
        bindState()
        refreshDevices()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func buildUI() {
        guard let contentView = window?.contentView else { return }

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 12
        root.edgeInsets = NSEdgeInsets(top: 16, left: 18, bottom: 16, right: 18)
        root.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: contentView.topAnchor),
            root.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            root.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
        ])

        // 1. Sound & 3D Surround Dials
        let soundBox = makeBox(title: "Sound & 3D Surround Dials")
        let soundStack = NSStackView()
        soundStack.orientation = .vertical
        soundStack.alignment = .leading
        soundStack.spacing = 7

        modeSegmented.selectedSegment = 0
        modeSegmented.target = self
        modeSegmented.action = #selector(onModeChanged)

        [lfeSlider, surroundSlider, widthSlider, claritySlider, surround3DSlider, roomSlider].forEach {
            $0.target = self
            $0.action = #selector(onAudioControlsChanged)
        }
        upmixCheckbox.state = .on
        upmixCheckbox.target = self
        upmixCheckbox.action = #selector(onAudioControlsChanged)

        soundStack.addArrangedSubview(modeSegmented)
        soundStack.addArrangedSubview(labeledRow("Bass / Rear Woofer:", lfeSlider))
        soundStack.addArrangedSubview(labeledRow("Surround & Tweeters:", surroundSlider))
        soundStack.addArrangedSubview(labeledRow("3D Stage Width:", widthSlider))
        soundStack.addArrangedSubview(labeledRow("3D Clarity / Air:", claritySlider))
        soundStack.addArrangedSubview(labeledRow("3D Surround Intensity:", surround3DSlider))
        soundStack.addArrangedSubview(labeledRow("3D Room Depth:", roomSlider))
        soundStack.addArrangedSubview(upmixCheckbox)
        setBoxContent(soundBox, view: soundStack)
        root.addArrangedSubview(soundBox)

        // 2. Head Tracking Dials
        let trackBox = makeBox(title: "Head Tracking & Sensor Telemetry")
        let trackStack = NSStackView()
        trackStack.orientation = .vertical
        trackStack.alignment = .leading
        trackStack.spacing = 7

        smoothingSlider.target = self
        smoothingSlider.action = #selector(onTuningChanged)
        yawScaleSlider.target = self
        yawScaleSlider.action = #selector(onTuningChanged)
        invertYawCheckbox.target = self
        invertYawCheckbox.action = #selector(onTuningChanged)
        invertPitchCheckbox.target = self
        invertPitchCheckbox.action = #selector(onTuningChanged)

        hidTelemetryLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        hidTelemetryLabel.textColor = .secondaryLabelColor
        anglesLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        anglesLabel.textColor = .secondaryLabelColor

        trackStack.addArrangedSubview(labeledRow("Smoothing:", smoothingSlider))
        trackStack.addArrangedSubview(labeledRow("Yaw Scale:", yawScaleSlider))
        trackStack.addArrangedSubview(NSStackView(views: [invertYawCheckbox, invertPitchCheckbox]))
        trackStack.addArrangedSubview(hidTelemetryLabel)
        trackStack.addArrangedSubview(anglesLabel)
        setBoxContent(trackBox, view: trackStack)
        root.addArrangedSubview(trackBox)

        // 3. Devices, Driver & Levels
        let devBox = makeBox(title: "Devices, Driver & Audio Levels")
        let devStack = NSStackView()
        devStack.orientation = .vertical
        devStack.alignment = .leading
        devStack.spacing = 7

        let refreshBtn = NSButton(title: "Refresh", target: self, action: #selector(onRefresh))
        btConnectButton.target = self
        btConnectButton.action = #selector(onConnectSony)
        let btRow = NSStackView(views: [btStatusLabel, NSView(), refreshBtn, btConnectButton])
        btRow.alignment = .centerY
        btStatusLabel.font = .systemFont(ofSize: 11.5, weight: .medium)

        installDriverButton.target = self
        installDriverButton.action = #selector(onInstallDriver)
        let drvRow = NSStackView(views: [driverStatusLabel, NSView(), installDriverButton])
        drvRow.alignment = .centerY
        driverStatusLabel.font = .systemFont(ofSize: 11.5, weight: .medium)

        autoSwitchCheckbox.state = .on
        levelLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        levelLabel.textColor = .secondaryLabelColor

        let guideBtn = NSButton(title: "Show Setup Guide…", target: self, action: #selector(onShowGuide))
        guideBtn.controlSize = .small

        devStack.addArrangedSubview(btRow)
        devStack.addArrangedSubview(labeledRow("Headphones:", outputPopup))
        devStack.addArrangedSubview(drvRow)
        devStack.addArrangedSubview(labeledRow("7.1.4 Source:", inputPopup))
        devStack.addArrangedSubview(autoSwitchCheckbox)
        devStack.addArrangedSubview(NSStackView(views: [levelLabel, NSView(), guideBtn]))
        setBoxContent(devBox, view: devStack)
        root.addArrangedSubview(devBox)

        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.textColor = .systemRed
        root.addArrangedSubview(errorLabel)
    }

    private func bindState() {
        headTracker.$yawDegrees.combineLatest(headTracker.$pitchDegrees, headTracker.$rollDegrees)
            .receive(on: RunLoop.main)
            .sink { [weak self] y, p, r in
                self?.anglesLabel.stringValue = String(format: "Yaw: %+.1f°   Pitch: %+.1f°   Roll: %+.1f°", y, p, r)
            }
            .store(in: &cancellables)

        headTracker.$deviceName.combineLatest(headTracker.$sampleRateHz, headTracker.$packetCount)
            .receive(on: RunLoop.main)
            .sink { [weak self] name, rate, pkts in
                self?.hidTelemetryLabel.stringValue = String(format: "HID: %@ • %.1f Hz (%llu pkts)", name, rate, pkts)
            }
            .store(in: &cancellables)

        spatialEngine.$inputPeakDB.combineLatest(spatialEngine.$outputPeakDB, spatialEngine.$isDiscreteAtmosDetected)
            .receive(on: RunLoop.main)
            .sink { [weak self] inDB, outDB, isAtmos in
                guard let self else { return }
                if inDB <= -90 {
                    self.levelLabel.stringValue = "In: Silent (-∞ dB) | Out: \(outDB <= -90 ? "-∞" : String(format: "%.1f", outDB)) dB"
                    self.levelLabel.textColor = .secondaryLabelColor
                } else {
                    let modeTag = isAtmos ? "Atmos 7.1.4" : (self.spatialEngine.homeTheatreUpmixEnabled ? "7.1.4 Upmix" : "Stereo")
                    self.levelLabel.stringValue = String(format: "In: %.1f dB (%@) | Out: %.1f dB", inDB, modeTag, outDB)
                    self.levelLabel.textColor = outDB > -90 ? .systemGreen : .systemOrange
                }
            }
            .store(in: &cancellables)
    }

    public func refreshDevices() {
        bluetoothManager.refresh()
        deviceManager.refresh()

        if let sony = bluetoothManager.sonyDevice {
            btStatusLabel.stringValue = "\(sony.name) — \(sony.isConnected ? "Connected" : "Paired")"
            btConnectButton.title = sony.isConnected ? "Connected" : "Connect"
            btConnectButton.isEnabled = !sony.isConnected
        } else {
            btStatusLabel.stringValue = "No Sony WH-1000XM5 paired"
            btConnectButton.title = "Bluetooth Settings…"
            btConnectButton.isEnabled = true
        }

        driverStatusLabel.stringValue = deviceManager.isDriverInstalled
            ? "✓ 7.1.4 Virtual Driver Installed"
            : "7.1.4 Virtual Driver Not Installed"
        driverStatusLabel.textColor = deviceManager.isDriverInstalled ? .systemGreen : .systemOrange

        outputPopup.removeAllItems()
        outputDeviceUIDs.removeAll()
        for dev in deviceManager.outputDevices where !dev.isDolbyEnablerVirtual {
            outputPopup.addItem(withTitle: "\(dev.name) (\(Int(dev.sampleRate)) Hz)")
            outputDeviceUIDs.append(dev.uid)
        }
        if let sonyIdx = deviceManager.outputDevices.filter({ !$0.isDolbyEnablerVirtual }).firstIndex(where: { $0.isSonyHeadphone }) {
            outputPopup.selectItem(at: sonyIdx)
        }

        inputPopup.removeAllItems()
        inputDeviceUIDs.removeAll()
        for dev in deviceManager.inputDevices {
            inputPopup.addItem(withTitle: "\(dev.name) (\(dev.inputChannels) ch)")
            inputDeviceUIDs.append(dev.uid)
        }
    }

    @objc private func onRefresh() { refreshDevices() }
    @objc private func onShowGuide() { onShowSetupGuide() }

    @objc private func onConnectSony() {
        if bluetoothManager.sonyDevice != nil {
            bluetoothManager.connectSonyDevice()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in self?.refreshDevices() }
        } else {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings")!)
        }
    }

    @objc public func onInstallDriver() {
        let bundledDriver = Bundle.main.resourcePath.map { "\($0)/DolbyEnablerAudio.driver" }
        let localDriver = FileManager.default.currentDirectoryPath + "/Driver/build/DolbyEnablerAudio.driver"
        let srcPath = (bundledDriver != nil && FileManager.default.fileExists(atPath: bundledDriver!)) ? bundledDriver! : localDriver

        guard FileManager.default.fileExists(atPath: srcPath) else {
            errorLabel.stringValue = "Driver bundle not found. Run Driver/install_driver.sh in Terminal."
            return
        }

        let dstPath = AudioDeviceManager.driverInstallPath
        let cmd = "rm -rf '\(dstPath)' && cp -R '\(srcPath)' '\(dstPath)' && chown -R root:wheel '\(dstPath)' && killall -9 coreaudiod || true"
        let script = "do shell script \"\(cmd)\" with administrator privileges"

        var errorDict: NSDictionary?
        if let appleScript = NSAppleScript(source: script) {
            appleScript.executeAndReturnError(&errorDict)
            if let err = errorDict {
                errorLabel.stringValue = "Driver install failed: \(err[NSAppleScript.errorMessage] ?? "Unknown")"
            } else {
                errorLabel.stringValue = ""
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.refreshDevices() }
            }
        }
    }

    @objc private func onModeChanged() {
        let modes = SpatialAudioEngine.SpatialMode.allCases
        let idx = modeSegmented.selectedSegment
        if idx >= 0 && idx < modes.count {
            spatialEngine.spatialMode = modes[idx]
        }
    }

    @objc private func onAudioControlsChanged() {
        spatialEngine.lfeBoost = Float(lfeSlider.doubleValue)
        spatialEngine.surroundBoost = Float(surroundSlider.doubleValue)
        spatialEngine.soundstageWidth = Float(widthSlider.doubleValue)
        spatialEngine.clarityAmount = Float(claritySlider.doubleValue)
        spatialEngine.surround3DIntensity = Float(surround3DSlider.doubleValue)
        spatialEngine.roomDepthDB = Float(roomSlider.doubleValue)
        spatialEngine.homeTheatreUpmixEnabled = (upmixCheckbox.state == .on)
    }

    @objc private func onTuningChanged() {
        headTracker.smoothingFactor = smoothingSlider.doubleValue
        spatialEngine.yawSensitivity = yawScaleSlider.doubleValue
        spatialEngine.invertYaw = invertYawCheckbox.state == .on
        spatialEngine.invertPitch = invertPitchCheckbox.state == .on
    }

    private func labeledRow(_ title: String, _ control: NSView) -> NSStackView {
        let lbl = NSTextField(labelWithString: title)
        lbl.font = .systemFont(ofSize: 11.5)
        lbl.widthAnchor.constraint(equalToConstant: 145).isActive = true
        let row = NSStackView(views: [lbl, control])
        row.alignment = .centerY
        return row
    }

    private func makeBox(title: String) -> NSBox {
        let box = NSBox()
        box.title = title
        box.titleFont = .systemFont(ofSize: 12, weight: .semibold)
        box.boxType = .primary
        return box
    }

    private func setBoxContent(_ box: NSBox, view: NSView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        box.contentView?.addSubview(view)
        if let cv = box.contentView {
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: cv.topAnchor, constant: 6),
                view.bottomAnchor.constraint(equalTo: cv.bottomAnchor, constant: -6),
                view.leadingAnchor.constraint(equalTo: cv.leadingAnchor, constant: 8),
                view.trailingAnchor.constraint(equalTo: cv.trailingAnchor, constant: -8)
            ])
        }
    }
}
