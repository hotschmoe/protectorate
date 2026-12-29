# Pi Roam Architecture Review for Protectorate

Status: research review, 2026-12-29.
Source inspected: shallow clone of `https://github.com/earendil-works/pi` at commit `d5c6ac0` into
`references/pi-roam/` (gitignored). Local CLI checked: `pi 1.11.0` (`/home/hotschmoe/.local/bin/pi`).
Package version inside clone: `@earendil-works/pi-roam` `1.12.0` (`apps/roam/package.json`).

Note on provenance: this review distinguishes what is directly visible in the open-source monorepo
(`references/pi-roam/`) from what lives in Earendil's closed/hosted Radius service or public alpha
announcements (`pi.dev/roam`, `earendil.com`).

## 1. Repository Layout

`https://github.com/earendil-works/pi` is a TypeScript/Node monorepo containing both the Pi CLI and
Pi Roam:

| Path | Role |
|---|---|
| `apps/roam/` | Core Pi Roam server, `pi-roam` CLI, supervisor, `src/things/`, and 45 built-in plugins in `plugins/` (3,534 `.ts`/`.tsx` files in `src/` and `plugins/`) |
| `apps/roam-mac/` | Native SwiftUI + WebView wrapper (macOS 26.2+, Apple Silicon, bundles Node v26.15.1 + `pi-env` + Pi Roam runtime) |
| `apps/roam-windows/` | Native C# WinUI 3 + WebView2 wrapper (Windows 11 x64/ARM64, Native AOT, MSIX) |
| `packages/chord/` | Distributed object runtime: contracts, documents, SQLite store, cached tables, live queries/lists, hot-reloadable plugins, HTTP/WS server, React bindings |
| `packages/durable/` | Crash-surviving agent runtime: append-only entries, atomic commits, typed documents, durable task state machines, sleep/signals, compaction, code mode |
| `packages/env/` | Rust `pi-env` remote execution daemon (framed stdin/stdout protocol, SSH deployment, `listFiles`, persistent `keptPty` terminals, `openProcess`) |
| `packages/coding-agent/` | The `pi` CLI (`--mode rpc`, JSONL session tree, compaction, skills, extensions, MCP, containerization docs) |
| `packages/codemode/` | QuickJS-in-WASM sandbox running model-written JS in a worker thread with only injected `tools` |
| `packages/ai/`, `packages/agent/`, `packages/mcp/`, `packages/schema/`, `packages/tui/`, `packages/telemetry/`, `packages/evals/` | Supporting libraries |

Closed/hosted pieces NOT in this repo (referenced only by wire contract and docs in
`apps/roam/docs/radius-sharing.md` and `apps/roam/plugins/radius/README.md`):

- **Radius control plane and relay** (`radius.pi.dev`, `radius.earendil.com`, `*.rdtun.com`):
  `cortex` proxy, view/guest/join cookies, `/__join-link`, `/__grant`, `/__leave`, email sharing,
  org roster backend, `plans/plan-pi-sharing.md`, and `pi-server.host.v6` server implementation.
- **Public alpha marketing/hosted notes** (from web docs): public alpha caveat warning that agents
  run unsandboxed with host user permissions.

## 2. How Pi Roam Works

### 2.1 Multiplayer and shared workspace model

- **Topology:** One Node.js server per "Pi" (`apps/roam/src/server.ts`) under a supervisor
  (`apps/roam/src/supervisor.ts`), plus one forked worker process per active session
  (`apps/roam/plugins/runner/local-runner.ts`), plus code-mode worker threads inside a session
  worker. Pages talk to the server over WebSocket `/chord` (`apps/roam/docs/base.md`).
- **Things layer** (`apps/roam/src/things/`, `apps/roam/docs/things.md`): Hierarchical workspaces
  (`Global` / Pi root -> project workspaces -> leaf sessions) hold typed "things" (content such as
  Markdown documents, canvases, HTML widgets; or configuration such as instructions, model providers,
  tool switches, SSH hosts).
- **One writer, cached World:** `ThingsStore` (`apps/roam/src/things/store.ts`) owns every table
  and serializes writes. Permission checks run inside `tx.check` in the commit step, so a write and
  its authorization are atomic. After commit, `World.apply` (`apps/roam/src/things/world.ts`)
  updates in-memory memos, live lists, and open views before the write resolves.
- **Real-time collaboration primitives:**
  - `pi.markdown-documents`: shared collaborative Markdown (`plugin.text(...)`) edited concurrently
    by people and agents; diffs applied without overwriting concurrent typing
    (`apps/roam/docs/plugins.md`).
  - `pi.canvas`: shared boards using Chord presence, live cursors, and drawing events
    (`apps/roam/README.md`).
  - `pi.html-widgets`: versioned HTML widgets rendered in sandboxed iframes of their own origin,
    with `pi.send` to message the session agent and `pi.download` gated by user confirmation.
  - `pi.sessions` + `pi.transcript`: multiple viewers hold the same `AgentConversation` object on
    the session worker (`apps/roam/docs/sessions.md`). Stop withdraws every person's queued
    messages and returns them into each sender's composer draft (`ReturnsDoc`).
- **Desired vs observed separation:** On `pi.sessions.agent` (`apps/roam/docs/sessions.md`),
  desired state (`model`, `location`, `settings`) is stored separately from worker-reported observed
  state (`conversations`, fenced by `ctx.incarnation` and monotonic `seq`).
- **Persistence:** Chord SQLite store per server and per session worker; derived FTS5 transcript
  index in `server/search.sqlite` (`apps/roam/plugins/search/`) that trims stale tails on recovery
  and handles CJK tokenization via `splitCjk`.

### 2.2 RBAC roles and auth model

- **Four hierarchical rungs plus `none`** (`apps/roam/src/things/rungs.ts`):
  - `viewer`: read and see place, things, people.
  - `participant`: use and change content.
  - `editor`: make, move, remove, rename, hide, configure.
  - `admin`: share; has every tick.
  - `none`: explicit deny removing inherited access at a place and below.
  - Plugin-defined extra roles (`plugin(...).role(name, { label })`) are also supported.
- **Per-party reach (`{ people, agents }`):** Ticks can grant different rungs to people vs a
  session's own agents (`apps/roam/src/things/rungs.ts`). Example: tool configuration kinds set
  `{ people: editor, agents: admin }`, so a session's own agent (Editor of its own session, capped
  at Participant on inherited things from above) cannot widen its own permissions or alter tool
  switches (`apps/roam/docs/plugins.md`, `apps/roam/docs/pi-roam.md`).
- **Here ticks (`here: true`):** Evaluated against the caller's role at the place the thing is
  opened through, uncapped (used for hands-on actions like using a machine at a project).
- **Private workspaces and temporary elevations:** Marking a workspace Private stops inheritance
  from above (except Admins). Agents can call `ask_elevation` to request time-bounded Admin from
  Admins (`apps/roam/docs/things.md`, `apps/roam/docs/harness.md`).
- **No existence oracle:** `Locate`, admissions, and lists return identical `denied` for missing,
  hidden, or unauthorized targets.
- **Local auth (`apps/roam/plugins/sign-in/README.md`):**
  - Token-based sign-ins only (never cookies locally); tokens shown once and stored hashed, 400-day
    idle expiry.
  - Owner links (10 min, single use) via `pi-roam` / `pi-roam login --link`.
  - Device links (10 min, single use) to sign in another device as yourself (refused through relays).
  - Invite links (`/_pi-roam/invite/#<id>.<secret>`, 1 min to 90 days, optional use cap).
  - Local CLI-to-server IPC uses a private Unix socket (`server.sock`, 0700 dir) with no token; on
    Windows, a named pipe with HMAC proof against `server.key` (`apps/roam/docs/base.md`, ERNDL-1059).
- **Relayed auth (`apps/roam/docs/radius-sharing.md`):**
  - Rule 1: Pi is the authority and pushes the whole allowed set `{ users, admissions }` to Radius
    via `PUT /v1/servers/<server>/access`.
  - Rule 2: A Pi token presented over a relayed channel is accepted only if bound to the exact
    identity the relay vouched for (`owner`, `user`, `admission`, `joining`, `joiningUser`).

### 2.3 Plugin, app, extension, and skills model

- **Everything outside `apps/roam/src/` is a plugin:** 45 built-in plugins in `apps/roam/plugins/`
  plus third-party plugins from npm, git, or local folders (`~/.config/pi/server/<name>/plugins/`
  and `~/.config/pi/plugins/`).
- **Three-facet architecture** (`apps/roam/docs/plugins.md`): Every plugin folder has a 16 KiB-capped
  `plugin.json` manifest and up to three facets: `server.ts` (trusted, once per Pi), `worker.ts`
  (once per session), and `web.tsx` (React UI, once per browser tab).
- **Strict contract isolation:** Plugins import only `@earendil-works/pi-roam/v1*` and built-in
  plugin contracts (`/v1/<plugin>`, `/v1/<facet>/<plugin>`), which are bundled as copies. Shared
  page identity uses named component tokens and `namedContext`.
- **Tool sets (agent tools as switchable things):** Plugins do not dump tools into every session.
  They declare a `toolSwitches` kind; a place inherits, switches off individual tools, overrides,
  or disables the set (`apps/roam/docs/harness.md`).
- **Hot reload (`pi-roam apply`):** Changes to plugins rebuild with esbuild and roll out live across
  server, workers, and pages while keeping tables and running calls; plugins that fail keep their
  old version. Changes to base `src/` report "restart needed" (`apps/roam/docs/base.md`).
- **Skills (`packages/coding-agent/docs/skills.md`):** Implements the Agent Skills spec
  (`SKILL.md` with frontmatter `name`, `description`, optional `scripts/`, `references/`, `assets/`).
  Only `name`, `description`, and path enter the system prompt; the model loads `SKILL.md` on demand
  or via `/skill:name`.
- **Code Mode (`packages/codemode/README.md`):** Instead of putting dozens of full tool JSON schemas
  into every LLM prompt, most tools sit behind a single QuickJS-in-WASM tool. Models discover schemas
  on demand via `api("<namespace>")` and batch calls with `Promise.all`; nested calls stay out of
  LLM context and only the script's output returns.
- **Agent-editable platform:** With Work on This device, agents can scaffold (`pi-roam plugin new`),
  edit, check, and hot-apply plugins to build custom apps/tools mid-session.
- **Device policy:** Optional root-owned `/etc/pi/pi.json` (macOS managed prefs, Windows registry)
  can lock seeded values, restrict `allowSources`, `deny`, or `require` plugins.

### 2.4 Session tree, branching, RPC, compaction, and steering model

- **CLI / standalone Pi (`packages/coding-agent/`):**
  - **JSONL entry tree (`session-format.md`):** Every line has `id` and `parentId` (v3 format).
    Entry types: `session` header, `message` (including incremental `system` prompt/tool patches),
    `model_change`, `thinking_level_change`, `usage`, `compaction` (with `firstKeptEntryId` and
    system checkpoint), `context_edit` (append-only omission/replacement leaving raw history intact),
    `branch_summary`, `custom`, `custom_message`, `label`, `session_info`.
  - **RPC protocol (`rpc.md`, `rpc-commands.md`):** Strict LF-delimited JSONL on stdin/stdout (explicitly
    warns against splitting on `U+2028`/`U+2029`). Supports `prompt` (with `streamingBehavior`:
    `steer` or `followUp`), `steer`, `follow_up`, `abort`, `clear_queue`, `compact`, `fork`, `clone`,
    `get_tree`, `get_entries`, `switch_session`, `set_model`, `set_thinking_level`, `bash`, and
    `extension_ui_request`/`response`. Key lifecycle signal: wait for `agent_settled`, not `agent_end`
    (retries/overflow recovery/compaction/queued steers may follow).
  - **Compaction (`compaction.md`):** Triggers at `contextTokens > contextWindow - reserveTokens`
    (default 16,384). Walks backwards to keep `keepRecentTokens` (default 20k) without splitting tool
    call/result pairs. Handles split user-message spans via two-part merge. On overflow/length, uses
    `context_edit` omissions before compact-and-retry. Branch switching offers `branch_summary`.
- **Durable / Pi Roam (`packages/durable/README.md`, `apps/roam/docs/sessions.md`):**
  - Replaces raw JSONL files with SQLite-backed atomic commits of immutable entries, typed JSON
    documents (`pi.agent`, `pi.provider`, `pi.live`, `pi.inbox`, `pi.usage`), and checkpointed task
    state machines with durable `sleepUntil` and typed `signals` (zero process held while sleeping).
  - Idempotent `requestId` deduplication on `submit`.
  - **Subagents (`apps/roam/plugins/subagents/README.md`):** Conversations inside the same session
    worker with optional `context: "fork"`, per-subagent model/location/tools allowlist (`[]` for
    untrusted text reading), `wait: true` or `once: true` with JSON `schema` for structured fan-out.
  - **Agent-to-agent (`apps/roam/plugins/agent-to-agent/README.md`):** Place-scoped "agent networks"
    using the `pi.agent-to-agent.messages` override kind. Each session has an `inbox` (`open` or
    `replies`; Private defaults to `replies`). Cross-session sends grant one `reply` token.
- **Current Protectorate integration:** `src/drivers/pi.zig` already speaks `pi --mode rpc` (handles
  `get_state`, `prompt`, `steer`, `abort`, `compact`, `agent_settled`, `compaction_end`,
  `auto_retry_*`, and cancels `extension_ui_request`). Note that `pi-roam` itself does NOT replace
  `pi --mode rpc`; it is built on `pi-durable` and `chord`, speaking its own Chord WebSocket
  protocol.

### 2.5 Remote access model (Radius, SSH, `pi-env`)

- **Three machine kinds** implementing `pi.environments.machine`:
  1. `This device` (local host).
  2. `SSH host` (`apps/roam/plugins/ssh/README.md`): deploys the small Rust `pi-env` daemon over SSH
     (strict host-key checking, explicit fingerprint trust, secrets kept in server vault `pi.secrets`
     and `ssh-agent` so workers never hold SSH keys or passwords).
  3. `Radius machine` (`apps/roam/plugins/radius/README.md`): reaches user machines enrolled with
     Radius's `pi-env agent`.
- **`pi-env` daemon (`packages/env/README.md`):** Single small Rust binary speaking a framed
  stdin/stdout protocol. Provides `listFiles` (fd-style gitignore-aware bounded walk),
  `openFileSearch`, `openProcess` (pipes with process-group cleanup), and persistent `keptPty`
  terminals (4 MiB ring buffer, offset-based replay/reattach across restarts and page reloads).
- **Radius relay (closed/hosted side, inferred from `radius-sharing.md`):**
  - Outbound WebSocket `pi-server.host.v6` from Pi Roam to Radius; relay assigns
    `x-radius-origin` (`https://<label>.rdtun.com`) and `x-radius-join-url`
    (`https://radius.earendil.com/j/<handle>`).
  - Guest invite links keep the secret in the URL path (not fragment) so email/OAuth redirects
    preserve it; link GETs redeem nothing (scanner-safe).
  - Radius is optional; without it, Pi Roam binds `127.0.0.1` by default (or `0.0.0.0` behind a
    reverse proxy with explicit `--public-host`).
  - Note: in `pi-roam`, `radius` also doubles as an optional LLM gateway/MCP server/model catalog
    and backup target.

### 2.6 Mobile, web, and desktop UX patterns

- **Web-first + thin native shells:** React 19 + Elanor design system + Base UI, served directly by
  `pi-roam`. Requires modern browsers with the Navigation API (Chrome 102+, Safari 26.2+, Firefox
  147+; `apps/roam/README.md`).
- **Desktop and phone parity (`apps/roam/docs/page.md`, `apps/roam/docs/apps.md`):**
  - Above 48rem: collapsible sidebar rail (width persisted per device, compact icon mode). Below
    48rem: left drawer triggered by title bar icon or swipe (avoiding the 48px OS back-gesture zone).
  - Sheets tie into browser history so Back closes overlays before navigating away.
  - Persistent chrome stays mounted (`keepMounted`) across view switches so iframe widgets,
    documents, canvases, diffs, files, and terminals keep state/scroll without refetching.
- **High-signal transcript UX (`apps/roam/docs/sessions.md`):**
  - Four configurable `DetailLevel` modes (1: answers + results only; 2: collapsed `Ticker` activity
    lines per run; 3: closed thought rows; 4: open thoughts + individual step rows).
  - Clicking a run's activity line opens its steps in a side pane (desktop) or bottom sheet (phone).
  - `TextReveal` animates streaming tokens smoothly without re-rendering full rows.
  - `keepMounted` + virtualized Shiki syntax highlighting (64-line blocks tokenized only when on
    screen; 1 MB TS file drops from 480 MB DOM / 233k spans to 33 MB / 2k nodes).
  - First-wave pre-holding (`usePreHold` on `pointerdown` before `click`) hides navigation latency.
  - Compaction and handoff markers are clickable buttons opening the committed summary in a tab.
  - Unified Inbox (`~inbox`) aggregating pending requests/questions across all workspaces with
    5-second undo on Decline.
  - Subagents bar directly above the composer ("Subagents · 3 running · 1 failed"), expandable into
    Failed/Running/Done groups with per-subagent tabs.
- **Native shells (`apps/roam-mac/README.md`, `apps/roam-windows/README.md`):** Thin SwiftUI/WebView
  and WinUI 3/WebView2 wrappers communicating via a shared conformance-tested `host-bridge`
  protocol, handling safe areas, drag regions, crash recovery state machines, per-Pi webview
  profiles, and deep links (`<bundle>://open/<pi-id>/<route>`).

### 2.7 Sandboxing, security model, and known alpha limitations

- **No built-in agent sandbox (`SECURITY.md`, `packages/coding-agent/docs/containerization.md`):**
  Both `pi` CLI and `pi-roam` explicitly run agents with the full permissions of the host OS user.
  No built-in filesystem, process, network, or credential isolation exists. `containerization.md`
  recommends wrapping Pi in Docker, Docker Sandboxes, OpenShell, or the Gondolin micro-VM extension.
- **QuickJS sandbox is for Code Mode only:** `packages/codemode` isolates model-written orchestration
  scripts inside QuickJS-WASM (no `fetch`, `process`, `require`, or timers), but those scripts invoke
  host `tools` such as `bash`, `read`, `write`, `edit` which execute directly on the host/remote.
- **Single-user OS trust boundary:** Any process running as the owner OS user can talk to
  `server.sock` (no token) to stop/apply/mint owner links (`apps/roam/docs/base.md`,
  `apps/roam/plugins/sign-in/README.md`).
- **Known alpha / platform limitations documented in repo:**
  - **Node 26.15.1+ required** (`apps/roam/package.json` `engines.node`).
  - **Heavy JS dependency footprint:** 30+ runtime npm deps (`react`, `esbuild`, `shiki`, `katex`,
    `pele`, `quickjs-wasi`, `@codemirror/*`, `ws`, `semver`, `marked`, etc.) plus `node_modules`.
  - **Windows support in progress (ERNDL-1059):** hard-kill only on stop (no process groups), SSH
    hosts disabled on Windows servers, key vault key stored unencrypted protected by profile ACLs.
  - **Browser floor:** Navigation API required (Chrome 102, Safari 26.2, Firefox 147).
  - **No automatic secret protection from agents:** docs warn that data/state dirs are only "told"
    to agents to leave alone (`apps/roam/README.md`), not kernel-enforced.
  - **Search index not atomic with store:** power loss can orphan FTS5 cleanup markers; `pi.search`
    cannot detect a lost tail whose entry IDs were reused (`apps/roam/docs/sessions.md`).
  - **Single-process event-loop risk:** `stall-watch.ts` logs when the Node event loop stalls >=5s;
    pages disconnect at 30s and workers at 5m.
  - **HTTP proxy hop is cleartext** unless on WireGuard/SSH (`apps/roam/README.md`).
  - **No quota/subscription router or fleet job scheduler:** focuses on interactive sessions and
    model gateway billing (Radius), not multi-harness quota ranking or cross-arch node builds.
  - **Install story still evolving:** `apps/roam/docs/install.md` is marked "(planned)" for parts of
    Windows and CLI rollout; `pi-roam` v1.12.0 is explicitly experimental/alpha.

## 3. Architecture Comparison: Pi Roam vs Protectorate

| Dimension | Pi Roam (`earendil-works/pi`, `apps/roam`) | Protectorate (`src/`, `app/`) |
|---|---|---|
| Core stack | TypeScript / Node 26.15.1+, SQLite, esbuild, React 19, ~30 npm deps + Rust `pi-env` | Single Zig 0.17.1 binary (stdlib only, 0 Zig deps) + Flutter client (desktop/web/Android) |
| Reliability model | Atomic SQLite commits (`durable`), task checkpoints, unit/browser/mutation tests | One-writer pure `apply(state, event)`, CRC32C journal, record-before-effect, VOPR DST (`src/dst/`) |
| Primary paradigm | Multiplayer collaborative workspace for people + agents; apps & plugins | Self-hosted single-owner software factory: Envoy orchestrator + coding sleeves + fleet jobs |
| Harness strategy | Owns the agent loop (`pi-durable` + `pi-ai`), one runtime | Hands-off toward harnesses: drives Claude Code, Codex, Grok, Antigravity, and Pi (`--mode rpc`) untouched |
| Multi-tenancy / auth | Full RBAC (Viewer/Participant/Editor/Admin/None + per-party `{people, agents}`), invites, groups | Owner token, envoy-only token, paired device tokens, D9 taint tracking for vendor agents |
| Agent sandboxing | None by default (host user permissions); recommends Docker/Gondolin | Light isolation via bubblewrap (PID/mount/tmpfs/ro git hooks/credential masks) or Landlock |
| Remote machines | SSH (`pi-env` daemon) + Radius relay; interactive tools + kept PTYs | Node-dialed Noise IK (`X25519` + `ChaCha20-Poly1305`) fleet link; presence-gated cross-arch build/test jobs |
| Extensibility | Hot-reloadable 3-facet plugins, agent-authored UI/apps, Code Mode, skills | Static compiled L0-L5 modules; schema-driven `api.g.dart` codegen; no plugin runtime |
| Session model | Append-only tree (`id`/`parentId`), durable tasks, subagents, cross-session inbox | Durable sleeve identity + versioned incarnation `g`, linear transcript + native resume/brief + `src/history/` BM25 |
| Compaction | Auto threshold + split-turn + `context_edit` + clickable summary tab | Native harness compaction (`/compact` for Envoy >=500k tokens; Pi `compact` RPC) + `src/history/` |
| Fleet / quota | Radius org budgets/credits (hosted gateway) | Local read-only subscription quota readers, pure `select_target`, auto-resleeve, guardrails G1-G14 |
| UI | Web-first React/Elanor + SwiftUI/WinUI wrappers, rich collab & detail levels | Flutter (dark amber dev tool, Inter + JetBrains Mono, chat-first, command palette, xterm.dart) |

**Where they align:**
- One-writer state transition discipline (Chord/Durable single commit line vs Protectorate core lock
  and `apply`).
- Record-before-effect / idempotent `requestId` deduplication.
- Desired vs observed state separation, fenced by generation/incarnation.
- Local-first self-hosted data ownership, zero mandatory cloud dependency.
- Thin native shells over a self-hosted web/API server with strict framing/origin checks.
- Hardened `git` invocations (hooks disabled, read-only metadata protections).
- Explicit threat modeling of prompt injection and untrusted external callers.
- Built-in BM25/FTS transcript search outside the primary state store.

**Where they diverge:**
- **Dependency philosophy:** Protectorate strictly enforces zero external Zig dependencies and a
  single static binary with VOPR simulation. Pi Roam assumes Node 26, npm, esbuild, QuickJS-WASM,
  SQLite, and React to achieve maximum runtime malleability and hot-reloadable plugins.
- **Harness ownership:** Protectorate treats vendor CLIs (Claude, Codex, Grok, Antigravity, Pi) as
  black-box sleeves with quota-based dispatch and resleeving. Pi Roam owns the entire loop via
  `pi-durable` and `pi-ai`, enabling deep features (subagents, `context_edit`, durable sleep,
  Code Mode) that third-party CLI protocols do not uniformly expose.
- **Audience:** Protectorate is a single-owner software factory with fleet build nodes and a D9
  outsider boundary. Pi Roam is a multiplayer agentic OS for teams and families.

## 4. Top Features Worth Adopting Natively into Protectorate

Ranked by **value to Protectorate / (Zig + Flutter complexity and TigerStyle fit)**:

| Rank | Feature from Pi Roam | Source reference | Value | Complexity & TigerStyle fit |
|---|---|---|---|---|
| 1 | **Transcript detail levels (1-4) + collapsed run `Ticker` + side/sheet step inspector** | `apps/roam/docs/sessions.md`, `plugins/transcript/rows.ts` | High: keeps chat-first Envoy and sleeve views scannable while preserving full tool visibility | Low (Flutter-only state + grouping over existing transcript stream; zero hub/journal change) |
| 2 | **Queued-message return on Stop + per-sender `withdraw` / edit-before-delivery** | `apps/roam/docs/sessions.md` (`ReturnsDoc`, `withdraw`) | High: avoids losing carefully written prompts when interrupting a sleeve or Envoy | Low-Med (small addition to core queue + `app/`; fits existing `sleeve inbox --drop` / `--supersede` model) |
| 3 | **Wait for `agent_settled` + strict LF-only JSONL framing audit + `context_edit`/extension-UI policy** | `packages/coding-agent/docs/rpc.md`, `src/drivers/pi.zig` | High: fixes subtle race/truncation bugs on Pi sleeves (`U+2028`/`U+2029` safety, retry/overflow settle ordering) | Low (small Zig audit in `src/drivers/pi.zig` + VOPR/e2e cases; pure protocol correctness) |
| 4 | **Persistent `keptPty` ring buffer + offset replay on reconnect** | `packages/env/README.md` (`openTerminal`, `keep`) | High: restores output history across Flutter reloads and mobile disconnects (surviving hub restarts also requires independent process supervision and reconnection ownership) | Med (bounded fixed-size ring buffer fits TigerStyle directly; zero deps) |
| 5 | **Session inbox policy (`open` vs `replies` + 1-shot reply grant)** | `apps/roam/plugins/agent-to-agent/README.md` | High: tightens Protectorate's D9/sleeve-mail surface so relays/workers cannot spam or probe unrelated sleeves | Low-Med (pure predicate + small journaled field in `src/core/`, directly testable in VOPR) |
| 6 | **Viewport-bounded syntax highlighting + `keepMounted` tabs + clickable compaction summary viewer** | `apps/roam/docs/page.md` (`CodeText` 64-line blocks), `apps/roam/docs/sessions.md` | Med-High: stops large diffs/logs from janking Flutter web/Android; lets owner inspect what `/compact` kept/dropped | Low-Med (Flutter-only, pure UI perf + `app/lib/chat.dart` upgrade noted in `REVISIT.md`) |
| 7 | **Structured `pi-env`-style `listFiles` + process-group kill on timeout** | `packages/env/README.md` | Med: speeds up workspace browsing and guarantees clean child teardown on Windows nodes | Low-Med (bounded iterative walk in `src/node/` with Job Objects on Windows) |
| 8 | **Unified approval/question Inbox screen with 5s undo + keyboard next/prev** | `apps/roam/docs/apps.md` (`~inbox`) | Med: better mobile/desktop UX when multiple sleeves or D9 turns wait on the owner | Low-Med (Flutter screen over existing `approval` API + history-backed sheet/back handling) |
| 9 | **History-search CJK bigram/char splitting + stale-tail trim fence** | `apps/roam/plugins/search/message-query.ts`, `database.ts` | Low-Med: improves `src/history/` correctness if non-ASCII logs are searched or crash recovery drops trailing entries | Low (tiny tokenizer change + existing manifest cursor check in `src/history/`) |
| 10 | **Per-party `{ people, agents }` permission table & `here` ticks** | `apps/roam/src/things/rungs.ts`, `rules.ts` | Low today (single-owner), High if Protectorate ever goes multi-user | High to build full `World` cache/RBAC tree; defer until multi-user is actually requested |

**What NOT to adopt into Protectorate:**
- **Hot-reloadable 3-facet JS plugin runtime (`chord` + `esbuild`):** directly violates
  Protectorate's zero-dependency Zig binary, deterministic VOPR model, and single-writer simplicity.
- **QuickJS-WASM Code Mode inside the hub:** unnecessary while sleeves are external vendor CLIs
  bringing their own loops and tools. (Pi sleeves can use Pi's own `--tools +codemode` natively.)
- **Radius hosted relay / org roster sync:** Protectorate already has its own Noise IK fleet link
  and LAN/WireGuard Traefik trust boundary (SPEC 3.2, principle 7).
- **Full multiplayer CRDT/Canvas/HTML-widgets suite:** out of scope for a software factory.

## 5. Dynamic Extension Architectures: Letting Envoy Add Capabilities on the Fly

Pi Roam solves dynamic extensibility with a three-facet JS/TS plugin system (`server.ts`,
`worker.ts`, `web.tsx`) compiled live via `esbuild` and hot-rolled by `pi-roam apply`
(`apps/roam/docs/plugins.md`, `apps/roam/docs/base.md`), plus agent-callable plugin scaffolding
(`pi__control__plugins__new`, `pi__control__plugins__apply`) and an in-process QuickJS-WASM
sandbox (`packages/codemode/README.md`) for code-mode scripts.

In Protectorate, the goal is similar — let Envoy add or modify capabilities (tools, automations,
dashboards) on the fly — while keeping three non-negotiable invariants: **zero Zig dependencies**
(`build.zig.zon` uses `std` only), **one-writer core state lock + journaled `apply`**, and
**TigerStyle bounded fault domains / VOPR determinism**.

### Comparison of the three options

| Criterion | (a) In-process WASM runtime in Zig hub | (b) Out-of-process sandboxed executable extensions | (c) Managed web/WASM previews as hot-swappable UI apps |
|---|---|---|---|
| **How it works** | Embed a WASM engine (Wasmtime, Wasmer, wasm3, QuickJS-WASM) directly inside `protectorate` to run Envoy-generated modules | Manifest (`extension.json`, capped size) + executable (Zig/Go/Rust binary, script, or WASI binary run via an external host runtime) under `<home>/extensions/<name>/`, talking bounded JSON-over-stdio; callbacks hit hub HTTP API with a scoped `PROTECTORATE_TOKEN` | Reuse existing `protectorate preview start` (`src/hub/previews.zig`, `app/lib/screens/previews.dart`) to serve static web/WASM bundles (HTML/JS/CSS or WASM) or local apps as pinned/embedded tabs in Flutter with zero Flutter rebuild |
| **Zero-dep Zig policy** | **Violates.** Requires linking a C/C++ or Rust runtime (or building an unverified custom interpreter from scratch) | **Preserves.** Hub only spawns a child process using `std` pipes and existing `src/sandbox/` + JSON parser | **Preserves.** Already built in `src/hub/previews.zig`, `src/cli/commands.zig`, `src/cli/mcp.zig` (`.scope = .sleeve`) |
| **Fault domain & state lock** | **Poor.** A runtime bug, OOM, JIT flaw, or stack blowup inside the hub process can stall, corrupt, or crash the single-writer core loop and live fleet sessions | **Strong.** Hard OS process boundary, bwrap mount/PID isolation, cgroup v2 memory cap, monotonic wall-clock timeout; a crash or hang kills only that extension process | **Strong.** Browser/iframe origin isolation for UI; server process (if any) is separate and stoppable via `preview stop` |
| **Attack surface** | Adds a large C/Rust interpreter/JIT attack surface directly inside the privileged hub binary that holds `auth.json` and the fleet key | Reuses existing `src/sandbox/` credential masks (`~/.ssh`, hub state, other logins) and narrows callbacks via a scoped token; **note:** must also fix `REVISIT.md` "Scopes are coarse" before trusting untrusted extension callbacks | Static `--dir` previews currently emit COOP/COEP under `--coop` (not CSP yet) in `src/hub/previews.zig`, and `app/lib/screens/previews.dart` opens URLs externally; `-- <argv...>` command previews need the same sandbox/D9 discipline as (b) |
| **Hot add/edit by Envoy** | Needs compile-to-WASM + ABI versioning + live module swap inside the hub | **Trivial.** Write manifest + binary/script, register via CLI/MCP; next invocation runs the new version with zero hub restart and zero base-code change | **Already works.** Envoy builds HTML/JS/WASM into a dir and calls `preview_start` (with `--dir`, `--https`, `--coop`); Flutter shows it immediately on reload/tab switch |
| **D9 / outsider boundary** | Hard to audit opaque WASM bytecode or constrain side effects cleanly without fine-grained host imports | Clean: install/edit/enable of an extension is an explicit journaled action, D9-gated during vendor-agent or marked-sleeve turns (same gate as removals, mass spawns, and node jobs) | Clean for static previews; D9-gate external `-- <argv...>` previews and any preview that requests a hub API token |
| **Capabilities** | Fast in-memory pure transforms; weak for OS/CLI/git/network workflows | Full power: new CLI/MCP tools, repo checkers, quota readers, custom notifications, webhook bridges, WASM via external `wasmtime`/`wasmer` if installed | Rich interactive UI "apps" (kanban, diff viewer, metrics dashboard, canvas, mini-tools) without touching `app/` or rebuilding Flutter |
| **Fit with Pi Roam lessons** | Mirrors `packages/codemode` QuickJS-WASM, which Pi Roam uses **only** for short stateless model scripts in a worker thread, NOT as its server plugin host | Mirrors Pi Roam's `plugin.json` manifest + isolated execution boundary + explicit `pi-roam apply`, without Node 26/esbuild or shared-heap plugins | Mirrors Pi Roam's `pi.html-widgets` (sandboxed iframe apps of their own origin) and custom web apps without React/esbuild coupling |

### Key design details for combining (b) + (c)

1. **Reject (a)** (in-process WASM inside the Zig hub). Even Pi Roam itself does not run plugins
   in an embedded WASM engine in its main server loop — it puts QuickJS-WASM in a separate worker
   thread strictly for short orchestration scripts (`packages/codemode/README.md`). Putting a C/Rust
   WASM engine inside `protectorate` breaks the zero-dependency rule, widens the privileged hub's
   attack surface, and puts the single-writer core lock in the same fault domain as Envoy-written
   code.
2. **Adopt (b) for backend/tool extensions:**
   - Directory layout: `<home>/extensions/<name>/manifest.json` (strictly capped, e.g., 16 KiB like
     Pi Roam's `plugin.json`, declaring `name`, `description`, `entry` argv, `timeout_ms`,
     `memory_max`, `scopes`, and optional `ui_dir`).
   - Protocol: bounded LF-delimited JSON-over-stdio (one request in, one response out, hard byte
     cap matching `src/net/` / `src/drivers/` style — no `U+2028`/`U+2029` splitting).
   - Isolation: launched through the existing `src/sandbox/` bwrap helper (read-only host root,
     masked credentials, private `TMPDIR`, cgroup v2 memory cap, monotonic deadline + process-group
     kill). If the owner wants WASI sandboxing for a specific extension, the manifest simply invokes
     a host WASI runner (`wasmtime run ...`) as the executable — zero runtime linked into the hub.
   - Auth & callbacks: inject a narrowly scoped `PROTECTORATE_TOKEN` (requires completing the
     per-sleeve/per-extension capability scope work noted in `REVISIT.md` "Scopes are coarse").
   - Governance: journaled `ExtensionInstalled` / `ExtensionRemoved` / `ExtensionInvoked` events so
     VOPR covers lifecycle invariants; **D9-gated** when installed, edited, or enabled in a turn
     started by a vendor agent or a D9-marked sleeve.
   - Never run automatically inside `apply(state, event)`: extensions are triggered as bounded
     external intents/tools, keeping the core state machine pure and deterministic.
3. **Adopt (c) for UI "apps" (building on existing `previews`):**
   - Protectorate already ships `protectorate preview list|start|register|stop`
     (`src/cli/commands.zig`, `src/cli/mcp.zig`, `src/hub/previews.zig`) and `app/lib/screens/previews.dart`.
   - Extending this with an optional `pin_as_tab` / `app` flag (and manifest `ui_dir` link for
     extensions in (b)) lets Envoy ship hot-swappable dashboards, Kanban boards, or WASM visualizers
     as static bundles served from an isolated preview origin/iframe with `--coop`, **without**
     modifying or rebuilding Flutter.
   - Treat embedded preview iframes strictly like Pi Roam's `pi.html-widgets`: separate origin,
     sandboxed iframe attributes, explicit postMessage bridge (never sharing the owner's raw device
     token into untrusted preview JS).

Together, **(b) + (c)** deliver the practical upside of Pi Roam's agent-malleable platform (Envoy
builds both new backend tools and new UI apps on the fly) while keeping Protectorate's Zig core
zero-dependency, single-writer, sandboxed, and TigerStyle.

## 6. Evaluation of the Three Pi Roam Integration Options

### Option 1: Wrap Pi Roam as a harness/sleeve inside Protectorate's sandbox

- **Feasibility:** Technically possible to launch `pi-roam server --dir <sleeve-dir> --port <ephemeral>`
  inside bwrap, since it runs headless on `127.0.0.1` and supports `--dir`.
- **Pros:** Gives a sleeve access to Pi Roam's full `pi-durable` features (subagents, Code Mode,
  plugins, widgets, collaborative docs) without reimplementing them.
- **Cons:**
  - **Mismatch with harness driver model:** Protectorate drives harnesses via stdin/stdout headless
    protocols (`stream-json`, ACP, `app-server`, `pi --mode rpc`). `pi-roam` is a multi-process
    HTTP/WS Chord server (`server` + `supervisor` + forked `worker` per session + code-mode threads),
    not a single CLI RPC pipe.
  - **Process & resource bloat:** Breaks SPEC 12a item 12 (count runtime processes), requires Node
    26.15.1+ in the hub image, competes with Protectorate's 4 GiB default cgroup v2 memory cap, and
    duplicates session storage, history indexing, compaction, and process supervision.
  - **Sandbox friction:** `pi-roam` relies on Unix sockets (`server.sock` <=108 bytes), caches, and
    spawning worker processes/sub-daemons (`pi-env`). It would require special sandbox allowances
    and still lack a native Protectorate transcript/turn-settlement/approval mapping.
  - **No quota/resleeve integration:** Protectorate cannot rank or resleeve cleanly into/out of a
    `pi-roam` workspace without writing a bespoke Chord WebSocket client in Zig.
- **Verdict:** **Reject.** Pi CLI (`pi --mode rpc`) is already integrated in `src/drivers/pi.zig`
  and gives Protectorate clean access to Pi's models, skills, MCP, and `--tools +codemode` with none
  of the architectural conflict.

### Option 2: Run Pi Roam as a managed preview / dedicated tab inside Protectorate's Flutter UI

- **Feasibility:** Moderate on desktop/web (embed via iframe on web or WebView on desktop);
  poor on Android and across Traefik without extra proxy routing and Navigation API compatibility.
- **Pros:** Lets the owner experiment with Pi Roam's alpha multiplayer UI, collaborative Markdown,
  Canvas, and agent-built plugins side-by-side with Protectorate without modifying Protectorate's
  core state machines.
- **Cons:**
  - **Dual auth and dual state:** Two servers, two token systems (Protectorate device tokens vs
    Pi Roam owner links/tokens), two history indexes, two terminal managers, and no shared Envoy
    context.
  - **Security posture mismatch:** Pi Roam executes agents unsandboxed with host user permissions
    unless manually containerized (`SECURITY.md`). Embedding it behind Protectorate's Traefik/app
    surface risks blurring Protectorate's outsider/D9 boundary.
  - **Browser compatibility & embedding friction:** Requires Chrome 102+/Safari 26.2+/Firefox 147+
    Navigation API and special CSP/proxy path handling.
  - **Maintenance tax:** Node 26.15.1+ plus frequent alpha breaking changes in `pi-roam` (`1.12.0`
    explicitly warns APIs change without notice).
- **Verdict:** **Optional / standalone only.** If the owner wants to try Pi Roam for collaborative
  non-factory workflows, run it separately in a container/VM on its own port/subdomain rather than
  embedding it inside Flutter. Do not couple Protectorate's UI or release pipeline to it.

### Option 3: Cherry-pick Pi Roam's best primitives natively into Protectorate

- **Feasibility:** High. Almost every high-value pattern (detail levels, queued-prompt return on
  Stop, strict RPC hardening, ring-buffer PTY replay, `replies`-only inbox grants, unified approval
  inbox, block-virtualized syntax highlighting) maps cleanly onto Zig stdlib + Flutter + VOPR.
- **Pros:**
  - Preserves Protectorate's single Zig static binary, zero-dependency policy, VOPR simulation
    coverage, and TigerStyle invariants.
  - Benefits **all** harnesses (Claude Code, Codex, Grok, Antigravity, Pi), not just Pi.
  - Zero Node 26 runtime requirement on hub or nodes.
  - Incrementally shippable; each item is independently verifiable with `make dst`, `make e2e`, and
    `scripts/app-e2e.sh`.
- **Cons:** Does not give Protectorate hot-reloadable third-party JS apps, collaborative CRDT
  Markdown/Canvas, or multi-user RBAC out of the box (none of which are current SPEC goals).
- **Verdict:** **Recommended.**

## 7. Recommendation and Phased Implementation Sketch

**Recommendation:** Adopt **Option 3** (cherry-pick Pi Roam's best primitives natively) plus the
**(b) + (c)** dynamic extension pair from Section 5 (out-of-process sandboxed executable extensions
+ managed preview UI apps). Keep the existing `pi --mode rpc` sleeve driver (`src/drivers/pi.zig`)
for Pi access, and run `pi-roam` separately in a container only if/when you want to explore its
multiplayer/plugin UX firsthand.

### Phase 1: Low-risk driver & protocol hardening (Zig only)
- Prioritize Pi turn-settlement correctness (`src/drivers/pi.zig`, `src/drivers/session.zig`) ahead of UI enhancements.
- Audit `src/drivers/pi.zig` and `src/drivers/session.zig` against `packages/coding-agent/docs/rpc.md`:
  - Confirm line splitting uses LF (`\n`) only (never Unicode line separators `U+2028`/`U+2029`).
  - Confirm turn settlement waits for `agent_settled` rather than `agent_end` when retries or
    compaction may follow (check current `on_settled` path for duplicate settle edge cases).
  - Document/allow optional `--tools +codemode` and `--skill <path>` passthrough via sleeve
    `extra_args` so Pi sleeves can leverage Pi's own Code Mode and skills without hub changes.
  - Decide whether `extension_ui_request` (`confirm`/`select`) should stay auto-cancelled or route
    to `approval_request` (already tracked in `REVISIT.md`).

### Phase 2: Chat-first UX upgrades (Flutter only)
- Add configurable transcript **detail levels (1-4)** in `app/` inspired by
  `apps/roam/docs/sessions.md` (default level 2: collapsed per-run activity line summarizing tool
  counts + duration, expanding into a side pane on desktop or bottom sheet on phone).
- Add **block-chunked syntax highlighting** and clickable links/tables in `app/lib/chat.dart`
  (addressing the `REVISIT.md` markdown gap) plus a read-only **compaction summary** viewer when
  tapping compaction markers.
- Add a unified **Inbox** view for pending approvals/questions across Envoy and sleeves with
  keyboard navigation and a short undo grace window on dismiss/decline.
- Add a compact **child sleeves bar** above a root sleeve's composer (mirroring Pi Roam's
  `SubagentsBar`: count of running/failed children, click to inspect/jump).

### Phase 3: Core & terminal durability (Zig + VOPR)
- Add **return-queued-on-stop**: when an owner/Envoy interrupts a sleeve, return withdrawn queued
  messages to the client draft (structured response or event) rather than silently dropping them,
  leaving D9/agent mail semantics intact.
- Add **inbox mode (`open` | `replies`) and single-use reply grants** to sleeve mail in `src/core/`
  for tighter non-hierarchical communication if cross-tree messaging is ever added, verified with
  VOPR replay invariants.
- Add **fixed-size ring-buffer offset replay** on taken-over PTYs so desktop/web/mobile reconnects
  resume exact byte offsets without losing scrollback (fits `docs/design/tigerstyle-network.md`
  bounded-memory goals).

### Phase 4: Dynamic extensions (b) + preview UI apps (c)
- **Preview UI apps (c):** treat embedded previews as a separate isolation deliverable (CSP, origin
  isolation, sandboxed iframe attributes, explicit postMessage bridge, no raw device token exposed
  to preview JS) on top of existing `src/hub/previews.zig` (which currently emits COOP/COEP only)
  and `app/lib/screens/previews.dart` (which currently opens URLs externally).
- **Out-of-process extensions (b):** start with pure 1-request/1-response extensions with no
  callback token, using an explicit execution contract (bounded LF-delimited JSON-over-stdio, hard
  byte cap, exit semantics, `<home>/extensions/<name>/manifest.json` 16 KiB cap) fenced by
  `src/sandbox/` bwrap + cgroup v2 + timeout. Bind D9 owner approval to an immutable extension
  version (content digest/hash) before enabling or upgrading, and defer scoped callback tokens until
  per-extension capability scoping is implemented. Optional `ui_dir` registers a matching preview
  automatically.

### Phase 5: Deferred (revisit only if requirements change)
- Multi-user RBAC (`viewer` / `participant` / `editor` / `admin` + per-party `{ people, agents }`
  reach + temporary elevations): adopt `apps/roam/src/things/rungs.ts` semantics if Protectorate
  moves beyond single-owner LAN/WireGuard operation.
- Non-hub remote access (Radius-style outbound relay + path-token invites): only if WAN access
  (currently explicitly deferred in SPEC principle 7) becomes a goal.
- In-process WASM runtime or hot-reloadable JS plugin engine inside the Zig hub: rejected unless
  Protectorate's zero-dependency single-binary principle is explicitly reversed.
