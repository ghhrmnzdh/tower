// Tower — Claude accounts: the strip of per-account cards (popover + dashboard),
// the tag an agent row wears, the filter pill, and Settings → Accounts.
//
// Several Claude subscriptions on one Mac (`c` = ~/.claude, `cw` =
// ~/.claude-work) each get a card: who it is, its plan's session and week, when
// they reset, and its agents. Tap a card to see only that account's agents.
// The daemon discovers accounts on its own (docs/ACCOUNTS.md); with one account
// nothing here renders and every surface looks exactly as before.
//
// Design (DESIGN.md): the account colour is identity, never status — a
// monogram and a dot. Meters stay ink until the warn line. Needs-you is the
// card's only loud note. Nothing here loops: rings and numbers move on a
// spring only when a value changes.

import AppKit
import SwiftUI

// --------------------------------------------------------------------------- //
// Shared pieces
// --------------------------------------------------------------------------- //

/// The account's mark: its initial on its colour. A soft top light, so it reads
/// as a small object rather than a flat dot.
struct AccountMonogram: View {
    let account: GAccount
    var size: CGFloat = 22
    var body: some View {
        let c = AccountPalette.color(account.slot)
        Circle()
            .fill(c.gradient)
            .overlay(Circle().strokeBorder(Color.white.opacity(0.22), lineWidth: 0.5))
            .overlay(
                Text(account.monogram)
                    .font(.system(size: size * 0.5, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.18), radius: 0.5, y: 0.5)
            )
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// The shell alias as a technical token — `cw`.
struct AliasChip: View {
    let alias: String
    var size: CGFloat = 9.5
    var body: some View {
        Text(alias)
            .font(TowerDesign.Font.mono(size))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 5).padding(.vertical, 1.5)
            .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(Color.primary.opacity(0.07)))
            .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 0.5))
            .fixedSize()
            .help("Launch it with `\(alias)`")
    }
}

/// Whose agent this is — the account's monogram, the same lettered disc its
/// card and the menu bar wear (no shell alias: that's setup detail, kept in
/// Settings). Only when there's more than one account to tell apart; never
/// moves the row.
struct AccountTag: View {
    @ObservedObject var model: TowerModel
    let session: GAgentSession
    var body: some View {
        if model.multiAccount, !session.isCodex, let a = model.accountFor(session) {
            AccountMonogram(account: a, size: 14)
            .fixedSize()
            .help("\(a.displayName) account")
            .accessibilityLabel("\(a.displayName) account")
        }
    }
}

/// "Showing Work · Clear" — above a filtered agent list.
struct AccountFilterPill: View {
    @ObservedObject var model: TowerModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    var body: some View {
        if let a = model.activeAccountFilter {
            HStack(spacing: 6) {
                Circle().fill(AccountPalette.color(a.slot)).frame(width: 6, height: 6)
                (Text("Showing ") + Text(a.displayName).fontWeight(.semibold))
                    .font(.system(size: 11))
                    .lineLimit(1)
                Text("·").foregroundStyle(.quaternary)
                Button {
                    withAnimation(.tower(TowerDesign.Motion.settle, reduced: reduceMotion)) {
                        model.accountFilter = nil
                    }
                } label: {
                    Text("Clear").font(.system(size: 11, weight: .medium))
                        .foregroundStyle(hovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                }
                .buttonStyle(.plain)
                .onHover { hovering = $0 }
                .help("Show every account's agents")
            }
            .padding(.horizontal, 9).frame(height: 22)
            .background(Capsule(style: .continuous).fill(Color.primary.opacity(0.06)))
            .overlay(Capsule(style: .continuous)
                .strokeBorder(AccountPalette.color(a.slot).opacity(0.35), lineWidth: 0.75))
            .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .leading)))
        }
    }
}

/// What a card says about an account's plan right now.
enum AccountPlanLook {
    case signedOut
    case gated(net: Bool)
    case disabled
    case meters(GPlan)
    case error(String)
    case loading
}

extension TowerModel {
    func planLook(_ a: GAccount) -> AccountPlanLook {
        if a.isSignedOut { return .signedOut }
        let p = plan(of: a)
        if p?.disabled == true { return .disabled }
        if usageGate(for: p) != nil { return .gated(net: usageGateIsNet(p)) }
        if let p, p.ok == true { return .meters(p) }
        if let e = p?.error, !e.isEmpty { return .error(e) }
        return .loading
    }

    /// An account's agents, counted from the live rows (so they agree with the
    /// list beneath to the agent): working, what truly needs you, your turn.
    /// Falls back to the daemon's own tally for rows that carry no account.
    func agentCounts(_ a: GAccount) -> (working: Int, urgent: Int, yourTurn: Int) {
        let tagged = agentSessions.contains { $0.account != nil }
        guard tagged else {
            return (a.agents?.working ?? 0, a.agents?.needs ?? 0, 0)
        }
        let mine: (GAgentSession) -> Bool = { $0.account == a.id }
        let urgent = urgentNeeds.filter(mine).count
        return (workingAgents.filter(mine).count, urgent,
                needsYou.filter(mine).count - urgent)
    }
}

/// White below the warn line, then yellow, then red — the user's thresholds.
private func meterTint(_ pct: Int) -> Color {
    pct >= dangerAt() ? Color(nsColor: .systemRed)
        : pct >= warnAt() ? Color(nsColor: .systemYellow) : TowerDesign.ink
}

/// "34%" with a smaller percent sign — rounded, ticking on change.
private struct PctText: View {
    let pct: Int
    var size: CGFloat
    var body: some View {
        (Text("\(pct)") + Text("%").font(.system(size: size * 0.62, weight: .semibold, design: .rounded)))
            .font(.system(size: size, weight: .semibold, design: .rounded))
            .monospacedDigit()
            .contentTransition(.numericText(value: Double(pct)))
            .lineLimit(1)
            .fixedSize()
    }
}

/// A hairline-thin bar — the week, under the session ring.
private struct ThinBar: View {
    let fraction: Double
    var tint: Color
    var height: CGFloat = 3.5
    var body: some View {
        Capsule().fill(Color.primary.opacity(0.09))
            .overlay(alignment: .leading) {
                GeometryReader { g in
                    Capsule().fill(tint)
                        .frame(width: max(height, g.size.width * min(max(fraction, 0), 1)))
                }
            }
            .frame(height: height)
    }
}

/// The agents line: "2 working · 1 needs you" — needs-you the only loud note.
/// Where the words don't fit it sheds them, "working" first, never truncating.
private struct AccountAgentsLine: View {
    let counts: (working: Int, urgent: Int, yourTurn: Int)
    var size: CGFloat = 10.5
    var symbolsOnly = false
    var body: some View {
        if symbolsOnly {
            AgentsLineBody(counts: counts, size: size, words: .none)
        } else {
            ViewThatFits(in: .horizontal) {
                AgentsLineBody(counts: counts, size: size, words: .all)
                AgentsLineBody(counts: counts, size: size, words: .urgentOnly)
                AgentsLineBody(counts: counts, size: size, words: .none)
            }
        }
    }
}

private struct AgentsLineBody: View {
    enum Words { case all, urgentOnly, none }
    let counts: (working: Int, urgent: Int, yourTurn: Int)
    var size: CGFloat
    var words: Words
    private var symbolsOnly: Bool { words == .none }
    var body: some View {
        let (w, u, t) = counts
        HStack(spacing: symbolsOnly ? 7 : 5) {
            if w == 0 && u == 0 && t == 0 {
                Text("No agents").foregroundStyle(.tertiary)
            }
            if w > 0 {
                item("waveform", words == .all ? "\(w) working" : "\(w)", .secondary)
                    .help("\(w) working")
            }
            if u > 0 {
                if w > 0 && !symbolsOnly { dot }
                item("hand.raised.fill", symbolsOnly ? "\(u)" : "\(u) need\(u == 1 ? "s" : "") you",
                     Color(nsColor: .systemOrange))
                    .help("\(u) need\(u == 1 ? "s" : "") you")
            }
            if t > 0 && (symbolsOnly || u == 0) {
                if (w > 0 || u > 0) && !symbolsOnly { dot }
                item("arrowshape.turn.up.left.fill", words == .all ? "\(t) your turn" : "\(t)", .secondary)
                    .help("\(t) finished — your turn")
            }
        }
        .font(.system(size: size, weight: .medium))
        .lineLimit(1)
        .fixedSize()
    }
    private var dot: some View { Text("·").foregroundStyle(.quaternary) }
    private func item(_ symbol: String, _ text: String, _ tint: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol).font(.system(size: size * 0.82, weight: .semibold))
            Text(text).monospacedDigit().contentTransition(.numericText())
        }
        .foregroundStyle(tint == .secondary ? AnyShapeStyle(.secondary) : AnyShapeStyle(tint))
    }
}

/// The card's inline name: double-click to rename, ⏎ commits, esc cancels.
private struct AccountName: View {
    @ObservedObject var model: TowerModel
    let account: GAccount
    var size: CGFloat
    @Binding var renaming: Bool
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        if renaming {
            TextField("Name", text: $draft)
                .textFieldStyle(.plain)
                .font(.system(size: size, weight: .semibold))
                .focused($focused)
                .onSubmit(commit)
                .onExitCommand { renaming = false }
                .onAppear {
                    draft = account.displayName
                    DispatchQueue.main.async { focused = true }
                }
                .onChange(of: focused) { _, f in if !f && renaming { commit() } }
                .padding(.horizontal, 3).padding(.vertical, 1)
                .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(AccountPalette.color(account.slot).opacity(0.6), lineWidth: 1))
        } else {
            Text(account.displayName)
                .font(.system(size: size, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.tail)
                .contentTransition(.opacity)
                .highPriorityGesture(TapGesture(count: 2).onEnded { renaming = true })
                .help("Double-click to rename")
        }
    }

    private func commit() {
        let name = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        renaming = false
        if name != account.displayName { model.renameAccount(account.id, name) }
    }
}

/// Right-click on any account card.
struct AccountMenu: View {
    @ObservedObject var model: TowerModel
    let account: GAccount
    var rename: (() -> Void)?
    var body: some View {
        if model.multiAccount {
            Button(model.activeAccountFilter?.id == account.id
                   ? "Show All Agents" : "Show Only \(account.displayName)’s Agents") {
                model.toggleAccountFilter(account.id)
            }
            Divider()
        }
        if let rename { Button("Rename…", action: rename) }
        Button(account.isSignedOut ? "Sign In…" : "Sign In Again…") { model.loginAccount(account.id) }
        Button("Copy Launch Command") { copyToClipboard(account.launchCommand) }
        if !account.isPrimary {
            Divider()
            Button("Hide from the Strip") { model.hideAccount(account.id, true) }
        }
        Divider()
        Button("Add Another Account…") { openAccountsSettings() }
    }
}

/// Settings opens with Accounts on top — where an account is added.
@MainActor func openAccountsSettings() {
    (NSApp.delegate as? AppDelegate)?.openDashboard(tab: .settings)
}

/// One account: a quiet way to add the next. A small person-plus beside the
/// plan header — no card, no strip, nothing to set up until you want it.
struct AddAccountHint: View {
    @State private var hovering = false
    var body: some View {
        Button { openAccountsSettings() } label: {
            Image(systemName: "person.crop.circle.badge.plus")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(hovering ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                .frame(width: 18, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help("Add another Claude account")
        .accessibilityLabel("Add another Claude account")
    }
}

/// "Sign in" — the one action a signed-out card offers.
private struct SignInButton: View {
    @ObservedObject var model: TowerModel
    let account: GAccount
    var compact = false
    @State private var hovering = false
    @State private var copied = false
    var body: some View {
        Button {
            model.loginAccount(account.id) { _ in copied = true }
        } label: {
            Text(copied ? "Command copied" : "Sign in")
                .font(.system(size: compact ? 10 : 11, weight: .semibold))
                .foregroundStyle(TowerDesign.onInk)
                .padding(.horizontal, compact ? 8 : 10).frame(height: compact ? 18 : 21)
                .background(Capsule(style: .continuous)
                    .fill(TowerDesign.ink.opacity(hovering ? 0.85 : 1)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(copied ? "Paste it in a terminal to sign in"
                     : "Open Terminal on `claude /login` for this account")
    }
}

// --------------------------------------------------------------------------- //
// Popover — the strip under the header card
// --------------------------------------------------------------------------- //

/// The accounts, side by side: two → two equal columns; three or more → a
/// compact grid (three across, or two-by-two for four).
struct AccountsStrip: View {
    @ObservedObject var model: TowerModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let list = model.accounts
        let cols = (list.count == 2 || list.count == 4) ? 2 : 3
        let rows = stride(from: 0, to: list.count, by: cols).map {
            Array(list[$0..<min($0 + cols, list.count)])
        }
        VStack(spacing: 6) {
            ForEach(rows.indices, id: \.self) { r in
                HStack(alignment: .top, spacing: 6) {
                    ForEach(rows[r]) { a in
                        AccountCard(model: model, account: a, compact: cols == 3)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    // A short last row keeps the grid's column width.
                    ForEach(0..<(cols - rows[r].count), id: \.self) { _ in
                        Color.clear.frame(maxWidth: .infinity)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 8).padding(.bottom, 4)
        .animation(.tower(TowerDesign.Motion.settle, reduced: reduceMotion),
                   value: list.map(\.id))
        .animation(.tower(TowerDesign.Motion.settle, reduced: reduceMotion),
                   value: model.activeAccountFilter?.id)
    }
}

struct AccountCard: View {
    @ObservedObject var model: TowerModel
    let account: GAccount
    var compact = false
    @AppStorage(PopPref.accountLimits) private var cardLimits = "week"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var renaming = false

    var body: some View {
        let selected = model.activeAccountFilter?.id == account.id
        let dimmed = model.activeAccountFilter != nil && !selected
        let tone = AccountPalette.color(account.slot)
        VStack(alignment: .leading, spacing: compact ? 7 : 9) {
            header
            planBody
                .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 0)
            AccountAgentsLine(counts: model.agentCounts(account),
                              size: compact ? 10 : 10.5, symbolsOnly: compact)
        }
        .padding(.horizontal, compact ? 8 : 10).padding(.vertical, compact ? 8 : 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(hovering ? 0.07 : 0.045))
                // The account's light, barely there — identity, not status.
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(RadialGradient(colors: [tone.opacity(selected ? 0.20 : 0.11), .clear],
                                         center: .topLeading, startRadius: 0,
                                         endRadius: compact ? 90 : 130))
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(selected ? tone.opacity(0.75) : Color.primary.opacity(0.07),
                                  lineWidth: selected ? 1.25 : 0.5)
            }
        }
        .opacity(dimmed ? 0.55 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hovering = h } }
        .onTapGesture {
            guard !renaming else { return }
            withAnimation(.tower(TowerDesign.Motion.settle, reduced: reduceMotion)) {
                model.toggleAccountFilter(account.id)
            }
        }
        .contextMenu { AccountMenu(model: model, account: account) { renaming = true } }
        .help(selected ? "Showing only \(account.displayName)’s agents — click to show all"
                       : "Show only \(account.displayName)’s agents")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(account.displayName) account")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var header: some View {
        HStack(spacing: compact ? 6 : 7) {
            AccountMonogram(account: account, size: compact ? 18 : 22)
            VStack(alignment: .leading, spacing: 0) {
                AccountName(model: model, account: account,
                            size: compact ? 11.5 : 12.5, renaming: $renaming)
                if !compact, let sub = account.plan_label ?? account.org {
                    Text(sub).font(.system(size: 10)).foregroundStyle(.tertiary).lineLimit(1)
                }
            }
            .layoutPriority(1)
            Spacer(minLength: 2)
        }
    }

    @ViewBuilder private var planBody: some View {
        switch model.planLook(account) {
        case .meters(let p):
            meters(p)
        case .signedOut:
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "person.crop.circle.badge.questionmark")
                        .font(.system(size: compact ? 11 : 12))
                    Text("Not signed in")
                        .font(.system(size: compact ? 10.5 : 11.5, weight: .medium))
                }
                .foregroundStyle(.secondary)
                SignInButton(model: model, account: account, compact: compact)
            }
        case .gated(let net):
            note(net ? "wifi.slash" : "location.slash.fill",
                 "Usage paused",
                 net ? "Until the connection steadies" : "Until your location is confirmed",
                 tint: Color(nsColor: .systemOrange))
                .help(model.usageGate(for: model.plan(of: account))?.detail ?? "")
        case .disabled:
            note("gauge.with.dots.needle.0percent", "Live limits off", nil, tint: .secondary)
        case .error(let e):
            note("exclamationmark.circle", "Limits unavailable", e,
                 tint: Color(nsColor: .systemOrange))
                .help(e)
        case .loading:
            HStack(spacing: 6) {
                Spinner(.mini)
                Text("Reading limits…").font(.system(size: 10.5)).foregroundStyle(.secondary)
            }
            .frame(height: compact ? 34 : 44, alignment: .leading)
        }
    }

    /// The plan's limits as quiet rows — label, reset, percent, hairline bar.
    /// The ones picked in Settings → Accounts (Week by default) that this plan
    /// actually has (a Max plan has no session window).
    @ViewBuilder private func meters(_ p: GPlan) -> some View {
        let rows = limitRows(p)
        VStack(alignment: .leading, spacing: compact ? 6 : 8) {
            ForEach(rows, id: \.0) { r in limitRow(r.0, r.1) }
        }
        .animation(.tower(TowerDesign.Motion.settle, reduced: reduceMotion),
                   value: rows.map { $0.1.pct ?? -1 })
    }

    private func limitRows(_ p: GPlan) -> [(String, GPlanBucket)] {
        _ = cardLimits   // re-render when Settings changes the pick
        return PopPref.accountLimitRows(p).map { ($0.label, $0.bucket) }
    }

    private func limitRow(_ label: String, _ b: GPlanBucket) -> some View {
        let pct = b.pct ?? 0
        return VStack(alignment: .leading, spacing: compact ? 3 : 4) {
            HStack(alignment: .firstTextBaseline, spacing: 5) {
                Text(label)
                    .font(.system(size: compact ? 10 : 11, weight: .medium))
                    .foregroundStyle(.secondary)
                if !compact, let r = b.resetShort {
                    Text(r)
                        .font(.system(size: 9.5, weight: .medium)).monospacedDigit()
                        .foregroundStyle(.tertiary).lineLimit(1).fixedSize()
                }
                Spacer(minLength: 2)
                PctText(pct: pct, size: compact ? 11 : 13)
                    .foregroundStyle(pct >= warnAt() ? AnyShapeStyle(meterTint(pct))
                                                     : AnyShapeStyle(.primary))
            }
            ThinBar(fraction: Double(pct) / 100, tint: meterTint(pct),
                    height: compact ? 3 : 4)
        }
        .help(tip(label, pct, b))
    }

    private func tip(_ label: String, _ pct: Int, _ b: GPlanBucket) -> String {
        b.resets_at.map { "\(label): \(pct)% used · resets \(resetClock($0)) (\(b.resetDisplay ?? ""))" }
            ?? "\(label): \(pct)% used"
    }

    private func note(_ symbol: String, _ title: String, _ line: String?, tint: Color) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: compact ? 10 : 11, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: compact ? 10.5 : 11.5, weight: .semibold))
                if let line, !compact {
                    Text(line).font(.system(size: 10)).foregroundStyle(.secondary)
                        .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(minHeight: compact ? 34 : 44, alignment: .center)
    }
}

// --------------------------------------------------------------------------- //
// Dashboard — the same accounts, roomier: bigger rings for the session AND the
// week (and Fable, if you track it), reset times, who's signed in.
// --------------------------------------------------------------------------- //
struct DashAccountsStrip: View {
    @ObservedObject var model: TowerModel
    @Environment(\.dashLayout) private var layout
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let list = model.accounts
        // As many across as keep each card ≥ ~340 pt; wrap the rest.
        let fit = max(1, Int((layout.width - 48 + DashStyle.gap) / (340 + DashStyle.gap)))
        let cols = min(list.count, max(fit, 1))
        let rows = stride(from: 0, to: list.count, by: cols).map {
            Array(list[$0..<min($0 + cols, list.count)])
        }
        VStack(spacing: DashStyle.gap) {
            ForEach(rows.indices, id: \.self) { r in
                HStack(alignment: .top, spacing: DashStyle.gap) {
                    ForEach(rows[r]) { a in
                        DashAccountCard(model: model, account: a)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    ForEach(0..<(cols - rows[r].count), id: \.self) { _ in
                        Color.clear.frame(maxWidth: .infinity)
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .animation(.tower(TowerDesign.Motion.settle, reduced: reduceMotion),
                   value: model.activeAccountFilter?.id)
    }
}

struct DashAccountCard: View {
    @ObservedObject var model: TowerModel
    let account: GAccount
    @AppStorage(PopPref.accountLimits) private var cardLimits = "week"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var renaming = false

    var body: some View {
        let selected = model.activeAccountFilter?.id == account.id
        let dimmed = model.activeAccountFilter != nil && !selected
        let tone = AccountPalette.color(account.slot)
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 11) {
                AccountMonogram(account: account, size: 34)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 7) {
                        AccountName(model: model, account: account, size: 15, renaming: $renaming)
                        if let label = account.plan_label { Chip(text: label) }
                    }
                    Text(account.identityLine ?? abbreviatedDir(account.dir))
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                }
                .layoutPriority(1)
                Spacer(minLength: 8)
                AccountAgentsLine(counts: model.agentCounts(account), size: 11.5)
            }
            planBody
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background {
            ZStack {
                DashStyle.surface(hovering ? DashStyle.fillHover : DashStyle.fill)
                RoundedRectangle(cornerRadius: DashStyle.radius, style: .continuous)
                    .fill(RadialGradient(colors: [tone.opacity(selected ? 0.18 : 0.10), .clear],
                                         center: .topLeading, startRadius: 0, endRadius: 220))
                if selected {
                    RoundedRectangle(cornerRadius: DashStyle.radius, style: .continuous)
                        .strokeBorder(tone.opacity(0.75), lineWidth: 1.25)
                }
            }
        }
        .opacity(dimmed ? 0.6 : 1)
        .contentShape(RoundedRectangle(cornerRadius: DashStyle.radius, style: .continuous))
        .onHover { h in withAnimation(.easeOut(duration: 0.15)) { hovering = h } }
        .onTapGesture {
            guard !renaming else { return }
            withAnimation(.tower(TowerDesign.Motion.settle, reduced: reduceMotion)) {
                model.toggleAccountFilter(account.id)
            }
        }
        .contextMenu { AccountMenu(model: model, account: account) { renaming = true } }
        .help(selected ? "Showing only \(account.displayName)’s agents — click to show all"
                       : "Show only \(account.displayName)’s agents")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder private var planBody: some View {
        switch model.planLook(account) {
        case .meters(let p):
            let _ = cardLimits   // re-render when Settings changes the pick
            let limits: [(String, GPlanBucket?)] = PopPref.accountLimitRows(p)
                .map { ($0.label, Optional($0.bucket)) }
            // Rings with their words beside them when the card is wide; the
            // words tuck under each ring when it isn't.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 18) {
                    ForEach(limits, id: \.0) { l in meter(l.0, l.1, stacked: false) }
                    Spacer(minLength: 0)
                }
                HStack(alignment: .top, spacing: 10) {
                    ForEach(limits, id: \.0) { l in
                        meter(l.0, l.1, stacked: true).frame(maxWidth: .infinity)
                    }
                }
            }
            .shimmer(p.refreshing == true)
        case .signedOut:
            HStack(spacing: 10) {
                Image(systemName: "person.crop.circle.badge.questionmark")
                    .font(.system(size: 18)).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Not signed in").font(.system(size: 13, weight: .semibold))
                    Text("Sign in once and its limits and agents show up here.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                SignInButton(model: model, account: account)
            }
            .frame(minHeight: 58)
        case .gated:
            UsagePaused(model: model, plan: model.plan(of: account)).frame(minHeight: 58)
        case .disabled:
            Text("Live limits are off — turn them on in Settings.")
                .font(.system(size: 12)).foregroundStyle(.secondary).frame(minHeight: 58)
        case .error(let e):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(Color(nsColor: .systemOrange))
                Text("Limits unavailable — \(e)").font(.system(size: 12))
                    .foregroundStyle(.secondary).lineLimit(2)
            }
            .frame(minHeight: 58)
        case .loading:
            HStack(spacing: 8) {
                Spinner(.small)
                Text("Reading /usage…").font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .frame(minHeight: 58)
        }
    }

    @ViewBuilder private func meter(_ label: String, _ b: GPlanBucket?, stacked: Bool) -> some View {
        if let b, let pct = b.pct {
            let ring = ZStack {
                RingGauge(fraction: Double(pct) / 100, tint: meterTint(pct), lineWidth: stacked ? 5.5 : 6)
                PctText(pct: pct, size: stacked ? 13 : 14)
            }
            .frame(width: stacked ? 52 : 58, height: stacked ? 52 : 58)
            let words = VStack(alignment: stacked ? .center : .leading, spacing: 2) {
                Text(label).font(.system(size: 12, weight: .medium))
                if let r = stacked ? b.resetShort.map { "↻ \($0)" } : b.resetDisplay.map({ "resets \($0)" }) {
                    Text(r).font(.system(size: 10.5)).monospacedDigit()
                        .foregroundStyle(.tertiary).lineLimit(1).fixedSize()
                }
            }
            Group {
                if stacked {
                    VStack(spacing: 6) { ring; words }
                } else {
                    HStack(spacing: 10) { ring; words }
                }
            }
            .help(b.resets_at.map { "\(label): \(pct)% used · resets \(resetClock($0))" }
                  ?? "\(label): \(pct)% used")
            .animation(.tower(TowerDesign.Motion.settle, reduced: reduceMotion), value: pct)
        }
    }
}

func abbreviatedDir(_ dir: String?) -> String {
    guard let dir else { return "" }
    return (dir as NSString).abbreviatingWithTildeInPath
}

// --------------------------------------------------------------------------- //
// Settings → Accounts — every account (hidden ones too): its name, how to
// launch it, sign in, show or hide; and adding one, start to finish.
// --------------------------------------------------------------------------- //
struct AccountsSettingsSection: View {
    @ObservedObject var model: TowerModel
    @AppStorage(PopPref.accountLimits) private var cardLimits = "week"
    @AppStorage(PopPref.menubarAccounts) private var menubar = "week"

    var body: some View {
        Section {
            ForEach(model.allAccounts) { a in
                AccountSettingsRow(model: model, account: a)
            }
            AddAccountRow(model: model)
        } header: {
            Text("Accounts")
        } footer: {
            Text("Tower finds each Claude Code login on its own — `~/.claude` and any `CLAUDE_CONFIG_DIR` your shell sets — and reads every account’s limits with its own sign-in.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
        }
        if model.allAccounts.count > 1 {
            Section {
                LabeledContent("Cards show") {
                    HStack(spacing: 6) {
                        limitToggle("session", "Session")
                        limitToggle("week", "Week")
                        limitToggle("fable", "Fable")
                    }
                }
                Picker("Menu bar shows", selection: $menubar) {
                    Text("Icon only").tag("off")
                    Text("Session % per account").tag("session")
                    Text("Week % per account").tag("week")
                    Text("Closest limit per account").tag("auto")
                }
                .onChange(of: menubar) { (NSApp.delegate as? AppDelegate)?.updateIcon() }
            } header: {
                Text("Account limits")
            } footer: {
                Text("A limit a plan doesn’t have is left out — Max plans have no session window.")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
        }
    }

    private func limitToggle(_ key: String, _ label: String) -> some View {
        let on = Set(cardLimits.split(separator: ",").map(String.init))
        return Toggle(label, isOn: Binding(
            get: { on.contains(key) },
            set: { v in
                var next = on
                if v { next.insert(key) } else { next.remove(key) }
                if next.isEmpty { return }     // at least one limit stays on
                cardLimits = ["session", "week", "fable"].filter(next.contains)
                    .joined(separator: ",")
            }))
            .toggleStyle(.button)
            .controlSize(.small)
    }
}

struct AccountSettingsRow: View {
    @ObservedObject var model: TowerModel
    let account: GAccount
    @State private var draft = ""
    @State private var copied = false
    @FocusState private var editing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                AccountMonogram(account: account, size: 28)
                    .opacity(account.hidden == true ? 0.45 : 1)
                VStack(alignment: .leading, spacing: 2) {
                    TextField("Name", text: $draft, prompt: Text(account.displayName))
                        .textFieldStyle(.plain)
                        .labelsHidden()
                        .font(.system(size: 13, weight: .semibold))
                        .focused($editing)
                        .onSubmit(commit)
                        .onChange(of: editing) { _, f in if !f { commit() } }
                    Text(subtitle).font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                if account.isSignedOut {
                    SignInButton(model: model, account: account)
                } else {
                    Button("Sign In…") { model.loginAccount(account.id) }
                        .controlSize(.small)
                        .help("Open Terminal on `claude /login` for this account")
                }
                Toggle("", isOn: Binding(
                    get: { account.hidden != true },
                    set: { model.hideAccount(account.id, !$0) }))
                    .labelsHidden().toggleStyle(.tower).controlSize(.mini)
                    .disabled(account.isPrimary)
                    .help(account.isPrimary ? "The primary account always shows"
                                            : "Show this account in the strip")
            }
            HStack(spacing: 8) {
                Image(systemName: "terminal").font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                Text(account.launchCommand)
                    .font(TowerDesign.Font.mono(11))
                    .textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 6)
                Button(copied ? "Copied" : "Copy") {
                    copyToClipboard(account.launchCommand)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { copied = false }
                }
                .buttonStyle(.link).font(.system(size: 11))
                .help("Copy the command that opens this account")
            }
            .padding(.horizontal, 9).frame(height: 26)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.05)))
            .padding(.leading, 38)
        }
        .padding(.vertical, 3)
        .onAppear { draft = account.custom_name == true ? account.displayName : "" }
        .onChange(of: account.displayName) { _, n in
            if !editing { draft = account.custom_name == true ? n : "" }
        }
    }

    private var subtitle: String {
        [account.plan_label, account.identityLine ?? abbreviatedDir(account.dir),
         account.hidden == true ? "hidden" : nil]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// Empty restores the derived name (the daemon's rule).
    private func commit() {
        let n = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let current = account.custom_name == true ? account.displayName : ""
        guard n != current else { return }
        model.renameAccount(account.id, n)
    }
}

/// Name it → Add → the line for your shell, Copy, and "Sign in now".
struct AddAccountRow: View {
    @ObservedObject var model: TowerModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var name = ""
    @State private var busy = false
    @State private var result: [String: Any]?
    @State private var failed: String?
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 20)).foregroundStyle(.tertiary)
                    .frame(width: 28)
                TextField("Add an account", text: $name, prompt: Text("Add an account — name it, e.g. Client"))
                    .textFieldStyle(.plain).labelsHidden().font(.system(size: 13))
                    .onSubmit(add)
                Spacer(minLength: 8)
                if busy { Spinner(.small) }
                Button("Add", action: add)
                    .buttonStyle(InkButtonStyle())
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || busy)
            }
            if let failed {
                Text(failed).font(.system(size: 11)).foregroundStyle(Color(nsColor: .systemOrange))
                    .padding(.leading, 38)
            }
            if let r = result {
                added(r).padding(.leading, 38)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(.vertical, 3)
        .animation(.tower(TowerDesign.Motion.settle, reduced: reduceMotion), value: result != nil)
    }

    @ViewBuilder private func added(_ r: [String: Any]) -> some View {
        let line = (r["alias_line"] as? String) ?? (r["launch"] as? String) ?? ""
        let id = r["id"] as? String
        VStack(alignment: .leading, spacing: 8) {
            Label("Added. Put this line in your shell profile (~/.zshrc) to open it by name:",
                  systemImage: "checkmark.circle.fill")
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .labelStyle(.titleAndIcon)
            HStack(spacing: 8) {
                Text(line).font(TowerDesign.Font.mono(11)).textSelection(.enabled)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 6)
                Button(copied ? "Copied" : "Copy") {
                    copyToClipboard(line); copied = true
                }
                .buttonStyle(.link).font(.system(size: 11))
            }
            .padding(.horizontal, 9).padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.05)))
            HStack(spacing: 8) {
                if let id {
                    Button("Sign In Now") { model.loginAccount(id) }
                        .buttonStyle(InkButtonStyle())
                }
                Button("Done") { result = nil; copied = false }
                    .buttonStyle(.link).font(.system(size: 11))
            }
        }
    }

    private func add() {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !n.isEmpty, !busy else { return }
        busy = true; failed = nil; result = nil; copied = false
        model.addAccount(n) { res in
            busy = false
            if let res, res["ok"] as? Bool != false, res["error"] == nil {
                result = res; name = ""
            } else {
                failed = (res?["error"] as? String).map { "Couldn’t add it — \($0)" }
                    ?? "Tower didn’t answer — is the guard running?"
            }
        }
    }
}
