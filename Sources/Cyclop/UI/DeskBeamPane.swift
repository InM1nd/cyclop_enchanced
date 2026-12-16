import AppKit
import SwiftUI

/// Mirror this Mac to a Windows PC running DeskBeam: who is connected, the
/// one button that shares, and pairing for a PC seen for the first time.
struct DeskBeamPane: View {
    @ObservedObject var beam: DeskBeamStore
    @State private var copied = false

    /// Teal for "your screen is being watched" — the rim uses it too.
    static let accent = Color(red: 0.18, green: 0.86, blue: 0.72)
    static let ready = Color(red: 0.35, green: 0.82, blue: 0.55)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            status
            if !beam.hasScreenPermission { permission }
            if let error = beam.lastError {
                Text(verbatim: error)
                    .font(.system(size: 10))
                    .foregroundStyle(Color(red: 1.0, green: 0.55, blue: 0.45))
                    .lineLimit(2)
            }
            options
            Rectangle().fill(Theme.hairline).frame(height: 1)
            pairing
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.top, 2)
    }

    // MARK: - Status

    private var status: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(beam.isStreaming ? Self.accent : (beam.isConnected ? Self.ready : Theme.tertiary))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                if let client = beam.connectedClient {
                    Text(verbatim: client.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(beam.isStreaming ? localized("Sharing this screen") : localized("Connected — ready to share"))
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.secondary)
                } else {
                    Text("Waiting for DeskBeam")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                    address
                }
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
            HStack(spacing: 6) {
                Image(systemName: beam.isStreaming ? "stop.fill" : "display")
                    .font(.system(size: 11, weight: .semibold))
                Text(beam.isStreaming ? localized("Stop Sharing") : localized("Share Screen"))
                    .font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(beam.isStreaming ? Color.black : .white)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Capsule().fill(beam.isStreaming ? Self.accent : Theme.surfaceHover))
            .contentShape(Capsule())
            .opacity(beam.isConnected || beam.isStreaming ? 1 : 0.45)
        }
        .buttonStyle(.plain)
        .disabled(!beam.isConnected && !beam.isStreaming)
    }

    private var permission: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(Color(red: 1.0, green: 0.78, blue: 0.20))
            Text("Screen Recording permission is needed to share.")
                .font(.system(size: 10))
                .foregroundStyle(Theme.secondary)
            Spacer(minLength: 0)
            Button {
                beam.requestScreenPermission()
            } label: {
                Text("Allow…")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Theme.surface))
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - Options

    private var options: some View {
        HStack(spacing: 6) {
            pill(localized("Mirror"), active: true)
            pill(localized("Extend (soon)"), active: false)
            Spacer(minLength: 0)
            if beam.availableDisplays.count > 1 {
                Picker(selection: $beam.selectedDisplayID) {
                    ForEach(beam.availableDisplays) { display in
                        Text(verbatim: display.name).tag(display.id)
                    }
                } label: {
                    EmptyView()
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .fixedSize()
                .disabled(beam.isStreaming)
                .help(localized("Display to share"))
            }
        }
    }

    private func pill(_ title: String, active: Bool) -> some View {
        Text(verbatim: title)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(active ? .white : Theme.tertiary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(active ? Theme.surfaceHover : Theme.surface))
    }

    // MARK: - Pairing

    private var pairing: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text(localized("Paired PCs").uppercased())
                    .font(.system(size: 9, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(Theme.tertiary)
                Spacer(minLength: 0)
                if let code = beam.pairingCode, let expiresAt = beam.pairingExpiresAt {
                    pairingCode(code, expiresAt: expiresAt)
                } else {
                    Button {
                        beam.beginPairing()
                    } label: {
                        Label(localized("Pair PC"), systemImage: "plus")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(Theme.surface))
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            if beam.pairedClients.isEmpty {
                Text("No PCs yet. Press Pair PC and type the code into DeskBeam on Windows.")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.tertiary)
            } else {
                ScrollView {
                    VStack(spacing: 4) {
                        ForEach(beam.pairedClients) { client in
                            pairedRow(client)
                        }
                    }
                }
                .scrollIndicators(.never)
            }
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
                        .font(.system(size: 22, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                    Text(verbatim: formatTime(remaining))
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundStyle(Theme.tertiary)
                } else {
                    Text("Code expired")
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.tertiary)
                }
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

    private func pairedRow(_ client: DeskBeamServer.PairedClient) -> some View {
        let online = beam.connectedClient?.id == client.clientId
        return HStack(spacing: 8) {
            Image(systemName: "pc")
                .font(.system(size: 11))
                .foregroundStyle(online ? Self.ready : Theme.tertiary)
            Text(verbatim: client.clientName)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white)
                .lineLimit(1)
            if online {
                Text("Online")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(Self.ready)
            }
            Spacer(minLength: 0)
            Button {
                beam.removeClient(client.clientId)
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.tertiary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(localized("Forget this PC"))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Theme.surface))
    }
}
