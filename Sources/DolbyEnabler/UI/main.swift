import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let bluetoothManager = BluetoothManager()
    private let headTracker = HeadTrackerHID()
    private let deviceManager = AudioDeviceManager()
    private let spatialEngine = SpatialAudioEngine()

    private var windowController: MainWindowController?
    private var settingsController: SettingsWindowController?
    private var onboardingController: OnboardingWindowController?
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        headTracker.onOrientationUpdate = { [weak spatialEngine] q in
            Task { @MainActor in
                spatialEngine?.updateHeadOrientation(q)
            }
        }
        headTracker.startMonitoring()

        let sc = SettingsWindowController(
            bluetoothManager: bluetoothManager,
            headTracker: headTracker,
            deviceManager: deviceManager,
            spatialEngine: spatialEngine,
            onShowSetupGuide: { [weak self] in
                self?.showSetupGuide()
            }
        )
        settingsController = sc

        let wc = MainWindowController(
            bluetoothManager: bluetoothManager,
            headTracker: headTracker,
            deviceManager: deviceManager,
            spatialEngine: spatialEngine,
            settingsController: sc,
            onShowSetupGuide: { [weak self] in
                self?.showSetupGuide()
            }
        )
        windowController = wc
        wc.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)

        setupMainMenu()
        setupStatusBarItem()

        // Show layman setup guide on first launch or if the 7.1.4 driver is not installed yet
        let completed = UserDefaults.standard.bool(forKey: "hasCompletedOnboarding")
        if !completed || !deviceManager.isDriverInstalled {
            showSetupGuide()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        spatialEngine.stop(restoreSystemOutput: true, deviceManager: deviceManager)
        headTracker.stopMonitoring()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            windowController?.showWindow(nil)
        }
        return true
    }

    private func showSetupGuide() {
        if onboardingController == nil {
            onboardingController = OnboardingWindowController(deviceManager: deviceManager) { [weak self] in
                self?.windowController?.refreshStatus()
            }
        } else {
            onboardingController?.refreshDriverState()
        }
        onboardingController?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func setupMainMenu() {
        let mainMenu = NSMenu()
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)

        let appMenu = NSMenu(title: "Sony Spatial")
        appMenu.addItem(NSMenuItem(title: "About Sony Spatial", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ","))
        appMenu.addItem(NSMenuItem(title: "Setup Guide…", action: #selector(openGuide), keyEquivalent: ""))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(title: "Hide Sony Spatial", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h"))
        appMenu.addItem(NSMenuItem(title: "Quit Sony Spatial", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appMenuItem.submenu = appMenu

        NSApp.mainMenu = mainMenu
    }

    private func setupStatusBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "headphones", accessibilityDescription: "Sony Spatial")

        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Show Sony Spatial", action: #selector(showMainWindow), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "Setup Guide…", action: #selector(openGuide), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Check for Updates…", action: #selector(checkForUpdates), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Re-center Head", action: #selector(recenterHead), keyEquivalent: "r"))
        menu.addItem(NSMenuItem(title: "Toggle Spatial Audio", action: #selector(toggleSpatial), keyEquivalent: "s"))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit Sony Spatial", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
        statusItem = item
    }

    @objc private func checkForUpdates() {
        UpdateChecker.checkForUpdates()
    }

    @objc private func showMainWindow() {
        windowController?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func openSettings() {
        settingsController?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func openGuide() {
        showSetupGuide()
    }

    @objc private func recenterHead() {
        headTracker.recenter()
    }

    @objc private func toggleSpatial() {
        windowController?.onToggleEngine()
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
