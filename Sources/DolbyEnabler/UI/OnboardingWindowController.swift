import AppKit

@MainActor
public final class OnboardingWindowController: NSWindowController {
    private let deviceManager: AudioDeviceManager
    private let onComplete: () -> Void

    private let driverStatusLabel = NSTextField(labelWithString: "")
    private let installDriverButton = NSButton(title: "Install Audio Driver", target: nil, action: nil)
    private let errorLabel = NSTextField(wrappingLabelWithString: "")

    public init(deviceManager: AudioDeviceManager, onComplete: @escaping () -> Void) {
        self.deviceManager = deviceManager
        self.onComplete = onComplete

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 470),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "Welcome to Sony Spatial"
        window.center()

        super.init(window: window)
        buildUI()
        refreshDriverState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    private func buildUI() {
        guard let contentView = window?.contentView else { return }

        let root = NSStackView()
        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 14
        root.edgeInsets = NSEdgeInsets(top: 22, left: 24, bottom: 20, right: 24)
        root.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(root)
        NSLayoutConstraint.activate([
            root.topAnchor.constraint(equalTo: contentView.topAnchor),
            root.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            root.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
        ])

        let title = NSTextField(labelWithString: "Set Up 3D Spatial Audio in 3 Quick Steps")
        title.font = .systemFont(ofSize: 18, weight: .bold)
        let subtitle = NSTextField(wrappingLabelWithString: "Follow these one-time steps so your Sony WH-1000XM5 can play Dolby Atmos & head-tracked 3D sound from Apple Music.")
        subtitle.font = .systemFont(ofSize: 12.5)
        subtitle.textColor = .secondaryLabelColor
        root.addArrangedSubview(title)
        root.addArrangedSubview(subtitle)

        // Step 1: Driver
        installDriverButton.bezelStyle = .rounded
        installDriverButton.target = self
        installDriverButton.action = #selector(onInstallDriver)
        let step1 = makeStepCard(
            number: "1",
            title: "Install the Virtual 7.1.4 Audio Driver",
            detail: "This lets Apple Music send full 12-channel surround sound instead of plain stereo. Mac will ask for your password once.",
            accessory: NSStackView(views: [driverStatusLabel, installDriverButton])
        )
        root.addArrangedSubview(step1)

        // Step 2: Headphones
        let btBtn = NSButton(title: "Open Bluetooth Settings", target: self, action: #selector(onOpenBluetooth))
        btBtn.controlSize = .small
        let step2 = makeStepCard(
            number: "2",
            title: "Connect Your Sony WH-1000XM5",
            detail: "Pair and connect your headphones to your Mac. (Tip: if head tracking doesn't appear, temporarily disconnect your phone's Bluetooth and re-pair your headphones once.)",
            accessory: btBtn
        )
        root.addArrangedSubview(step2)

        // Step 3: Apple Music
        let musicBtn = NSButton(title: "Open Apple Music", target: self, action: #selector(onOpenMusic))
        musicBtn.controlSize = .small
        let step3 = makeStepCard(
            number: "3",
            title: "Set Apple Music Dolby Atmos to Automatic",
            detail: "In the Music app, open Settings → Playback and set Dolby Atmos to \"Automatic\". Then click Enable Spatial Audio in Sony Spatial!",
            accessory: musicBtn
        )
        root.addArrangedSubview(step3)

        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.textColor = .systemRed
        root.addArrangedSubview(errorLabel)

        let footer = NSStackView()
        footer.orientation = .horizontal
        let doneBtn = NSButton(title: "Get Started", target: self, action: #selector(onDone))
        doneBtn.bezelStyle = .rounded
        doneBtn.controlSize = .large
        doneBtn.keyEquivalent = "\r"
        footer.addArrangedSubview(NSView())
        footer.addArrangedSubview(doneBtn)
        root.addArrangedSubview(footer)
    }

    private func makeStepCard(number: String, title: String, detail: String, accessory: NSView) -> NSBox {
        let box = NSBox()
        box.boxType = .primary
        box.titlePosition = .noTitle

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        let heading = NSTextField(labelWithString: "Step \(number): \(title)")
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        let desc = NSTextField(wrappingLabelWithString: detail)
        desc.font = .systemFont(ofSize: 11.5)
        desc.textColor = .secondaryLabelColor

        stack.addArrangedSubview(heading)
        stack.addArrangedSubview(desc)
        stack.addArrangedSubview(accessory)

        box.contentView?.addSubview(stack)
        if let cv = box.contentView {
            NSLayoutConstraint.activate([
                stack.topAnchor.constraint(equalTo: cv.topAnchor, constant: 8),
                stack.bottomAnchor.constraint(equalTo: cv.bottomAnchor, constant: -8),
                stack.leadingAnchor.constraint(equalTo: cv.leadingAnchor, constant: 10),
                stack.trailingAnchor.constraint(equalTo: cv.trailingAnchor, constant: -10)
            ])
        }
        return box
    }

    public func refreshDriverState() {
        deviceManager.refresh()
        if deviceManager.isDriverInstalled {
            driverStatusLabel.stringValue = "✓ Driver Installed"
            driverStatusLabel.textColor = .systemGreen
            installDriverButton.isHidden = true
        } else {
            driverStatusLabel.stringValue = "Not installed yet"
            driverStatusLabel.textColor = .systemOrange
            installDriverButton.isHidden = false
        }
    }

    @objc private func onInstallDriver() {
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
                errorLabel.stringValue = "Install cancelled or failed: \(err[NSAppleScript.errorMessage] ?? "Unknown")"
            } else {
                errorLabel.stringValue = ""
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                    self?.refreshDriverState()
                }
            }
        }
    }

    @objc private func onOpenBluetooth() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings")!)
    }

    @objc private func onOpenMusic() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Music") {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    @objc private func onDone() {
        UserDefaults.standard.set(true, forKey: "hasCompletedOnboarding")
        close()
        onComplete()
    }
}
