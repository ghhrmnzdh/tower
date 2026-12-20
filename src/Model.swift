// Tower — model layer: paths, state.json decodables, the polling model,
// and small formatting helpers shared by every view.

import AppKit
import SwiftUI
import Combine

// --------------------------------------------------------------------------- //
// Paths (mirror towerd.py)
// --------------------------------------------------------------------------- //
enum Paths {
    static let home = FileManager.default.homeDirectoryForCurrentUser
    static let dir = home.appendingPathComponent(".tower")
    static let state = dir.appendingPathComponent("state.json")
    static let cmd = dir.appendingPathComponent("cmd")
}

// --------------------------------------------------------------------------- //
// Decodable model — matches build_state() in towerd.py
// --------------------------------------------------------------------------- //
struct GLocation: Decodable {
    var status: String?
    var ip: String?
    var city: String?
    var region: String?
    var country_name: String?
    var country_cc: String?
    var in_target: Bool?
    var isp: String?
    var error: String?
}

struct GGuard: Decodable {
    var target_cc: String?
    var enforce: Bool?
    var block_all: Bool?
    var allowed: Int?
    var blocked: Int?
    var proxy_port: Int?
    var proxy_up: Bool?
    var claude_allowed: Bool?   // fail-closed gate: is a Claude request permitted?
    var net_ok: Bool?           // usable path to Anthropic right now?
    var pending: Bool?          // a Claude request is held/retrying on the guard
    var holding: Int?           // Claude requests parked in-proxy right now
}

struct GRouting: Decodable { var installed: Bool?; var intended: Bool? }
/// Claude Desktop / Claude on the web — fenced per app through the guard.
struct GApps: Decodable {
    struct Desktop: Decodable {
        var installed: Bool?; var running: Bool?; var guarded: Bool?; var pid: Int?
        var fence: Bool?        // Codex only: the opt-in OpenAI-host fence is on
    }
    struct Web: Decodable { var available: Bool?; var browser: String?; var running: Bool?; var guarded: Bool? }
    var desktop: Desktop?
    var web: Web?
    /// The Codex desktop app (inside ChatGPT.app) — a launcher, like Desktop.
    var codex: Desktop?
}

struct GKeepawake: Decodable {
    var on: Bool?; var mode: String?
    /// Held awake right now (vs. armed and standing by), and why / why not:
    /// working | grace | standby | off.
    var holding: Bool?; var reason: String?; var grace_left: Int?
}
struct GSettings: Decodable { var theme: String?; var country: String?; var plan_week_tokens: Int?; var plan_enabled: Bool? }

struct GSession: Decodable {
    var tokens: Int?; var input: Int?; var output: Int?; var cache: Int?
    var cost: Double?; var msgs: Int?; var since: Double?
}
struct GBucket: Decodable {
    var tokens: Int?; var cost: Double?
    /// The week only: when it began, and why — "plan" (your weekly reset) or
    /// "calendar" (Monday, until the plan has been read).
    var since: Double?; var basis: String?
}

/// "since Tue 10:30" — where the week began, for its tile.
func weekSincePhrase(_ b: GBucket?) -> String? {
    guard let t = b?.since else { return nil }
    let f = DateFormatter()
    f.dateFormat = b?.basis == "plan" ? "EEE HH:mm" : "EEE"
    return (b?.basis == "plan" ? "since your reset " : "since ") + f.string(from: Date(timeIntervalSince1970: t))
}
struct GPace: Decodable {
    var tokens_per_active_hr: Int?; var active_hrs: Int?
    var projected_week_tokens: Int?; var projected_week_cost: Double?
    var live_tpm: Int?
}
struct GHeadroom: Decodable { var used_week_tokens: Int?; var plan_week_tokens: Int?; var pct: Double? }
struct GModel: Decodable, Identifiable {
    var model: String; var tokens: Int; var cost: Double; var pct: Double
    var id: String { model }
}
struct GDay: Decodable, Identifiable {
    var day: String; var tokens: Int; var cost: Double
    var id: String { day }
}
struct GUsage: Decodable {
    var session: GSession?
    var today: GBucket?
    var week: GBucket?
    var pace: GPace?
    var headroom: GHeadroom?
    var byModel: [GModel]?
    var series: [GDay]?
}

// Real plan usage — mirrors `claude -p /usage` (Settings → Usage page).
struct GPlanBucket: Decodable {
    var pct: Int?
    var resets: String?
    var resets_at: Double?

    /// Live relative reset time, no timezone, never rounded down a whole unit:
    /// "in 42m", "in 2h 14m", "in 37h 5m" (anything under 48h counts hours and
    /// minutes), "in 3d 4h". Falls back to the raw stamp with the "(timezone)" trimmed off.
    /// The countdown without its "in" — "2h", "6d 14h" — for tight rows.
    var resetShort: String? {
        resetDisplay.map { $0.hasPrefix("in ") ? String($0.dropFirst(3)) : $0 }
    }
    var resetDisplay: String? {
        if let at = resets_at { return resetPhrase(at - Date().timeIntervalSince1970) }
        guard let r = resets, !r.isEmpty else { return nil }
        return r.replacingOccurrences(of: #"\s*\([^)]*\)\s*$"#, with: "",
                                      options: .regularExpression)
    }
}
/// Seconds until a reset, in the unit a person would say it in.
func resetPhrase(_ secs: Double) -> String {
    if secs <= 30 { return "now" }
    let m = Int((secs / 60).rounded(.up))          // whole minutes, never short
    if m < 60 { return "in \(m)m" }
    let h = m / 60
    if h < 48 { return m % 60 == 0 ? "in \(h)h" : "in \(h)h \(m % 60)m" }
    let d = h / 24, rh = h % 24
    return rh == 0 ? "in \(d)d" : "in \(d)d \(rh)h"
}

/// The reset moment itself, for tooltips — "Mon 10:30 AM".
func resetClock(_ at: Double) -> String {
    let f = DateFormatter()
    f.setLocalizedDateFormatFromTemplate("EEE j:mm")
    return f.string(from: Date(timeIntervalSince1970: at))
}

struct GLast24h: Decodable { var requests: Int?; var sessions: Int? }
/// Claude's own "what's contributing to your limits usage?" report, per window
/// (24h / 7d): approximate, this machine only, shares overlap.
struct GUsageTip: Decodable, Identifiable {
    var pct: Int?; var text: String?; var hint: String?
    var id: String { text ?? "\(pct ?? 0)" }
}
struct GUsageTop: Decodable, Identifiable {
    var name: String?; var pct: Int?
    var id: String { name ?? "?" }
}
struct GUsageWindow: Decodable {
    var requests: Int?; var sessions: Int?
    var tips: [GUsageTip]?
    var top: [String: [GUsageTop]]?
}
struct GPlan: Decodable {
    var ok: Bool?
    var updated: Double?
    var stale: Bool?
    var refreshing: Bool?
    var disabled: Bool?
    var gated: Bool?            // /usage withheld: guard not passing
    var gate_reason: String?   // "net" | "geo"
    var error: String?
    var session: GPlanBucket?
    var week: GPlanBucket?
    var fable: GPlanBucket?
    var last24h: GLast24h?
    var billing: String?           // "subscription" | "API key" | …
    var windows: [String: GUsageWindow]?
}

// Live traffic feed events (published by the daemon, deque of 50).
struct GEvent: Decodable {
    var t: String?; var host: String?; var kind: String?; var action: String?
}

struct GProcs: Decodable { var daemon_pid: Int?; var keepawake_pid: Int? }

// ---- Network health (daemon `net` key) — all optional so the app runs
// against an older daemon that doesn't publish it yet. ---- //
struct GNetSample: Decodable {
    var t: Double?; var internet_ms: Double?; var api_ms: Double?
}
struct GSpeedtest: Decodable {
    var running: Bool?; var progress: Double?; var mbps_down: Double?
    var ms: Double?; var bytes: Int?; var at: Double?; var error: String?
    var cooldown_until: Double?
}
struct GNet: Decodable {
    var status: String?          // checking|online|degraded|offline|api_issue|captive
    var raw_status: String?
    var reason: String?
    var internet_ms: Double?
    var api_ms: Double?
    var api_error: String?
    var last_change: Double?
    var checked: Double?
    var history: [GNetSample]?
    var speedtest: GSpeedtest?
}

enum NetStatus: String {
    case checking, online, degraded, offline, apiIssue = "api_issue", captive
    case unknown
    init(raw: String?) { self = NetStatus(rawValue: raw ?? "") ?? .unknown }
}

// ---- Agent monitoring (daemon `agents` key) ---- //
struct GTicks: Decodable {
    var tools_done: Int?; var files: Int?; var errors: Int?; var subagents: Int?
}
struct GHealth: Decodable { var level: String?; var reasons: [String]? }
struct GPendingTool: Decodable { var name: String?; var detail: String?; var since: Double? }
/// A subagent running inside a session (from SubagentStart/Stop hooks).
struct GSubagent: Decodable, Identifiable {
    var agent_id: String?
    var type: String?            // "Explore", "general-purpose", …
    var status: String?          // working|done
    var activity: String?
    var result: String?
    var since: Double?
    var started: Double?
    var desc: String?            // the brief the parent gave it ("Find hook installers")
    var tools: Int?
    var id: String { agent_id ?? "\(since ?? 0)" }
    var working: Bool { status == "working" }
    var typeName: String { (type?.isEmpty == false ? type : nil) ?? "subagent" }
    /// What it's doing now (working) or what it came back with (done).
    var now: String { working ? (activity ?? "working…") : (result ?? "done") }
    /// Run time: live while working, frozen at the stop once done.
    var elapsed: String {
        guard let t0 = started ?? since else { return "" }
        let end = working ? Date().timeIntervalSince1970 : (since ?? t0)
        return durString(end - t0)
    }
    var line: String { "↳ \(typeName) · \(now)" }
}

struct GAgentSession: Decodable, Identifiable {
    var session_id: String?
    var pid: Int?
    var kind: String?            // interactive|background|infra
    var model: String?
    var model_family: String?    // fable|opus|sonnet|haiku|other
    var effort: String?          // low|medium|high|xhigh|max (nil = unknown)
    var context: String?         // context-window tag, e.g. "1M" (nil = default)
    var project_name: String?
    var cwd: String?
    var git_root: String?
    var git_branch: String?
    var title: String?
    var last_prompt: String?
    var status: String?          // working|pending_tool|waiting_input|asking|done|failed|idle|gone
    var status_since: Double?
    var turn_at: Double?         // when the current turn's prompt landed
    var activity: String?
    var result: String?          // first line of the agent's final answer (done rows)
    var pending_tool: GPendingTool?
    var tty: String?
    var focusable: Bool?
    var guarded: Bool?           // true routed, false started-before-guard, nil unknown
    var last_activity: Double?
    var started: Double?
    var ticks: GTicks?
    var health: GHealth?
    var dismissed: Bool?
    var subagents: [GSubagent]?
    var account: String?         // the Claude account (config dir) it runs under; nil for Codex
    var agent: String?           // "claude" (hooks) | "codex" (CodexWatcher)
    var id: String { session_id ?? "\(pid ?? 0)" }
    /// Subagents worth a line under the row: the running ones first, then a
    /// just-finished one or two, capped so a fan-out can't swamp the list.
    var subagentLines: [GSubagent] { Array(subagentsOrdered.prefix(3)) }
    /// Running first (oldest first — the fan-out order), then finished, newest first.
    var subagentsOrdered: [GSubagent] {
        let subs = subagents ?? []
        return subs.filter(\.working).sorted { stableBefore($0.started, $0.agent_id, $1.started, $1.agent_id) }
            + subs.filter { !$0.working }.sorted { stableBefore($1.since, $1.agent_id, $0.since, $0.agent_id) }
    }

    var tier: ModelTier { ModelTier(family: model_family) }

    /// Full model name — version parsed from the id and the context-window tag
    /// appended when present: "Opus 4.8 · 1M", "Sonnet 5", "Haiku 4.5". Falls
    /// back to the bare tier name when there's no id/version.
    var isCodex: Bool { agent == "codex" }

    var modelDisplay: String {
        // Codex models aren't Claude tiers — name them as they are.
        if isCodex { return "Codex · \(model?.isEmpty == false ? model! : "unknown")" }
        let base = tier.display
        var out = base
        if let raw = model?.lowercased() {
            // drop any bracketed suffix ("claude-opus-4-8[1m]" → "claude-opus-4-8")
            let id = raw.split(separator: "[").first.map(String.init) ?? raw
            // numeric runs, dropping any 6+ digit run (a yyyymmdd date suffix)
            let nums = id.split { !$0.isNumber }.map(String.init).filter { $0.count < 6 }
            if !nums.isEmpty { out = "\(base) \(nums.joined(separator: "."))" }
        }
        if let c = context, !c.isEmpty { out += " · \(c)" }
        return out
    }

    /// The effort chip label, upper-cased ("HIGH", "XHIGH", "ULTRA"). nil hides it.
    var effortLabel: String? {
        guard let e = effort?.trimmingCharacters(in: .whitespaces), !e.isEmpty
        else { return nil }
        return e.uppercased()
    }
}
struct GNeedsYou: Decodable, Identifiable {
    var session_id: String?; var reason: String?; var since: Double?
    var id: String { session_id ?? "?" }
}
struct GCollision: Decodable, Identifiable {
    var git_root: String?; var session_ids: [String]?
    var level: String?; var files: [String]?
    var id: String { git_root ?? "?" }
}
struct GAgentSummary: Decodable {
    var working: Int?; var needs_you: Int?; var done_today: Int?; var top_tier: String?
    var working_claude: Int?     // working Claude agents only (Codex excluded)
    var unguarded: Int?          // started before the guard, routing on
    var pinned: Int?             // still proxy-pinned, routing off
}
struct GAgentEvent: Decodable {
    var t: Double?; var session_id: String?; var from: String?; var to: String?
}
struct GAgentsMeta: Decodable {
    var lsof_ok: Bool?; var parse_errors: Int?; var claude_versions: [String]?
}
struct GAgents: Decodable {
    var sessions: [GAgentSession]?
    var needs_you: [GNeedsYou]?
    var collisions: [GCollision]?
    var summary: GAgentSummary?
    var events: [GAgentEvent]?
    var meta: GAgentsMeta?
}

// ---- Claude accounts (daemon `accounts` key, docs/ACCOUNTS.md) ---- //
// Decoded leniently: every field optional, and a field of an unexpected shape
// is dropped rather than failing the whole state.json (a front-end must never
// go blank because the daemon grew a field).
struct GAccountAgents: Decodable {
    var working: Int?; var needs: Int?; var total: Int?
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        working = try? c.decodeIfPresent(Int.self, forKey: .working)
        needs = try? c.decodeIfPresent(Int.self, forKey: .needs)
        total = try? c.decodeIfPresent(Int.self, forKey: .total)
    }
    private enum K: String, CodingKey { case working, needs, total }
}

struct GAccount: Decodable, Identifiable {
    var rawID: String?
    var dir: String?
    var primary: Bool?
    var name: String?
    var custom_name: Bool?
    var alias: String?
    var launch: String?
    var email: String?
    var org: String?
    var plan_label: String?
    var signed_in: Bool?
    var slot: Int?
    var hidden: Bool?
    var plan: GPlan?
    var agents: GAccountAgents?

    var id: String { rawID ?? dir ?? "?" }
    var isPrimary: Bool { primary == true }
    /// What to call it: the daemon's name, else the dir's suffix.
    var displayName: String {
        if let n = name?.trimmingCharacters(in: .whitespaces), !n.isEmpty { return n }
        let base = ((dir ?? "") as NSString).lastPathComponent
        let suffix = base.replacingOccurrences(of: ".claude-", with: "")
            .replacingOccurrences(of: ".claude", with: "")
        return suffix.isEmpty ? "Personal" : suffix.capitalized
    }
    /// The shortest honest tag for a row: the alias (`cw`), else the name.
    var shortTag: String {
        if let a = alias, !a.isEmpty { return a }
        let n = displayName
        return n.count <= 9 ? n : String(n.prefix(8)) + "…"
    }
    /// One letter for the monogram.
    var monogram: String { String(displayName.prefix(1)).uppercased() }
    /// The command that opens this account — the alias when there is one.
    var launchCommand: String {
        if let a = alias, !a.isEmpty { return a }
        if let l = launch, !l.isEmpty { return l }
        return isPrimary ? "claude" : "CLAUDE_CONFIG_DIR=\(dir ?? "~/.claude-…") claude"
    }
    /// "me@work.com · Acme" — whatever identity the login carries.
    var identityLine: String? {
        let parts = [email, org].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
    var isSignedOut: Bool { signed_in == false }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        func s(_ k: K) -> String? { (try? c.decodeIfPresent(String.self, forKey: k)) ?? nil }
        func b(_ k: K) -> Bool? { (try? c.decodeIfPresent(Bool.self, forKey: k)) ?? nil }
        rawID = s(.id); dir = s(.dir); name = s(.name); alias = s(.alias)
        launch = s(.launch); email = s(.email); org = s(.org); plan_label = s(.plan_label)
        primary = b(.primary); custom_name = b(.custom_name)
        signed_in = b(.signed_in); hidden = b(.hidden)
        slot = (try? c.decodeIfPresent(Int.self, forKey: .slot)) ?? nil
        plan = (try? c.decodeIfPresent(GPlan.self, forKey: .plan)) ?? nil
        agents = (try? c.decodeIfPresent(GAccountAgents.self, forKey: .agents)) ?? nil
    }
    private enum K: String, CodingKey {
        case id, dir, primary, name, custom_name, alias, launch, email, org
        case plan_label, signed_in, slot, hidden, plan, agents
    }
}

struct GAccounts: Decodable {
    var multi: Bool?
    var list: [GAccount]?
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        multi = (try? c.decodeIfPresent(Bool.self, forKey: .multi)) ?? nil
        // One malformed entry drops only itself.
        if var arr = try? c.nestedUnkeyedContainer(forKey: .list) {
            var out: [GAccount] = []
            while !arr.isAtEnd {
                if let a = try? arr.decode(GAccount.self) { out.append(a) }
                else { _ = try? arr.decode(Skip.self) }
            }
            list = out
        }
    }
    /// Consumes any element (object, null, string…) so the loop always advances.
    private struct Skip: Decodable { init(from d: Decoder) {} }
    private enum K: String, CodingKey { case multi, list }
}

struct GState: Decodable {
    var ts: Double?
    var location: GLocation?
    var guardInfo: GGuard?
    var routing: GRouting?
    var keepawake: GKeepawake?
    var apps: GApps?
    var settings: GSettings?
    var usage: GUsage?
    var plan: GPlan?
    var recent: [GEvent]?
    var net: GNet?
    var agents: GAgents?
    var procs: GProcs?
    var version: String?
    var accounts: GAccounts?

    enum CodingKeys: String, CodingKey {
        case ts, location, routing, keepawake, settings, usage, plan, recent, net, agents, procs, version, apps, accounts
        case guardInfo = "guard"      // `guard` is a Swift keyword
    }
}

// Customizable colour thresholds (shared by the menu bar + popover).
func warnAt() -> Int { let v = UserDefaults.standard.integer(forKey: "warnAt"); return v == 0 ? 60 : v }
func dangerAt() -> Int { let v = UserDefaults.standard.integer(forKey: "dangerAt"); return v == 0 ? 85 : v }

// Usage level → colour: white (low) → yellow (mid) → red (near the limit).
func levelColor(_ pct: Int) -> Color {
    pct >= dangerAt() ? .red : (pct >= warnAt() ? .yellow : .primary)
}
func levelNSColor(_ pct: Int) -> NSColor {
    pct >= dangerAt() ? .systemRed : (pct >= warnAt() ? .systemYellow : .labelColor)
}

// --------------------------------------------------------------------------- //
// Overall guard status
// --------------------------------------------------------------------------- //
enum GuardStatus {
    case starting          // no fresh daemon state yet
    case protected         // routed + in target country + stable net
    case blocking          // routed + confirmed outside target (Claude blocked)
    case unstable          // routed + no usable path to Anthropic (Claude blocked)
    case locating          // routed + location not confirmed (fail-CLOSED → blocked)
    case unrouted          // daemon up but Claude not routed through the guard
    case monitor           // enforcement off — watching only

    var symbol: String {
        switch self {
        case .starting:        return "shield"
        case .protected:       return "checkmark.shield.fill"
        case .blocking:        return "exclamationmark.shield.fill"
        case .unstable:        return "wifi.exclamationmark"
        case .locating:        return "shield.lefthalf.filled"
        case .unrouted:        return "shield.slash"
        case .monitor:         return "eye"
        }
    }
    var tint: NSColor {
        switch self {
        case .protected:       return .systemGreen
        case .blocking:        return .systemOrange
        case .unstable:        return .systemOrange
        case .locating:        return .systemOrange
        case .unrouted:        return .secondaryLabelColor
        case .monitor:         return .systemBlue
        case .starting:        return .secondaryLabelColor
        }
    }
    var title: String {
        switch self {
        case .starting:        return "Starting…"
        case .protected:       return "Protected"
        case .blocking:        return "Blocking Claude"
        case .unstable:        return "Blocking — connection unstable"
        case .locating:        return "Blocking — confirming location…"
        case .unrouted:        return "Not routed"
        case .monitor:         return "Monitor only"
        }
    }
    var swiftUIColor: Color { Color(tint) }
}

// A pending dangerous action (turn guard off / quit). Presented as a
// destructive alert; a second one follows before `perform` runs.
struct DangerRequest: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let confirmLabel: String
    /// Which surface asked — only that surface presents the alerts, so a
    /// mounted-but-closed dashboard never competes with the popover for them.
    let surface: DangerSurface
    let perform: () -> Void
}
enum DangerSurface { case popover, dashboard }

// --------------------------------------------------------------------------- //
// Model: polls state.json, exposes it, sends commands
// --------------------------------------------------------------------------- //
final class TowerModel: ObservableObject {
    // The daemon snapshot, re-read every second. Deliberately NOT @Published: the
    // status item and notifier read it directly on each poll, and SwiftUI is told
    // about a change only while one of its surfaces is on screen. The popover and
    // dashboard stay mounted when closed, so publishing every poll re-laid-out and
    // re-rendered both whole trees each second for windows nobody could see — the
    // bulk of the app's CPU over a long session.
    var state: GState?
    var alive = false          // daemon producing fresh state?

    /// Whether each SwiftUI surface is on screen (popover shown; dashboard open
    /// and not fully covered). Flipping one publishes, so a surface catches up to
    /// the latest snapshot the moment it appears.
    @Published var popoverVisible = false
    @Published var dashboardVisible = false
    var anySurfaceVisible: Bool { popoverVisible || dashboardVisible }

    /// Bring a surface on screen without animating its catch-up: what changed
    /// while it was hidden already happened (the old always-live view absorbed
    /// those reorders and fades unseen), so it opens showing the present rather
    /// than replaying the diff.
    func reveal(_ show: () -> Void) {
        var t = Transaction()
        t.disablesAnimations = true
        withTransaction(t, show)
    }

    private var timer: Timer?
    private var dirWatch: DispatchSourceFileSystemObject?

    func start() {
        refresh()
        watchStateDir()
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            if self.dirWatch == nil { self.watchStateDir() }   // ~/.tower appeared late
            self.refresh()
        }
    }

    /// The daemon rewrites state.json the moment a hook event lands (an atomic
    /// rename, so the folder changes). Watching ~/.tower delivers that now instead
    /// of on the next 1s tick — agent rows move in milliseconds, at zero polling.
    private func watchStateDir() {
        let fd = open(Paths.state.deletingLastPathComponent().path, O_EVTONLY)
        guard fd >= 0 else { return }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: .write, queue: .main)
        src.setEventHandler { [weak self] in self?.refresh() }
        src.setCancelHandler { close(fd) }
        src.resume()
        dirWatch = src
    }

    /// state.json's modification date at the last decode. The daemon rewrites
    /// it only on change (plus a 2s heartbeat), so most ticks are one stat.
    private var stateStamp: Date?

    func refresh() {
        let stamp = (try? FileManager.default.attributesOfItem(
            atPath: Paths.state.path))?[.modificationDate] as? Date
        if let stamp, stamp == stateStamp, let s = state {
            // Unchanged file: skip the read + decode. Still publish while a
            // surface is visible, so its relative clocks ("12s ago") keep ticking.
            if anySurfaceVisible { objectWillChange.send() }
            alive = Date().timeIntervalSince1970 - (s.ts ?? 0) < 5.0
            return
        }
        stateStamp = stamp
        let s = (try? Data(contentsOf: Paths.state))
            .flatMap { try? JSONDecoder().decode(GState.self, from: $0) }
        if anySurfaceVisible { objectWillChange.send() }
        guard let s else {
            alive = false
            return
        }
        // "alive" = state stamped within the last 5 seconds.
        let age = Date().timeIntervalSince1970 - (s.ts ?? 0)
        alive = age < 5.0
        state = s
    }

    var status: GuardStatus {
        guard alive, let s = state else { return .starting }
        let routed = s.routing?.installed ?? false
        let enforce = s.guardInfo?.enforce ?? true
        if !routed { return .unrouted }
        if !enforce { return .monitor }
        // Fail-closed: the daemon is the source of truth for whether a Claude
        // request is allowed right now. If it is, we're protected; otherwise
        // report WHY it's blocking (unstable net > unconfirmed location >
        // off-country) so the status stays honest.
        if s.guardInfo?.claude_allowed == true { return .protected }
        if s.guardInfo?.net_ok == false { return .unstable }
        let locStatus = s.location?.status ?? "CHECKING"
        if locStatus != "OK" { return .locating }
        return .blocking   // confirmed OK location, but not the target country
    }

    /// A Claude request is parked on the guard right now — held in-proxy or
    /// retrying — waiting for a healthy path. Drives the shimmering
    /// "reconnecting" indicator; the daemon flips it false the instant the
    /// guard passes, so the shimmer clears exactly as Claude resumes.
    var retryPending: Bool {
        guard alive else { return false }
        return state?.guardInfo?.pending == true
    }

    /// When the guard isn't passing Claude, `/usage` is withheld (running it
    /// would itself be an off-country / unstable request). Returns the
    /// (headline, detail) to show INSTEAD of usage meters — distinguishing an
    /// internet/connection fault from a location/VPN fault — or nil when usage
    /// should render normally.
    var usageGate: (headline: String, detail: String)? { usageGate(for: state?.plan) }

    /// The same gate for any account's plan. Off means off: once routing is off
    /// or enforcement is off the daemon runs /usage directly, so a failing guard
    /// predicate only pauses usage while the guard is actually enforcing. The
    /// daemon's own `plan.gated` always wins.
    func usageGate(for plan: GPlan?) -> (headline: String, detail: String)? {
        // Explicitly disabled is a separate, existing message — not a gate.
        if plan?.disabled == true { return nil }
        let enforcing = state?.routing?.installed == true
            && (state?.guardInfo?.enforce ?? true)
        let gated = plan?.gated == true
            || (enforcing && state?.guardInfo?.claude_allowed == false)
        guard gated else { return nil }
        let target = state?.guardInfo?.target_cc
            ?? state?.settings?.country ?? "your country"
        if usageGateIsNet(plan) {
            return ("Usage paused — connection unstable",
                    "Can’t reach Anthropic right now. Check your internet "
                    + "connection or VPN. Usage returns on its own once the "
                    + "link is stable.")
        }
        return ("Usage paused — location not confirmed",
                "You appear to be outside \(target). If you’re on a VPN, set "
                + "it to \(target). Usage returns once your location is "
                + "confirmed.")
    }
    /// Is a usage gate the connection (vs the location / VPN)? Prefer the
    /// daemon's own gate_reason; fall back to net_ok.
    func usageGateIsNet(_ plan: GPlan?) -> Bool {
        plan?.gate_reason == "net" || state?.guardInfo?.net_ok == false
    }

    // ---- Dangerous-action double confirmation ------------------------------ //
    // Turning routing off, disabling enforcement, or quitting all let Claude
    // reach the API WITHOUT the guard. These are gated behind a two-stage
    // confirmation (see DangerRequest); the wording escalates when agents are
    // working right now. AppKit flows (quit) do their own two-step NSAlert.
    @Published var danger1: DangerRequest?   // first confirmation
    @Published var danger2: DangerRequest?   // final "are you sure" confirmation

    /// Claude agents actively working right now — an unguarded switch-off hits
    /// them. The daemon's Claude-only count when it publishes one (Codex isn't
    /// behind this guard); else the rows, Codex left out.
    var agentsWorking: Int {
        state?.agents?.summary?.working_claude
            ?? workingAgents.filter { !$0.isCodex }.count
    }

    /// Between the stages: stage 1 confirmed, stage 2 not yet on screen. Kept
    /// published so the popover stays pinned open across the hand-off.
    @Published private(set) var dangerStaging: UUID?

    func requestDanger(_ title: String, _ message: String, from surface: DangerSurface,
                       confirm: String, perform: @escaping () -> Void) {
        dangerStaging = nil
        danger2 = nil
        danger1 = DangerRequest(title: title, message: message, confirmLabel: confirm,
                                surface: surface, perform: perform)
    }
    /// Stage 1 confirmed: take the request, let alert 1 finish dismissing, then
    /// present the final confirmation on a later runloop turn — SwiftUI drops
    /// an alert asked for while another is still being dismissed.
    func confirmDangerStage1() {
        guard let req = danger1 else { return }
        danger1 = nil
        dangerStaging = req.id
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, self.dangerStaging == req.id else { return }
            self.dangerStaging = nil
            self.danger2 = req
        }
    }
    func confirmDangerStage2() {
        let p = danger2?.perform
        danger2 = nil
        p?()
    }
    /// An alert going away clears only its own stage — the binding setter runs
    /// AFTER a button's action, so clearing both here wiped the stage-2 request
    /// stage 1 had just handed over (the guard could never be switched off).
    func dismissDanger1() { if danger1 != nil { danger1 = nil } }
    func dismissDanger2() { if danger2 != nil { danger2 = nil } }
    func cancelDanger() { danger1 = nil; danger2 = nil; dangerStaging = nil }
    /// Any stage of a switch-off confirmation is in flight.
    var dangerInFlight: Bool { danger1 != nil || danger2 != nil || dangerStaging != nil }

    // ---- Derived agent views (shared by popover, dashboard, icon, notifier) ---- //

    var netStatus: NetStatus { NetStatus(raw: state?.net?.status) }

    /// The guard, distilled to a radar look for the menu bar and header.
    var radarState: RadarState {
        switch status {
        case .unrouted: return .off
        case .blocking: return .holdGeo
        case .unstable: return .holdNet
        case .locating, .starting: return .verify
        case .protected, .monitor:
            // A live net fault still reads as a held connection.
            switch netStatus {
            case .offline, .captive, .apiIssue: return .holdNet
            default: return .clear
            }
        }
    }

    /// Keep-awake, distilled to a lamp glow for the radar + beacon. Orthogonal
    /// to the guard state — the Mac can be held awake in any of them. Lit only
    /// while the Mac is actually held; armed-but-standing-by is a dark core.
    var awakeGlow: AwakeGlow {
        guard let ka = state?.keepawake, ka.on == true,
              ka.holding ?? true else { return .none }
        return ka.mode == "clamshell" ? .clamshell : .idle
    }
    /// The keep-awake headline from live policy: holding the Mac right now,
    /// armed and waiting for work, or off.
    var keepAwakeTitle: String {
        let mode = keepAwakeMode
        guard mode != "off" else { return "Sleep allowed" }
        let lid = mode == "clamshell" ? "lid closed" : "lid open"
        return state?.keepawake?.holding == false ? "Armed · \(lid)" : "Holding awake · \(lid)"
    }
    /// The consequence line for the keep-awake row and card, from live policy.
    var keepAwakeLine: String {
        let ka = state?.keepawake
        return KeepAwakeCopy.line(keepAwakeMode, reason: ka?.reason,
                                  graceLeft: ka?.grace_left)
    }
    /// "off" | "idle" | "clamshell" — the effective keep-awake mode.
    var keepAwakeMode: String {
        (state?.keepawake?.on == true ? state?.keepawake?.mode : nil) ?? "off"
    }

    /// Sessions worth showing (daemon already excludes "infra").
    var agentSessions: [GAgentSession] { state?.agents?.sessions ?? [] }

    /// The needs-you queue, ranked failed > blocked > asking > done,
    /// oldest first within a rank. Dismissed rows are already excluded
    /// daemon-side; filter again defensively.
    var needsYou: [GAgentSession] {
        agentSessions
            .filter { AgentStatus(raw: $0.status).needsYouRank != nil && $0.dismissed != true }
            .sorted {
                let ra = AgentStatus(raw: $0.status).needsYouRank ?? 9
                let rb = AgentStatus(raw: $1.status).needsYouRank ?? 9
                if ra != rb { return ra < rb }
                return stableBefore($0.status_since, $0.id, $1.status_since, $1.id)
            }
    }

    /// Agents at work right now (working / pending grace), in the order they
    /// started — a fixed place per agent, so a busy floor never reshuffles
    /// under the pointer as their updates land.
    var workingAgents: [GAgentSession] {
        agentSessions
            .filter { AgentStatus(raw: $0.status) == .working }
            .sorted { stableBefore($0.started, $0.id, $1.started, $1.id) }
    }

    /// Resting: idle sessions, collapsed by default.
    var resting: [GAgentSession] {
        agentSessions.filter {
            let st = AgentStatus(raw: $0.status)
            return st == .idle || st == .gone
        }
    }

    var collisions: [GCollision] { state?.agents?.collisions ?? [] }

    /// Highest-tier model among agents at work — the menu bar mark.
    var topTierWorking: ModelTier? {
        let working = agentSessions.filter {
            let st = AgentStatus(raw: $0.status)
            return st == .working || st == .pendingTool
        }
        return working.map { ModelTier(family: $0.model_family) }.max()
    }

    var needsYouCount: Int { needsYou.count }

    /// What actually needs you — failed, waiting on an approval, or asking. A
    /// finished turn ("your turn") is listed, but it isn't an interruption, so
    /// it never inflates the menu-bar count or a needs-you badge.
    var urgentNeeds: [GAgentSession] {
        needsYou.filter { (AgentStatus(raw: $0.status).needsYouRank ?? 9) <= 2 }
    }
    var urgentCount: Int { urgentNeeds.count }
    /// Finished turns waiting on your next prompt — quiet, not urgent.
    var yourTurnCount: Int { needsYouCount - urgentCount }

    /// The plan % the menu bar shows for a mode ("session" | "week" | "auto" —
    /// the limit you'll hit first), or nil. Never a stale number: while the
    /// guard withholds /usage the bar shows no percentage at all.
    func planPct(mode: String) -> Int? {
        guard let plan = state?.plan, plan.ok == true, usageGate == nil else { return nil }
        switch mode {
        case "session": return plan.session?.pct
        case "week":    return plan.week?.pct
        case "auto":        // the closest of the limits you track
            return PopPref.trackedLimits(plan).compactMap { $0.bucket?.pct }.max()
        default:        return nil
        }
    }

    /// The user's routing INTENT (vs `installed`, the settings.json file truth).
    /// Falls back to the file truth for a daemon that predates the field.
    var routingIntended: Bool {
        state?.routing?.intended ?? state?.routing?.installed ?? false
    }
    /// Live agents started before the guard while routing is on — restart them to
    /// protect them. Trust the daemon's summary; re-derive defensively as a floor.
    var unguardedCount: Int {
        guard routingIntended else { return 0 }
        if let n = state?.agents?.summary?.unguarded { return n }
        return agentSessions.filter { $0.guarded == false && $0.pid != nil
            && $0.kind != "infra" && $0.status != "gone" }.count
    }
    /// Something to open through the guard: Desktop installed, or a Chrome-family
    /// browser for claude.ai.
    var hasClaudeApps: Bool {
        state?.apps?.desktop?.installed == true || state?.apps?.web?.available == true
            || state?.apps?.codex?.installed == true
    }
    /// Claude Desktop is running WITHOUT the guard — the only Desktop state
    /// worth a popover row (Tower sees no live activity from it otherwise).
    var desktopGap: Bool {
        guard let d = state?.apps?.desktop else { return false }
        return d.installed == true && d.running == true && d.guarded != true
    }
    /// The unguarded live chats themselves, oldest first — the banner's links.
    var unguardedSessions: [GAgentSession] {
        guard routingIntended else { return [] }
        return agentSessions
            .filter { $0.guarded == false && $0.pid != nil
                && $0.kind != "infra" && $0.status != "gone" }
            .sorted { ($0.started ?? 0) < ($1.started ?? 0) }
    }
    /// Live agents still guarded by a proxy the user has since turned off — they
    /// keep working until restarted. Only meaningful while routing is off.
    var pinnedCount: Int {
        guard !routingIntended else { return 0 }
        if let n = state?.agents?.summary?.pinned { return n }
        return agentSessions.filter { $0.guarded == true && $0.pid != nil
            && $0.kind != "infra" && $0.status != "gone" }.count
    }
    /// Live agents currently reaching the API THROUGH Tower's proxy (regardless of
    /// routing intent). On quit the daemon keeps their proxy port open as an
    /// unguarded pass-through until they exit — used to warn on quit.
    var proxyPinnedCount: Int {
        agentSessions.filter { $0.guarded == true && $0.pid != nil
            && $0.kind != "infra" && $0.status != "gone" }.count
    }

    var anyFailed: Bool { needsYou.contains { AgentStatus(raw: $0.status) == .failed } }
    /// True while at least one agent has a tool call in flight (menu-bar breath).
    var anyTooling: Bool {
        agentSessions.contains {
            AgentStatus(raw: $0.status) == .working && $0.pending_tool != nil
        }
    }

    // ---- Claude accounts (docs/ACCOUNTS.md) -------------------------------- //

    /// Every account the daemon knows, hidden ones included (Settings lists them).
    var allAccounts: [GAccount] { state?.accounts?.list ?? [] }
    /// The accounts the strip shows, in the daemon's (discovery) order.
    var accounts: [GAccount] { allAccounts.filter { $0.hidden != true } }
    /// More than one account to show → the strip, the row tags, the filter.
    /// With one (or an older daemon) every surface looks exactly as before.
    var multiAccount: Bool { state?.accounts?.multi == true && accounts.count > 1 }
    var primaryAccount: GAccount? { allAccounts.first { $0.isPrimary } }
    /// The account the usage views describe: the one picked (tap a card),
    /// else the primary. Nil with a single account.
    var focusAccount: GAccount? {
        guard multiAccount else { return nil }
        return activeAccountFilter ?? primaryAccount
    }
    /// That account's real plan (/usage) — the top-level plan with one account.
    var focusPlan: GPlan? { focusAccount.map { plan(of: $0) } ?? state?.plan }
    /// "Work" — for panel titles; nil with a single account.
    var focusName: String? { focusAccount?.displayName }

    func account(id: String?) -> GAccount? {
        guard let id else { return nil }
        return allAccounts.first { $0.id == id }
    }
    /// The account a session runs under — nil for Codex rows / older daemons.
    func accountFor(_ s: GAgentSession) -> GAccount? { account(id: s.account) }
    /// An account's plan: its own reading, or the top-level one for the primary.
    func plan(of a: GAccount) -> GPlan? { a.plan ?? (a.isPrimary ? state?.plan : nil) }

    /// One account's number for the menu bar (Settings → Accounts → Menu bar):
    /// nil when its limits can't honestly be shown (signed out, paused, off).
    func accountPct(_ a: GAccount, mode: String) -> Int? {
        guard let p = plan(of: a), p.ok == true, usageGate(for: p) == nil else { return nil }
        switch mode {
        case "session": return p.session?.pct
        case "week":    return p.week?.pct
        case "auto":    return [p.session?.pct, p.week?.pct, p.fable?.pct].compactMap { $0 }.max()
        default:        return nil
        }
    }

    /// The agent list's account filter (tap a card). Ignored unless it still
    /// names a shown account, so a hidden / vanished account never strands an
    /// empty list behind a filter nobody can see.
    @Published var accountFilter: String?
    var activeAccountFilter: GAccount? {
        guard multiAccount, let id = accountFilter else { return nil }
        return accounts.first { $0.id == id }
    }
    /// Keep only the filtered account's rows. Never reorders — rows hold still.
    func filtered(_ list: [GAgentSession]) -> [GAgentSession] {
        guard let a = activeAccountFilter else { return list }
        return list.filter { $0.account == a.id }
    }
    func toggleAccountFilter(_ id: String) {
        accountFilter = (activeAccountFilter?.id == id) ? nil : id
    }

    func renameAccount(_ id: String, _ name: String) {
        send(["cmd": "account_rename", "account": id,
              "name": name.trimmingCharacters(in: .whitespacesAndNewlines)])
    }
    func hideAccount(_ id: String, _ hidden: Bool) {
        if hidden, accountFilter == id { accountFilter = nil }
        send(["cmd": "account_hide", "account": id, "hidden": hidden])
    }
    /// Opens Terminal on `claude /login` for the account. Where the daemon can't
    /// open a terminal it answers with the command; it goes on the clipboard and
    /// `fallback` says so.
    func loginAccount(_ id: String, fallback: ((String) -> Void)? = nil) {
        request(["cmd": "account_login", "account": id]) { res in
            guard res?["ok"] as? Bool == false, let cmd = res?["command"] as? String else { return }
            copyToClipboard(cmd)
            fallback?(cmd)
        }
    }
    /// Registers a new account dir; the reply carries its id and the alias line.
    func addAccount(_ name: String, done: @escaping ([String: Any]?) -> Void) {
        request(["cmd": "account_add",
                 "name": name.trimmingCharacters(in: .whitespacesAndNewlines)], done: done)
    }

    /// A command that wants its answer: tagged with an id, the daemon writes
    /// `cmd/<id>.done`, polled here for a few seconds (nil on timeout).
    func request(_ cmd: [String: Any], timeout: TimeInterval = 6,
                 done: @escaping ([String: Any]?) -> Void) {
        let id = UUID().uuidString
        var c = cmd; c["id"] = id
        send(c)
        let reply = Paths.cmd.appendingPathComponent("\(id).done")
        let deadline = Date().addingTimeInterval(timeout)
        func poll() {
            if let data = try? Data(contentsOf: reply) {
                try? FileManager.default.removeItem(at: reply)
                done((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])
                return
            }
            guard Date() < deadline else { done(nil); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { poll() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { poll() }
    }

    // Fire-and-forget command. Written atomically (temp → rename) so the
    // daemon's watcher never reads a half-written file.
    func send(_ cmd: [String: Any]) {
        try? FileManager.default.createDirectory(at: Paths.cmd, withIntermediateDirectories: true)
        guard let data = try? JSONSerialization.data(withJSONObject: cmd) else { return }
        let id = UUID().uuidString
        let tmp = Paths.cmd.appendingPathComponent(".\(id).tmp")
        let dst = Paths.cmd.appendingPathComponent("\(id).json")
        do {
            try data.write(to: tmp)
            try FileManager.default.moveItem(at: tmp, to: dst)
        } catch { try? FileManager.default.removeItem(at: tmp) }
        // Nudge the UI: state.json will reflect the change within ~1s anyway.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.refresh() }
    }
}

// --------------------------------------------------------------------------- //
// Formatting helpers
// --------------------------------------------------------------------------- //
func copyToClipboard(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

func fmtTokens(_ n: Int) -> String {
    let d = Double(n)
    if d >= 1e9 { return String(format: "%.2fB", d / 1e9) }
    if d >= 1e6 { return String(format: "%.1fM", d / 1e6) }
    if d >= 1e3 { return String(format: "%.1fK", d / 1e3) }
    return "\(n)"
}
func fmtCost(_ c: Double) -> String {
    if c >= 10_000 { return String(format: "$%.1fK", c / 1000) }
    if c >= 1000 {   // "$1,247" — grouped so a four-digit cost reads at a glance
        let f = NumberFormatter(); f.numberStyle = .decimal; f.maximumFractionDigits = 0
        return "$" + (f.string(from: NSNumber(value: c.rounded())) ?? String(format: "%.0f", c))
    }
    return c >= 100 ? String(format: "$%.0f", c) : String(format: "$%.2f", c)
}
func modelDisplay(_ id: String) -> String {
    let s = id.lowercased()
    if s.contains("opus")   { return "Opus" }
    if s.contains("sonnet") { return "Sonnet" }
    if s.contains("haiku")  { return "Haiku" }
    if s.contains("fable")  { return "Fable" }
    if id == "unknown" || id.isEmpty { return "Other" }
    return id
}
func modelColor(_ id: String) -> Color {
    let s = id.lowercased()
    if s.contains("opus")   { return .purple }
    if s.contains("sonnet") { return .blue }
    if s.contains("haiku")  { return .teal }
    if s.contains("fable")  { return .pink }
    return .gray
}
/// A run length: "42s", "3m 05s", "1h 12m".
func durString(_ secs: Double) -> String {
    let s = Int(max(0, secs))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return String(format: "%dm %02ds", s / 60, s % 60) }
    return String(format: "%dh %02dm", s / 3600, (s % 3600) / 60)
}

/// A total, stable order for rows: by time, then by id, so two rows that
/// share a timestamp never trade places from one update to the next.
func stableBefore(_ ta: Double?, _ ia: String?, _ tb: Double?, _ ib: String?) -> Bool {
    let a = ta ?? 0, b = tb ?? 0
    return a != b ? a < b : (ia ?? "") < (ib ?? "")
}

/// A running clock, to the second while it's short: "42s", "4m 12s", "1h 5m".
func elapsedString(sinceEpoch: Double) -> String {
    let s = Int(max(0, Date().timeIntervalSince1970 - sinceEpoch))
    if s < 60 { return "\(s)s" }
    if s < 3600 { return "\(s / 60)m \(String(format: "%02d", s % 60))s" }
    return "\(s / 3600)h \(String(format: "%02d", s / 60 % 60))m"
}

func agoString(sinceEpoch: Double) -> String {
    let secs = max(0, Date().timeIntervalSince1970 - sinceEpoch)
    if secs < 90 { return "\(Int(secs))s" }
    let mins = secs / 60
    if mins < 90 { return "\(Int(mins))m" }
    let hrs = mins / 60
    if hrs < 36 { return String(format: "%.1fh", hrs) }
    return "\(Int(hrs / 24))d"
}

// Keep-awake, in the user's language — named by the consequence, not the
// mechanism (the TUI card already reads this way). Shared by the popover row
// and the dashboard card so the two never drift.
enum KeepAwakeCopy {
    /// Headline for the dashboard card.
    static func title(_ mode: String) -> String {
        switch mode {
        case "idle":      return "Staying awake"
        case "clamshell": return "On vigil · lid closed OK"
        default:          return "Sleep allowed"
        }
    }
    /// The consequence, one line. Keep-awake holds only while there's work, so
    /// an armed mode reports what the policy is doing right now.
    static func line(_ mode: String, reason: String? = nil, graceLeft: Int? = nil) -> String {
        if mode == "off" { return "The Mac may sleep on its own — a long agent can be cut off." }
        switch reason {
        case "standby": return "Armed — the Mac sleeps normally until an agent works."
        case "grace":
            let m = max(1, ((graceLeft ?? 0) + 59) / 60)
            return "Agents idle — letting the Mac sleep in \(m) min."
        default:
            return mode == "clamshell"
                ? "Agents keep running even after you close the lid."
                : "Agents keep running; the screen still sleeps."
        }
    }
    /// Menu / picker option labels, in mode order [off, idle, clamshell].
    static let options: [(mode: String, label: String)] = [
        ("off", "Sleep allowed"),
        ("idle", "Awake — lid open"),
        ("clamshell", "Awake — lid closed"),
    ]
}

// Country table (matches the TUI). Sorted by name for the picker.
let COUNTRIES: [(cc: String, name: String)] = [
    ("US", "United States"), ("CA", "Canada"), ("GB", "United Kingdom"),
    ("DE", "Germany"), ("FR", "France"), ("AU", "Australia"), ("JP", "Japan"),
    ("IN", "India"), ("SG", "Singapore"), ("NL", "Netherlands"),
    ("IE", "Ireland"), ("ES", "Spain"), ("IT", "Italy"), ("SE", "Sweden"),
    ("CH", "Switzerland"), ("BR", "Brazil"), ("MX", "Mexico"),
    ("KR", "South Korea"), ("AE", "UAE"), ("NO", "Norway"), ("FI", "Finland"),
    ("DK", "Denmark"), ("BE", "Belgium"), ("AT", "Austria"), ("PL", "Poland"),
    ("PT", "Portugal"), ("CZ", "Czechia"), ("NZ", "New Zealand"),
    ("ZA", "South Africa"), ("TR", "Türkiye"), ("IL", "Israel"),
    ("AR", "Argentina"), ("CL", "Chile"), ("HK", "Hong Kong"),
    ("TW", "Taiwan"), ("TH", "Thailand"), ("MY", "Malaysia"),
    ("ID", "Indonesia"), ("PH", "Philippines"), ("SA", "Saudi Arabia"),
    ("EG", "Egypt"), ("NG", "Nigeria"), ("UA", "Ukraine"),
].sorted { $0.name < $1.name }

// ISO country code → flag emoji (regional indicators).
func flag(_ cc: String?) -> String {
    guard let cc = cc, cc.count == 2 else { return "" }
    var out = ""
    for u in cc.uppercased().unicodeScalars {
        guard let s = UnicodeScalar(127397 + u.value) else { return "" }
        out.unicodeScalars.append(s)
    }
    return out
}
