# Quota readers and target selection

Spawn defaults to Claude. `--harness auto` or Auto in the app opts into quota selection across
Claude, Codex, Grok and local Pi. An explicitly supplied model or provider uses the requested
harness or Claude. Envoy defaults to Claude and uses a fixed harness. Manual resleeves specify
their target and inherit launch
settings only from that harness.

Quota and auth guardrails rank the sleeve's configured alternatives, excluding its current
harness. The sleeve parks if there is no usable alternative. Automatic candidates must be
eligible according to the harness checks shared with `doctor`. `select_with_fallback` first
ranks fresh readings, then tries usable stale rows, then reset or unknown rows in candidate
order. Rows age out of the fresh pass after ten minutes.

Set `"quota_local_provider": "<provider>"` in the hub's `config.json` to override which free Pi
provider in `~/.pi/agent/models.json` is probed. When unset, the reader falls back to
`defaultProvider` in `~/.pi/agent/settings.json` (if it has a `baseUrl` in `models.json`) and
otherwise the first provider in `models.json` with a `baseUrl`. The hub probes `/v1/models` for
online status and latency, reports observed `tok/s` from settled `pi_local` turns, and passes the
first configured model ID and provider name when auto-selecting local Pi.

Auto spawn and guardrail outcomes appear in `protectorate event list` after journal replay.

The code takes the median USD cost of up to nine recent successful turns with reported costs in
the root workspace and its descendants. A median below $0.05 is small, below $0.50 is medium,
and the rest are large. A workspace without measured costs starts at medium. An owner can set
`--task-size small|medium|large` for a request. Envoy's requested class is clamped to at most
one class away from the measured class.

## Antigravity reader

Antigravity (`agy`) has no public quota CLI command or API. To remain strictly hands-off and
within Antigravity Terms of Service (using only the official `agy` CLI binary and never replaying
its private OAuth token against Google's internal `v1internal` endpoints), the Antigravity quota
reader only checks whether `~/.gemini/antigravity-cli/antigravity-oauth-token` exists on disk and
reports `managed by agy CLI (no public quota API)` with no windows.
