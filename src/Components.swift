// Tower — shared SwiftUI components: shimmer, danger alerts, subagent trees.

import SwiftUI

// Modern shimmer that sweeps across the masked content while active. Driven by
// a TimelineView that is paused off screen, never a `repeatForever` animation:
// that loop lives on in the view's @State after the overlay is removed and kept
// a closed popover rendering every frame.
struct Shimmer: ViewModifier {
    var active: Bool
    @Environment(\.surfaceVisible) private var visible
    func body(content: Content) -> some View {
        content.overlay {
            if active && visible {
                TimelineView(.animation(minimumInterval: 1.0 / 60, paused: false)) { tl in
                    let t = tl.date.timeIntervalSinceReferenceDate
                    let phase = -0.8 + 1.9 * (t / 1.1).truncatingRemainder(dividingBy: 1)
                    GeometryReader { g in
                        LinearGradient(colors: [.clear, Color.white.opacity(0.85), .clear],
                                       startPoint: .leading, endPoint: .trailing)
                            .frame(width: g.size.width * 0.6)
                            .offset(x: phase * g.size.width * 1.5)
                            .blendMode(.plusLighter)
                    }
                }
                .allowsHitTesting(false)
                .mask(content)
            }
        }
    }
}
extension View { func shimmer(_ active: Bool) -> some View { modifier(Shimmer(active: active)) } }

// Two-stage confirmation for anything that lets Claude reach the API WITHOUT
// the guard (route off, enforce off, quit). Wording escalates when agents are
// working right now. Attach once per surface; the model drives both stages and
// only the surface that asked presents them. It warns, it never blocks: two
// clicks and the guard is off.
//
// Each alert's isPresented setter clears ONLY its own stage. SwiftUI calls that
// setter after a button's action runs, so a setter that cancelled everything
// wiped the stage-2 request stage 1 had just handed over — the second alert
// never appeared, the switch snapped back on, and the only way to turn the
// guard off was to quit Tower. Cancel buttons cancel; stage 1's confirm hands
// over to stage 2 on a later runloop turn (TowerModel.confirmDangerStage1).
struct DangerAlerts: ViewModifier {
    @ObservedObject var model: TowerModel
    let surface: DangerSurface
    func body(content: Content) -> some View {
        let d1 = model.danger1?.surface == surface ? model.danger1 : nil
        let d2 = model.danger2?.surface == surface ? model.danger2 : nil
        content
            .alert(d1?.title ?? "",
                   isPresented: Binding(get: { d1 != nil },
                                        set: { if !$0 { model.dismissDanger1() } }),
                   presenting: d1) { d in
                Button("Cancel", role: .cancel) { model.cancelDanger() }
                Button(d.confirmLabel, role: .destructive) {
                    model.confirmDangerStage1()
                }
            } message: { d in
                Text(dangerBody(d.message))
            }
            // Stage 2 hangs off its own (invisible) view: two alerts chained
            // on one view can swallow the second presentation.
            .background {
                Color.clear
                    .alert("Are you absolutely sure?",
                           isPresented: Binding(get: { d2 != nil },
                                                set: { if !$0 { model.dismissDanger2() } }),
                           presenting: d2) { _ in
                        Button("Keep the guard on", role: .cancel) { model.cancelDanger() }
                        Button("Yes, disable protection", role: .destructive) {
                            model.confirmDangerStage2()
                        }
                    } message: { _ in
                        Text("This lets Claude Code reach the API with NO location "
                             + "guard — requests can go out from the wrong country. "
                             + dangerAgentClause())
                    }
            }
    }
    private func dangerBody(_ base: String) -> String {
        model.agentsWorking > 0
            ? base + "\n\n⚠︎ " + dangerAgentClause()
            : base
    }
    private func dangerAgentClause() -> String {
        let n = model.agentsWorking
        return n > 0
            ? "\(n) Claude agent\(n == 1 ? " is" : "s are") working right now "
              + "and will immediately send unguarded requests."
            : "No agents are working right now."
    }
}
extension View {
    func dangerAlerts(_ model: TowerModel, surface: DangerSurface) -> some View {
        modifier(DangerAlerts(model: model, surface: surface))
    }
}

// --------------------------------------------------------------------------- //
// Subagents — a parent's fan-out, drawn as a tree hanging off its model mark.
// A hairline rail drops from the parent's glyph; each child branches off it
// with a status node (a solid neutral dot while running, a
// quiet check once done). Running children read in full, finished ones step
// back to tertiary. No motion of its own: the rail grows/shrinks with the
// list (state change), it never pulses.
// --------------------------------------------------------------------------- //
struct SubagentTree: View {
    let subagents: [GSubagent]
    /// x of the rail, in the tree's own coordinates (the parent glyph's center).
    var rail: CGFloat = TowerDesign.Size.rowGlyph / 2
    /// Rows shown before the rest fold into "+N more".
    var limit: Int = 4
    /// Wide surfaces add each child's live activity and tool count.
    var detailed: Bool = false

    var body: some View {
        let shown = Array(subagents.prefix(limit))
        let rest = subagents.count - shown.count
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(shown.enumerated()), id: \.element.id) { i, sub in
                SubagentNode(sub: sub, rail: rail,
                             last: i == shown.count - 1 && rest == 0,
                             detailed: detailed)
            }
            if rest > 0 {
                let running = subagents.dropFirst(limit).filter(\.working).count
                HStack(spacing: 0) {
                    TreeRail(last: true).frame(width: rail + 10)
                    Text("+\(rest) more" + (running > 0 ? " · \(running) running" : ""))
                        .font(TowerDesign.Font.caption.weight(.medium))
                        .foregroundStyle(.tertiary)
                }
                .frame(height: 16)
                .towerRow()
            }
        }
    }
}

struct SubagentNode: View {
    let sub: GSubagent
    let rail: CGFloat
    let last: Bool
    let detailed: Bool

    var body: some View {
        HStack(spacing: 0) {
            TreeRail(last: last)
                .frame(width: rail + 10)
                .overlay(alignment: .trailing) { node.offset(x: 3.5) }
            HStack(spacing: 6) {
                Text(sub.typeName)
                    .font(TowerDesign.Font.mono(9.5))
                    .foregroundStyle(sub.working ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
                    .padding(.horizontal, 5).frame(height: 15)
                    .background(RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(Color.primary.opacity(sub.working ? 0.09 : 0.05)))
                Text(sub.desc ?? sub.now)
                    .font(TowerDesign.Font.activity)
                    .foregroundStyle(sub.working ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                    .lineLimit(1).truncationMode(.tail)
                if detailed, sub.desc != nil {
                    Text(sub.now)
                        .font(TowerDesign.Font.activity).foregroundStyle(.tertiary)
                        .lineLimit(1).truncationMode(.tail)
                        .layoutPriority(-1)
                }
                Spacer(minLength: 6)
                if detailed, let n = sub.tools, n > 0 {
                    Text("\(n) ✓").font(TowerDesign.Font.counter).foregroundStyle(.tertiary)
                }
                Text(sub.elapsed)
                    .font(TowerDesign.Font.counter)
                    .foregroundStyle(sub.working ? AnyShapeStyle(.secondary) : AnyShapeStyle(.quaternary))
            }
            .padding(.leading, 8)
        }
        .frame(height: 19)
        .help(sub.desc.map { "\($0)\n\(sub.now)" } ?? sub.now)
        .towerRow()
    }

    @ViewBuilder private var node: some View {
        if sub.working {
            Circle().fill(Color.primary.opacity(0.7)).frame(width: 6, height: 6)
        } else {
            Image(systemName: "checkmark")
                .font(.system(size: 7, weight: .heavy))
                .foregroundStyle(.tertiary)
                .frame(width: 7, height: 7)
        }
    }
}

/// One segment of the rail: down through the row (or to its middle, for the
/// last child) with a rounded elbow out to the node.
struct TreeRail: View {
    let last: Bool
    var body: some View {
        Canvas { ctx, size in
            let x = size.width - 10, mid = size.height / 2, r: CGFloat = 4
            var p = Path()
            p.move(to: CGPoint(x: x, y: 0))
            p.addLine(to: CGPoint(x: x, y: mid - r))
            p.addQuadCurve(to: CGPoint(x: x + r, y: mid), control: CGPoint(x: x, y: mid))
            p.addLine(to: CGPoint(x: size.width - 1, y: mid))
            if !last {
                p.move(to: CGPoint(x: x, y: mid - r))
                p.addLine(to: CGPoint(x: x, y: size.height))
            }
            ctx.stroke(p, with: .color(.primary.opacity(0.16)), lineWidth: 1)
        }
    }
}

/// The only spinner Tower uses. A `ProgressView` animates forever — even in a
/// closed popover or dashboard, which stay mounted and, while hidden, stop
/// following the model. A spinner frozen into a hidden tree (e.g. the popover's
/// "Starting up…" from launch) then re-rendered SwiftUI every display frame for
/// as long as the app ran. Off screen this is a still, same-sized placeholder.
struct Spinner: View {
    var size: ControlSize = .small
    @Environment(\.surfaceVisible) private var visible
    init(_ size: ControlSize = .small) { self.size = size }
    var body: some View {
        if visible {
            ProgressView().controlSize(size)
        } else {
            let d: CGFloat = size == .mini ? 10 : 16
            Color.clear.frame(width: d, height: d)
        }
    }
}
