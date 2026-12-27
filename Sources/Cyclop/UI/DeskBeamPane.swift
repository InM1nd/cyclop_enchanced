import AppKit
import CyclopLogic
import SwiftUI

/// Share this Mac with a Windows PC or a TV running DeskBeam, as two cards over one
/// strip that fit the standard body (≈504×156 pt): the session on the left —
/// who, Mirror or Extend, and the two buttons, this screen there and that
/// screen here; the four switches
/// on the right, one per row so they line up; and below, whatever needs
/// attention next — an error, a permission, a pairing code — or, when
/// nothing does, the display, the frame rate and pairing.
struct DeskBeamPane: View {
    @ObservedObject var beam: DeskBeamStore
    @State private var copied = false

    /// Teal for "your screen is being watched" — the rim uses it too.
    static let accent = Color(red: 0.18, green: 0.86, blue: 0.72)
    static let ready = Color(red: 0.35, green: 0.82, blue: 0.55)
    private static let warning = Color(red: 1.0, green: 0.78, blue: 0.20)
    private static let failure = Color(red: 1.0, green: 0.55, blue: 0.45)

    /// 116 + 8 + 26 = 150 (+2 top), inside the 208 − notch − 14 ≈ 156 pt body.
    private static let cardsHeight: CGFloat = 116
    private static let stripHeight: CGFloat = 26
    private static let sessionWidth: CGFloat = 210
    private static let cardRadius: CGFloat = 11

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                sessionCard
                    .frame(width: Self.sessionWidth)
                optionsCard
            }
            .frame(height: Self.cardsHeight)
            strip
                .frame(height: Self.stripHeight)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .padding(.top, 2)
        .animation(Theme.contentAnimation, value: beam.isStreaming)
        .animation(Theme.contentAnimation, value: beam.mode)
        // TCC sends no notification: a permission granted in System
        // Settings is seen the next time the pane shows…
        .onAppear { beam.refresh() }
        // …or, while remote control waits on Accessibility, within 1.5 s.
        // The id flips once access arrives, which ends the loop.
        .task(id: awaitingAccessibility) {
            guard awaitingAccessibility else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                beam.refreshPermissions()
            }
        }
    }

    private var awaitingAccessibility: Bool {
        beam.controlEnabled && !toTV && !beam.hasAccessibilityPermission
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: Self.cardRadius, style: .continuous)
                    .fill(Theme.surface)
            )
    }

    // MARK: - Left card: the session

    private var sessionCard: some View {
        card {
            VStack(alignment: .leading, spacing: 0) {
                header
                Spacer(minLength: 6)
                modePicker
                Spacer(minLength: 6)
                HStack(spacing: 6) {
                    shareButton
                    openPCButton
                }
            }
            .padding(10)
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(beam.isStreaming ? Self.accent : (beam.isConnected ? Self.ready : Theme.tertiary))
                .frame(width: 8, height: 8)
                .shadow(color: beam.isStreaming ? Self.accent.opacity(0.7) : .clear, radius: 4)
            VStack(alignment: .leading, spacing: 1) {
                name
                subtitle
            }
            Spacer(minLength: 0)
        }
    }

    private var toTV: Bool { beam.connectedClient?.isTV == true }

    /// Where Share goes — a menu once there is a choice.
    @ViewBuilder
    private var name: some View {
        let label = Text(verbatim: beam.connectedClient?.name ?? localized("Waiting for DeskBeam"))
            .font(.system(size: 12.5, weight: .semibold))
            .foregroundStyle(.white)
        if beam.connectedClients.count > 1 {
            Menu {
                ForEach(beam.connectedClients, id: \.id) { client in
                    Button { beam.select(client) } label: {
                        Label(client.name, systemImage: client.isTV ? "tv" : "pc")
                    }
                }
            } label: {
                label + Text(verbatim: " ▾").font(.system(size: 10, weight: .semibold)).foregroundStyle(Theme.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .lineLimit(1)
            .padding(.leading, -3) // the menu button's own inset
            // A session belongs to one device from start to end.
            .disabled(beam.isStreaming || viewing)
            .help(localized("Choose the device to share to"))
        } else {
            label
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    @ViewBuilder
    private var subtitle: some View {
        if beam.isConnected {
            Text(verbatim: beam.isStreaming ? localized("Sharing now") : viewing ? localized("PC open here") : localized("Ready to share"))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(beam.isStreaming || viewing ? Self.accent : Theme.secondary)
                .lineLimit(1)
        } else if let address = beam.localAddress {
            // For typing into the Windows agent when Bonjour cannot get through.
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(address, forType: .string)
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.2))
                    copied = false
                }
            } label: {
                HStack(spacing: 4) {
                    Text(verbatim: address)
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .lineLimit(1)
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(copied ? Self.ready : Theme.tertiary)
                }
                .foregroundStyle(Theme.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(localized("Copy address"))
        } else {
            Text(verbatim: localized("Starting…"))
                .font(.system(size: 10))
                .foregroundStyle(Theme.tertiary)
        }
    }

    private var modePicker: some View {
        HStack(spacing: 2) {
            segment(localized("Mirror"), icon: "rectangle.on.rectangle", mode: .mirror, help: toTV ? localized("Show this screen on the TV") : localized("Show this screen on the PC"))
            segment(localized("Extend"), icon: "rectangle.split.2x1", mode: .extend, help: toTV ? localized("Use the TV as a second display") : localized("Add a second display the size of the PC's monitor"))
        }
        .padding(2)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.black.opacity(0.35))
        )
        // The display exists for the whole share; switching means a new one.
        .disabled(beam.isStreaming)
        .opacity(beam.isStreaming ? 0.55 : 1)
    }

    private func segment(_ title: String, icon: String, mode: DeskBeamStore.Mode, help: String) -> some View {
        let active = beam.mode == mode
        return Button {
            beam.mode = mode
        } label: {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 9, weight: .semibold))
                Text(verbatim: title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .font(.system(size: 10.5, weight: .medium))
            .foregroundStyle(active ? .white : Theme.secondary)
            .frame(maxWidth: .infinity)
            .frame(height: 20)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(active ? Theme.surfaceHover : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private var shareButton: some View {
        let live = beam.isStreaming
        return bigButton(
            live ? localized("Stop") : localized("Share"), icon: live ? "stop.fill" : toTV ? "tv" : "display",
            live: live, usable: (beam.isConnected && !viewing) || live,
            help: live ? localized("Stop Sharing") : localized("Share Screen")
        ) { beam.toggleStreaming() }
    }

    private var viewing: Bool { beam.pcSession != .none }

    private var openPCButton: some View {
        let live = viewing
        let allowed = beam.openablePC != nil
        return bigButton(
            live ? localized("Close PC") : localized("Open PC"), icon: live ? "xmark" : "pc",
            live: live, usable: (allowed && !beam.isStreaming) || live,
            help: beam.connectedClients.contains { !$0.isTV } && !allowed
                ? localized("Opening this PC is turned off in DeskBeam's settings on Windows.")
                : localized("See the PC's screen in a window here and control it")
        ) { beam.togglePC() }
    }

    private func bigButton(
        _ title: String, icon: String, live: Bool, usable: Bool, help: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                Text(verbatim: title)
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .padding(.horizontal, 4)
            .foregroundStyle(live ? Color.black : .white)
            .frame(maxWidth: .infinity)
            .frame(height: 28)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(live ? Self.accent : Theme.surfaceHover)
            )
            .shadow(color: live ? Self.accent.opacity(0.45) : .clear, radius: 8)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .opacity(usable ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .disabled(!usable)
        .help(help)
    }

    // MARK: - Right card: the switches

    private var optionsCard: some View {
        card {
            VStack(spacing: 0) {
                row(
                    localized("Audio"),
                    icon: beam.audioEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill",
                    help: toTV ? localized("Play this Mac's sound on the TV") : localized("Share system audio with the PC")
                ) {
                    if beam.audioEnabled { muteMacChip }
                    toggle(localized("Audio"), $beam.audioEnabled)
                }
                divider
                row(
                    localized("Control"),
                    icon: "cursorarrow.motionlines",
                    help: localized("Let the PC control this Mac's mouse and keyboard"),
                    warning: awaitingAccessibility
                ) {
                    toggle(localized("Control"), $beam.controlEnabled)
                }
                .disabled(toTV)
                .opacity(toTV ? 0.45 : 1)
                divider
                row(
                    toTV ? localized("Match TV") : localized("Match PC"),
                    icon: "aspectratio",
                    help: beam.mode == .extend
                        ? toTV ? localized("Extend always has the TV's shape") : localized("Extend always has the PC monitor's shape")
                        : toTV ? localized("Match the TV's aspect ratio (no black bars)") : localized("Match the PC monitor's aspect ratio (no black bars)")
                ) {
                    if beam.mode == .extend {
                        Text(verbatim: pcAspect)
                            .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Theme.tertiary)
                            .padding(.horizontal, 6)
                            .frame(height: 16)
                            .background(Capsule(style: .continuous).fill(Color.white.opacity(0.06)))
                    } else {
                        // Decided when sharing starts, like the mode.
                        toggle(toTV ? localized("Match TV") : localized("Match PC"), $beam.matchPCAspect)
                            .disabled(beam.isStreaming)
                            .opacity(beam.isStreaming ? 0.55 : 1)
                    }
                }
                divider
                row(
                    localized("Clipboard"),
                    icon: "doc.on.clipboard",
                    help: localized("Share copied text between this Mac and the PC")
                ) {
                    toggle(localized("Clipboard"), $beam.clipboardSyncEnabled)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
    }

    /// Extend's display has the PC's own pixels, so its shape is the PC's:
    /// the nearest common name for it, 16:9 until the PC reports a size.
    private var pcAspect: String {
        guard let client = beam.connectedClient, client.width > 0, client.height > 0 else { return "16:9" }
        let ratio = Double(client.width) / Double(client.height)
        let common: [(Double, Double)] = [(16, 9), (16, 10), (21, 9), (32, 9), (4, 3), (5, 4), (3, 2)]
        let best = common.min { abs($0.0 / $0.1 - ratio) < abs($1.0 / $1.1 - ratio) }!
        return "\(Int(best.0)):\(Int(best.1))"
    }

    private var divider: some View {
        Theme.hairline.frame(height: 1)
    }

    /// Every row the same height, its switch at the trailing edge, so the
    /// four switches line up whatever the label's length.
    private func row<Trailing: View>(
        _ title: String, icon: String, help: String, warning: Bool = false,
        @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(Theme.secondary)
                .frame(width: 16)
            Text(verbatim: title)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
            if warning {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(Self.warning)
            }
            Spacer(minLength: 4)
            trailing()
        }
        .frame(maxHeight: .infinity)
        .help(help)
    }

    /// Named for VoiceOver; the row shows the name.
    private func toggle(_ title: String, _ isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn)
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()
            .tint(Self.accent)
    }

    private var muteMacChip: some View {
        let on = beam.autoMuteMac
        return Button {
            beam.autoMuteMac.toggle()
        } label: {
            HStack(spacing: 3) {
                Image(systemName: on ? "speaker.slash.fill" : "laptopcomputer")
                    .font(.system(size: 8, weight: .semibold))
                Text(verbatim: localized("Mute Mac"))
                    .lineLimit(1)
            }
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(on ? Self.accent : Theme.secondary)
            .padding(.horizontal, 7)
            .frame(height: 17)
            .background(Capsule(style: .continuous).fill(on ? Self.accent.opacity(0.16) : Color.white.opacity(0.06)))
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .help(localized("Mute this Mac's speakers while its sound plays on the PC"))
    }

    // MARK: - Strip: what needs attention, else the footer

    @ViewBuilder
    private var strip: some View {
        if let error = beam.lastError {
            notice(error, icon: "xmark.octagon.fill", color: Self.failure) {
                circleButton("xmark", help: localized("Cancel")) { beam.lastError = nil }
            }
        } else if let code = beam.pairingCode, let expiresAt = beam.pairingExpiresAt {
            // Ahead of the permissions: the user just asked for it, and
            // Open PC needs neither of them.
            pairingCode(code, expiresAt: expiresAt)
        } else if !beam.hasScreenPermission {
            notice(localized("Screen Recording permission is needed to share."), icon: "exclamationmark.triangle.fill", color: Self.warning) {
                smallButton(localized("Allow…")) { beam.requestScreenPermission() }
            }
        } else if awaitingAccessibility {
            notice(localized("macOS blocks remote control. Reset the old Accessibility entry."), icon: "exclamationmark.triangle.fill", color: Self.warning) {
                smallButton(localized("Reset & Allow"), icon: "arrow.counterclockwise") {
                    beam.resetAndRequestAccessibilityPermission()
                }
                .help(localized("Remove Cyclop's old Accessibility entry and ask again, then switch Cyclop on. If the warning stays, restart Cyclop."))
            }
        } else {
            footer
        }
    }

    private var footer: some View {
        HStack(spacing: 6) {
            if beam.mode == .mirror, beam.availableDisplays.count > 1 {
                Picker(selection: $beam.selectedDisplayID) {
                    ForEach(beam.availableDisplays) { display in
                        Text(verbatim: display.name).tag(display.id)
                    }
                } label: {
                    EmptyView()
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .frame(maxWidth: 130)
                .disabled(beam.isStreaming)
                .help(localized("Display to share"))
            }
            frameRatePicker
            Spacer(minLength: 0)
            pairedMenu
            smallButton(localized("Pair"), icon: "plus") { beam.beginPairing() }
        }
        .padding(.horizontal, 2)
    }

    private var frameRatePicker: some View {
        HStack(spacing: 2) {
            ForEach(DeskBeamStore.frameRates, id: \.self) { rate in
                let active = beam.targetFPS == rate
                Button {
                    beam.targetFPS = rate
                } label: {
                    Text(verbatim: "\(rate)")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(active ? .white : Theme.secondary)
                        .padding(.horizontal, 7)
                        .frame(height: 18)
                        .background(Capsule(style: .continuous).fill(active ? Theme.surfaceHover : .clear))
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
            }
            Text(verbatim: localized("Hz"))
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(Theme.tertiary)
                .padding(.leading, 1)
                .padding(.trailing, 6)
        }
        .padding(2)
        .background(Capsule(style: .continuous).fill(Theme.surface))
        // The display and encoder are made for one rate per share.
        .disabled(beam.isStreaming)
        .opacity(beam.isStreaming ? 0.55 : 1)
        .help(localized("Frame rate. 120 is smoother on ProMotion and 144–165 Hz monitors; 60 sends half the frames. Applies from the next share."))
    }

    private func notice<Action: View>(_ text: String, icon: String, color: Color, @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(color)
            Text(verbatim: text)
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.8))
                .lineLimit(1)
                .truncationMode(.tail)
                .help(text)
            Spacer(minLength: 0)
            action()
        }
        .padding(.leading, 10)
        .padding(.trailing, 3)
        .frame(maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(color.opacity(0.12))
        )
    }

    private func smallButton(_ title: String, icon: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon).font(.system(size: 9, weight: .semibold)) }
                Text(verbatim: title).lineLimit(1)
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(height: 20)
            .background(Capsule(style: .continuous).fill(Theme.surfaceHover))
            .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func circleButton(_ icon: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 9, weight: .semibold))
                .frame(width: 20, height: 20)
                .background(Circle().fill(Theme.surfaceHover))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .help(help)
    }

    /// Paired devices, one "forget" each, folded into a menu: the list would
    /// otherwise be what makes the pane tall.
    @ViewBuilder
    private var pairedMenu: some View {
        if !beam.pairedClients.isEmpty {
            Menu {
                ForEach(beam.pairedClients) { client in
                    let online = beam.connectedClients.contains { $0.id == client.clientId }
                    Button(role: .destructive) {
                        beam.removeClient(client.clientId)
                    } label: {
                        Text(verbatim: online ? "\(localized("Forget %@", client.clientName)) · \(localized("Online"))" : localized("Forget %@", client.clientName))
                    }
                }
            } label: {
                Text(verbatim: "\(localized("%ld paired", beam.pairedClients.count)) ▾")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(localized("Paired devices"))
        }
    }

    /// Drawn from its own one-second clock so the countdown never redraws
    /// anything but itself.
    private func pairingCode(_ code: String, expiresAt: Date) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = expiresAt.timeIntervalSince(context.date)
            HStack(spacing: 8) {
                if remaining > 0 {
                    Text(verbatim: DeskBeamPairingCode.grouped(code))
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                    Text(verbatim: formatTime(remaining))
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(Self.accent)
                    Text(verbatim: localized("Enter this code in DeskBeam on the PC or TV"))
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else {
                    Text(verbatim: localized("Code expired"))
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.tertiary)
                }
                Spacer(minLength: 0)
                circleButton(remaining > 0 ? "xmark" : "arrow.clockwise", help: remaining > 0 ? localized("Cancel") : localized("New code")) {
                    remaining > 0 ? beam.cancelPairing() : beam.beginPairing()
                }
            }
            .padding(.leading, 10)
            .padding(.trailing, 3)
            .frame(maxHeight: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Self.accent.opacity(0.10))
            )
        }
    }
}
