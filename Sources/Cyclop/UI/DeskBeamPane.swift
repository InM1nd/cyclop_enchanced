import AppKit
import SwiftUI

/// Share this Mac with a Windows PC running DeskBeam, in rows that fit the
/// standard body: who is connected and the one button that shares; how
/// (mirror or second monitor, sound, remote control, clipboard), with the
/// switches that only matter for some of those on a line of their own; and
/// whatever needs attention next — an error, a permission, a pairing code,
/// or pairing. Every switch carries its name: no icon is left to guess.
struct DeskBeamPane: View {
    @ObservedObject var beam: DeskBeamStore
    @State private var copied = false

    /// Teal for "your screen is being watched" — the rim uses it too.
    static let accent = Color(red: 0.18, green: 0.86, blue: 0.72)
    static let ready = Color(red: 0.35, green: 0.82, blue: 0.55)
    private static let warning = Color(red: 1.0, green: 0.78, blue: 0.20)
    private static let failure = Color(red: 1.0, green: 0.55, blue: 0.45)

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            status
            options
            secondaryOptions
            context
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.top, 2)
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
        beam.controlEnabled && !beam.hasAccessibilityPermission
    }

    // MARK: - Row 1: status

    private var status: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(beam.isStreaming ? Self.accent : (beam.isConnected ? Self.ready : Theme.tertiary))
                .frame(width: 8, height: 8)
            if let client = beam.connectedClient {
                Text(verbatim: client.name)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(beam.isStreaming ? localized("Sharing this screen") : localized("Connected — ready to share"))
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.secondary)
                    .lineLimit(1)
            } else {
                Text("Waiting for DeskBeam")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                address
            }
            Spacer(minLength: 0)
            shareButton
        }
    }

    /// For typing into the Windows agent when Bonjour cannot get through.
    @ViewBuilder
    private var address: some View {
        if let address = beam.localAddress {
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
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 8, weight: .semibold))
                }
                .foregroundStyle(Theme.secondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(localized("Copy address"))
        } else {
            Text("Starting…")
                .font(.system(size: 10))
                .foregroundStyle(Theme.tertiary)
        }
    }

    private var shareButton: some View {
        Button {
            beam.toggleStreaming()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: beam.isStreaming ? "stop.fill" : "display")
                    .font(.system(size: 10, weight: .semibold))
                Text(beam.isStreaming ? localized("Stop Sharing") : localized("Share Screen"))
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(beam.isStreaming ? Color.black : .white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(beam.isStreaming ? Self.accent : Theme.surfaceHover))
            .contentShape(Capsule())
            .opacity(beam.isConnected || beam.isStreaming ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .disabled(!beam.isConnected && !beam.isStreaming)
    }

    // MARK: - Row 2: how

    private var options: some View {
        HStack(spacing: 6) {
            HStack(spacing: 2) {
                segment(localized("Mirror"), icon: "rectangle.on.rectangle", mode: .mirror, help: localized("Show this screen on the PC"))
                segment(localized("Extend"), icon: "rectangle.split.2x1", mode: .extend, help: localized("Add a second display the size of the PC's monitor"))
            }
            .padding(2)
            .background(Capsule().fill(Theme.surface))
            // The display exists for the whole share; switching means a new one.
            .disabled(beam.isStreaming)
            .opacity(beam.isStreaming ? 0.55 : 1)
            Spacer(minLength: 0)
            toggle(
                localized("Audio"),
                icon: beam.audioEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill",
                isOn: $beam.audioEnabled,
                help: localized("Share system audio with the PC")
            )
            toggle(
                localized("Control"),
                icon: "cursorarrow.motionlines",
                isOn: $beam.controlEnabled,
                help: localized("Let the PC control this Mac's mouse and keyboard")
            )
            toggle(
                localized("Clipboard"),
                icon: "doc.on.clipboard",
                isOn: $beam.clipboardSyncEnabled,
                help: localized("Share copied text between this Mac and the PC")
            )
        }
    }

    /// Switches that refine one above: Match PC under Mirror, Mute Mac under
    /// Audio. Gone when neither applies.
    @ViewBuilder
    private var secondaryOptions: some View {
        if beam.mode == .mirror || beam.audioEnabled {
            HStack(spacing: 6) {
                if beam.mode == .mirror {
                    toggle(
                        localized("Match PC"),
                        icon: "aspectratio",
                        isOn: $beam.matchPCAspect,
                        help: localized("Match the PC monitor's aspect ratio (no black bars)")
                    )
                    // Decided when sharing starts, like the mode.
                    .disabled(beam.isStreaming)
                    .opacity(beam.isStreaming ? 0.55 : 1)
                }
                Spacer(minLength: 0)
                if beam.audioEnabled {
                    toggle(
                        localized("Mute Mac"),
                        icon: beam.autoMuteMac ? "speaker.slash.fill" : "laptopcomputer",
                        isOn: $beam.autoMuteMac,
                        help: localized("Mute this Mac's speakers while its sound plays on the PC")
                    )
                }
            }
        }
    }

    private func segment(_ title: String, icon: String, mode: DeskBeamStore.Mode, help: String) -> some View {
        let active = beam.mode == mode
        return Button {
            beam.mode = mode
        } label: {
            Label {
                Text(verbatim: title)
            } icon: {
                Image(systemName: icon).font(.system(size: 9, weight: .semibold))
            }
            .labelStyle(.titleAndIcon)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(active ? .white : Theme.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(Capsule().fill(active ? Theme.surfaceHover : .clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    private func toggle(_ title: String, icon: String, isOn: Binding<Bool>, help: String) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            Label {
                Text(verbatim: title).lineLimit(1)
            } icon: {
                Image(systemName: icon).font(.system(size: 9, weight: .semibold))
            }
            .labelStyle(.titleAndIcon)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(isOn.wrappedValue ? Color.black : Theme.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(Capsule().fill(isOn.wrappedValue ? Self.accent.opacity(0.9) : Theme.surface))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
    }

    // MARK: - Row 3: what needs attention

    @ViewBuilder
    private var context: some View {
        if let error = beam.lastError {
            notice(error, icon: "xmark.octagon.fill", color: Self.failure) {
                Button {
                    beam.lastError = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Theme.surface))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .help(localized("Cancel"))
            }
        } else if !beam.hasScreenPermission {
            notice(localized("Screen Recording permission is needed to share."), icon: "exclamationmark.triangle.fill", color: Self.warning) {
                smallButton(localized("Allow…")) { beam.requestScreenPermission() }
            }
        } else if beam.controlEnabled, !beam.hasAccessibilityPermission {
            notice(localized("macOS blocks remote control. Reset the old Accessibility entry."), icon: "exclamationmark.triangle.fill", color: Self.warning) {
                smallButton(localized("Reset & Allow"), icon: "arrow.counterclockwise") {
                    beam.resetAndRequestAccessibilityPermission()
                }
                .help(localized("Remove Cyclop's old Accessibility entry and ask again, then switch Cyclop on. If the warning stays, restart Cyclop."))
            }
        } else if let code = beam.pairingCode, let expiresAt = beam.pairingExpiresAt {
            pairingCode(code, expiresAt: expiresAt)
        } else {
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
                    .fixedSize()
                    .disabled(beam.isStreaming)
                    .help(localized("Display to share"))
                }
                Spacer(minLength: 0)
                pairedMenu
                smallButton(localized("Pair PC"), icon: "plus") { beam.beginPairing() }
            }
        }
    }

    private func notice<Action: View>(_ text: String, icon: String, color: Color, @ViewBuilder action: () -> Action) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 10))
                .foregroundStyle(color)
            Text(verbatim: text)
                .font(.system(size: 10))
                .foregroundStyle(Theme.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
                .help(text)
            Spacer(minLength: 0)
            action()
        }
    }

    private func smallButton(_ title: String, icon: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon { Image(systemName: icon).font(.system(size: 9, weight: .semibold)) }
                Text(verbatim: title)
            }
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(Capsule().fill(Theme.surface))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    /// Paired PCs, one "forget" each, folded into a menu: the list would
    /// otherwise be what makes the pane tall.
    @ViewBuilder
    private var pairedMenu: some View {
        if !beam.pairedClients.isEmpty {
            Menu {
                ForEach(beam.pairedClients) { client in
                    let online = beam.connectedClient?.id == client.clientId
                    Button(role: .destructive) {
                        beam.removeClient(client.clientId)
                    } label: {
                        Text(verbatim: online ? "\(localized("Forget %@", client.clientName)) · \(localized("Online"))" : localized("Forget %@", client.clientName))
                    }
                }
            } label: {
                Text(verbatim: localized("%ld paired", beam.pairedClients.count))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.secondary)
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .help(localized("Paired PCs"))
        }
    }

    /// Drawn from its own one-second clock so the countdown never redraws
    /// anything but itself.
    private func pairingCode(_ code: String, expiresAt: Date) -> some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = expiresAt.timeIntervalSince(context.date)
            HStack(spacing: 8) {
                if remaining > 0 {
                    Text(verbatim: "\(code.prefix(3)) \(code.suffix(3))")
                        .font(.system(size: 18, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                    Text(verbatim: formatTime(remaining))
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(Theme.tertiary)
                    Text("Type this code into DeskBeam on Windows")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(1)
                } else {
                    Text("Code expired")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.tertiary)
                }
                Spacer(minLength: 0)
                Button {
                    remaining > 0 ? beam.cancelPairing() : beam.beginPairing()
                } label: {
                    Image(systemName: remaining > 0 ? "xmark" : "arrow.clockwise")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Theme.surface))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.white)
                .help(remaining > 0 ? localized("Cancel") : localized("New code"))
            }
        }
    }
}
