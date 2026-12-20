# Multiple Claude accounts

People with more than one Claude subscription run each from its own Claude Code
config dir: `~/.claude` (plain `claude`) plus e.g. `~/.claude-work` launched as
`CLAUDE_CONFIG_DIR=~/.claude-work claude` (usually behind an alias like `cw`).
Tower finds them on its own and shows each account's plan limits and agents.

## Discovery (zero setup)
An account is a Claude Code config dir. The daemon collects them from:
1. the default `~/.claude` (always; it is the *primary* account),
2. `CLAUDE_CONFIG_DIR=…` assignments in the shell rc files (`~/.zshrc`,
   `~/.zprofile`, `~/.bashrc`, `~/.bash_profile`, `~/.profile`,
   `~/.config/fish/config.fish`) — the alias on the same line names it (`cw`),
3. `~/.claude-*` / `~/.config/claude-*` dirs holding a `.claude.json`,
4. a running `claude` whose environment carries `CLAUDE_CONFIG_DIR`,
5. ones the user added in Settings (`cfg["accounts"]`).
Deduped by `realpath`. Never reads under a TCC-protected root.

Identity comes from `claude auth status` (local, ~0.2s, no API request), run
with the account's `CLAUDE_CONFIG_DIR`, once at discovery and again only when
the dir's `.claude.json` mtime moves. Default name: the org name for a team /
enterprise login, "Personal" for an individual plan, else the dir suffix
(`~/.claude-work` → "Work"). The user's rename wins and is stored in
`cfg["account_names"][realpath]`.

## Routing and hooks cover every account
`route_on`/`route_off` and `hooks_on`/`hooks_off` edit every account's
`settings.json`, deduped by realpath and written through symlinks (a symlinked
`settings.json` stays a symlink). An account Tower knows about is never left
unguarded.

## Plan usage per account
Each account has its own `/usage` reading, run with its `CLAUDE_CONFIG_DIR`, on
its own `_plan_wait` schedule driven by *its* activity (hook events attributed
to it). The PROBE_HOME fast mirror only serves the default account — the
Keychain login of a `CLAUDE_CONFIG_DIR` account is keyed to the dir's path —
so secondary accounts always take the full probe, on a slower floor.
Same gate as everything else: `/usage` runs only when `State.usage_allowed()`.
A signed-out account never boots `/usage` (its plan reads
`{"ok": false, "signed_out": true, "error": "not signed in — run cw, then /login"}`);
a login with no plan (API key, Bedrock) gets `no_plan` and drops to the idle
floor. Failures back off (doubling, capped at the idle floor).

Attribution of agents: the hook's `transcript_path` prefix (a string match —
never realpath'd, because a `~/.claude-work/projects` may be a symlink into
`~/.claude`), else the claude process's `CLAUDE_CONFIG_DIR` (read from the
`KERN_PROCARGS2` env that follows argv, once per process). Codex rows: none.

## state.json
```
"accounts": {
  "multi": true,                 # more than one shown account → show the strip
  "list": [{
    "id": "3f9a01c2",            # sha256(realpath(dir))[:8], stable
    "dir": "/Users/me/.claude-work",
    "primary": false,            # the ~/.claude account; its plan is also top-level "plan"
    "name": "Work",              # display name (custom or derived)
    "custom_name": false,
    "alias": "cw",               # shell alias that launches it, or null
    "launch": "CLAUDE_CONFIG_DIR=~/.claude-work claude",
    "email": "me@work.com",      # or null
    "org": "Acme",               # or null
    "plan_label": "Team",        # "Max 20×" | "Max 5×" | "Pro" | "Team" | "Enterprise" | null
    "signed_in": true,           # true | false | null (unknown yet)
    "slot": 1,                   # stable colour slot 0…5, in discovery order
    "hidden": false,             # hidden ones are listed (Settings shows them); views filter
    "plan": { …same shape as the top-level "plan"… },
    "agents": {"working": 2, "needs": 1, "total": 5}
  }]
}
```
Agent session rows carry `"account": "<id>"` (null for Codex rows).

## Commands (`cmd/*.json`)
`"account"` names the account; `"id"` stays the reply id (`cmd/<id>.done`).
An older sender that put the account in `"id"` is still understood.

- `{"cmd": "account_rename", "account": "…", "name": "Work"}` — `""` restores the derived name.
- `{"cmd": "account_add", "name": "Client"}` — creates `~/.claude-<slug>` if
  missing (linking `settings.json`, `CLAUDE.md`, `skills`, `agents`, `commands`
  and `plugins` from `~/.claude` so your setup comes along — history stays
  separate), registers it, routes + hooks it. The suggested alias never shadows
  an existing command. Returns `{ok, id, dir, launch, alias_line}`.
- `{"cmd": "account_login", "account": "…"}` — opens Terminal on
  `CLAUDE_CONFIG_DIR=<dir> claude /login` (user-initiated; macOS `open` of a
  `.command` file, no Automation prompt). Returns `{ok}` or `{ok:false, command}`
  where it can't open a terminal (copy the command instead).
- `{"cmd": "account_hide", "account": "…", "hidden": true}` — drops it from the
  strip (never deletes anything). The primary can't be hidden.
- `refreshplan` refreshes every account.
