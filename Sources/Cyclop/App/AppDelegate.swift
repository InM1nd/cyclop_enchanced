import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var controller: NotchController?
    private var statusItem: NSStatusItem?
    private var privacyItem: NSMenuItem?
    private var privacyAllItem: NSMenuItem?
    private var privacySectionItems: [PrivacyMode.Section: NSMenuItem] = [:]
    private var idleItem: NSMenuItem?
    private var shareItem: NSMenuItem?
    private var openPCItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        controller = NotchController()
        controller?.install()
        installStatusItem()
        // Created now, not on first open: the System screen gathers history
        // in the background while it is the chosen idle screen.
        _ = IdleScreenController.shared
        // Listening from launch, so the Windows agent is already connected by
        // the time anyone wants to share. No capture until they do.
        DeskBeamStore.shared.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        IdleScreenController.shared.hide(animated: false)
        DeskBeamStore.shared.shutdown()
        controller?.teardown()
    }

    // MARK: - Menu bar item

    private func installStatusItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(
            systemSymbolName: "eye.fill",
            accessibilityDescription: "Cyclop"
        )
        item.button?.image?.isTemplate = true

        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(withTitle: "Cyclop \(Bundle.main.shortVersion)", action: nil, keyEquivalent: "")
        menu.addItem(.separator())

        let toggle = NSMenuItem(
            title: localized("Open Panel"),
            action: #selector(togglePanel),
            keyEquivalent: ""
        )
        toggle.target = self
        menu.addItem(toggle)

        let settings = NSMenuItem(
            title: localized("Settings…"),
            action: #selector(openSettings),
            keyEquivalent: ","
        )
        settings.target = self
        menu.addItem(settings)

        let idle = NSMenuItem(
            title: localized("Idle Screen"),
            action: #selector(toggleIdleScreen),
            keyEquivalent: ""
        )
        idle.target = self
        menu.addItem(idle)
        idleItem = idle

        let share = NSMenuItem(
            title: localized("Share Screen"),
            action: #selector(toggleScreenShare),
            keyEquivalent: ""
        )
        share.target = self
        menu.addItem(share)
        shareItem = share

        let openPC = NSMenuItem(title: localized("Open PC"), action: #selector(togglePC), keyEquivalent: "")
        openPC.target = self
        menu.addItem(openPC)
        openPCItem = openPC

        // Sits next to the panel switch rather than in the Settings tab: it
        // changes what the panel shows, and it is the one people look for in a
        // hurry, with the camera already running.
        //
        // A submenu rather than a plain switch, because the tabs hold different
        // things and not everyone wants all of them covered. "All" comes first
        // and is what most people will ever touch; the sections below it are
        // for the case where that is too much.
        let privacy = NSMenuItem(title: localized("Hide Contents"), action: nil, keyEquivalent: "")
        let submenu = NSMenu()
        submenu.autoenablesItems = false

        let all = NSMenuItem(title: localized("All"), action: #selector(togglePrivacyAll), keyEquivalent: "")
        all.target = self
        submenu.addItem(all)
        privacyAllItem = all
        submenu.addItem(.separator())

        for section in PrivacyMode.Section.allCases {
            let item = NSMenuItem(
                title: section.title,
                action: #selector(togglePrivacySection(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = section.rawValue
            submenu.addItem(item)
            privacySectionItems[section] = item
        }

        privacy.submenu = submenu
        menu.addItem(privacy)
        privacyItem = privacy

        menu.addItem(.separator())
        let quit = NSMenuItem(title: localized("Quit"), action: #selector(quit), keyEquivalent: "q")
        quit.target = self
        menu.addItem(quit)

        item.menu = menu
        statusItem = item
    }

    @objc private func togglePanel() {
        controller?.toggle()
    }

    @objc private func openSettings() {
        controller?.openSettings()
    }

    @objc private func toggleIdleScreen() {
        IdleScreenController.shared.toggle()
        idleItem?.state = IdleScreenController.shared.isActive ? .on : .off
    }

    /// With no PC connected there is nothing to share to — the panel opens
    /// on the DeskBeam tab, where one gets paired.
    @objc private func toggleScreenShare() {
        let beam = DeskBeamStore.shared
        if beam.isStreaming || beam.isConnected {
            beam.toggleStreaming()
            if beam.lastError == nil { return }
        }
        controller?.show(.deskBeam)
    }

    @objc private func togglePC() {
        let beam = DeskBeamStore.shared
        beam.togglePC()
        if beam.lastError != nil { controller?.show(.deskBeam) }
    }

    private func refreshShareItem() {
        let beam = DeskBeamStore.shared
        openPCItem?.title = beam.pcSession == .none ? localized("Open PC") : localized("Close PC")
        openPCItem?.state = beam.pcSession == .none ? .off : .on
        shareItem?.state = beam.isStreaming ? .on : .off
        if beam.isStreaming {
            shareItem?.title = localized("Stop Sharing")
        } else if let client = beam.connectedClient {
            shareItem?.title = localized("Share Screen to %@", client.name)
        } else {
            shareItem?.title = localized("Share Screen")
        }
    }

    /// Everything shown is re-read when the menu opens, not kept fresh in
    /// between: a menu nobody is looking at deserves no bookkeeping.
    func menuWillOpen(_ menu: NSMenu) {
        refreshPrivacyItems()
        idleItem?.state = IdleScreenController.shared.isActive ? .on : .off
        refreshShareItem()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    @objc private func togglePrivacyAll(_ sender: NSMenuItem) {
        guard let privacy = controller?.privacy else { return }
        // Anything short of everything means "turn the rest on too"; only a
        // full house turns them all off. One press, and no state where the
        // item says All while half the sections are open.
        privacy.setCoveringAll(!privacy.coversAll)
        refreshPrivacyItems()
    }

    @objc private func togglePrivacySection(_ sender: NSMenuItem) {
        guard let privacy = controller?.privacy,
              let raw = sender.representedObject as? String,
              let section = PrivacyMode.Section(rawValue: raw) else { return }
        privacy.setCovering(section, !privacy.covers(section))
        refreshPrivacyItems()
    }

    /// The parent item carries the summary: a tick when every section is
    /// covered, a dash when some are. Without it the state is a submenu away,
    /// and this is the one switch worth reading at a glance.
    private func refreshPrivacyItems() {
        guard let privacy = controller?.privacy else { return }
        privacyItem?.state = privacy.coversAll ? .on : (privacy.coversAny ? .mixed : .off)
        privacyAllItem?.state = privacy.coversAll ? .on : .off
        for (section, item) in privacySectionItems {
            item.state = privacy.covers(section) ? .on : .off
        }
    }
}

extension Bundle {
    var shortVersion: String {
        (infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
    }
}

