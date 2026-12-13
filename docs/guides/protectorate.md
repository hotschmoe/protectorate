# Protectorate Sleeve Guide

Quick reference for sleeves running inside Protectorate.

## CLI Cheat Sheet (`protectorate` is on PATH)

Pass `--json` anywhere before `--` for machine-readable JSON output.

- **Mail Envoy or your parent:**
  ```bash
  protectorate mail "$PROTECTORATE_ENVOY" "<short summary>"
  # or for multi-line / code-bearing reports:
  protectorate mail "$PROTECTORATE_ENVOY" --message-file - <<'EOF'
  ...
  EOF
  ```
  - Child sleeves can mail their parent with `protectorate mail "$PROTECTORATE_PARENT" ...`.
  - **No ack ping-pong:** Do not send acknowledgment-only replies ("received", "noted", "confirmed") to status/closeout messages.
  - **No double reports:** If you already sent explicit mail to Envoy or your parent during a turn, settle normally — the hub suppresses the redundant automatic settle report.

- **Serve a web preview over LAN (never spawn ad-hoc servers inside bwrap or via Docker):**
  ```bash
  # Static directory (available to sleeves; allocated open port, survives sleeve restarts, no-store cache, optional HTTPS/COOP):
  protectorate preview start <name> --dir <dir> [--https] [--coop] [--port N]
  # Register an external server (available to sleeves):
  protectorate preview register <name> --url http://host:port
  # Dynamic command (Envoy/owner scope only; hub injects $PORT and supervises outside bwrap):
  protectorate preview start <name> [--https] [--port N] -- <cmd...>
  # Inspect or stop previews:
  protectorate preview list
  protectorate preview stop <name>
  ```
  Sleeves can use `--dir` static previews and `preview register`; dynamic command previews (`-- <cmd...>`) require Envoy or owner scope. Use `--https` for WebGPU or secure-context browser APIs, and `--coop` for `SharedArrayBuffer` / WASM threads.

- **Run a fleet node job (never write `sleep` polling loops):**
  ```bash
  protectorate job run --node <node> --wait --logs -- <cmd...>
  protectorate job logs <job-id>
  ```
  Use `--wait --logs` to block until completion and print the job's stdout/stderr log directly.

- **Git worktrees:**
  - Root sleeves: merge or cherry-pick child work by branch ref (`git merge pt/<sleeve-id>` or `git cherry-pick <sha>`) from your own repository root. Do not `cd` into another sleeve's worktree directory to run `git` commands (it is mounted read-only).

## Browser & Visual Verification (`$PROTECTORATE_GUIDES/pt-browse.mjs`)

Verify web apps and games in real headless Chrome (uses `$TMPDIR` for its profile, accepts self-signed HTTPS certs, captures console/page/network errors, and writes a PNG you can inspect directly with your file-read tool):

```bash
node "$PROTECTORATE_GUIDES/pt-browse.mjs" http://127.0.0.1:8100 \
  --shot "$TMPDIR/preview.png" \
  --wait 1500 \
  --width 1280 --height 720
```

Optional flags:
- `--click <x,y>` (repeatable) — click viewport coordinates
- `--key <Key[:holdMs]>` (repeatable, e.g. `--key ArrowRight:400`) — hold a key
- `--eval "<js>"` — evaluate a JS expression after actions and include the result in JSON output
- `--timeout <ms>` — overall timeout (default 20000)

Always inspect the saved PNG with your image-capable file reader when judging visuals, and check the returned `errors` array for uncaught exceptions or HTTP >=400 failures.
