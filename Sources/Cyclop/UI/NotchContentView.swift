import SwiftUI

struct NotchContentView: View {
    @ObservedObject var vm: NotchViewModel

    private var isOpen: Bool { vm.isOpen || vm.isDropTargeted }
    private var size: CGSize { vm.bodySize }
    private var topRadius: CGFloat { isOpen ? Theme.openTopRadius : Theme.collapsedTopRadius }

    var body: some View {
        // The shape is wider than the body by `topRadius` on each side: that
        // slack is where the concave shoulders live, so it must not be clipped.
        let shape = NotchShape(
            topRadius: topRadius,
            bottomRadius: isOpen ? Theme.openBottomRadius : Theme.collapsedBottomRadius
        )
        let shapeWidth = size.width + 2 * topRadius
        let rim = (isOpen && vm.rimPreview == .none) ? nil : Self.rimColor(for: vm.collapsedRim)
        // Collapsed, paint a hair past the reported notch: `auxiliaryTop*Area`
        // width is occasionally a point shy of the cutout the eye reads, and a
        // stroke on that tight box looked biased to one side.
        let islandWidth = shapeWidth + (isOpen ? 0 : 2)
        let rimThickness: CGFloat = 1.5
        let rimPad: CGFloat = rim == nil ? 0 : rimThickness + 2

        ZStack(alignment: .top) {
            if let rim {
                // Plate behind the island, same path, evenly larger — uniform
                // on left/right/bottom. A stroked+blurred path was what made
                // one side look tighter than the other.
                shape
                    .fill(rim.opacity(0.45))
                    .frame(
                        width: islandWidth + 2 * (rimThickness + 1),
                        height: size.height + rimThickness + 1
                    )
                    .blur(radius: 1.2)
                shape
                    .fill(rim)
                    .frame(
                        width: islandWidth + 2 * rimThickness,
                        height: size.height + rimThickness
                    )
            }

            shape
                .fill(Color.black)
                .frame(width: islandWidth, height: size.height)
                .shadow(color: .black.opacity(isOpen ? 0.5 : 0), radius: 18, y: 8)

            VStack(spacing: 0) {
                header
                if isOpen {
                    content
                        .transition(.opacity)
                }
            }
            .frame(width: size.width, height: size.height, alignment: .top)
            .clipped()
        }
        .frame(
            width: islandWidth + 2 * rimPad,
            height: size.height + rimPad,
            alignment: .top
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(Theme.openAnimation, value: isOpen)
        .animation(Theme.paneAnimation, value: vm.tab)
        .animation(.easeInOut(duration: 0.35), value: vm.collapsedRim)
    }

    /// Meeting neon, then memory yellow/red, then pomodoro. Green memory
    /// is silence — the island stays black, same as Activity Monitor's
    /// "everything is fine".
    private static func rimColor(for rim: NotchViewModel.CollapsedRim) -> Color? {
        switch rim {
        case .none:
            return nil
        case .deskBeam:
            return DeskBeamPane.accent
        case .meeting(let pulsing):
            let neon = Color(red: 0.45, green: 0.85, blue: 1.0)
            return pulsing ? neon : neon.opacity(0.55)
        case .memoryWarn:
            return Color(red: 1.0, green: 0.78, blue: 0.20)
        case .memoryCritical:
            return Color(red: 1.0, green: 0.35, blue: 0.32)
        case .pomodoro(.work):
            return Color(red: 1.0, green: 0.38, blue: 0.32)
        case .pomodoro(.shortBreak):
            return Color(red: 0.35, green: 0.82, blue: 0.55)
        case .pomodoro(.longBreak):
            return Color(red: 0.40, green: 0.62, blue: 1.0)
        }
    }

    // MARK: - Header
    //
    // This strip sits directly on top of the menu bar. Menu bar utilities such
    // as Ice watch for clicks there with a global event monitor — a passive
    // observer that sees the click no matter which window consumes it — so
    // clicking here toggles them as a side effect. Nothing interactive goes in
    // this row; the tab switcher lives in the rail below.

    private var header: some View {
        HStack(spacing: 0) {
            if isOpen {
                Text(vm.tab.title.uppercased())
                    .font(.system(size: 9, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(Theme.tertiary)
                    .padding(.leading, 16)
                    .id(vm.tab)
                    .transition(.opacity)
            }
            Spacer(minLength: 0)
            Color.clear.frame(width: vm.geometry.notchSize.width, height: 1)
            Spacer(minLength: 0)
            if isOpen {
                trailing
                    .padding(.trailing, 12)
                    .transition(.opacity)
            }
        }
        .frame(height: vm.geometry.notchSize.height)
    }

    @ViewBuilder
    private var trailing: some View {
        HStack(spacing: 8) {
            if vm.pomodoro.isRunning, vm.tab != .pomodoro {
                Text(vm.pomodoro.clock)
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.8))
            }
            tabTrailing
            deskBeamButton
            idleEyeButton
        }
    }

    private var idleEyeButton: some View {
        Button {
            IdleScreenController.shared.show()
        } label: {
            Image(systemName: "eye.fill")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Theme.tertiary)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(localized("Idle Screen"))
    }

    /// One click shares the screen with the connected PC, or stops sharing.
    /// With no PC connected there is nothing to share to, so it opens the
    /// tab where one is paired instead.
    private var deskBeamButton: some View {
        let beam = vm.deskBeam
        return Button {
            if beam.isStreaming || beam.isConnected {
                beam.toggleStreaming()
                if beam.lastError != nil { vm.select(.deskBeam) }
            } else {
                vm.select(.deskBeam)
            }
        } label: {
            Image(systemName: "display")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(beam.isStreaming ? DeskBeamPane.accent : Theme.tertiary)
                .frame(width: 18, height: 18)
                .overlay(alignment: .topTrailing) {
                    if beam.isConnected, !beam.isStreaming {
                        Circle()
                            .fill(DeskBeamPane.ready)
                            .frame(width: 5, height: 5)
                            .offset(x: -1, y: 2)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(beam.isStreaming ? localized("Stop Sharing") : localized("Share Screen"))
    }

    @ViewBuilder
    private var tabTrailing: some View {
        switch vm.tab {
        case .media:
            HStack(spacing: 6) {
                if vm.media.track != nil {
                    EqualizerBars(isAnimating: vm.media.isPlaying)
                }
                Text(vm.media.sourceName ?? "")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.tertiary)
            }
        case .shelf:
            counter(vm.shelf.items.count)
        case .clipboard:
            counter(vm.clipboard.items.count)
        case .snippets:
            counter(vm.snippets.items.count)
        case .calendar:
            if let next = vm.calendar.next {
                Text(CalendarPane.countdown(to: next, from: vm.calendar.now))
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(next.isRunning ? Color.white.opacity(0.8) : Theme.tertiary)
            }
        case .translate:
            EmptyView()
        case .notes:
            NotesCounter(notes: vm.notes)
        case .teleprompter:
            EmptyView()
        case .credits:
            EmptyView()
        case .pomodoro:
            Text(vm.pomodoro.clock)
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(vm.pomodoro.isRunning ? Color.white.opacity(0.8) : Theme.tertiary)
        case .memory:
            Circle()
                .fill(MemoryPane.color(for: vm.memory.level))
                .frame(width: 7, height: 7)
        case .colorPicker:
            if let hex = vm.colorPicker.current?.hex {
                Text(hex)
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(Theme.tertiary)
            }
        case .deskBeam:
            if let client = vm.deskBeam.connectedClient {
                Text(verbatim: client.name)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.tertiary)
                    .lineLimit(1)
            }
        case .settings:
            EmptyView()
        }
    }

    @ViewBuilder
    private func counter(_ value: Int) -> some View {
        if value > 0 {
            Text("\(value)")
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.tertiary)
        }
    }

    // MARK: - Body

    private var content: some View {
        HStack(spacing: 14) {
            Rail(vm: vm, tabs: vm.visibleLeftRail)
            panes
            Rail(vm: vm, tabs: vm.visibleRightRail)
        }
        .padding(.horizontal, 14)
        // The body's height is measured from this same number, so the two
        // cannot drift apart into a rail that does not fit.
        .padding(.bottom, NotchGeometry.bodyBottomPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var panes: some View {
        // Content is replaced in place — no travel. The rail is vertical and
        // the panes are unrelated, so a direction would only be decoration.
        ZStack {
            pane
                .id(vm.tab)
                .transition(.asymmetric(
                    insertion: .opacity
                        .combined(with: .scale(scale: 0.97))
                        .animation(Theme.paneIn),
                    removal: .opacity
                        .combined(with: .scale(scale: 1.02))
                        .animation(Theme.paneOut)
                ))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }

    @ViewBuilder
    private var pane: some View {
        switch vm.tab {
        case .media:
            MediaPane(media: vm.media)
        case .shelf:
            ShelfPane(shelf: vm.shelf, isTargeted: vm.isDropTargeted)
        case .clipboard:
            ClipboardPane(clipboard: vm.clipboard, privacy: vm.privacy)
        case .calendar:
            CalendarPane(calendar: vm.calendar, privacy: vm.privacy)
        case .snippets:
            SnippetsPane(snippets: vm.snippets, privacy: vm.privacy, wantsKeyboard: $vm.wantsKeyboard)
        case .translate:
            TranslatePane(translator: vm.translator, wantsKeyboard: $vm.wantsKeyboard)
        case .notes:
            NotesPane(notes: vm.notes, privacy: vm.privacy, wantsKeyboard: $vm.wantsKeyboard)
        case .teleprompter:
            TeleprompterPane(prompter: vm.teleprompter, wantsKeyboard: $vm.wantsKeyboard)
        case .credits:
            CreditsPane(
                usage: vm.usage, codex: vm.codex, cursor: vm.cursor, opencode: vm.opencode,
                antigravity: vm.antigravity, sessions: vm.sessions, providers: vm.usageProviders
            )
        case .pomodoro:
            PomodoroPane(pomodoro: vm.pomodoro)
        case .memory:
            MemoryPane(memory: vm.memory, cleanup: vm.cleanup)
        case .colorPicker:
            ColorPickerPane(picker: vm.colorPicker)
        case .deskBeam:
            DeskBeamPane(beam: vm.deskBeam)
        case .settings:
            SettingsPane(
                shelf: vm.shelf,
                sleepManager: vm.sleepManager,
                memory: vm.memory,
                usageProviders: vm.usageProviders,
                updater: vm.updater,
                modules: vm.modules,
                setModuleEnabled: vm.setModuleEnabled,
                applyModulePreset: vm.applyModulePreset,
                compact: true,
                onOpenFull: { vm.onOpenFullSettings?() },
                onPreviewYellow: { vm.previewMemoryWarn() },
                onPreviewRed: { vm.previewMemoryCritical() },
                onPreviewMeeting: { vm.previewMeeting() }
            )
        }
    }
}

/// Watches the note store itself rather than reading through the view model:
/// notes are born and deleted inside the pane while this counter is on
/// screen, and the view model deliberately does not forward keystroke-driven
/// stores.
private struct NotesCounter: View {
    @ObservedObject var notes: NoteStore

    var body: some View {
        if !notes.notes.isEmpty {
            Text("\(notes.notes.count)")
                .font(.system(size: 10, weight: .medium).monospacedDigit())
                .foregroundStyle(Theme.tertiary)
        }
    }
}

/// Tab switcher.
///
/// Hovering switches tabs, but only after the pointer has stopped: a pointer
/// crossing the rail on its way somewhere else is gone in a few dozen
/// milliseconds, while one that came to choose stays put. The same dwell
/// threshold is what separates "the mouse was flung across the top of the
/// screen" from "the mouse came to the notch" in `PointerWatcher`.
private struct Rail: View {
    @ObservedObject var vm: NotchViewModel
    /// Which icons this rail carries — there are two rails now, one per side.
    let tabs: [NotchViewModel.Tab]

    @State private var hovered: NotchViewModel.Tab?

    /// Long enough to swallow a pass-through, short enough that a deliberate
    /// hover still feels like it answered instantly.
    private let dwell = Duration.milliseconds(150)

    var body: some View {
        VStack(spacing: NotchGeometry.railSpacing) {
            ForEach(tabs) { tab in
                Button {
                    vm.select(tab)
                } label: {
                    Image(systemName: tab.symbol)
                        .font(.system(size: 12, weight: .medium))
                        .frame(width: 30, height: vm.geometry.railIconHeight(forIconCount: vm.railIconCount))
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(fill(for: tab))
                        )
                        .foregroundStyle(vm.tab == tab ? Color.white : Theme.tertiary)
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                        // A render-time transform. Growing the frame instead
                        // would re-lay out the rail on every hover, and layout
                        // that runs on pointer movement is exactly the kind
                        // that shows up as a stutter.
                        .scaleEffect(hovered == tab ? 1.15 : 1)
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside {
                        hovered = tab
                    } else if hovered == tab {
                        hovered = nil
                    }
                }
            }
        }
        .frame(width: 30)
        // Centred in the height an ordinary tab has, then that block pinned to
        // the top of whatever height this tab actually got. On the eight normal
        // tabs the two are the same and nothing moves; on the teleprompter the
        // extra 192 pt goes to the script below, and the icons stay put.
        .frame(height: vm.geometry.standardContentHeight, alignment: .center)
        .frame(maxHeight: .infinity, alignment: .top)
        .animation(Theme.contentAnimation, value: hovered)
        // Moving to another icon cancels the pending switch along with the
        // task, so only the icon actually rested on ever wins.
        .task(id: hovered) {
            guard let hovered, hovered != vm.tab else { return }
            try? await Task.sleep(for: dwell)
            guard !Task.isCancelled else { return }
            vm.select(hovered)
        }
    }

    private func fill(for tab: NotchViewModel.Tab) -> Color {
        if vm.tab == tab { return Theme.surfaceHover }
        return hovered == tab ? Theme.surface : .clear
    }
}
