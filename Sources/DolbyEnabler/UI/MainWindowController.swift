import AppKit
import Combine

@MainActor
public final class MainWindowController: NSWindowController {
    private let bluetoothManager: BluetoothManager
    private let headTracker: HeadTrackerHID
    private let deviceManager: AudioDeviceManager
    private let spatialEngine: SpatialAudioEngine
    private let settingsController: SettingsWindowController
    private let onShowSetupGuide: () -> Void

    private var cancellables = Set<AnyCancellable>()

    private let statusPill = NSTextField(labelWithString: "Ready")
    private let toggleEngineButton = NSButton(title: "Enable Spatial Audio", target: nil, action: nil)
    private let settingsButton = NSButton(image: NSImage(systemSymbolName: "gearshape.fill", accessibilityDescription: "Settings")!, target: nil, action: nil)

    private let headStageView = HeadStageNSView()
    private let recenterButton = NSButton(title: "Re-center Head", target: nil, action: nil)
    private let testSweepButton = NSButton(title: "Test Speakers", target: nil, action: nil)

    private let volumeSlider = NSSlider(value: 0.75, minValue: 0.0, maxValue: 1.0, target: nil, action: nil)
    private let volumeValueLabel = NSTextField(labelWithString: "75%")
    private let muteButton = NSButton(checkboxWithTitle: "Mute", target: nil, action: nil)

    private let footerStatusLabel = NSTextField(labelWithString: "")
    private let quickInstallButton = NSButton(title: "Install Driver…", target: nil, action: nil)
    private let errorLabel = NSTextField(wrappingLabelWithString: "")

    public init(
        bluetoothManager: BluetoothManager,
        headTracker: HeadTrackerHID,
        deviceManager: AudioDeviceManager,
        spatialEngine: SpatialAudioEngine,
        settingsController: SettingsWindowController,
        onShowSetupGuide: @escaping () -> Void
    ) {
        self.bluetoothManager = bluetoothManager
        self.headTracker = headTracker
        self.deviceManager = deviceManager
        self.spatialEngine = spatialEngine
        self.settingsController = settingsController
        self.onShowSetupGuide = onShowSetupGuide

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 470, height: 525),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Sony Spatial"
        window.center()

        super.init(window: window)
        buildUI()
        bindState()
        refreshStatus()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func buildUI() {
        guard let contentView = window?.contentView else { return }

        let root = NSStackView()
        root.orientation = .vertical
        root.spacing = 14
        root.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 14, right: 20)
        root.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: contentView.topAnchor),
            root.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            root.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
        ])

        // Clean Header
        let header = NSStackView()
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8

        let titleStack = NSStackView()
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 2
        let titleLbl = NSTextField(labelWithString: "Sony Spatial")
        titleLbl.font = .systemFont(ofSize: 17, weight: .bold)
        statusPill.font = .systemFont(ofSize: 11.5, weight: .medium)
        statusPill.textColor = .secondaryLabelColor
        titleStack.addArrangedSubview(titleLbl)
        titleStack.addArrangedSubview(statusPill)

        toggleEngineButton.bezelStyle = .rounded
        toggleEngineButton.controlSize = .large
        toggleEngineButton.target = self
        toggleEngineButton.action = #selector(onToggleEngine)

        settingsButton.bezelStyle = .rounded
        settingsButton.controlSize = .large
        settingsButton.toolTip = "Settings & Sound Dials"
        settingsButton.target = self
        settingsButton.action = #selector(onOpenSettings)

        header.addArrangedSubview(titleStack)
        header.addArrangedSubview(NSView())
        header.addArrangedSubview(toggleEngineButton)
        header.addArrangedSubview(settingsButton)
        root.addArrangedSubview(header)

        // Central 3D Speaker Map
        headStageView.translatesAutoresizingMaskIntoConstraints = false
        headStageView.heightAnchor.constraint(equalToConstant: 320).isActive = true
        root.addArrangedSubview(headStageView)

        // Essential everyday controls: Volume + Re-center + Test
        volumeSlider.target = self
        volumeSlider.action = #selector(onVolumeChanged)
        muteButton.target = self
        muteButton.action = #selector(onVolumeChanged)
        volumeValueLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        volumeValueLabel.widthAnchor.constraint(equalToConstant: 42).isActive = true

        let volIcon = NSImageView(image: NSImage(systemSymbolName: "speaker.wave.2.fill", accessibilityDescription: "Volume")!)
        volIcon.contentTintColor = .secondaryLabelColor
        let volRow = NSStackView(views: [volIcon, volumeSlider, volumeValueLabel, muteButton])
        volRow.alignment = .centerY
        root.addArrangedSubview(volRow)

        recenterButton.target = self
        recenterButton.action = #selector(onRecenter)
        recenterButton.bezelStyle = .rounded
        testSweepButton.target = self
        testSweepButton.action = #selector(onTestSweep)
        testSweepButton.bezelStyle = .rounded
        testSweepButton.isEnabled = false
        let actionRow = NSStackView(views: [recenterButton, testSweepButton])
        actionRow.distribution = .fillEqually
        root.addArrangedSubview(actionRow)

        // Minimal Footer
        quickInstallButton.controlSize = .small
        quickInstallButton.target = self
        quickInstallButton.action = #selector(onQuickInstall)
        let helpBtn = NSButton(title: "Setup Guide", target: self, action: #selector(onHelp))
        helpBtn.controlSize = .small
        helpBtn.bezelStyle = .inline

        footerStatusLabel.font = .systemFont(ofSize: 11)
        footerStatusLabel.textColor = .secondaryLabelColor
        let footer = NSStackView(views: [footerStatusLabel, NSView(), quickInstallButton, helpBtn])
        footer.alignment = .centerY
        root.addArrangedSubview(footer)

        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.textColor = .systemRed
        root.addArrangedSubview(errorLabel)
    }

    private func bindState() {
        headTracker.$yawDegrees.combineLatest(headTracker.$pitchDegrees, headTracker.$rollDegrees)
            .receive(on: RunLoop.main)
            .sink { [weak self] y, p, r in
                self?.headStageView.yawDegrees = y
                self?.headStageView.pitchDegrees = p
                self?.headStageView.rollDegrees = r
            }
            .store(in: &cancellables)

        headTracker.$state.combineLatest(headTracker.$deviceName)
            .receive(on: RunLoop.main)
            .sink { [weak self] state, _ in
                guard let self else { return }
                self.headStageView.isTracking = (state == .streaming)
                self.refreshStatus()
            }
            .store(in: &cancellables)

        spatialEngine.$isRunning.combineLatest(spatialEngine.$isTestToneActive, spatialEngine.$testToneChannelLabel, spatialEngine.$lastError)
            .receive(on: RunLoop.main)
            .sink { [weak self] running, testing, label, err in
                guard let self else { return }
                self.toggleEngineButton.title = running ? "Stop Spatial Audio" : "Enable Spatial Audio"
                self.testSweepButton.isEnabled = running
                self.testSweepButton.title = testing ? "Stop Test (\(label))" : "Test Speakers"
                self.headStageView.activeTestLabel = label
                self.errorLabel.stringValue = err ?? ""
                self.refreshStatus()
            }
            .store(in: &cancellables)
    }

    public func refreshStatus() {
        bluetoothManager.refresh()
        deviceManager.refresh()
        settingsController.refreshDevices()

        let sonyText = bluetoothManager.sonyDevice.map { $0.isConnected ? "\($0.name) Connected" : "\($0.name) Paired" } ?? "Headphones Not Paired"
        let trackText = headTracker.state == .streaming ? "Head Tracking Active" : headTracker.state.rawValue
        statusPill.stringValue = "\(sonyText) • \(trackText)"
        statusPill.textColor = headTracker.state == .streaming ? .systemGreen : .secondaryLabelColor

        quickInstallButton.isHidden = deviceManager.isDriverInstalled
        footerStatusLabel.stringValue = deviceManager.isDriverInstalled
            ? (spatialEngine.isRunning ? "7.1.4 Spatial Engine Running" : "Ready — Click Enable Spatial Audio")
            : "Virtual 7.1.4 Driver Required"

        if let outDev = selectedOutputDevice() {
            let hwVol = deviceManager.getOutputVolume(outDev.id)
            volumeSlider.doubleValue = Double(hwVol)
            volumeValueLabel.stringValue = (muteButton.state == .on) ? "Muted" : "\(Int(round(hwVol * 100)))%"
        }
    }

    private func selectedOutputDevice() -> AudioDeviceInfo? {
        let outIdx = settingsController.outputPopup.indexOfSelectedItem
        let outUIDs = settingsController.outputDeviceUIDs
        guard outIdx >= 0, outIdx < outUIDs.count else { return nil }
        return deviceManager.outputDevices.first(where: { $0.uid == outUIDs[outIdx] })
    }

    @objc public func onToggleEngine() {
        if spatialEngine.isRunning {
            spatialEngine.stop(restoreSystemOutput: true, deviceManager: deviceManager)
            return
        }
        settingsController.refreshDevices()
        let inIdx = settingsController.inputPopup.indexOfSelectedItem
        let outIdx = settingsController.outputPopup.indexOfSelectedItem
        let inUIDs = settingsController.inputDeviceUIDs
        let outUIDs = settingsController.outputDeviceUIDs

        guard inIdx >= 0, inIdx < inUIDs.count,
              outIdx >= 0, outIdx < outUIDs.count,
              let inDev = deviceManager.inputDevices.first(where: { $0.uid == inUIDs[inIdx] }),
              let outDev = deviceManager.outputDevices.first(where: { $0.uid == outUIDs[outIdx] }) else {
            errorLabel.stringValue = "Please install the 7.1.4 driver and connect your WH-1000XM5 first."
            return
        }

        headTracker.startMonitoring()
        spatialEngine.start(
            inputDevice: inDev,
            outputDevice: outDev,
            switchSystemDefaultOutput: settingsController.autoSwitchCheckbox.state == .on,
            deviceManager: deviceManager
        )
    }

    @objc public func onRecenter() { headTracker.recenter() }
    @objc private func onTestSweep() { spatialEngine.toggleSpeakerSweepTest() }
    @objc private func onQuickInstall() { settingsController.onInstallDriver() }
    @objc private func onHelp() { onShowSetupGuide() }

    @objc private func onOpenSettings() {
        settingsController.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func onVolumeChanged() {
        let vol = Float(volumeSlider.doubleValue)
        let muted = (muteButton.state == .on)
        spatialEngine.isMuted = muted
        if let outDev = selectedOutputDevice() {
            deviceManager.setOutputVolume(outDev.id, volume: vol)
            deviceManager.setOutputMute(outDev.id, muted: muted)
        }
        volumeValueLabel.stringValue = muted ? "Muted" : "\(Int(round(vol * 100)))%"
    }
}
