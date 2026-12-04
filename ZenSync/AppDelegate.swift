import AppKit
import UserNotifications

enum SyncState {
    case ready
    case pulling
    case zenRunning
    case pushing
    case error
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var localVersionItem: NSMenuItem!
    private var iCloudVersionItem: NSMenuItem!
    private var pushMenuItem: NSMenuItem!
    private var pullMenuItem: NSMenuItem!
    private var restoreMenuItem: NSMenuItem!
    private var state: SyncState = .ready {
        didSet { updateStatusDisplay() }
    }
    private var firstRunWindow: FirstRunWindow?
    private var restoreWindow: RestoreWindow?
    private var linkServer: LinkServer?
    private var linkServerWindow: LinkServerWindow?
    private var linkServerSubmenuItem: NSMenuItem!
    private var linkServerStatusItem: NSMenuItem!
    private var linkServerEnableItem: NSMenuItem!
    private var linkServerPortItem: NSMenuItem!

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }

        SyncEngine.migrateIfNeeded()
        setupStatusBar()
        setupWorkspaceObservers()
        LaunchAgent.registerLoginItem()

        let serverCfg = SyncEngine.readConfig()
        if serverCfg.serverEnabled {
            startLinkServer(port: serverCfg.serverPort, bindAddress: serverCfg.serverBindAddress, persistToggleOnFailure: true)
        }
        refreshLinkServerMenu()

        if SyncEngine.isZenRunning() {
            state = .zenRunning
        } else {
            checkFirstRun()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        linkServer?.stop()
    }

    // MARK: - Status Bar

    private func setupStatusBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        let zenIcon = NSWorkspace.shared.icon(forFile: "/Applications/Zen.app")
        zenIcon.size = NSSize(width: 18, height: 18)
        statusItem.button?.image = zenIcon

        let menu = NSMenu()
        menu.delegate = self

        localVersionItem = NSMenuItem(title: "Local: –", action: nil, keyEquivalent: "")
        localVersionItem.isEnabled = false
        menu.addItem(localVersionItem)

        iCloudVersionItem = NSMenuItem(title: "iCloud: –", action: nil, keyEquivalent: "")
        iCloudVersionItem.isEnabled = false
        menu.addItem(iCloudVersionItem)

        menu.addItem(NSMenuItem.separator())

        pushMenuItem = NSMenuItem(title: "Push to iCloud", action: #selector(pushClicked), keyEquivalent: "")
        menu.addItem(pushMenuItem)

        pullMenuItem = NSMenuItem(title: "Pull from iCloud", action: #selector(pullClicked), keyEquivalent: "")
        menu.addItem(pullMenuItem)

        menu.addItem(NSMenuItem.separator())

        restoreMenuItem = NSMenuItem(title: "Restore Backup\u{2026}", action: #selector(restoreClicked), keyEquivalent: "")
        menu.addItem(restoreMenuItem)

        menu.addItem(NSMenuItem.separator())

        linkServerSubmenuItem = NSMenuItem(title: "Link Server", action: nil, keyEquivalent: "")
        let linkServerSubmenu = NSMenu(title: "Link Server")

        linkServerStatusItem = NSMenuItem(title: "Disabled", action: nil, keyEquivalent: "")
        linkServerStatusItem.isEnabled = false
        linkServerSubmenu.addItem(linkServerStatusItem)

        linkServerSubmenu.addItem(NSMenuItem.separator())

        linkServerEnableItem = NSMenuItem(title: "Enable Link Server",
                                           action: #selector(toggleLinkServer),
                                           keyEquivalent: "")
        linkServerSubmenu.addItem(linkServerEnableItem)

        linkServerPortItem = NSMenuItem(title: "Change Port\u{2026}",
                                         action: #selector(changeLinkServerPort),
                                         keyEquivalent: "")
        linkServerSubmenu.addItem(linkServerPortItem)

        linkServerSubmenuItem.submenu = linkServerSubmenu
        menu.addItem(linkServerSubmenuItem)

        menu.addItem(NSMenuItem.separator())

        menu.addItem(NSMenuItem(title: "Quit", action: #selector(quitClicked), keyEquivalent: "q"))

        statusItem.menu = menu
        updateStatusDisplay()
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        refreshVersionDisplay()
        refreshLinkServerMenu()
    }

    private func refreshVersionDisplay() {
        let config = SyncEngine.readConfig()
        let localId = config.currentVersionId

        if let localId = localId {
            localVersionItem.title = "Local: v\(localId)"
        } else {
            localVersionItem.title = "Local: not synced"
        }

        if let remote = SyncEngine.latestICloudVersion() {
            // Always show provenance (when/from where it was pushed) so a stale snapshot
            // can never masquerade as "up to date".
            let provenance = Self.provenanceText(for: remote)
            if remote.id != localId {
                iCloudVersionItem.title = "iCloud: v\(remote.id) \u{2191} newer \u{00B7} \(provenance)"
            } else {
                iCloudVersionItem.title = "iCloud: v\(remote.id) \u{00B7} \(provenance)"
            }
        } else {
            iCloudVersionItem.title = "iCloud: no data"
        }
    }

    private static func provenanceText(for entry: VersionEntry) -> String {
        if let date = ISO8601DateFormatter().date(from: entry.timestamp) {
            let rel = RelativeDateTimeFormatter()
            rel.unitsStyle = .abbreviated
            return "pushed \(rel.localizedString(for: date, relativeTo: Date())) from \(entry.machineId)"
        }
        return "from \(entry.machineId)"
    }

    private func updateStatusDisplay() {
        DispatchQueue.main.async { [self] in
            let syncing = state == .pushing || state == .pulling
            let zenRunning = state == .zenRunning

            switch state {
            case .ready:
                restoreMenuItem.isEnabled = true
                restoreMenuItem.toolTip = nil
            case .pulling, .pushing:
                restoreMenuItem.isEnabled = false
            case .zenRunning:
                restoreMenuItem.isEnabled = false
                restoreMenuItem.toolTip = "Close Zen first"
            case .error:
                restoreMenuItem.isEnabled = !SyncEngine.isZenRunning()
            }

            pushMenuItem.isEnabled = !syncing && !zenRunning
            pullMenuItem.isEnabled = !syncing && !zenRunning
        }
    }

    // MARK: - Workspace Observers

    private func setupWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter

        center.addObserver(
            self,
            selector: #selector(appDidLaunch(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )

        center.addObserver(
            self,
            selector: #selector(appDidTerminate(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
    }

    @objc private func appDidLaunch(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == SyncEngine.zenBundleID else { return }

        Logger.shared.log("Zen launched")
        state = .zenRunning
    }

    @objc private func appDidTerminate(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == SyncEngine.zenBundleID else { return }

        Logger.shared.log("Zen quit")
        state = .ready
    }

    // MARK: - First Run

    private func checkFirstRun() {
        let config = SyncEngine.readConfig()
        if !config.firstRunDone && SyncEngine.iCloudFolderIsEmpty() {
            showFirstRun()
        }
    }

    private func showFirstRun() {
        firstRunWindow = FirstRunWindow()
        firstRunWindow?.onComplete = { [weak self] in
            self?.firstRunWindow = nil
        }
        firstRunWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Menu Actions

    @objc private func pushClicked() {
        let wasRunning = SyncEngine.isZenRunning()

        let doSync = { [self] in
            state = .pushing

            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let ok = SyncEngine.pushVersioned()

                DispatchQueue.main.async { [self] in
                    if ok {
                        state = .ready
                        Logger.shared.log("Push completed")
                        if wasRunning { SyncEngine.launchZen() }
                    } else {
                        state = .error
                        sendNotification(title: "ZenSync", body: "Push failed")
                    }
                }
            }
        }

        if wasRunning {
            SyncEngine.quitZen { [self] graceful in
                DispatchQueue.main.async {
                    if graceful {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                            doSync()
                        }
                    } else {
                        self.showForceQuitAlert(then: doSync)
                    }
                }
            }
        } else {
            doSync()
        }
    }

    @objc private func pullClicked() {
        let wasRunning = SyncEngine.isZenRunning()

        let doSync = { [self] in
            self.state = .pulling

            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let ok = SyncEngine.pullVersioned()

                DispatchQueue.main.async { [self] in
                    if ok {
                        state = .ready
                        Logger.shared.log("Pull completed")
                        if wasRunning {
                            // Delay relaunch so Zen reads the freshly pulled session data
                            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                                SyncEngine.launchZen()
                            }
                        }
                    } else {
                        state = .error
                        sendNotification(title: "ZenSync", body: SyncEngine.lastError ?? "Pull failed")
                    }
                }
            }
        }

        if wasRunning {
            SyncEngine.quitZen { [self] graceful in
                DispatchQueue.main.async {
                    if graceful {
                        // Wait for Zen to fully release file locks before pulling
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                            doSync()
                        }
                    } else {
                        self.showForceQuitAlert(then: doSync)
                    }
                }
            }
        } else {
            doSync()
        }
    }

    private func showForceQuitAlert(then action: @escaping () -> Void) {
        let alert = NSAlert()
        alert.messageText = "Zen is not responding"
        alert.informativeText = "Force quit and sync anyway?"
        alert.alertStyle = .critical
        alert.addButton(withTitle: "Force Quit")
        alert.addButton(withTitle: "Cancel")

        if alert.runModal() == .alertFirstButtonReturn {
            if let zenApp = NSWorkspace.shared.runningApplications.first(where: {
                $0.bundleIdentifier == SyncEngine.zenBundleID
            }) {
                zenApp.forceTerminate()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                action()
            }
        }
    }

    @objc private func restoreClicked() {
        guard !SyncEngine.isZenRunning() else { return }
        restoreWindow = RestoreWindow()
        restoreWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func quitClicked() {
        NSApp.terminate(nil)
    }

    // MARK: - Link Server

    @objc private func toggleLinkServer() {
        var cfg = SyncEngine.readConfig()
        if linkServer?.isRunning == true {
            linkServer?.stop()
            cfg.serverEnabled = false
            SyncEngine.writeConfig(cfg)
            refreshLinkServerMenu()
        } else {
            startLinkServer(port: cfg.serverPort, bindAddress: cfg.serverBindAddress, persistToggleOnFailure: false)
        }
    }

    @objc private func changeLinkServerPort() {
        let cfg = SyncEngine.readConfig()
        let window = LinkServerWindow(currentPort: cfg.serverPort)
        window.onSubmit = { [weak self] newPort in
            var c = SyncEngine.readConfig()
            c.serverPort = newPort
            SyncEngine.writeConfig(c)
            if self?.linkServer?.isRunning == true {
                self?.linkServer?.stop()
                self?.startLinkServer(port: newPort, bindAddress: c.serverBindAddress, persistToggleOnFailure: false)
            }
            self?.refreshLinkServerMenu()
        }
        linkServerWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func startLinkServer(port: Int, bindAddress: String?, persistToggleOnFailure: Bool) {
        let server = LinkServer()
        server.onStateChange = { [weak self] in
            DispatchQueue.main.async { self?.refreshLinkServerMenu() }
        }
        self.linkServer = server
        server.start(port: port, bindAddress: bindAddress) { [weak self] result in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch result {
                case .success:
                    self.linkServer = server
                    var c = SyncEngine.readConfig()
                    c.serverEnabled = true
                    SyncEngine.writeConfig(c)
                    self.refreshLinkServerMenu()
                case .failure(let err):
                    if !persistToggleOnFailure {
                        var c = SyncEngine.readConfig()
                        c.serverEnabled = false
                        SyncEngine.writeConfig(c)
                    }
                    self.showLinkServerError(err, port: port)
                    self.refreshLinkServerMenu()
                }
            }
        }
    }

    private func showLinkServerError(_ err: LinkServer.StartError, port: Int) {
        let alert = NSAlert()
        switch err {
        case .invalidPort:
            alert.messageText = "Invalid port"
            alert.informativeText = "Port must be between 1024 and 65535."
        case .portInUse(let p):
            alert.messageText = "Port \(p) is already in use"
            alert.informativeText = "Pick a different port via \u{201C}Change Port\u{2026}\u{201D}."
        case .invalidBindAddress(let address):
            alert.messageText = "Invalid Link Server bind address"
            alert.informativeText = "serverBindAddress \u{201C}\(address)\u{201D} in ~/.zensync/config.json is not an IP address. Use e.g. 127.0.0.1, or remove it to listen on all interfaces."
        case .unknown(let underlying):
            alert.messageText = "Could not start Link Server"
            alert.informativeText = underlying.localizedDescription
        }
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Change Port\u{2026}")
        alert.addButton(withTitle: "Cancel")
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            changeLinkServerPort()
        }
    }

    private func refreshLinkServerMenu() {
        guard linkServerStatusItem != nil else { return }
        let cfg = SyncEngine.readConfig()
        if linkServer?.isRunning == true, let port = linkServer?.currentPort {
            let ip = linkServer?.bindAddress ?? LinkServer.lanIPv4() ?? "127.0.0.1"
            let host = ip.contains(":") ? "[\(ip)]" : ip
            linkServerStatusItem.title = "http://\(host):\(port)"
            linkServerEnableItem.title = "Disable Link Server"
            linkServerEnableItem.state = .on
        } else {
            linkServerStatusItem.title = "Disabled"
            linkServerEnableItem.title = "Enable Link Server"
            linkServerEnableItem.state = .off
        }
        linkServerPortItem.title = "Change Port\u{2026} (current: \(cfg.serverPort))"
    }

    // MARK: - Notifications

    private func sendNotification(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
