# CLAUDE.md

Tower: a control tower for your Claude agents — pin Claude Code to a country
(the fence), isolate network faults (the weather), watch usage, and monitor
every running Claude agent. One daemon, two front-ends (menubar app + terminal
dashboard). Formerly Geo Guard, then Corral.

It guards Claude Code (every Claude account on the machine — see
docs/ACCOUNTS.md) and *observes* Codex read-only; it is an **honest status layer** — a little helper
so Claude is never confused by a shifting location. If something looks wrong
(off-country, unstable net, a blocked request), that is the app *doing its job*
and reporting the truth, not the app being broken. There is no need to quit it
when you see a fault — quitting only removes the guard and routes Claude back to
a direct connection. Leave it running; it will clear itself when the underlying
condition (your location or your connection) recovers.

## Layout
- `src/towerd.py` — the daemon (proxy + geo + usage + plan + net health +
  agent monitor + file IPC). stdlib only.
- `src/*.swift` — native menu-bar app (main / AppDelegate / Model /
  DesignSystem / Glyph / StatusIcon / Popover / Dashboard / Notifier /
  Components).
- `src/Glyph.swift` — the identity marks: the tower **radar** (guard status,
  five animated states) and the still per-model marks. One geometry backs both
  the live SwiftUI `Canvas` views and the menu-bar `ImageRenderer` templates.
- `src/tower-tui.py` — terminal dashboard (curses, stdlib only).
- `src/tower-tray.py` — the Linux top-bar front-end (the menu-bar app's
  counterpart): GTK3 + AyatanaAppIndicator3 via the distro's `python3-gi`, a
  StatusNotifierItem whose radar is a **Cairo port of `drawRadar()`** (same
  0…100 box, same five states, same lamp — port changes, don't reinvent them).
  Frames are pre-rendered per (state, awake) into `~/.cache/tower/icons`
  because SNI carries an icon *name*, not a surface, and the host only reloads
  when the name changes.
- `src/_linux.py` / `src/_win.py` + `src/_wincurses.py` — the per-OS edges,
  imported only on their own platform. Linux: `systemd-inhibit` keep-awake
  (idle **and** the lid, no admin; its holder watches the daemon's pid so a
  kill -9 can't leave the machine sleepless), `/proc/<pid>/cwd` instead of
  `lsof -d cwd`, and tmux-only tab focus (no `osascript`). No TCC there, so
  `_PROTECTED_ROOTS` is empty.
- `Tower Identity Study.html` — the radar + model marks, live (design reference).
- `build.sh` — compiles the app bundle from `src/` (`-target arm64-apple-macos14.0`).
- `packaging/deb/` — the Debian/Ubuntu package: `build.sh` (plain `dpkg-deb`,
  no debhelper), the systemd **user** unit, wrappers, man pages, and
  `ci-smoke.sh` (install → run → SIGTERM un-routes → remove, in a container).
- `docs/` — ARCHITECTURE.md, DESIGN.md, APP.md, TUI.md, LINUX.md, ACCOUNTS.md.
- One Debian package with all three parts. GTK3 + the indicator bindings are
  **Recommends, never Depends** — that is what lets the same .deb install on a
  headless box (`--no-install-recommends`) and still arm the guard there. So
  `tower-tray` must degrade in words, not a traceback, when they are absent;
  `ci-smoke.sh` tests both halves of that bargain.

## Build / run
- `./build.sh` then `open "Tower.app"`.
- TUI: `python3 "Tower.app/Contents/Resources/tower-tui.py"`.
- Deb: `packaging/deb/build.sh` → `dist/tower_<version>_all.deb`. Verify on a
  release you claim: `docker run --rm -v "$PWD:/pkg" -w /pkg ubuntu:22.04 bash
  packaging/deb/ci-smoke.sh dist/tower_<v>_all.deb`. The version comes from
  `src/Info.plist`, same as `release.sh` — one place to bump.
- Tray, live: `python3 src/tower-tray.py`. To *see* the panel without a
  session, reparent its child into a `Gtk.OffscreenWindow` and
  `get_surface().write_to_png(...)` — X11/Wayland screen grabs of it come back
  black, and GNOME refuses `org.gnome.Shell.Screenshot` to plain callers.

## Invariants — don't break these
- **Never route Claude via the shell.** Routing edits `~/.claude/settings.json`
  `env` only (`HTTPS_PROXY`/`HTTP_PROXY`, plus `CLAUDE_CODE_RETRY_WATCHDOG` /
  `CLAUDE_CODE_MAX_RETRIES` so a blocked/outaged request stays PENDING in
  Claude's native retry spinner instead of erroring, and
  `CLAUDE_STREAM_FIRST_BYTE_TIMEOUT_MS` + `API_TIMEOUT_MS` so a long chat's
  multi-MB request on a slow link isn't aborted before its first byte — the
  second is the ceiling that caps the first, so they move together). Shell aliases broke the
  `claude` command before. `route_off` removes those keys, but leaves a
  retry value the user customised themselves (`RETRY_ENV`).
- **Fail-closed:** a Claude request is allowed ONLY when *confirmed* inside the
  target country AND the network has a usable path to Anthropic. Anything
  uncertain — location checking/cached/errored, or the net offline/captive/
  edge-unreachable — is blocked. There is no allow-through fallback; the cure
  for false blocks is durable, accurate detection (multi-source geo in
  `geo_loop`), not letting unconfirmed traffic through. `claude -p /usage` is
  itself a Claude request: it is gated on the *same* predicate as the proxy
  (`State.usage_allowed()` — `claude_allowed()` while the guard is enforcing)
  and never runs off-country or on an unstable net while the guard is ON. Once
  the user has switched the guard off, usage runs like Claude itself does:
  direct. Never make the user quit Tower to see their usage.
  The one intentional pass-through: while routing is ON the gate is fully
  fail-closed, but a double-confirmed route-OFF sets `State.routed = False`, which
  makes `should_block` a pass-through for sessions still pinned to the proxy —
  the same direct, unguarded connection new sessions get. "Off means off," not
  "stuck-gated." A double-confirmed quit is the same off: its lingering relay
  passes pinned sessions through rather than stranding them on ECONNREFUSED. `state.routed` may only be flipped by the double-confirmed route
  command or the persisted `cfg["routed"]`; it never fails open on its own.
- **Block with 503, never 403 — the block is PENDING, not FAILED.** A blocked
  Claude request is *held* a few seconds (re-checking so a sub-second blip
  clears with no visible retry), then answered `503 + Retry-After`. Claude Code
  retries 5xx into its native "Retrying · attempt x/y" spinner — the durable
  "pending" UX that resumes on its own when the guard clears — but treats 403 as
  broken auth and kills the turn. The long-outage tolerance comes from the retry
  budget (`RETRY_ENV`), NOT from a long hold: the hold is pre-CONNECT and a long
  one risks tripping the client's tunnel connect timeout. Don't "fix" the block
  by returning 403, and don't stretch `BLOCK_HOLD_S` to cover outages.
- **Usage can't be shown when the guard is on but not passing.** When `/usage`
  is gated, front-ends show a *spacious, honest message* (not stale numbers) that
  says whether it's the **connection** (net) or the **location/VPN** (geo) —
  driven by `plan.gate_reason` / `guard.net_ok`, never guessed. Front-ends
  treat `guard.claude_allowed == false` as gated ONLY while routing is installed
  and enforcing; switched off, usage shows. A login with no plan (signed out,
  API key, Bedrock) replaces the reading wholesale (`plan.no_plan`) — the
  reason in words, never the old numbers under it.
- **No Claude request on an unstable connection.** "Unstable" = no trustworthy
  path to Anthropic (offline / captive portal / edge unreachable), NOT merely
  slow — a "degraded" (high-latency but reachable) link still allows traffic.
  `NetMonitor` publishes `state.net_ok`; it *does* feed `should_block()`.
- **On by default.** Opening the app starts the daemon, and the daemon routes
  Claude on startup unless you've *explicitly* turned routing off
  (`cfg["routed"] == False`). You never have to arm it by hand.
- **The proxy endpoint is durable.** A Claude session captures `HTTPS_PROXY` once
  at launch and can never change it, so the proxy address must not move under it.
  `bind_proxy` prefers the *same* port every run (persisted `cfg["proxy_port"]`,
  retrying briefly for a dying predecessor) so a pinned session survives a daemon
  restart; the app's pollTimer respawns a daemon that dies unexpectedly (kill -9);
  and `route_off` runs on every clean exit *and* via `atexit`. A confirmed quit
  doesn't close the port either: the daemon releases its lock and lingers as a
  pass-through **relay** (`_relay_for_pinned`) until every claude process launched
  while routed has exited; the next daemon evicts it (`_evict_relay`, gated on the
  relay's flock) and reclaims the same port. Don't reintroduce port drift or an
  endpoint that vanishes mid-session — that is the "only a new chat works" /
  ECONNREFUSED-after-quit bug.
- **Never let a live tunnel carry a short timeout.** `socket.create_connection`
  leaves its connect timeout ON the socket, so the relay must reset it
  (`_upstream_connect` → `settimeout(TUNNEL_IDLE_S)`); a short idle timeout
  silently guillotines slow-first-byte and idle keep-alive tunnels mid-session.
  And idle means *both* directions quiet: a request sends nothing back until it
  has arrived whole, so the upstream-read half hears only silence while a big
  body crawls up a slow link. Each `_pipe` half gets the other's ledger and a
  read timeout ends it only when the other half has stopped too
  (`_still_moving`) — never time one direction out on its own.
  Sockets on the hot path also set `TCP_NODELAY` (Nagle batches streamed tokens).
  The flip side — cut what is *dead*, never what is *slow*: the upstream leg
  carries TCP keepalive + a retransmission drop time (`UPSTREAM_KEEPIDLE_S`…),
  so a silently dead path (VPN reconnect, dropped NAT flow) reaches Claude as a
  closed connection within ~2 min instead of a full first-byte-window stall.
- **Dangerous switch-offs are double-confirmed.** Anything that lets Claude
  reach the API *without* the guard — turning routing off, disabling
  enforcement, quitting/stopping the guard — is a destructive action. Both
  front-ends must **warn hard and require a second, explicit confirmation**
  before it takes effect, and the warning must call out how many agents are
  *working right now* (they'd immediately send unguarded requests), and quit/stop
  additionally calls out how many chats are *pinned to the proxy* (they keep
  working through the relay, but unguarded, until Tower is reopened). Turning the
  guard *on* stays one tap; only the off-direction is gated. App: `TowerModel.requestDanger` + `DangerAlerts` +
  `proxyPinnedCount`; TUI: `danger_confirm` + `_pinned_note`; tray:
  `TowerTray.danger` (two `_ask` dialogs) + `proxy_pinned_count`. A toggle in
  the off-direction must snap back to ON until the second confirmation lands —
  never leave a switch showing a state the daemon isn't in. The warning must
  never *block*: both stages have to be reachable. `DangerAlerts` once dropped
  stage 2 (dismissing alert 1 ran `cancelDanger()` and wiped it), so the switch
  could never be turned off and people quit Tower instead — each alert clears
  only its own stage, and stage 2 is presented on the next runloop turn.
- **The package starts nothing; the dashboard does.** The `.deb`'s `postinst`
  never enables or starts the daemon (root has no user session to enable it in,
  and a proxy that rewrites `~/.claude/settings.json` should be a knowing
  choice). "On by default" is preserved by `tower` → `ensure_daemon()`, exactly
  as opening the app preserves it on macOS; the systemd **user** unit is the
  opt-in login-item analog. `prerm` SIGTERMs running daemons only on a real
  *remove* (each un-routes on its way out); an *upgrade* leaves them running,
  so the guard and every pinned chat survive it.
- **Never trip a macOS permission prompt.** Tower must never make macOS ask for
  Photos / Music / Contacts / Desktop / Documents / Downloads. Two rules keep it
  hermetic: (1) the daemon NEVER opens or enumerates anything under a
  TCC-protected folder — guard every filesystem read with `_is_protected()`
  (`_PROTECTED_ROOTS`); an agent working there still gets a row, but derive its
  fields from the path string, not I/O (no git-root/branch/collision reads).
  (2) Every `claude -p /usage` runs sandboxed — empty `ZDOTDIR` (no shell rc is
  sourced), `--strict-mcp-config` + empty `--mcp-config` (no MCP servers spawn),
  a neutral `cwd=CONFIG_DIR`, and `--no-session-persistence`. The CLI itself is
  located by plain stats of known install paths (`find_claude`), never by asking
  a login shell. The only prompts Tower may ever cause are
  Notifications (lazy, first real alert) and Terminal/iTerm control (only on a
  user-initiated focus). Keep-awake — lid-closed included — needs no password
  (`kPMSetClamshellSleepState`); don't reintroduce an admin prompt for it.
- **Observe, never steer, Claude Code sessions.** The agent monitor is fed by
  HTTP hooks Tower adds to `~/.claude/settings.json` (`hooks_on`, next to the
  routing env; the user's own hooks are never touched, and `hooks_off` removes
  ours on every exit and Reset). The hook endpoint always answers an empty 200 —
  never a decision, never a block — and Tower never injects input. Don't infer
  agent status from transcripts again; the hooks are the source of truth.
  **Needs-you is earned, not flashed:** a permission request or a Stop must
  stand (`PERM_SETTLE_S` / `DONE_SETTLE_S`) before it counts, a Stop with
  subagents still out stays working, and a session whose process exits without
  a SessionEnd is *gone*, never *failed*. Mid-work noise must never reach the
  needs-you count.
  **Rows hold still:** working agents (and running subagents) sit in the order
  they *started*, ties broken by id; needs-you by rank, then when it began;
  resting by when it went quiet. Never sort a list by `last_activity`, tier or
  anything a hook event moves: with many agents at work the rows swapped on
  every update and clicks landed on the wrong one. Daemon `rows.sort`, app
  `stableBefore`, TUI `agents_view`, tray `working.sort` all follow this.
- **Claude Desktop is fenced per app, never system-wide.** Tower opens it with
  Chromium's `--proxy-server` pointed at its proxy — covering its chats and the
  Claude Code it runs. Never change the macOS system proxy / PAC settings, and
  never quit the user's Desktop without an explicit relaunch click. "Claude on
  the web" is claude.ai in a Chrome-family app window on a **Tower-only
  profile** (`--user-data-dir` + `--proxy-server`): guarded, but a separate
  sign-in, never the user's own Chrome profile — say so wherever it's offered.
  Both are *launchers*, not monitors (Tower sees no live activity from either):
  the popover's "Claude apps" section is **off by default** (Settings adds it),
  the dashboard offers them from its toolbar's **Open Claude** menu, the TUI
  from its actions. Desktop running unguarded is amber, and its fix is the
  explicit "Relaunch guarded".
- **Every Claude account is guarded and observed.** An account is a Claude Code
  config dir (`~/.claude`, `~/.claude-work` via `CLAUDE_CONFIG_DIR`, …), found
  with zero setup (`Accounts`: shell-rc aliases, `~/.claude-*`, running
  processes' env, hook transcript paths). `route_on`/`route_off`/`hooks_on`/
  `hooks_off` cover EVERY known account's settings.json (`_settings_paths`),
  deduped by realpath and written *through* symlinks — never replace a linked
  settings.json with a copy. Each account's `/usage` runs with its own
  `CLAUDE_CONFIG_DIR` on its own activity (secondaries: full probes only, slower
  floor; the fast mirror can't carry a per-dir Keychain login). Names come from
  `claude auth status`; the user's rename (`cfg["account_names"]`) wins. Never
  read a token to tell accounts apart.
- **Codex is fenced per app, opt-in, and only when launched through the guard.** The
  Codex desktop app lives inside ChatGPT.app (Electron + a bundled `codex
  app-server` that makes the API calls). `open_codex` starts it with
  `--proxy-server` *and* `HTTPS_PROXY`/`HTTP_PROXY` in its launch environment
  (the child inherits it); a running unguarded app is only quit on an explicit
  relaunch, like Claude Desktop. The proxy gates OpenAI hosts
  (`is_openai_host`) with `State.codex_allowed()`: fail-closed on the same geo
  confirmation as Claude, but without the Anthropic path probes. Never edit
  `~/.codex/config.toml` or the shell to route it, and the `codex` CLI is not
  covered (run it with `HTTPS_PROXY` set yourself). The fence is OFF until the
  user first opens Codex through the guard (`cfg["codex_fence"]`); once on it
  applies to every proxy client's OpenAI traffic. Unguarded Codex is never
  amber — it's the normal state. Observation of Codex threads (`CodexWatcher`)
  is read-only and independent of the fence: rows tagged `agent: "codex"`,
  never counted in guard coverage, danger counts, accounts or plan activity.
- **Daemon is single-instance** (`flock` on `~/.tower/daemon.lock`).
- **Front-ends are thin:** read `~/.tower/state.json`, write `cmd/*.json`.
  All logic lives in the daemon. Keep the app and TUI feature-matched
  (exception: the TUI's agent view is a compact card for now).
- **No third-party deps:** Python stdlib + AppKit/SwiftUI only. Net probes are
  raw sockets (macOS urllib silently picks up system proxies).
- **Real plan usage** comes from `claude -p /usage` (Claude does the auth — never
  read the token). Local token/cost is a separate, clearly-labeled estimate.
- **Transcript parsing is defensive** (the usage estimate): the JSONL format is
  undocumented and drifts; per-line try/except, never crash.
- **Cost scales with change, never with history.** Tower runs for weeks over a
  transcript corpus that only grows, and it once heated the laptop doing exactly
  that. Periodic work must be proportional to what changed: offset-tail
  transcripts (never re-read a file from the top), keep only what the numbers
  need (the usage index drops files older than its window and counts each message
  id once), skip Tower's own probe directory (`PROBE_PROJECT_DIR`), and never let
  a probe write artifacts that later scans must walk. Front-ends likewise do no
  work off screen: the model publishes only while a surface is visible, and every
  continuous animation honors `\.surfaceVisible`. Spinners are `Spinner`, never
  a raw `ProgressView`, loops are `TimelineView(paused:)` never
  `repeatForever`, and every `symbolEffect` is gated on visibility (`build.sh`
  refuses all three): a closed popover stops following the model, so motion
  frozen into it animates forever. The
  menu-bar radar moves only for a short burst after its state changes
  (`menubarMotionS`). On macOS 26+ every status-item image change is a CPU
  snapshot of the whole item, so a state that merely lasts, like agents at
  work, must never keep it animating.
  `claude -p /usage` re-reads the transcript history (~21s CPU), so it runs
  only when the plan can have moved (`_plan_wait`: Claude activity, a reset, a
  stale surface opening, an idle floor), never on a fixed fast poll. On macOS
  the frequent probe runs in the `PROBE_HOME` mirror, with an empty `projects`
  and the same numbers for ~1s CPU. The mirror only ever creates and removes
  links and never reads behind them. Never enable it where the login is a
  credentials file.
- **The design system is law:** docs/DESIGN.md — the mark is the state (radar =
  guard, model mark = model), motion = state change (failure never bounces),
  one loudest thing at a time, Reduce Motion always honored.
