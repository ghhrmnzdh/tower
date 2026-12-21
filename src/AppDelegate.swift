// Tower — app delegate: status item, popover, daemon supervision, quit flow.

import AppKit
import Combine
import CoreText
import IOKit
import SwiftUI

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    let model = TowerModel()
    var statusItem: NSStatusItem!
    var popover = NSPopover()
    /// What the status button currently shows. Assigning a title or tooltip
    /// re-lays-out the menu bar item even when the value is identical, so the
    /// poll only touches what actually changed.
    private var shownBadge: [String]?          // nil until first applied
    private var shownStill: StillIconKey?
    var pollTimer: Timer?
    /// App-lifetime App Nap exemption. As an accessory app with no window, Tower
    /// is a prime App Nap target, and a napped 1s pollTimer is throttled for
    /// minutes — the daemon's event ring then fires as a batch of stale "finished
    /// its turn" notifications when the app next gets CPU. `.userInitiatedAllowing-
    /// IdleSystemSleep` disables App Nap WITHOUT taking a system/display-sleep
    /// assertion, so idle sleep still works and keep-awake stays a separate,
    /// opt-in feature. Held for the process lifetime; never ended.
    var pollActivity: NSObjectProtocol?
    /// ~15fps clock, live only for a short burst after the radar's state changes.
    var animTimer: Timer?
    var daemon: Process?
    var confirmedQuit = false
    // Crash-resilience watchdog: if the daemon dies unexpectedly (kill -9, panic)
    // while we're running, sessions pinned to its proxy break until it's back. We
    // respawn it — single-instance flock makes an extra spawn harmless, and the
    // daemon rewrites settings.json on startup so new sessions heal too. The only
    // intentional daemon exit is a full app quit (confirmedQuit), which we skip.
    var daemonDeadSince: Date?
    var lastRespawn: Date?
    lazy var dashboard = DashboardWindowController(model: model)
    private var dangerPin: AnyCancellable?
    lazy var notifier = Notifier(model: model)

    /// A menu-bar app has no menu bar of its own, so without a main menu the
    /// dashboard ignored ⌘W and its text fields ignored ⌘C/⌘V. This menu is never
    /// shown (an accessory app owns no menu bar); it only carries the standard key
    /// equivalents to the key window. There is deliberately no Quit (⌘Q): quitting
    /// turns the guard off, which is double-confirmed from the popover only.
    static func keyMenu() -> NSMenu {
        func item(_ title: String, _ action: Selector, _ key: String,
                  _ mods: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
            i.keyEquivalentModifierMask = mods
            return i
        }
        func sub(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let m = NSMenu(title: title)
            items.forEach(m.addItem)
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            top.submenu = m
            return top
        }
        let main = NSMenu()
        main.addItem(sub("Tower", []))
        main.addItem(sub("Edit", [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", [.command, .shift]),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
        ]))
        main.addItem(sub("Window", [
            item("Close Window", #selector(NSWindow.performClose(_:)), "w"),
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
        ]))
        return main
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        registerBundledFonts()                  // JetBrains Mono, before any UI
        UserDefaults.standard.register(defaults: PopPref.defaults)
        NSApp.setActivationPolicy(.accessory)   // menubar agent, no dock icon
        NSApp.mainMenu = Self.keyMenu()         // ⌘W, ⌘M and the edit keys, for the dashboard

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.action = #selector(togglePopover)
        statusItem.button?.target = self
        statusItem.button?.contentTintColor = nil   // the radar carries its own colors
        updateIcon()

        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        // Let SwiftUI's own layout size drive the popover. `.preferredContentSize`
        // makes the hosting controller publish its fitting size (and keep
        // republishing it as the content reflows), which NSPopover observes and —
        // because `animates` is true — smoothly resizes to. Without it the popover
        // is measured once from a stale/zero size: at launch the short "Starting…"
        // view is mis-sized and floats detached from the menu bar, and when the
        // daemon comes alive and the real content appears the window can't grow to
        // fit. The width is a constant (popoverWidth), so only the height animates.
        let host = NSHostingController(rootView: PopoverView(model: model))
        host.sizingOptions = [.preferredContentSize]
        popover.contentViewController = host

        // A switch-off asked from the popover is confirmed in two alerts hosted
        // by the popover. A transient popover closes when focus moves to an
        // alert, taking the next stage with it, so it is pinned open from the
        // first alert until the last one is answered.
        dangerPin = Publishers.CombineLatest3(model.$danger1, model.$danger2, model.$dangerStaging)
            .receive(on: RunLoop.main)
            .sink { [weak self] d1, d2, staging in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let pinned = d1?.surface == .popover || d2?.surface == .popover
                        || staging != nil
                    let want: NSPopover.Behavior = pinned ? .applicationDefined : .transient
                    if self.popover.behavior != want { self.popover.behavior = want }
                }
            }

        launchDaemonIfNeeded()
        model.start()

        // Keep the 1s poll firing even while inactive: without this, App Nap
        // throttles the timer for minutes and the daemon's event backlog fires
        // as stale notifications on resume. Allows idle system sleep (see property).
        pollActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Poll daemon state every second for live agent status and timely notifications")

        // Poll daemon state once a second: refresh the icon, fire notifications,
        // and start/stop the smooth animation clock as the radar state changes.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshAnimClock()     // first, so the icon knows if it's live
                self.updateIcon()
                self.notifier.process()
                self.superviseDaemon()
            }
        }
    }

    /// Respawn the daemon if it has been unexpectedly dead for >10s (throttled to
    /// once / 30s). Never fires during an intentional app quit.
    private func superviseDaemon() {
        if confirmedQuit { return }
        if model.alive {
            daemonDeadSince = nil
            return
        }
        let now = Date()
        if daemonDeadSince == nil {
            daemonDeadSince = now
            // Fail-safe: a lid-closed hold is a kernel flag that outlives the
            // daemon. With nobody left to release it, a closed lid could never
            // sleep the Mac — restore lid sleep now; a live daemon re-takes it
            // on its next tick if an agent is still working.
            LidSleep.restore()
        }
        guard now.timeIntervalSince(daemonDeadSince ?? now) > 10 else { return }
        if let last = lastRespawn, now.timeIntervalSince(last) < 30 { return }
        lastRespawn = now
        launchDaemonIfNeeded()
    }

    /// How long the bar's radar moves after its state changes, before it settles
    /// on that state's still frame.
    static let menubarMotionS: TimeInterval = 12
    private var motionState: RadarState?
    private var motionSince = Date.distantPast

    /// Motion = state change: the bar's radar animates for a short burst when its
    /// state changes, then holds that state's still frame — the ring's colour
    /// and dash already say clear / held / unguarded. It never animates for a
    /// state that simply lasts, however long it lasts. On macOS 26+ every
    /// `button.image` assignment makes AppKit snapshot the whole status item on
    /// the CPU (`NSStatusItem _updateReplicants` → `cacheDisplayInRect`) for the
    /// out-of-process menu bar. Our own render is ~1% of that. A 15fps loop that
    /// "agents working" kept alive all day therefore pinned the app at 30–45% CPU.
    /// Long-lived states (agents at work, an hours-long offline hold, keep-awake)
    /// must never keep this clock running. The popover and dashboard radars still
    /// move while they're on screen.
    private func radarShouldAnimate() -> Bool {
        let state = model.radarState
        if state != motionState { motionState = state; motionSince = Date() }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion { return false }
        if state == .off { return false }
        return Date().timeIntervalSince(motionSince) < Self.menubarMotionS
    }

    private func refreshAnimClock() {
        let want = radarShouldAnimate()
        if want, animTimer == nil {
            // 15fps for at most `menubarMotionS`. Each frame costs a SwiftUI
            // ImageRenderer pass plus an AppKit snapshot of the status item.
            let t = Timer(timeInterval: 1.0 / 15.0, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tickIcon() }
            }
            RunLoop.main.add(t, forMode: .common)   // keep ticking during menu tracking
            animTimer = t
        } else if !want, animTimer != nil {
            animTimer?.invalidate()
            animTimer = nil
        }
    }

    func openDashboard(tab: DashboardTab) {
        popover.performClose(nil)
        dashboard.open(tab: tab)
    }

    // ---- Menubar icon ---- //
    // The Tower radar (see StatusIcon.swift). Badge text: needs-you count, then
    // optional usage %.

    /// One animation frame (~15fps, only during a state-change burst): repaint the
    /// radar and nothing else. The badge, tooltip and title belong to the 1 Hz
    /// poll — re-assigning them every frame re-laid-out the menu bar item 30×/s.
    private func tickIcon() {
        guard let button = statusItem.button else { return }
        // A bar nobody can see (a full-screen app, a sleeping or locked display)
        // needs no frames; the next visible tick resumes at the live phase.
        if let w = button.window, !w.occlusionState.contains(.visible) { return }
        let icon = menubarIcon(for: model, phase: Date().timeIntervalSinceReferenceDate)
        button.image = icon.image
        button.image?.accessibilityDescription = icon.describe
    }

    /// The 1 Hz refresh: radar, tooltip, badge — each assigned only on change.
    func updateIcon() {
        guard let button = statusItem.button else { return }
        let describe: String
        if animTimer != nil {
            // Live: tickIcon owns the frames; paint this one too so a state
            // change lands within the poll even if the bar was just occluded.
            let icon = menubarIcon(for: model, phase: Date().timeIntervalSinceReferenceDate)
            button.image = icon.image
            button.image?.accessibilityDescription = icon.describe
            describe = icon.describe
            shownStill = nil
        } else {
            // Still: the legible frame the popover shows when its radar is paused
            // (phase 0) — the quiet state is completely still, and the same frame
            // is only rendered again when something it depends on changes.
            let key = StillIconKey(model: model)
            if key != shownStill || button.image == nil {
                let icon = menubarIcon(for: model, phase: 0)
                button.image = icon.image
                button.image?.accessibilityDescription = icon.describe
                shownStill = key
            }
            describe = menubarDescription(for: model)
        }
        let tip = "Tower — \(describe)"
        if button.toolTip != tip { button.toolTip = tip }

        // Freeze the button's WIDTH while the popover is open. The status item is
        // variableLength, so changing the badge text (needs-you count / usage %)
        // or toggling imagePosition RESIZES the button. The open popover is
        // anchored to this exact button (`show(relativeTo: b.bounds, of: b)`), so
        // resizing it moves the anchor out from under the popover — AppKit then
        // repositions the window and re-lays the hosted SwiftUI content, and that
        // reflow is what shoved/clipped the popover's middle every time the agent
        // count changed (e.g. dismissing an agent). The radar image is fixed-size
        // so it's safe to keep animating; only the badge is deferred, and it
        // catches up on the next poll once the popover closes.
        guard !popover.isShown else { return }

        // Badge: the urgent count as a filled notification pill (red when
        // something failed, orange for an approval / question), then the plan %
        // beside a tiny live ring. The ONLY count the bar may show is what
        // actually needs you — never a running/working count, never a finished
        // turn — and even that is user-toggleable.
        let urgent = UserDefaults.standard.bool(forKey: PopPref.needsBadge) ? model.urgentCount : 0
        let failed = model.anyFailed
        let mode = UserDefaults.standard.string(forKey: "menubarMode") ?? "session"
        // Several accounts: one monogram + number per account (Settings →
        // Accounts → Menu bar shows) instead of the single plan %.
        let multi = model.multiAccount
        let acctMode = UserDefaults.standard.string(forKey: PopPref.menubarAccounts) ?? "week"
        let accts: [MenubarBadge.Account] = multi ? model.accounts.compactMap { a in
            model.accountPct(a, mode: acctMode).map {
                MenubarBadge.Account(letter: a.monogram, tone: AccountPalette.nsColor(a.slot),
                                     pct: $0, name: a.displayName)
            }
        } : []
        let pct = multi ? nil : model.planPct(mode: mode)
        let badge = [urgent > 0 ? "\(urgent)\(failed ? "!" : "")" : "",
                     pct.map { "\($0)|\(levelNSColor($0).description)" } ?? "",
                     accts.map { "\($0.letter)\($0.slotKey)\($0.pct)|\(levelNSColor($0.pct).description)" }
                        .joined(separator: ",")]
        guard badge != shownBadge else { return }
        shownBadge = badge
        if urgent == 0 && pct == nil && accts.isEmpty {
            button.attributedTitle = NSAttributedString(string: "")
            button.title = ""
            button.imagePosition = .imageOnly
        } else {
            button.attributedTitle = MenubarBadge.title(urgent: urgent, failed: failed, pct: pct,
                                                        accounts: accts)
            button.imagePosition = .imageLeading
        }
    }

    // ---- Daemon supervision ---- //
    func launchDaemonIfNeeded() {
        // The daemon is single-instance (flock), so an extra spawn is harmless —
        // it just exits. We always try; whoever wins owns the lock.
        guard let res = Bundle.main.resourcePath else { return }
        let script = res + "/towerd.py"
        guard FileManager.default.fileExists(atPath: script) else {
            alert("Missing daemon", "towerd.py was not found in the app bundle.")
            return
        }
        let py = firstExisting([
            "/opt/homebrew/bin/python3", "/usr/local/bin/python3",
            "/Library/Frameworks/Python.framework/Versions/Current/bin/python3",
            "/usr/bin/python3",
        ]) ?? "/usr/bin/python3"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: py)
        p.arguments = [script]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run(); daemon = p } catch {
            alert("Couldn't start guard", "Failed to launch python3:\n\(error.localizedDescription)")
        }
    }

    func firstExisting(_ paths: [String]) -> String? {
        paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // ---- Popover ---- //
    @objc func togglePopover() {
        if popover.isShown { popover.performClose(nil); return }
        guard let b = statusItem.button else { return }
        notifier.lastPopoverOpen = Date()
        // The closed popover doesn't follow the model (TowerModel.popoverVisible),
        // so wake it first. show() lays the content out synchronously, so it opens
        // at its up-to-date size — no stale-height open followed by a resize.
        model.reveal { model.popoverVisible = true }
        model.send(["cmd": "planstale"])   // refetch /usage only if the reading is stale
        // Standard status-item anchor: hang off the bottom edge of the button.
        // (The popover itself is height-capped in PopoverView so it can never
        // grow taller than the screen and get shoved out of place / clipped.)
        popover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func popoverDidClose(_ notification: Notification) {
        model.popoverVisible = false    // pauses its motion; stops following polls
    }

    // ---- Terminal dashboard (the popover's footer item) ---- //
    // Hand the bundled .command to LaunchServices and let Terminal run it.
    // Deliberately NOT an AppleScript `tell application "Terminal"` — that is an
    // Apple Event, and would make macOS ask for Automation permission the first
    // time. `open` asks for nothing. (See the "never trip a permission prompt"
    // invariant in CLAUDE.md.)
    @objc func openTerminalDashboard() {
        popover.performClose(nil)
        guard let cmd = Bundle.main.url(forResource: "Tower Terminal", withExtension: "command") else { return }
        NSWorkspace.shared.open(cmd)
    }

    // ---- Quit (Cmd-Q, or the popover button) ---- //
    func applicationWillTerminate(_ note: Notification) {
        LidSleep.restore()      // the daemon releases too; this covers its death
    }

    @objc func confirmQuit() { NSApp.terminate(nil) }

    /// Register the bundled JetBrains Mono faces (Resources/Fonts/*.ttf) with the
    /// process font manager so `Font.custom("JetBrainsMono-…")` resolves. Scoped
    /// to this process — never touches the user's installed fonts. Idempotent
    /// enough for a single launch; a duplicate-registration error is harmless.
    private func registerBundledFonts() {
        guard let dir = Bundle.main.url(forResource: "Fonts", withExtension: nil),
              let ttfs = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: nil)
        else { return }
        for url in ttfs where url.pathExtension.lowercased() == "ttf" {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if confirmedQuit { return .terminateNow }
        popover.performClose(nil)

        // Quitting removes routing → Claude connects directly, UNGUARDED. This
        // is a dangerous action, so we double-confirm and call out any agents
        // that are working right now (they'd send unguarded requests at once).
        let working = model.agentsWorking
        let pinned = model.proxyPinnedCount
        var clauses = ""
        if working > 0 {
            clauses += "\n\n⚠︎ \(working) Claude agent\(working == 1 ? " is" : "s are") "
                + "working right now and will immediately send requests with no "
                + "location guard."
        }
        if pinned > 0 {
            clauses += "\n\n⚠︎ \(pinned) open chat\(pinned == 1 ? "" : "s") route through "
                + "Tower now. They keep working, but go DIRECT with no guard "
                + "until you reopen Tower."
        }
        let agentClause = clauses
        let a = NSAlert()
        a.messageText = "Quit Tower and turn off the guard?"
        a.informativeText = "Quitting removes routing from settings.json — "
            + "Claude Code goes back to a DIRECT connection with no country "
            + "guard at all." + agentClause
        a.alertStyle = .critical
        a.addButton(withTitle: "Continue…")
        a.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard a.runModal() == .alertFirstButtonReturn else { return .terminateCancel }

        // Final confirmation — deliberately a second, distinct step.
        let b = NSAlert()
        b.messageText = "Are you absolutely sure?"
        b.informativeText = "This disables Claude Code's location protection "
            + "entirely until you reopen Tower." + agentClause
        b.alertStyle = .critical
        b.addButton(withTitle: "Quit & Disable Guard")
        b.addButton(withTitle: "Keep the Guard On")
        NSApp.activate(ignoringOtherApps: true)
        guard b.runModal() == .alertFirstButtonReturn else { return .terminateCancel }

        // Tell the daemon to quit → it removes routing and exits cleanly.
        confirmedQuit = true
        model.send(["cmd": "quit"])
        // Give the daemon a moment to route_off before we go.
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.2) {
            DispatchQueue.main.async { NSApp.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

    func alert(_ title: String, _ msg: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = msg
        a.alertStyle = .critical
        a.runModal()
    }
}

/// Sleep-on-lid-close, restored from the app side (the daemon owns turning it
/// off). IOPMrootDomain's kPMSetClamshellSleepState needs no privileges — the
/// same call the daemon makes — so the fail-safe never prompts.
enum LidSleep {
    static func restore() {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault,
                                              IOServiceMatching("IOPMrootDomain"))
        guard svc != 0 else { return }
        defer { IOObjectRelease(svc) }
        var conn: io_connect_t = 0
        guard IOServiceOpen(svc, mach_task_self_, 0, &conn) == KERN_SUCCESS else { return }
        defer { IOServiceClose(conn) }
        var enable: UInt64 = 0          // 0 = clamshell sleep NOT disabled
        _ = IOConnectCallScalarMethod(conn, 12 /* kPMSetClamshellSleepState */,
                                      &enable, 1, nil, nil)
    }
}
