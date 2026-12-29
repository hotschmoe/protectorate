# Operating a hub

Every command below runs against the hub's HTTP API and maps onto one API method. Global flags
come first:

```
protectorate [--home DIR] [--url URL] [--token TOKEN | --token-file PATH] [--json] <noun> <verb> ...
```

- `--home` defaults to `$PROTECTORATE_HOME`, else `~/.local/share/protectorate`.
- The URL is `--url`, else `$PROTECTORATE_URL`, else `listen_addr` from `<home>/config.json`, else
  `http://127.0.0.1:7470`. There is no unix-socket API.
- The token is `--token`, `--token-file` or `$PROTECTORATE_TOKEN`, else the owner token the CLI reads
  from `<home>/auth.json`. So a process that can read that file as the hub's user is the owner
  (REVISIT).
- `--json` prints the API's own answer instead of a table. `protectorate --version` prints the version.
  `protectorate` with no arguments prints the usage this page follows.

Harness names: `claude`, `codex`, `grok`, `pi_vendor`, `pi_local` (`pi` also works),
`antigravity` (`agy` also works).

Some behaviour in [SPEC.md](../SPEC.md) is design the code has not reached; this page describes
what the commands do now.

## Envoy

Envoy is a root sleeve that the hub starts itself, running in `<home>/envoy/` with a `CLAUDE.md` and
`AGENTS.md` there that describe this CLI. Persistent notes in `<home>/envoy/NOTES.md` are preserved
and automatically included in handoff briefs across compactions and resleeves. On hub restart, if
`auto_start_envoy` is true (default), the hub resumes Envoy when it was running prior to shutdown.

```
envoy send <text...> [--as NAME] [--message-file FILE]   # queue a message for Envoy; prints its request id
envoy wait [REQUEST_ID] [--timeout SECS]                 # wait for Envoy's reply and print it
envoy read [--from SEQ] [--limit N]                      # Envoy's chat from a transcript seq
envoy token                                              # the envoy-only token
```

`envoy wait` waits at most 60 s per call (30 s without `--timeout`); the reply says whether the
turn `settled`, so call it again if it did not. `--message-file -` reads the message from stdin.

**Vendor general agents** (installed on the hub machine) reach Protectorate only through Envoy. Give
them the envoy-only token, which can send to Envoy and read its replies and nothing else:

- through their shell tool: `PROTECTORATE_TOKEN=<envoy-only token> protectorate envoy send --as
  <agent> ...`, then `envoy wait`;
- through MCP: `protectorate mcp --envoy [--token-file PATH] [--as NAME]`, a stdio server with the
  tools `envoy_send`, `envoy_wait` and `envoy_read`. Without `--envoy`, `protectorate mcp` offers the
  full tool set with the caller's own token.

An agent that runs as the hub's user without the token is the owner, so always give it the token.

## Sleeves

```
sleeve list | sleeve show <sleeve> | sleeve inbox [<sleeve>] [--drop]
sleeve inbox-mode <sleeve> <open|replies>
sleeve spawn <name> (--path DIR | --new-path DIR | --parent SLEEVE [--readonly | --worktree])
      [--harness H] [--provider P] [--model M] [--effort E] [--resleeve-to H,H] [--budget N]
      [--message TEXT | --message-file FILE] [--until-done N] [--pi-tools SPEC]... [--pi-skill PATH]...
sleeve send <sleeve> <text...> [--steer | --supersede] [--until-done N] [--message-file FILE]
sleeve interrupt <sleeve> [--withdraw]
sleeve stop|rm <sleeve>
sleeve takeover <sleeve> [--shell] [--cols N] [--rows N]
sleeve takeover-close <sleeve> [--resume]
sleeve attach <sleeve> [--shell]
sleeve start <sleeve> [--harness H] [--provider P] [--model M] [--effort E] [--until-done N] [--pi-tools SPEC]... [--pi-skill PATH]...
sleeve resleeve <sleeve> --harness H [--provider P] [--model M] [--effort E]
sleeve transcript <sleeve> [--from SEQ] [--limit N]
sleeve wait <sleeve>... [--all | --any] [--until idle|done|blocked|parked|ended|report] [--after-seq N] [--timeout SECS]
sleeve push <sleeve> [--remote R] [--branch B] [--force]
sleeve diff <sleeve> [--stat] [--base REF]
```

A sleeve is named by its id or its name.

- **spawn** with `--path DIR` makes a root sleeve on an existing directory (a missing one is refused;
  the app UI can also start a root sleeve on an existing directory).
  A path that overlaps another live sleeve's claim is refused. With `--new-path DIR` the hub validates
  that `DIR` is a new path strictly inside `projects_dir` from `config.json` (no `.`/`..`, no symlinks
  under `projects_dir`, not inside the hub home; refused when `projects_dir` is unset), creates it,
  runs `git init -b main` with one empty commit, and claims it as a root. With `--parent SLEEVE` it makes a child of that root: its own git worktree
  at `<home>/worktrees/<id>` on branch `pt/<id>` by default, or a read-only view of the root with
  `--readonly`. A root has at most 8 live children. `--harness` defaults to `claude`.
  `--resleeve-to` is the ordered list of harnesses a quota or auth failure moves the sleeve to (at
  most three harnesses in all, counting `--harness`); with none, such a failure parks the sleeve.
  `--message` is the first prompt. `--budget N` counts settled turns, and when it is reached the
  `--until-done` rounds stop.
- **send** queues a message, delivered at the next turn boundary; `--steer` sends it into the
  current turn instead; `--supersede` drops the queued messages and interrupts the running turn
  before queueing the new one. `prompt` is another name for `send`. Called with the Envoy token the
  message is mail from Envoy; called with a sleeve's `PROTECTORATE_TOKEN` it is mail prefixed
  `[from sleeve <name>]`; any other caller sends as the owner. There are no sleeve-to-sleeve
  routing rules yet (REVISIT, "Scopes are coarse"). The reply says whether it was queued and the
  queue length.
- **--until-done N** (on spawn, send or start): when a turn ends normally with nothing queued, the
  hub queues the fixed message "Continue until done, or report status blocked/done.", at most N
  times. Stop, a budget limit and a declared `done` end it; the hub does not yet read a `STATUS:` line
  from the final message.
- **inbox** shows the messages queued for a sleeve (Envoy by default); `--drop` empties that queue and
  returns the dropped messages (`{"messages":[...]}`).
- **inbox-mode** sets a sleeve's inter-sleeve delivery policy (`open` or `replies`). Sleeves default
  to `open`, which accepts unsolicited mail and records a 1-shot reply grant back to the sender.
  In `replies` mode, mail is accepted only when a 1-shot reply grant from that sender exists,
  consuming the grant and issuing a reciprocal grant. Both explicit modes and active FIFO 1-shot
  grants persist across restarts in `<home>/inbox-policy.json` (version 2 schema).
- **interrupt** stops the current turn; `--withdraw` also removes queued owner prompts (leaving
  mail and agent mail in original order) and returns the withdrawn messages (`{"withdrawn":[...]}`).
  **stop** ends the incarnation; **rm** removes the sleeve (and, for a worktree sleeve, its worktree).
- **--pi-tools / --pi-skill** (repeatable on `spawn` and `start`) append allowlisted `--tools <spec>`
  and `--skill <path>` pairs for Pi sleeves. Other flags (such as `--session`, `--mode`, `--eval`)
  and NUL/CR/LF values are rejected by `drivers/pi.zig` `validate_extra_args`. Configured extra args
  persist across hub restarts in `<home>/sleeve-meta.json`.
- **start** starts a stopped or parked sleeve, optionally on another harness. **resleeve** moves a
  sleeve to another harness and writes a handoff brief to `<home>/briefs/<sleeve>.md`.
- **takeover** stops the managed incarnation, writes the handoff brief, and opens a hub-owned PTY
  session backed by a monotonic `ByteRing` (with offset replay, `ReadTerminal`, `WriteTerminal`, and
  `ResizeTerminal`). Pass `--shell` to launch a shell instead of the harness CLI, and `--cols`/`--rows`
  to set initial dimensions. **attach** opens or attaches to the hub-owned PTY, switches POSIX TTY
  stdin into raw mode (restoring it on exit), and streams output/input until `Ctrl-]` (`0x1d`)
  detaches or the PTY exits. **takeover-close** closes the hub PTY session (`--resume` restarts the
  sleeve in headless mode).
- **transcript** prints the chat: messages, tool calls and results, approvals, turns.
- **wait** blocks until the sleeves reach a state (default `done`, which is the same as `idle`: the
  incarnation is idle with nothing queued, or the sleeve is stopped). `--any` returns when one
  does. One call waits at most 60 s; check `reached` and call again. `--until report` is not a
  real report wait yet: it returns once the sleeve has an incarnation.
- **push** has the hub push the sleeve's branch (the hub, not the sleeve, runs `git push`).
- **diff** inspects the sleeve workspace's git status, recent commits, diff stat, and diff
  (`--stat` omits the full patch; `--base REF` diffs against a base ref). `sleeve show` also reports
  `d9_spawns_used/d9_spawn_limit` on Envoy when D9 is active.

Guardrails in code resume, resleeve or park a sleeve that fails. An unrequested exit counts as a
strike, and the second strike within an hour parks the sleeve (`strike_rate_exceeded`). A crash is
resumed on the same harness's native session, at most twice in 10 minutes. A quota or auth exit
moves the sleeve to the next harness in its `--resleeve-to` list; a third automatic resleeve within
an hour parks it (`resleeve_rate_exceeded`), and an empty list parks it (`no_fallback_target`).
`sleeve list` shows the park reason; `sleeve start` brings a parked sleeve back.

## Approvals and D9

```
approval list [--pending]
approval decide <id> allow|allow-once|allow-session|deny
```

Approvals come from two places: a supervised harness asking to run a tool, and the D9 rule. The
app shows them too, inline in the chat. Envoy cannot decide approvals.

**D9.** While Envoy's current turn was started by a vendor agent's message (`envoy send --as NAME`
with the envoy-only token), these calls by Envoy wait for the owner's approval, whatever Envoy
decides:

- `sleeve rm`;
- `job run`;
- `sleeve push`;
- `sleeve spawn` past `d9_spawn_limit` spawns in that turn (default 3).

The waiting call fails after `d9_approval_timeout_secs` (default 300, at most 600), both in
`config.json`. The owner's own turns and sleeve mail do not trigger it.

## Nodes

```
node list | node show <node>
node set <node> --jobs any|owner|none [--note TEXT]
node join-token
node add <NAME:NODE_KEY>
node approve <auth_id> [--name NAME] [--fingerprint FP]
node rename <node> <new-name>
node rm <node>
node files <node> [path] [--max N] [--depth D] [--hidden]
node push <node> <local_path> <remote_path> [--executable]
node update [<node>... | --all] [--version TAG] [--channel stable|dev] [--no-wait] [--cancel ROLLOUT_ID]
```

A node is named by its id or its name. The install steps (`join-token`, `add`, `approve`) are in
[install.md](install.md#join-and-approve).

- **list** shows each node's OS and arch, link, presence (PRESENT, AWAY or UNKNOWN), job policy,
  last contact and version; **show** adds the inventory and where presence came from.
- **set** records the job policy in the journal. `any` (the default) allows jobs, `none` refuses all
  of them (queued jobs stay queued and the scheduler skips the node), and `owner` is recorded and
  shown but the scheduler does not tell callers apart yet. The note is kept with the policy.
  Inventory and updates continue under every policy.
- **rename** changes the node's name in the journal; jobs keep to the node's id.
- **rm** disconnects the node and marks it removed, so its key is no longer accepted. To bring the
  machine back, it runs `join` again and the owner adds and approves it again. `--force` is accepted
  and ignored. Run `protectorate-node uninstall` on a live machine first.
- **files** lists files and directories on the node under `[path]` (default `.`), honoring
  `.gitignore`, sorted lexicographically, and skipping hidden entries unless `--hidden` is set.
  `--max` caps returned entries (default 500, printing `(truncated)` when hit) and `--depth` limits
  recursion (default 8).
- **push** transfers a local file to the node at `<remote_path>` (an absolute path without `..` or
  `.ptpart`) and returns its byte size and SHA-256. `--executable` sets the executable bit.
- **update** asks each approved node (or the named ones) to move to the hub's own version, or to
  `--version`. See Updates below.

The hub learns presence from each node's heartbeat (every 5 s) and inventory from its hello.

## Jobs

```
job run (--node ID | --arch ARCH) [--push LOCAL:REMOTE]... [--even-if-present] [--on-present idle|kill] [--maintenance]
      [--timeout SECS] [--cwd DIR] [--artifact PATH]... [--wait]
      [--exclusive] [--slots N] [--long-slots N] [--mem-mib N] [--parent-epoch EP]
      [--ttl-ms MS] [--wait-ms MS] -- <argv...>
job list [--node N] [--limit N] | job get|show <job> | job cancel <job>
job logs <job> [--offset N] [--limit N]
job artifact <job> <path> [--out FILE]
lease list <node> | lease acquire <node> [...] | lease renew|release <node> <lease> <epoch>
lease verify <node> <boot> <epoch> | lease unquarantine <node>
```

- `--node` names a node by id or name; `--arch` lets the hub pick the eligible node of that arch with
  the lowest id. An unknown `--node` target is rejected immediately without queueing a job.
  `--push LOCAL:REMOTE` (repeatable) uploads files to `--node` via `PushNodeFile` before submitting
  the job (cannot be combined with `--arch`; fails fast if a push fails). A node is eligible when
  it is approved, online, not excluded after a failure, its job policy is not `none`, and it is not
  PRESENT. `--even-if-present` overrides the PRESENT hold for one job (UNKNOWN presence is not
  held).
- If someone arrives while a job runs, the job keeps running unless it was started with
  `--on-present kill`, which cancels it.
- `--timeout` is in seconds; `--cwd` is an absolute path in the node's OS; `--artifact PATH`
  (repeatable) names a file the hub fetches when the job ends and checks against its sha256.
- The node admits a job through its admission authority: `--exclusive`, `--slots`, `--long-slots`,
  `--mem-mib` and `--parent-epoch` (a child borrowing its parent's lease) shape the lease, and
  `lease ...` lists and manages leases on a node. Jobs run in a fenced group (a cgroup on Linux, a
  Job Object on Windows) that is killed when the job is cancelled or its lease is lost.
- `job run --wait` prints the log and exits with the job's exit code.
- `hub info` shows `artifact_cap` (64 MiB). A job is never re-run by itself; one that loses its node
  goes lost, then abandoned after 24 hours.

A job result is the node's claim: `job get` says which node reported it.

## Quota

```
quota [list]
```

One row per subscription (Claude, Codex, Grok, Antigravity, the local endpoint): the reading, its
windows with percent used, and a note. The readers are read-only: they read the hub user's own
login files and never refresh or write a token, so a harness no sleeve has run for a while can read
`login expired` until one does. They refresh in the background every two minutes (set
`PROTECTORATE_NO_REMOTE_QUOTA` to turn them off). A failed read keeps the last windows, marked
stale, for at most 24 hours. How the Antigravity reader works is in
[srcmd/quota.md](srcmd/quota.md). The selector in `src/quota/select.zig` is not called by the hub
yet: a quota or auth failure resleeves to the next harness in the sleeve's list, whatever the
readings say.

## History

```
history search <query...> [--mode all|any|phrase] [--sleeve S]... [--harness H]
      [--session ID] [--role user|assistant|tool-call|tool-error|compaction]...
      [--since 7d|MS] [--until 7d|MS] [--limit N]
history read --doc ID | history read <session> [--from TURN] [--to TURN] [--after DOC]
history rebuild
```

A keyword index (BM25) over the native session logs on the hub machine (`~/.claude/projects`,
`~/.codex/sessions`, `~/.pi/agent/sessions`, `~/.grok`) and the hub's own transcripts, using fast
positional postings and CJK bigram tokenization. It is derived and rebuilt from those logs;
`history rebuild` compacts and rebuilds all segments on demand (printing `removed_segments`,
`new_segments`, `indexed_docs`, and `bytes_freed`), and `<home>/history/` can be deleted. `--since`
and `--until` take `7d`, `3h`, `30m`, `90s` or epoch milliseconds. `history read` returns at most 50
documents; `--after` is the last document id of the previous page. Any caller with a token can search
and read every sleeve's history and transcript (REVISIT, "History and transcripts ignore the
caller's reach").

## Events

```
event list [--from SEQ] [--limit N]
event read <seq>
```

Hub events: sleeve, job, node, approval, guardrail, harness and update news. The hub keeps the last
512 in memory, so a restart empties the list. `event read` marks everything up to that seq as read.

## Previews

```
preview list
preview start <name> (--dir DIR | -- <argv...>) [--port N] [--https] [--coop] [--app] [--csp POLICY] [--sleeve S] [--note T]
preview register <name> (--url URL | --port N [--host H] [--https]) [--app] [--node N] [--sleeve S] [--note T]
preview check [name]
preview stop <name|id>
```

`preview check` probes managed/registered previews (or a single named preview) over HTTP and reports
alive state, HTTP status code, latency in ms, and any error. Passing `--app` enables managed Preview
UI App mode for separate-origin iframe embedding, emitting `Content-Security-Policy` (customizable
with `--csp POLICY` on static and `--https` proxy previews only; rejected on plain command and
external registered previews), `X-Content-Type-Options: nosniff`, and `Referrer-Policy: no-referrer`.
Pi RPC sleeves target Pi `>= 0.80.4` (`agent_settled` after `agent_end` with `willRetry`).

## Extensions

```
ext list
ext install <name> --dir DIR [--no-ui]
ext rm <name>
ext run <name> [--input JSON | --input-file PATH]
```

Dynamic extensions live under `<home>/extensions/<name>/` and are described by a strict
`manifest.json` (max 16 KiB, unknown fields rejected):

- `name` (required): 1..64 bytes, `[a-z0-9][a-z0-9_-]*`
- `version` (required): 1..64 bytes, no control characters
- `description` (optional): at most 512 bytes
- `entry` (required): 1..32 argv strings; `entry[0]` must be a clean relative path
- `timeout_ms` (optional, default `15000`): `100..60000`
- `memory_max_bytes` (optional, default `256 MiB`): `16 MiB..1 GiB`
- `allow_sleeves` (optional, default `false`)
- `network` (optional, default `false`): when `false`, bubblewrap runs with `--unshare-net` to block
  outbound network access; required to be `true` when `scopes` is non-empty.
- `scopes` (optional, default `[]`): allowlisted capability subset (up to 8 unique entries from
  `read_sleeves`, `read_nodes`, `read_history`, `read_previews`, `read_quotas`, `read_events`,
  `read_extensions`, `send_mail`, `manage_previews`). Owner/Envoy-only methods remain default-denied
  regardless of scopes.
- `ui_dir` (optional): clean relative path to static UI assets; unless `--no-ui` is given, install
  auto-starts a managed `--app` preview named `ext-<name>` (and `ext rm` stops it).

Install and remove are `envoy_only` (owner/Envoy scope; D9 owner-approved in vendor-agent turns).
On install, the hub records a deterministic length-prefixed SHA-256 digest across all extension
files; before every `ext run`, the hub re-verifies the digest and returns HTTP 409 Conflict if any
file was modified. Credential paths (including `<home>/auth.json`) are masked when bubblewrap is
active. Pure extensions (`scopes: []`) run without `PROTECTORATE_TOKEN` and with `--unshare-net`
when `network` is `false`. Scoped extensions receive `PROTECTORATE_HUB` and a short-lived ephemeral
per-run `PROTECTORATE_TOKEN` restricted strictly to the declared scopes and revoked immediately when
the extension process exits. `ext list` and `ext info` output display `gen`, `net`
(`network`/`unshare-net`), and `scopes`.

## Doctor

```
doctor [--refresh]
```

Checks this machine: each harness CLI (present, version, how to install, and whether it is
`ready`, `installed` or `missing`; ready means the binary is on `PATH` and its login files exist), `gh` login, whether bwrap or Landlock is available, `git`, and any `sleeve_devices`. The
checks run on every call (`--refresh` is accepted); nothing is cached. On the hub, `doctor` overlays
live quota/login error readings from the cached quota table onto the matching harness and appends
any `history_capped` warnings to `problems`. `protectorate-node doctor` runs the same checks on a
node.

## Harness logins

```
harness login <claude|codex|grok|pi|agy> [-- ARGS...]
```

Sleeves use the hub user's own harness logins: there is no separate hub login store. `harness
login` runs the vendor's own login command in your terminal, as you, so the login lands in your
home: `claude`, `codex login`, `grok`, `pi` or `agy`, with the words after `--` passed to it (for
example `harness login codex -- --device-auth` on a machine without a browser). The sandbox keeps a
sleeve's own harness directory writable (so its token refreshes reach you) and masks the other
harnesses' directories and `~/.ssh`.

## Sleeve environment

A sleeve runs with a cleared environment: `PATH`, `LANG`, `LANGUAGE`, `LC_ALL`, `LC_CTYPE`, `TERM`,
`COLORTERM`, `TZ`, `USER`, `LOGNAME`, `SHELL`, `SSL_CERT_FILE`, `SSL_CERT_DIR`,
`NODE_EXTRA_CA_CERTS`, `XDG_CONFIG_HOME` and `XDG_DATA_HOME` are copied from the hub's environment,
`HOME` is the owner's home, `TMPDIR`, `TEMP` and `TMP` point to `<home>/run/<sleeve id>/tmp`, and the
hub adds `PROTECTORATE_SLEEVE`, `PROTECTORATE_WORKSPACE`, `PROTECTORATE_ENVOY`, `PROTECTORATE_GUIDES`,
`PROTECTORATE_URL`, `PROTECTORATE_JOB_ID`, and a sleeve-scoped `PROTECTORATE_TOKEN` (Envoy gets the
envoy token). Under the sandbox, the hub also pre-configures warm shared build caches under
`<home>/cache/` (`ZIG_GLOBAL_CACHE_DIR`, `CARGO_HOME`, `GOCACHE`, `GOMODCACHE`, `PUB_CACHE`), sets
`XDG_CACHE_HOME` under `TMPDIR`, and sets `CARGO_TARGET_DIR` under `TMPDIR` for `--readonly` sleeves.

- The toolchains are whatever is on the hub's `PATH`. The hub service gets the `PATH` of the shell that
  ran `install.sh` (written into the unit), which is often thinner than your login shell's: put
  Zig, Go, Flutter and the like on it, or reinstall from a shell that has them. There is no
  `sleeve_path` setting.
- With bubblewrap the host root is read-only, so only the workspace (when writable), `<home>/cache/`,
  the sleeve's own harness directory, its git directories and `TMPDIR` are writable. Host home caches
  (`~/.cargo`, `~/go`, `~/.cache`) stay untouched. The Landlock fallback allows writes to the same
  places.
- Credential paths (`~/.ssh`, `~/.config/gh`, `~/.aws`, `~/.gnupg`, `~/.docker`, `~/.kube`, other
  harnesses' directories and similar) are masked. The hub's own home is not masked.
- The default sleeve cap is 4 GiB. Set `sleeve_memory_max` in `config.json` to change it, or add a
  byte count keyed by sleeve name in `sleeve_memory_max_overrides`. Restart the hub to apply the
  configuration to new incarnations. Use a zero limit for an uncapped sleeve or `"scopes": false`
  to turn off all sleeve memory caps. `sleeve show` reports the applied limit and
  `PROTECTORATE_MEMORY_MAX` carries the configured byte count. A second launcher OOM within one
  hour parks the sleeve.

## Sleeve devices

`sleeve_devices` in `config.json` lists host device paths (for example `["/dev/aipu"]`). The hub
watches them once a second and records a `device_attached`, `device_detached` or `device_reattached`
event when one appears, disappears or is replaced; `doctor` shows whether each is present. They
are not bound into the sandbox yet, so a sleeve sees only the sandbox's own `/dev`. Restart the hub
after changing the list.

## Updates and rollback

**Harnesses** update through each program's own command, only when you ask:

```
harness update [PROGRAM...]          # none means every installed one
```

A program with an active sleeve is deferred. The result (started, deferred or skipped, with a
detail) is printed and recorded as an event. There is no automatic 24-hour update.

**The hub:**

```
hub info | hub state
hub prune [--dry-run] [--no-compact]
hub update [--check] [--channel stable|dev] [--version TAG]
hub update --rollback
hub probation [--retry-rollback]
```

`hub prune` removes old staged releases (keeping `current` and `previous`), old client bundles, and
stale run directories, and compacts history segments unless `--no-compact` is given. `--dry-run`
reports what would be removed and reclaimed without modifying disk. `hub info` also displays the hub
host inventory, current CPU/load/memory sample, LAN IP, and any `history_capped` warnings.

`hub update` downloads the release for this OS and arch from `update_repo` (default
`hotschmoe/protectorate`) on the channel (`update_channel`, default `stable`), checks it against its
`SHA256SUMS`, stages it in `<home>/releases/<version>/`, points `releases/current` at it
(`releases/previous` keeps the old one) and writes `releases/probation.json`. It also fetches the
release's app builds into `<home>/clients/<version>/`. It does not restart the hub: restart the unit
(`systemctl --user restart protectorate.service`). Keeping `~/.local/bin/protectorate` as a symlink
to `<home>/releases/current/protectorate` (`ln -sfn ~/.local/share/protectorate/releases/current/protectorate ~/.local/bin/protectorate`)
keeps the CLI version in lockstep with `hub update` automatically; a standalone copy in `~/.local/bin`
will skew behind the running hub. `--check` only reports what it would do;
`--version` can name a release that is already staged; `--rollback` points `current` back at
`previous`, again without a restart.

Before each start, the unit runs `releases/previous/protectorate hub probation`. A release marked on
trial gets one start recorded; if it is started a second time without having become healthy, the
probation check switches `current` back to `previous`. The hub marks itself healthy once its journal has
replayed, its listeners are bound and its fleet and HTTP workers are running. `--retry-rollback` forces the switch back. Sleeves do not survive the restart: they
resume as after a crash. There are no journal or other snapshots, so an update that changes the
journal format cannot be undone by a rollback.

**Nodes:** `node update` tells each node to move to the hub's own version (or `--version`). The node
tries to fetch the release from GitHub itself; if that fails the hub downloads it, checks it and
streams it to the node over the fleet link. The node stages it in its own `releases/` directory,
switches `current`, and exits; its supervisor (`protectorate-node supervise`, which the systemd
unit, the launchd agent and the Windows service all run) starts the new release. The node marks the release healthy after the hub has answered its first hello; a release
that starts twice without that is switched back by `protectorate-node probation`, which the
supervisor runs before every start. The command waits up to 90 s for every node, or returns the
rollout id at once with `--no-wait` (follow it with `event list`; `--cancel ROLLOUT_ID` abandons
it). See [Windows node updates](windows-node-update.md).
Update the hub first, then the nodes: nodes move to the hub's version by default.

**Apps:** the hub offers its own release's builds of the app. `hub info` lists them as client builds:
those of `protectorate-android.apk` and `protectorate-desktop-windows-{amd64,arm64}.zip` that sit in
`<home>/clients/<version>/`. A paired app whose version differs from the hub's shows a banner; Install
downloads `GET /api/client/<name>` with its device token (any authenticated token works).

- Android installs through the system installer, which asks to confirm. The first time, Android
  asks to allow installs from Protectorate; allow it and press Install again. Every release must
  be signed with the same key as the installed app.
- Windows: the app exits, a script waits for it, copies the new files over the install
  directory and starts the app again. Under `C:\Program Files` the copy asks UAC once. A failure
  is logged to `%TEMP%\protectorate-update.log` and the old app starts again; the settings in
  `%APPDATA%\protectorate` are untouched.
- The web app is served by the hub, so its banner offers Reload.

Neither installer has run on a real device yet.

## Devices

The app's event stream starts every connection with a snapshot of the hub's state and a `live`
marker, then follows new messages. After a reconnect the app reloads the transcripts it has open.
The hub keeps the last 512 stream messages in memory; the stream's sequence restarts when the hub
does (REVISIT, "Event stream sequence").

```
device list | device add <name> | device pair <code> | device revoke <id>
pair [<name>]                  # the same as device add
token                          # prints the owner and envoy-only tokens from <home>/auth.json
```

See [install.md](install.md#pairing-a-device).

## Where state lives

The hub owns one root, `<home>` (default `~/.local/share/protectorate`). The hub does not set a
mode on it, so make it private (`chmod 700`).

| Path | What | Back up |
|---|---|---|
| `auth.json` | the hub's fleet private key, the owner and envoy-only tokens, paired devices (tokens in plain text) and open pairing codes; written with mode 0600 | yes, and keep it secret |
| `config.json` | settings you wrote (optional) | yes |
| `journal/` | the journal: every state change, in 64 MiB segments, under an exclusive file lock | yes |
| `transcripts/` | each sleeve's chat transcript, one `.jsonl` per sleeve | yes |
| `briefs/` | handoff briefs, `<sleeve>.md` | yes |
| `inbox-policy.json` | inter-sleeve inbox modes and active FIFO 1-shot reply grants (v2 schema) | yes |
| `sleeve-meta.json` | per-sleeve persistent metadata including `--pi-tools` / `--pi-skill` `extra_args` | yes |
| `artifacts/` | node job logs and fetched artifacts | yes, if you need old job output |
| `worktrees/` | child sleeves' git worktrees | yes: uncommitted work lives only here |
| `envoy/` | Envoy's working directory and its `CLAUDE.md` and `AGENTS.md` | yes, if Envoy keeps files there |
| `history/` | the history index | no: derived, rebuilt from the logs |
| `releases/` | staged hub releases, `current` and `previous` links, `probation.json` | no: re-downloadable; keep it if you want to roll back |
| `clients/<version>/` | the release's app builds | no |
| `cache/` | warm shared build caches (`zig`, `cargo`, `go-build`, `go-mod`, `pub`) mounted rw into sandboxes | no |
| `guides/` | version-stamped language and engineering guides (`$PROTECTORATE_GUIDES`) | no: refreshed from the binary on start |
| `run/<sleeve id>/tmp` | each sleeve's `TMPDIR` | no |

Workspaces stay in your own directories; the hub writes nothing into a worked-on repo except the
git worktrees it creates for child sleeves (under `<home>/worktrees/`).

**Backing up.** Stop the hub (`systemctl --user stop protectorate.service`), copy the rows marked
yes, and start it again. The journal recovers a torn last frame, but a copy taken while the hub
runs can mix files from different moments, and the journal, `auth.json` and the transcripts have
to agree. To restore, put them back under an empty `<home>` and start the hub. A restore keeps the
fleet key, so nodes need no re-enrollment; without `auth.json` the hub generates a new key and every
node has to join again. The same copy moves the hub to a new machine of any architecture: point
`advertise_addrs` and the proxy at the new address. `hub export` and `hub import` do not exist.

A node keeps its state in its home: `config.json` (its name, the pinned hub key and addresses),
`node_key.hex` (its private key), `jobs/` (job logs), `releases/` and `install-manifest.json`
(default `/var/lib/protectorate-node` when installed as root, else `~/.local/share/protectorate-node`;
`%ProgramData%\protectorate-node` on Windows). Back up `node_key.hex` and `config.json` if you want
a reinstalled machine to keep its identity; otherwise it joins again as a new node.

`auth.json`, `node_key.hex` and the sleeve harness logins hold secrets. Never commit or share them.

## Logs

| Where | What |
|---|---|
| `journalctl --user -u protectorate.service` | the hub's output |
| `journalctl -u protectorate-node` | a Linux node (`--user` for a user service) |
| `sleeve transcript`, `event list`, `job logs` | what the hub saw from sleeves, itself and jobs |

A Windows node has no log file; its service output is not kept (see
[Windows node updates](windows-node-update.md)). None of these rotate beyond what journald does.

The blocking gate is `make check`; `make e2e` runs its real-binary scenarios (`scripts/zig-e2e.sh`)
and `make dst` the VOPR simulation. There is no separate background gate.
