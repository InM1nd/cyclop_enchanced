# Cyclop

*English · [Русский](README.ru.md)*

The MacBook notch as a working tool. A native SwiftUI/AppKit app: invisible at
rest, and on hover it unfolds downwards into a panel with a player, a shelf for
files, clipboard history, your next meetings — and one-click screen sharing to
a Windows PC or a Google TV.

> Enhanced fork of [akalikbergenov/cyclop](https://github.com/akalikbergenov/cyclop).
> All credit for the original app goes to its author; this fork adds DeskBeam
> screen sharing and other changes on top.

[![build](https://github.com/InM1nd/cyclop_enchanced/actions/workflows/build.yml/badge.svg)](https://github.com/InM1nd/cyclop_enchanced/actions/workflows/build.yml)

![The Cyclop panel](docs/panel.png)

**[Download the latest version](https://github.com/InM1nd/cyclop_enchanced/releases/latest)** —
macOS 15 or newer. The first launch needs one permission granted by hand,
[here is how](#installation).

```
0.0 % CPU at rest  ·  ≈40 MB + 14 MB helper  ·  8 MB bundle  ·  one permission, and only on a button
```

The Music tab shows whatever macOS is playing — a player or a browser tab — read
from macOS itself, with no permissions and nothing to configure in the browser.
How that works is below. (The screenshots here use sample data.)

## What it does

| Tab | What it does |
|---|---|
| **Music** | Artwork, track, artist, a scrubber that seeks, prev / play-pause / next. The source is **anything**: a player, a browser tab, any app macOS itself can see |
| **Shelf** | Drag files into the notch and they stay there until needed; drag a card out and the file goes wherever it is dropped. A click selects a card, ⌘-click selects several, and then the whole group is dragged. A screenshot taken to the clipboard is saved as a file and lands here too — including one taken on an iPhone, if you copy it there |
| **Clipboard** | The last 40 copies; a click puts an entry back on the clipboard |
| **Snippets** | A hand-kept list of what you are tired of retyping: an address, a phone number, an email. Added with a button in the panel, removed with the cross on a card; a click puts the text on the clipboard. The same list lives in `~/Library/Application Support/Cyclop/snippets.json` and can be edited there instead |
| **Calendar** | The next meeting a week ahead: how long until it starts and a button that joins the call — Zoom, Meet, Teams and others. The rest of the meetings as a list |
| **Translate** | Type on the left, the translation appears on the right — by itself, offline, using macOS's own facilities. English goes to Russian, Russian to English; the direction comes from the script the text is written in. macOS does not preinstall language packs, so the first time you have to download one: System Settings → General → Language & Region → "Translation Languages…" |
| **Teleprompter** | A script that scrolls under the camera at a speed you set. The notch is the one place on the screen a teleprompter belongs: reading happens right beside the lens, so on the recording the eyes stay on the camera instead of travelling to a window below it. The panel holds itself open while the text is moving — reading a script means not touching the trackpad |
| **Notes** | Scratch, on the right rail of icons: jot something down, come back, delete it or carry it off through the clipboard. Hovering lands with the caret ready; blank notes sweep themselves out. A note can become a todo list and back |
| **Usage** | Limits for Claude, Codex, Cursor, OpenCode and Antigravity. Each card can be hidden in Settings. Agents running on another machine count too, over SSH (Settings → Usage) |
| **Pomodoro** | Focus and break from the notch; the collapsed island carries the phase colour while a session is running |
| **Memory** | The same pressure graph Activity Monitor draws (green / yellow / red), plus a list of caches that are safe to drop. The notch glows **only on red** — yellow on the graph is ordinary work, especially on 16 GB. An optional RAM-% glow sits in Settings, off by default |
| **Colors** | An eyedropper; the value copies as HEX |
| **Screen (DeskBeam)** | One click shares this Mac's screen to a paired Windows PC or Google TV running [DeskBeam](https://github.com/InM1nd/deskbeam): mirrored, or as a second monitor. System audio, remote mouse and keyboard, shared clipboard. [Details below](#screen-sharing-deskbeam) |

The panel opens when the pointer reaches the notch and collapses when it leaves.
Tabs switch on hover as well — but only if the pointer has come to rest on the
icon: one passing through switches nothing. During a file drag the panel opens by
itself and goes straight to the shelf. The menu bar icon toggles the panel,
opens Settings, starts the idle screen, hides contents, and quits. Tabs on the
rails can be hidden from the full Settings window (Work / Call / Minimal
presets).

Sign in to the **Antigravity** desktop app once to see its quotas in
Cyclop’s **Usage** tab: the 5-hour and weekly limits, as percentage used, for
each model group. While Antigravity is open the numbers come from the app
itself. When it is closed, Cyclop asks Google directly — while the Usage tab is
open, at most every five minutes — with the sign-in Antigravity keeps on your
Mac. Google’s answer can leave out the
Gemini group, so Cyclop shows the last numbers it saw, with their age. If you
previously installed **Cyclop Gemini Usage**, remove it from
`chrome://extensions`.

![The Usage tab: Claude, Codex, Cursor and Antigravity limits](docs/usage.png)

## Focus and memory

**Pomodoro** runs focus and break timers from the notch. While a session is
running the collapsed island carries the phase colour — coral for focus, green
for a break, blue for a long break — so the timer is readable without opening
the panel.

![The Pomodoro tab with a focus session running and the coral rim, plus the collapsed notch in each phase colour](docs/pomodoro.png)

**Memory** shows Activity Monitor's pressure level with swap and free disk, and
a short list of caches that are safe to drop. Items that hold something you
might still want are tagged *Review* and start switched off; nothing is deleted
until you press **Clean Now**.

![The Memory tab: pressure, swap, free disk and the safe-cache cleanup list](docs/memory.png)

## Idle screens, Keep Awake and updates

![Idle screens: the System dashboard for this Mac and an SSH host, and the Radar scope](docs/idle-screens.png)

- **Idle Screens** — a full-screen idle display, started from the eye button in
  the panel header or from the menu bar icon. Styles: **ASCII** (Agents, Matrix,
  Stars, Portrait), generative art (Black Hole, Bioluminescence, Spectral Knot,
  Dendrites, Circuit Board), a **Radar** scope that sweeps over your agent
  usage, and **System** — a btop-style dashboard of per-core CPU, memory, swap,
  disk, network and the busiest processes, for this Mac and for the SSH hosts
  added in Settings → Usage. Style and colour are picked in Settings → Idle Screen.
- **Keep Awake** — Settings → General → *Keep Awake with Lid Closed* keeps the
  Mac running with the lid shut (a single `caffeinate -s`, stopped when Cyclop
  quits), for builds, downloads or a screen shared to a PC or a TV.
- **In-app GitHub auto-updates** — Settings → General → *Check for Updates*
  looks at the latest GitHub release, downloads the image and swaps the app in
  place. Only a build signed with the same certificate is installed; an ad-hoc
  copy is sent to the releases page instead. [Details](#installation).

The full Settings window gathers all of it — Keep Awake with Lid Closed, the
update check, Usage providers with remote SSH hosts, the Idle Screen style and
colour, and the Work / Call / Minimal presets with a switch for every tab.

![The full Settings window: General, Usage, Idle Screen, Modules and Memory glow](docs/settings.png)

## Screen sharing (DeskBeam)

The **DeskBeam** tab (display icon, right rail) streams this Mac to a Windows
PC running [DeskBeam](https://github.com/InM1nd/deskbeam), or opens that PC in a window
here. Pair once with the twelve-character code shown in the panel; after that the
PC's tray agent finds the Mac over Bonjour (`_deskbeam._tcp`) and either is one
click. Every connection is opened from the PC, so the Windows firewall never
prompts, and every one is encrypted and authenticated both ways (Noise,
`NNpsk0_25519_ChaChaPoly_SHA256`). DeskBeam 2.0 or newer is needed on the PC.

![The DeskBeam tab: a connected Windows PC, Mirror / Extend, and the Audio, Control, Match PC and Clipboard switches](docs/deskbeam.png)

- **TV** — a Google TV with [DeskBeam for TV](https://github.com/InM1nd/deskbeam#deskbeam-on-a-tv-android-tv--google-tv)
  works the same way: mirrored or as a second monitor, with the Mac's sound,
  at up to 60 fps. Open DeskBeam on the TV and it becomes where **Share** goes;
  with a PC connected as well, the name at the top of the tab is a menu to pick
  one. Nothing copied on the Mac is ever sent to a TV.
- **Mirror** — the PC shows the selected Mac display.
- **Match PC** — a Mirror option, on by default, for a PC of another shape
  (a 16:9 monitor against a 16:10 MacBook). Cyclop creates a virtual display
  the PC's size and mirrors the Mac's screen onto it, so the PC is filled edge
  to edge at 1:1 pixels: no black bars, nothing cropped or stretched.
- **Extend** — a virtual second monitor sized to the PC; drag windows onto it as
  onto a real one. It exists only while sharing.
- **Video** — ScreenCaptureKit at 60 or 120 fps, encoded in hardware by
  VideoToolbox: HEVC when the viewer can decode it, H.264 otherwise, both in
  low-latency mode.
- **Audio** — the Mac's system sound plays on the PC; the Mac's speakers mute
  automatically for the session and are restored exactly as they were.
- **Control** — optional remote mouse and keyboard from the PC, including
  drags, modifier clicks and scrolling. Needs Accessibility.
- **Clipboard** — plain text copied on either side appears on the other.
  Password-manager copies stay on the Mac.
- **Open PC** — the PC's screen in a window on this Mac, with its sound and your
  mouse and keyboard. ⌘ acts as Ctrl, ⌃ as the Windows key, ⌥ as Alt; ⌃⌘F is
  full screen. The title bar switches monitors and mutes. macOS keeps its own
  shortcuts, such as ⌘Tab and ⌘Space. The PC has to be awake and logged in: UAC
  prompts, the lock screen and windows of administrator apps can't be shown or
  controlled yet. Not at the same time as sharing.

The listener runs from launch but is an idle socket until a PC connects;
capture and encoding run only while a share is live. Mode applies from the next
share; audio, control and clipboard switch live.

## Requirements

- macOS 15 or newer (the Translate tab runs on Translation.framework)
- Swift 6 toolchain (the full Xcode is not needed, Command Line Tools are enough)

The app works on Macs without a notch too: the panel then treats a 180 × 24 pt
area at the top centre of the screen as one.

## Building

```bash
git clone https://github.com/InM1nd/cyclop_enchanced.git
cd cyclop_enchanced
./Scripts/make-signing-cert.sh  # once: local certificate, so macOS keeps permissions across rebuilds
./Scripts/bundle.sh          # swift build + assemble the .app + sign (ad-hoc without the certificate)
swift run CyclopLogicCheck   # glow + Usage grid, no XCTest needed
open build/Cyclop.app
```

The icon is generated in code, with no graphics editor involved:

```bash
swift Scripts/make-icon.swift "$PWD/Resources/AppIcon.icns"
```

## Installation

Open `Cyclop-<version>.dmg` and drag the app into Applications.

The first launch **will not work**: macOS will say the app cannot be verified.
That is expected — the image is ad-hoc signed, without a Developer ID, and not
notarised. It has to be allowed once:

**System Settings → Privacy & Security**, where a line about Cyclop and an
**"Open Anyway"** button will be waiting near the bottom.

Or, if one command is easier:

```bash
xattr -dr com.apple.quarantine /Applications/Cyclop.app
```

In macOS 15 the familiar Control-click route no longer works for this case, so it
is one of those two. The requirement itself only goes away with a paid Apple
Developer ID and notarisation.

Updating works the same way: open the new image and replace the app. Allowing it
again is not necessary. The version is the first line of the menu bar menu.

Releases come often, and a star does not announce them — it is a bookmark, not a
subscription. To hear about updates: the **Watch** button at the top right →
**Custom** → tick **Releases**. Only releases will arrive, no issues or pushes.

### Building the image yourself

```bash
./Scripts/dmg.sh
```

Puts `build/Cyclop-<version>.dmg` next to the app, with an `/Applications`
shortcut inside. The version number comes from `Scripts/version`.

### Cutting a release

```bash
./Scripts/release.sh
```

Builds the image, tags `v<version>` and creates a GitHub release with the `.dmg`
attached. The notes are two parts: a few lines written by hand, kept in
`docs/releases/<version>.md`, followed by the commit list GitHub assembles. The
script refuses to run without the hand-written part — a list of commits answers
"what changed in the code", while whoever arrives is asking "what does this give
me", and no generator turns the first answer into the second.

The number is written in **one place**, `Scripts/version`. From there it goes
into the app's `Info.plist`, into the image name and into the tag, so they cannot
drift apart. The script also refuses to run on a dirty tree, on unpushed commits,
or when the tag already exists.

Built images live on the [releases page](https://github.com/InM1nd/cyclop_enchanced/releases) —
that is the link to hand to people instead of a file.

After that, updates install from **Settings → General → Check for Updates**: the app
downloads the latest release and installs it only if it is signed with the same
certificate (`Scripts/make-signing-cert.sh`). An ad-hoc signed copy just opens the
releases page.

## Permissions

**None** — until you open the calendar or share the screen. The rest of the app
asks for no Automation, no Accessibility, no Screen Recording, and needs nothing
configured in the browser.
The pointer position is read through `NSEvent.mouseLocation`, the clipboard
through the public `NSPasteboard`, Now Playing through a helper (see below).

Calendar access is the only permission Cyclop asks for at launch of a feature.
It is needed by the Calendar tab alone, and the system dialog appears neither at
launch nor when the tab is opened, but on an explicit press of a button on a
screen that explains why. Don't use the calendar and that prompt never appears.

Cleaning system caches on the Memory tab is a second, optional permission: Full
Disk Access. Without it the rest of the list still runs; the pane says so and
offers the Settings button. Notifications for a meeting ten minutes out and for
the end of a pomodoro are the third — macOS asks when the first one is due.

A file put on the shelf from Downloads, Documents or the Desktop is the one thing
macOS asks about separately, and it asks when the shelf is opened, not at launch.
Refusing breaks nothing: the card stays, just without a preview.

DeskBeam needs Screen Recording to share the screen, Local Network to be found
by the PC or the TV, and Accessibility only if remote control is switched on. The
DeskBeam tab says when Screen Recording or Accessibility is missing and offers
the button to grant it.

Permissions would only be needed by the fallback path, if the main one ever stops
working: Automation for Apple Music and Spotify, and Accessibility for the media
keys.

## How it works

**The window.** A single `NSPanel` — borderless, non-activating, one level above
the menu bar, `canJoinAllSpaces`. It is always the same size (that of the
expanded panel) and never changes its frame: only the content animates. That is
what makes the animation smooth without the window geometry jerking about.

**Click-through.** The window frame is 700 × 252 pt at the top centre of the
screen, and most of the time almost all of it is transparent. Returning `nil`
from `hitTest` does not help: the window server has already chosen our window as
the recipient, and `nil` merely discards the event instead of passing it down.
Transparency does not affect routing either. The one thing that works is
`ignoresMouseEvents`, toggled by pointer position: inside the visible panel the
window takes clicks, outside it is completely transparent to events.

**Hover.** The pointer position is sampled on a timer rather than delivered by
event monitors. Monitors are structurally unreliable here: a global one never
sees events delivered to the app's own windows, and a local one only fires while
the app is active — which never happens to an `.accessory` app. Hovering would
then depend on which window happened to be under the pointer. Reading
`NSEvent.mouseLocation` does not depend on event routing and behaves identically
everywhere.

**The cursor.** Its shape is chosen by the window server from cursor regions: the
topmost window that claimed a region under the pointer wins. Claiming nothing
does not mean "leave the cursor alone", it means dropping out of that lookup, and
then the window below decides — over a text editor the panel was handed an
I-beam. Ordinary cursor rects will not do, as AppKit disables them for non-key
windows. So `NotchRootView` keeps an `NSTrackingArea` with `.cursorUpdate` and
`.activeAlways` over exactly its clickable area.

**Hovering over tabs.** The pointer crosses the panel in transit, so "hover
switches" would switch tabs on every crossing of the rail. The difference between
"I want this one" and "just passing" is time: a passing pointer clears an icon in
tens of milliseconds, a choosing one stops. A 150 ms threshold separates the two
cases, and nothing else is needed for it. The icon grows under the pointer via
`scaleEffect` rather than a change of `frame`: a layout that recalculates on
mouse movement reads as a stutter.

A tab that types takes the keyboard immediately — on hover as well. A panel that
shows a field but accepts no keys is worse than a caret dimmed for a second in
someone else's window, and the dwell on the rail already keeps a passing pointer
from arriving here at all. The reverse is still possible: a click into another
app drops the keyboard without touching the tab — what was typed stays, and the
panel is free to collapse. The keyboard comes back with a click on the field,
caught in the window's `sendEvent`: a gesture on `TextEditor` never fires,
because the text view claims mouseDown before SwiftUI does.

**A screenshot from the iPhone.** The Action button on the phone runs a shortcut
of two steps: "Take Screenshot" and "Copy to Clipboard". Continuity carries the
copy to the Mac, and the screenshot lands on the shelf. Not one tap, no cloud, no
shared network: the link is direct, like AirDrop's, and encrypted the same way.

There is no shorter path, and the others were tried. Syncing through Photos would
wait on the cloud. AirDrop cannot be aimed from a shortcut — iOS offers it only
through the share sheet, which costs a choice of device every time. A receiver of
our own on a port worked, but required a shared Wi-Fi and spoke plain HTTP. The
clipboard requires nothing.

It cost one correction in how the clipboard is polled. A copy made on the phone
arrives in two parts: macOS puts the type on the pasteboard the moment the phone
announces the copy, while the picture is still coming over the air. The change
counter has already moved and been marked as seen by then — so a single read
returned nothing, and the screenshot vanished entirely, without an error and
without a trace. An announced but not yet delivered picture is now waited for:
the poll repeats for up to six seconds and stops as soon as the clipboard moves
on, because a copy made meanwhile is the newer intention, and finishing a
superseded transfer would put the wrong thing on the shelf. If the picture never
arrives, the text that lay beside it is recorded instead — otherwise a copy that
merely offered an image would disappear from the history altogether.

**Snippets.** Clipboard history is a queue ordered by recency, and the thing
needed once a week is washed out of it precisely because it is rare. Snippets are
the opposite discipline: a short, permanent list that nothing fills by itself. It
lives in a file:

```json
[
  { "label": "Email", "text": "name@example.com" },
  { "text": "+1 555 000 00 00" }
]
```

`~/Library/Application Support/Cyclop/snippets.json`, where `label` may be left
out. "Show Snippets File" in the menu bar opens it in Finder.

Both sides can add to it: the button in the panel and your hands in the file. A
snippet made in the panel is appended to that same file — but the file is re-read
first. The copy in memory is only as fresh as the last visit to the tab, and
writing over it blind would silently undo whatever was added in an editor
meanwhile. A name without a value means nothing, so only the second field is
required; a row without a name shows itself, which is usually enough for an
address or a phone number.

The file is plain text — ordinary JSON in the user's folder, unencrypted. For an
email and an address that is fine; for anything that should not be left readable,
there is a password manager.

Clicking a snippet overwrites the clipboard, deliberately: what was overwritten
stays in the Clipboard tab one click away, whereas restoring it on a timer would
be guessing when the paste happens, and typing into another app's field directly
would have required Accessibility.

**Notes.** A second column of icons, on the right — and scratch notes open it:
a phone number from a call, half a link, a thought for the next half hour. This
is deliberately not note-taking — no folders, no formatting, no search. It is
the editor window with the unsaved buffer, replaced: jot, return, delete, or
carry it off through the clipboard.

Hovering onto the tab lands with the caret ready, and when there are no notes an
empty one is created on the spot: a welcome screen with a button would be slower
than the window this tab replaces. Blank notes sweep themselves out when the tab
is left — a trail of empty cards is exactly the clutter a scratchpad exists to
avoid. The first line stands in for a title in the list: notes here are too
short-lived to deserve naming as a separate step. Esc hands the keyboard back
and never clears the text — this is the one text in the panel that cannot be
re-derived from anywhere.

Everything is written to `~/Library/Application Support/Cyclop/notes.json` a
moment after the typing pauses, not on every keystroke; unlike the snippets file
it is not meant to be edited by hand, and it is plain text. The right column is
not decoration: the six icons on the left already fill the panel's height, and a
seventh would not fit.

**Hiding contents.** The "Hide Contents" menu bar item covers what the tabs
show with a field of twinkling dots — for a screen-shared call, a stream, or a
café. Enabled as a whole or per section — clipboard, snippets, calendar, notes —
and off by default. A hidden row is not drawn at all: this is no blur, there is
nothing in the frame to recover, and the field covers the whole row rather than
tracing the glyphs — a silhouette would give away the length. The eye on a row
uncovers it for a while, folding the panel covers everything again, and copying
works over the cover — the hidden can be used without being shown. Proposed and
written by the community (#16, PR #17).

**Languages.** Russian and English; macOS picks by the user's preferred language
list. The keys in the tables are the English text, so a string without a
translation stays an English phrase instead of turning into an identifier — which
is also what keeps the app readable when run straight from SwiftPM, where the
`.lproj` folders are not around at all.

Everything the app composes itself follows the chosen language rather than the
system one: those two differ more often than one expects. The weekday in the
meeting list and the language names in the Translate header come from
`Bundle.main.preferredLocalizations`, or a column headed in one language above a
button worded in another would read as a mistake.

Capitalisation is a matter of position, not of language. A label starts with a
capital in both, but the words it starts with may not carry one: English weekday
and month names are proper nouns and come out of a formatter capitalised wherever
they stand, while Russian ones are ordinary words and come out lower-case. So the
capital is applied where the label is built and is not written into the
translations. The countdown is abbreviated on purpose — "in 12 min" rather than a
spelled-out word: the full form does not fit the panel header, and an
abbreviation declines in no language, so plural forms are not needed at all.

An individual app's language can be changed in System Settings → General →
Language & Region → Applications.

**The keyboard.** The panel cannot become key by default: taking focus means
dimming the title of whatever window the user is in and stopping the caret
blinking in their text, which is far too rude for a window one merely hovered.
The Translate tab turns `canBecomeKey` on for as long as it is open;
`.nonactivatingPanel` allows keyboard input without activating the app, so the
editor underneath stays active. The keyboard goes back on Esc, on a tab change,
on a click into another app — which the panel catches as the loss of key status —
and simply when the panel collapses.

The panel does not try to stay open on account of text typed into it: there is
one rule for the whole app — open while the pointer is on it. What was typed
survives, so leaving and coming back is safe at any moment. Pinning was tried
here and removed: it added a second way to close the panel that had to be
remembered separately, and a panel that sometimes disobeys the pointer is worse
than one that always obeys it.

**Translation.** `Translation.framework`, entirely offline. Both languages are
named explicitly: Cyrillic goes out to English, everything else comes in to
Russian. The direction is decided by script rather than by language
identification — a single word is far too short to identify reliably, and
"привет" is regularly detected as Bulgarian. Leaving the source language to the
framework is not an option either: its identifier is a separate asset that is
equally not installed, so auto-detection fails with `unableToIdentifyLanguage`,
and the `translate` that follows never returns at all.

Language packs are not preinstalled in macOS. `prepareTranslation()` is what asks
the system for one, but it shows a window of its own and blocks until answered —
and there is nowhere to show it above the borderless panel of an app that is
never active. So the pair is checked through `LanguageAvailability` first, and if
the pack is missing the panel says so and offers a button into System Settings →
General → Language & Region → "Translation Languages…".

**Notch geometry.** The width is `screen.frame.width` minus
`auxiliaryTopLeftArea` and `auxiliaryTopRightArea`, the height comes from
`safeAreaInsets.top`. On the MacBook Air M4 it was developed on, that is
179 × 32 pt.

**Now Playing.** In macOS 15.4 the `mediaremoted` daemon began answering only
clients it trusts. For an ordinary app that looks like this (checked on 15.7.5
with music playing):

| Call | Answer |
|---|---|
| `MRMediaRemoteGetNowPlayingInfo` | 0 keys |
| `MRMediaRemoteGetNowPlayingApplicationIsPlaying` | `false` |
| `MRMediaRemoteGetNowPlayingApplicationPID` | 0 |
| `kMRMediaRemote…DidChange` notifications, 180 s with track changes | not one |

Claiming the `com.apple.mediaremote.external-access` entitlement is not an option
either: it makes it into the signature, but the process is killed at startup
(SIGKILL, exit 137).

The way around needs neither SIP disabled nor anything set in a browser.
`/usr/bin/perl` is an Apple platform binary (`Platform identifier=16`) that the
daemon trusts, and it is signed without library validation, meaning it can load a
foreign library. `Sources/CyclopMediaHelper/helper.m` compiles into
`libcyclopmedia.dylib`, is loaded into perl through `DynaLoader` and from there
receives the daemon's full answer:

```
$ perl -e 'use DynaLoader; DynaLoader::dl_load_file($ARGV[0], 0x01); sleep 4' libcyclopmedia.dylib
14 keys: Title=Sen, Artist=Yerbol Narimanuly, Album=Sen,
         Duration=202.39, ElapsedTime=131.23, ArtworkData=<10681 bytes JPEG>
```

The helper prints one line of JSON per change and takes commands on stdin;
`NowPlayingFeed` reads its stdout. Play/pause, next/prev and seeking go the same
way (`MRMediaRemoteSendCommand`, `MRMediaRemoteSetElapsedTime`). The helper exits
as soon as its stdin closes, so it cannot outlive the app.

This works for any source macOS itself can see: a player, a browser tab,
anything. The source name comes from the pid of the session's owner.

**The fallback.** If the helper fails to start three times in a row (perl
removed, the daemon closed to platform binaries too), `MediaController` switches
to scripting Apple Music and Spotify over AppleScript — and then, and only then,
the system asks for Automation.

**The cost of sitting still.** At rest the app does nothing, and that is
measurable: with the pointer still and the panel collapsed it sits at 0.0 % CPU,
and a sampling profiler shows the whole process asleep in `mach_msg2_trap`. The
fractions of a percent appear only while the pointer travels near the top edge
or the panel is open — the price of interaction, not of idling.

That comes from a rule rather than a trick: a timer runs only while somebody can
see what it produces. Pointer sampling requires place and motion both: 60 Hz
only while the pointer has moved recently near the top edge or on the open
panel; one that has stood still for three seconds drops sampling to 8 Hz
wherever it stands. Place alone was not enough — a cursor parked in the menu
bar, which lies entirely inside the warm band, used to hold full rate forever.
Movement is noticed on the next idle tick, 125 ms at worst, less than the dwell
a hover has to survive anyway. A sleeping display stops sampling entirely.

The track-position ticker runs only while the panel is open: the position is
derivable at any moment from an anchor of where it stood and when, and moving a
bar inside a closed panel — four wake-ups a second for as long as anything
plays — is painting for nobody. The calendar timer lives only while the panel is
open; changes to the meetings themselves arrive through `EKEventStoreChanged`
regardless. Store updates do not repaint a collapsed panel at all. Clipboard
polling reads one change counter twice a second, and image data is not touched
while screenshot saving is off — it used to be encoded to PNG in full and thrown
away. Every timer carries a tolerance so the system can coalesce wake-ups. And
no leaks: `leaks` against the live process finds zero.

## Limitations

- Now Playing rests on a private framework and on `/usr/bin/perl` remaining a
  platform binary without library validation. Apple can close this in any update
  — the Music and Spotify fallback takes over then. For the same reason the app
  is unfit for the App Store.
- Apple has deprecated the scripting runtimes (perl among them) and will remove
  them from the system one day. The helper survives exactly until that moment.
- The shelf references files rather than copying them: move the original and the
  card disappears on the next launch. The exception is clipboard screenshots,
  which are saved into `~/Pictures/Cyclop` and are never deleted automatically,
  even when the card leaves the shelf. Only the user clears that folder: the
  “Clear Screenshots Folder” menu bar item sends its contents to the Trash —
  a hand too, not a schedule.
- Entries typed `org.nspasteboard.ConcealedType` (password managers) never enter
  the clipboard history.
- The join button appears only if the call link is in the event itself — in the
  location field, the notes or the URL. Meet, Zoom, Teams, Webex, Whereby, Jitsi,
  Telemost and Discord are recognised.
- A screenshot from the iPhone arrives through Universal Clipboard, so it needs
  what that needs: one Apple ID, Bluetooth and Wi-Fi on, Handoff enabled and the
  devices near each other. And it overwrites the clipboard on the Mac — what was
  overwritten stays in the Clipboard tab one click away.
- macOS does not preinstall translation languages — the first time, the pack has
  to be downloaded through System Settings; the panel says so and opens the right
  screen.

## Layout

```
Sources/CyclopLogic            glow policy and the Usage grid — tested
Sources/Cyclop
├── main.swift                 entry point, .accessory
├── App/
│   ├── AppDelegate.swift      menu bar icon, launch at login
│   └── Strings.swift          string lookup, current language
├── Notch/
│   ├── NotchGeometry.swift    notch size and every rect derived from it
│   ├── NotchPanel.swift       the NSPanel above the menu bar
│   ├── NotchRootView.swift    panel hit-testing + drag & drop destination
│   ├── PointerWatcher.swift   pointer sampling: hover and click-through
│   └── NotchController.swift  window assembly, opening and closing
├── Model/NotchViewModel.swift
├── Services/
│   ├── MediaController.swift  picks the Now Playing source
│   ├── NowPlayingFeed.swift   runs the helper in perl, parses its stdout
│   ├── PlayerBridge.swift     fallback: AppleScript + media keys
│   ├── ShelfStore.swift
│   ├── ClipboardStore.swift
│   ├── ScreenshotVault.swift  clipboard screenshots onto disk
│   ├── SnippetStore.swift     snippets: reading and writing snippets.json
│   ├── NoteStore.swift        scratch notes: notes.json
│   ├── PrivacyMode.swift      hiding contents: sections and reveals
│   ├── Translator.swift       Translation.framework, direction by script
│   ├── CalendarStore.swift    EventKit: next meetings and the call link
│   └── DeskBeam/              screen sharing and Open PC: server, capture, input, PC window
└── UI/                        NotchShape, tab panes, theme

Sources/CyclopMediaHelper
└── helper.m                   dylib for /usr/bin/perl: MediaRemote -> JSON
```

## Thanks

The app is free — no subscriptions, no ads, no data collection. Cyclop was
created by [@akalikbergenov](https://github.com/akalikbergenov); this fork
builds on [the original](https://github.com/akalikbergenov/cyclop).

Thanks also to everyone who helped shape the original app in its first days:
[@DontTrustMexD](https://github.com/DontTrustMexD),
[@a58becde](https://github.com/a58becde),
[@ispy4you](https://github.com/ispy4you),
[@iFuzYs](https://github.com/iFuzYs),
[@zhd-dm](https://github.com/zhd-dm),
[@komekovars](https://github.com/komekovars),
[@superkai-sdk1](https://github.com/superkai-sdk1),
[@Ariet2003](https://github.com/Ariet2003).

## Licence

MIT
