#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

PT="${PT_E2E_HUB_BIN:-$ROOT_DIR/zig-out/bin/protectorate}"
PT_NODE="${PT_E2E_NODE_BIN:-$ROOT_DIR/zig-out/bin/protectorate-node}"

if [[ ! -x "$PT" || ! -x "$PT_NODE" ]]; then
  echo "missing binaries under zig-out/bin; run zig build -Doptimize=safe first" >&2
  exit 1
fi

TMP_ROOT="$(mktemp -d /tmp/pt-zig-e2e.XXXXXX)"
export PROTECTORATE_NO_HOST_HISTORY=1
PIDS=()

cleanup() {
  local rc=$?
  for pid in "${PIDS[@]}"; do
    kill "$pid" >/dev/null 2>&1 || true
  done
  sleep 0.3
  for pid in "${PIDS[@]}"; do
    kill -9 "$pid" >/dev/null 2>&1 || true
    wait "$pid" >/dev/null 2>&1 || true
  done
  if [[ $rc -eq 0 ]] && ! check_crashes "$TMP_ROOT"/*.log; then
    rc=1
  fi
  rm -rf "$TMP_ROOT"
  exit $rc
}
trap cleanup EXIT

check_crashes() {
  if grep -iH -E 'Segmentation fault|Illegal instruction|Bus error|panic|reached unreachable|integer overflow|index out of bounds|memory address out of bounds|attempt to use null|Memory leak' "$@"; then
    echo "hub or node crash detected" >&2
    return 1
  fi
}

wait_for_listen() {
  local log_file="$1"
  local i=0
  while [[ $i -lt 100 ]]; do
    if grep -q "protectorate listening " "$log_file" 2>/dev/null; then
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  echo "hub failed to start listening; log:" >&2
  cat "$log_file" >&2
  return 1
}

extract_port() {
  local line="$1"
  local key="$2"
  sed -n "s/.*${key}=[^:]*:\([0-9]*\).*/\1/p" <<<"$line"
}

rpc_post() {
  local port="$1"
  local token="$2"
  local method="$3"
  local body="$4"
  if [[ -n "$token" ]]; then
    curl -sf -X POST -H "Content-Type: application/json" -H "Authorization: Bearer $token" -d "$body" "http://127.0.0.1:${port}/api/${method}"
  else
    curl -sf -X POST -H "Content-Type: application/json" -d "$body" "http://127.0.0.1:${port}/api/${method}"
  fi
}

echo "=== E2E 1: Hub Web / REST / WS / Pairing / Envoy MCP ==="
HUB1="$TMP_ROOT/hub1"
LOG1="$TMP_ROOT/hub1.log"
mkdir "$TMP_ROOT/empty-path"
PATH="$TMP_ROOT/empty-path" "$PT" serve --home "$HUB1" --listen 127.0.0.1:0 --fleet-listen 127.0.0.1:0 --no-sandbox >"$LOG1" 2>&1 &
PID1=$!
PIDS+=("$PID1")
wait_for_listen "$LOG1"
LINE1="$(grep 'protectorate listening ' "$LOG1" | head -n1)"
HTTP1="$(extract_port "$LINE1" http)"
TOK1="$("$PT" token --home "$HUB1" | sed -n 's/^owner=//p')"

curl -sf "http://127.0.0.1:${HTTP1}/health" | grep -q '"ok":true'
curl -sf "http://127.0.0.1:${HTTP1}/" | grep -qiE '<!doctype html>|<html'
HDR1="$TMP_ROOT/web_hdr.txt"
curl -sf -D "$HDR1" -H "Accept-Encoding: gzip" "http://127.0.0.1:${HTTP1}/" | gzip -dc | grep -qiE '<!doctype html>|<html'
grep -qi '^content-encoding: *gzip' "$HDR1"

UNAUTH_CODE="$(curl -s -o /dev/null -w '%{http_code}' -X POST -d '{}' "http://127.0.0.1:${HTTP1}/api/GetState")"
if [[ "$UNAUTH_CODE" != "401" ]]; then
  echo "expected 401 unauthenticated GetState, got $UNAUTH_CODE" >&2
  exit 1
fi

PAIR_RESP="$(rpc_post "$HTTP1" "$TOK1" AddDevice '{"name":"e2e-tablet"}')"
PAIR_CODE="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["code"])' <<<"$PAIR_RESP")"
CLAIMED_JSON="$(rpc_post "$HTTP1" "" PairDevice "{\"code\":\"${PAIR_CODE}\"}")"
DEV_TOK="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["token"])' <<<"$CLAIMED_JSON")"
rpc_post "$HTTP1" "$DEV_TOK" GetState '{}' | grep -q '"hub"'

python3 - "$HTTP1" "$TOK1" <<'PY'
import base64, hashlib, json, os, socket, struct, sys

port = int(sys.argv[1])
tok = sys.argv[2]

key = base64.b64encode(os.urandom(16)).decode()
sock = socket.create_connection(("127.0.0.1", port), timeout=5)
req = (
    f"GET /api/events?access_token={tok} HTTP/1.1\r\n"
    f"Host: 127.0.0.1:{port}\r\n"
    f"Upgrade: websocket\r\n"
    f"Connection: Upgrade\r\n"
    f"Sec-WebSocket-Key: {key}\r\n"
    f"Sec-WebSocket-Version: 13\r\n\r\n"
)
sock.sendall(req.encode())

buf = b""
while b"\r\n\r\n" not in buf:
    buf += sock.recv(4096)
head, rest = buf.split(b"\r\n\r\n", 1)
assert b"101 " in head, f"ws upgrade failed: {head}"

def recv_ws_frame():
    global rest
    while len(rest) < 2:
        rest += sock.recv(4096)
    b0, b1 = rest[0], rest[1]
    pos = 2
    ln = b1 & 0x7f
    if ln == 126:
        while len(rest) < pos + 2:
            rest += sock.recv(4096)
        ln = struct.unpack("!H", rest[pos:pos+2])[0]
        pos += 2
    elif ln == 127:
        while len(rest) < pos + 8:
            rest += sock.recv(4096)
        ln = struct.unpack("!Q", rest[pos:pos+8])[0]
        pos += 8
    while len(rest) < pos + ln:
        rest += sock.recv(4096)
    payload = rest[pos:pos+ln]
    rest = rest[pos+ln:]
    return b0 & 0x0f, payload

op1, p1 = recv_ws_frame()
op2, p2 = recv_ws_frame()
m1 = json.loads(p1)
m2 = json.loads(p2)
assert m1["type"] == "snapshot", m1
assert m2["type"] == "live", m2
sock.close()
PY

MCP_OUT="$("$PT" --envoy --url "http://127.0.0.1:${HTTP1}" --token "$TOK1" <<'JSON'
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"status","arguments":{}}}
JSON
)"
grep -q 'protectorate-envoy' <<<"$MCP_OUT"
grep -q 'spawn_sleeve' <<<"$MCP_OUT"
grep -q '"isError":false' <<<"$MCP_OUT"
rpc_post "$HTTP1" "$TOK1" GetDoctor '{}' | python3 -c 'import json,sys; d=json.load(sys.stdin); assert all(not h["present"] for h in d["harnesses"]) and "git binary not found" in d["problems"], d'
ZOMBIES1="$(ps -eo pid,stat,ppid,comm | awk -v hub="$PID1" '$3 == hub && $2 ~ /^Z/')"
if [[ -n "$ZOMBIES1" ]]; then
  echo "hub retained children after failed process launches:" >&2
  echo "$ZOMBIES1" >&2
  exit 1
fi
kill "$PID1" >/dev/null 2>&1 || true
wait "$PID1" >/dev/null 2>&1 || true
check_crashes "$LOG1"
echo "E2E 1 PASSED"

echo "=== E2E 2 & 4: Real pi + hotschmoe-dd (bwrap), Crash/Replay & History BM25 ==="
if [[ "${SKIP_PI_E2E:-0}" == "1" ]]; then
  echo "=== E2E 2 & 4 SKIPPED (SKIP_PI_E2E=1) ==="
else
if ! command -v pi >/dev/null 2>&1; then
  echo "pi CLI not found in PATH" >&2
  exit 1
fi
HUB2="$TMP_ROOT/hub2"
REPO2="$TMP_ROOT/repo2"
mkdir -p "$REPO2"
git -C "$REPO2" init -q
git -C "$REPO2" config user.email "e2e@example.com"
git -C "$REPO2" config user.name "E2E"
echo "hello protectorate" > "$REPO2/README.md"
git -C "$REPO2" add README.md
git -C "$REPO2" commit -qm "init"

LOG2="$TMP_ROOT/hub2.log"
"$PT" serve --home "$HUB2" --listen 127.0.0.1:0 --fleet-listen 127.0.0.1:0 >"$LOG2" 2>&1 &
PID2=$!
PIDS+=("$PID2")
wait_for_listen "$LOG2"
LINE2="$(grep 'protectorate listening ' "$LOG2" | head -n1)"
HTTP2="$(extract_port "$LINE2" http)"
TOK2="$("$PT" token --home "$HUB2" | sed -n 's/^owner=//p')"

SPAWN_REQ="$(python3 - "$REPO2" <<'PY'
import json, sys
print(json.dumps({
    "name": "e2e-pi",
    "harness": "pi_local",
    "provider": "hotschmoe-local",
    "model": "hotschmoe-dd",
    "effort": "low",
    "path": sys.argv[1],
    "message": "Reply with exactly the token E2E_PI_MARKER_7391 and nothing else."
}))
PY
)"
SPAWN_RESP="$(rpc_post "$HTTP2" "$TOK2" SpawnSleeve "$SPAWN_REQ")"
SLV2="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' <<<"$SPAWN_RESP")"

MARKER_FOUND=0
for _ in $(seq 1 90); do
  TX_RESP="$(rpc_post "$HTTP2" "$TOK2" GetTranscript "{\"sleeve_id\":\"${SLV2}\"}")"
  if grep -q 'E2E_PI_MARKER_7391' <<<"$TX_RESP" && grep -q 'turn_settled' <<<"$TX_RESP"; then
    MARKER_FOUND=1
    break
  fi
  sleep 1
done
if [[ "$MARKER_FOUND" -ne 1 ]]; then
  echo "pi + hotschmoe-dd turn did not settle with marker in 90s; transcript:" >&2
  rpc_post "$HTTP2" "$TOK2" GetTranscript "{\"sleeve_id\":\"${SLV2}\"}" >&2 || true
  exit 1
fi
if grep -q '"type":"exited"' "$HUB2"/transcripts/*.jsonl || grep -qv '"g":1,' "$HUB2"/transcripts/*.jsonl; then
  echo "pi + hotschmoe-dd was killed or relaunched before its first turn settled; transcript:" >&2
  cat "$HUB2"/transcripts/*.jsonl >&2
  exit 1
fi

"$PT" --home "$HUB2" --url "http://127.0.0.1:$HTTP2" sleeve resleeve "$SLV2" \
  --harness pi_local --provider hotschmoe-local --model hotschmoe-dd --effort high >/dev/null
"$PT" --home "$HUB2" --url "http://127.0.0.1:$HTTP2" sleeve wait "$SLV2" --until idle --timeout 30 >/dev/null
rpc_post "$HTTP2" "$TOK2" GetTranscript "{\"sleeve_id\":\"$SLV2\"}" | python3 -c '
import json, sys
sessions = [row for row in json.load(sys.stdin)["entries"] if row["entry"]["type"] == "session_info"]
for generation, effort in [(1, "low"), (2, "high")]:
    assert any(row["g"] == generation and row["entry"]["effort"] == effort
               and row["entry"]["model"] == "hotschmoe-dd"
               and row["entry"]["provider"] == "hotschmoe-local" for row in sessions), sessions
'
BRIEF2="$HUB2/briefs/${SLV2}.md"
test -f "$BRIEF2"
grep -q 'Workspace:' "$BRIEF2"
grep -q '## Last assistant reply' "$BRIEF2"
grep -q 'E2E_PI_MARKER_7391' "$BRIEF2"

# Test SIGKILL + Journal Crash Replay
kill -9 "$PID2" >/dev/null 2>&1 || true
wait "$PID2" >/dev/null 2>&1 || true
check_crashes "$LOG2"

LOG2B="$TMP_ROOT/hub2b.log"
"$PT" serve --home "$HUB2" --listen 127.0.0.1:0 --fleet-listen 127.0.0.1:0 >"$LOG2B" 2>&1 &
PID2B=$!
PIDS+=("$PID2B")
wait_for_listen "$LOG2B"
LINE2B="$(grep 'protectorate listening ' "$LOG2B" | head -n1)"
HTTP2B="$(extract_port "$LINE2B" http)"

STATE2B="$(rpc_post "$HTTP2B" "$TOK2" GetState '{}')"
python3 -c '
import json, sys
slv_id = sys.argv[1]
st = json.load(sys.stdin)
assert st["hub"]["restore_error"] is None, st["hub"]
found = [s for s in st["sleeves"] if s["id"] == slv_id]
assert len(found) == 1, st["sleeves"]
assert found[0]["lifecycle"] == "stopped", found[0]
' "$SLV2" <<<"$STATE2B"
rpc_post "$HTTP2B" "$TOK2" GetTranscript "{\"sleeve_id\":\"${SLV2}\"}" | grep -q 'E2E_PI_MARKER_7391'
echo "E2E 2 PASSED"

# E2E 4: BM25 History search on restored transcript
HIST_RESP="$(rpc_post "$HTTP2B" "$TOK2" SearchHistory '{"query":"E2E_PI_MARKER_7391"}')"
python3 -c '
import json, sys
h = json.load(sys.stdin)
assert h["indexed_docs"] > 0, h
assert len(h["hits"]) >= 1, h
assert "E2E_PI_MARKER_7391" in h["hits"][0]["snippet"], h["hits"][0]
' <<<"$HIST_RESP"
kill "$PID2B" >/dev/null 2>&1 || true
wait "$PID2B" >/dev/null 2>&1 || true
check_crashes "$LOG2B"

SNAP_CNT="$(find "$HUB2/journal" -maxdepth 1 -name 'snapshot-*' | wc -l)"
if [[ "$SNAP_CNT" -lt 1 ]]; then
  echo "expected journal snapshot after clean hub shutdown under $HUB2/journal" >&2
  exit 1
fi

LOG2C="$TMP_ROOT/hub2c.log"
"$PT" serve --home "$HUB2" --listen 127.0.0.1:0 --fleet-listen 127.0.0.1:0 >"$LOG2C" 2>&1 &
PID2C=$!
PIDS+=("$PID2C")
wait_for_listen "$LOG2C"
LINE2C="$(grep 'protectorate listening ' "$LOG2C" | head -n1)"
HTTP2C="$(extract_port "$LINE2C" http)"
STATE2C="$(rpc_post "$HTTP2C" "$TOK2" GetState '{}')"
python3 -c '
import json, sys
slv_id = sys.argv[1]
st = json.load(sys.stdin)
assert st["hub"]["restore_error"] is None, st["hub"]
found = [s for s in st["sleeves"] if s["id"] == slv_id]
assert len(found) == 1, st["sleeves"]
assert found[0]["lifecycle"] == "stopped", found[0]
' "$SLV2" <<<"$STATE2C"
kill "$PID2C" >/dev/null 2>&1 || true
wait "$PID2C" >/dev/null 2>&1 || true
check_crashes "$LOG2C"
echo "E2E 4 PASSED"
fi

echo "=== E2E 3: Noise_IK Node Enrollment, Jobs, SHA-256 Artifacts, Rejects, Cancel, Reconnect ==="
HUB3="$TMP_ROOT/hub3"
NODE3="$TMP_ROOT/node3"
NODE_BAD="$TMP_ROOT/node_bad"
LOG3="$TMP_ROOT/hub3.log"
"$PT" serve --home "$HUB3" --listen 127.0.0.1:0 --fleet-listen 127.0.0.1:0 --no-sandbox >"$LOG3" 2>&1 &
PID3=$!
PIDS+=("$PID3")
wait_for_listen "$LOG3"
LINE3="$(grep 'protectorate listening ' "$LOG3" | head -n1)"
HTTP3="$(extract_port "$LINE3" http)"
FLEET3="$(extract_port "$LINE3" fleet)"
TOK3="$("$PT" token --home "$HUB3" | sed -n 's/^owner=//p')"

ENROLL="$(rpc_post "$HTTP3" "$TOK3" GetEnrollment '{}')"
JOIN_TOK="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["control_key"])' <<<"$ENROLL")"

JOIN_OUT="$("$PT_NODE" --home "$NODE3" join "$JOIN_TOK" --name e2e-node-1)"
python3 - "$NODE3/config.json" "$FLEET3" <<'PY'
import json, sys
p = sys.argv[1]
port = sys.argv[2]
with open(p) as f:
    cfg = json.load(f)
cfg["addrs"] = ["127.0.0.1:1", f"127.0.0.1:{port}"]
with open(p, "w") as f:
    json.dump(cfg, f, indent=2)
PY
NODE_KEY="$(sed -n 's/^  node_key: *//p' <<<"$JOIN_OUT")"
if [[ -z "$NODE_KEY" ]]; then
  echo "failed to parse node_key" >&2
  exit 1
fi

# Unapproved node MUST be rejected
if "$PT_NODE" --home "$NODE3" authorize >/dev/null 2>&1; then
  echo "expected unapproved node authorize to fail" >&2
  exit 1
fi

ADD_RESP="$(rpc_post "$HTTP3" "$TOK3" AddNode "{\"registration\":\"e2e-node-1:${NODE_KEY}\"}")"
AUTH_ID="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["auth_id"])' <<<"$ADD_RESP")"
rpc_post "$HTTP3" "$TOK3" ApproveNode "{\"auth_id\":\"${AUTH_ID}\",\"name\":\"e2e-node-1\"}" >/dev/null

# Wrong key node MUST ALSO be rejected
"$PT_NODE" --home "$NODE_BAD" join "$JOIN_TOK" --name intruder >/dev/null
if "$PT_NODE" --home "$NODE_BAD" authorize >/dev/null 2>&1; then
  echo "expected wrong-key node authorize to fail" >&2
  exit 1
fi

"$PT_NODE" --home "$NODE3" authorize >/dev/null
"$PT_NODE" --home "$NODE3" serve >"$TMP_ROOT/node3.log" 2>&1 &
NPID3=$!
PIDS+=("$NPID3")

ONLINE=0
for _ in $(seq 1 50); do
  NODES_JSON="$(rpc_post "$HTTP3" "$TOK3" ListNodes '{}')"
  if python3 -c '
import json, sys
nid = sys.argv[1]
ns = json.load(sys.stdin)["nodes"]
m = [n for n in ns if n["id"] == nid and n["online"] and n.get("inventory")]
sys.exit(0 if m else 1)
' "$AUTH_ID" <<<"$NODES_JSON"
  then
    ONLINE=1
    break
  fi
  sleep 0.2
done
if [[ "$ONLINE" -ne 1 ]]; then
  echo "node did not come online with inventory" >&2
  exit 1
fi

# A second connection with the same key replaces the still-live session.
"$PT_NODE" --home "$NODE3" authorize >/dev/null
REPLACED=0
for _ in $(seq 1 100); do
  NODES_JSON="$(rpc_post "$HTTP3" "$TOK3" ListNodes '{}')"
  if python3 -c '
import json, sys
nid = sys.argv[1]
ns = json.load(sys.stdin)["nodes"]
m = [n for n in ns if n["id"] == nid and n["online"] and n.get("inventory")]
sys.exit(0 if m else 1)
' "$AUTH_ID" <<<"$NODES_JSON"
  then
    REPLACED=1
    break
  fi
  sleep 0.2
done
if [[ "$REPLACED" -ne 1 ]]; then
  echo "node did not reconnect after session replacement" >&2
  exit 1
fi

# RunJob with artifact
JOB1_REQ="{\"target\":{\"type\":\"node\",\"node_id\":\"${AUTH_ID}\"},\"argv\":[\"sh\",\"-c\",\"echo E2E_JOB_STDOUT; printf 'artifact-payload-99' > out.bin; head -c 600000 /dev/zero > multi.bin\"],\"artifacts\":[\"out.bin\",\"multi.bin\"]}"
JOB1_RESP="$(rpc_post "$HTTP3" "$TOK3" RunJob "$JOB1_REQ")"
JID1="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' <<<"$JOB1_RESP")"

JOB1_DONE=0
for _ in $(seq 1 60); do
  J_ST="$(rpc_post "$HTTP3" "$TOK3" GetJob "{\"job_id\":\"${JID1}\"}")"
  if python3 -c '
import json, sys
j = json.load(sys.stdin)
sys.exit(0 if j["state"] == "succeeded" and len(j.get("artifacts", [])) == 2 else 1)
' <<<"$J_ST"
  then
    JOB1_DONE=1
    break
  fi
  sleep 0.2
done
if [[ "$JOB1_DONE" -ne 1 ]]; then
  echo "job 1 did not succeed with artifact" >&2
  rpc_post "$HTTP3" "$TOK3" GetJob "{\"job_id\":\"${JID1}\"}" >&2 || true
  exit 1
fi

rpc_post "$HTTP3" "$TOK3" GetJobLog "{\"job_id\":\"${JID1}\"}" | grep -q 'E2E_JOB_STDOUT'
ART_JSON="$(rpc_post "$HTTP3" "$TOK3" GetJobArtifact "{\"job_id\":\"${JID1}\",\"path\":\"out.bin\"}")"
python3 -c '
import hashlib, json, sys
a = json.load(sys.stdin)
raw = bytes.fromhex(a["hex"])
assert raw == b"artifact-payload-99", raw
want_sha = hashlib.sha256(raw).hexdigest()
assert a["sha256"] == want_sha, (a["sha256"], want_sha)
assert a["size_bytes"] == len(raw), a
' <<<"$ART_JSON"
MULTI_JSON="$(rpc_post "$HTTP3" "$TOK3" GetJobArtifact "{\"job_id\":\"${JID1}\",\"path\":\"multi.bin\"}")"
python3 -c '
import hashlib, json, sys
a = json.load(sys.stdin)
raw = bytes.fromhex(a["hex"])
assert raw == bytes(600000), len(raw)
assert a["sha256"] == hashlib.sha256(raw).hexdigest(), a["sha256"]
' <<<"$MULTI_JSON"

BAD_ART_ID="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Content-Type: application/json" -H "Authorization: Bearer ${TOK3}" -d '{"job_id":"../etc","path":"passwd"}' "http://127.0.0.1:${HTTP3}/api/GetJobArtifact")"
test "$BAD_ART_ID" = "400"
BAD_ART_PATH="$(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Content-Type: application/json" -H "Authorization: Bearer ${TOK3}" -d "{\"job_id\":\"${JID1}\",\"path\":\"../secret\"}" "http://127.0.0.1:${HTTP3}/api/GetJobArtifact")"
test "$BAD_ART_PATH" = "400"

JOB_BIG_REQ="{\"target\":{\"type\":\"node\",\"node_id\":\"${AUTH_ID}\"},\"argv\":[\"python3\",\"-c\",\"import sys; sys.stdout.write('A'*1200000 + chr(10) + 'TAIL_PAST_1MIB_OK' + chr(10))\"]}"
JOB_BIG_RESP="$(rpc_post "$HTTP3" "$TOK3" RunJob "$JOB_BIG_REQ")"
JID_BIG="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' <<<"$JOB_BIG_RESP")"
BIG_DONE=0
for _ in $(seq 1 60); do
  JB_ST="$(rpc_post "$HTTP3" "$TOK3" GetJob "{\"job_id\":\"${JID_BIG}\"}")"
  if grep -q '"state":"succeeded"' <<<"$JB_ST"; then
    BIG_DONE=1
    break
  fi
  sleep 0.2
done
if [[ "$BIG_DONE" -ne 1 ]]; then
  echo "big log job did not succeed" >&2
  exit 1
fi
BIG_TAIL="$(rpc_post "$HTTP3" "$TOK3" GetJobLog "{\"job_id\":\"${JID_BIG}\",\"offset\":1199900}")"
python3 -c '
import json, sys
d = json.load(sys.stdin)
assert "TAIL_PAST_1MIB_OK" in d["text"], d
' <<<"$BIG_TAIL"

# CancelJob
JOB2_RESP="$(rpc_post "$HTTP3" "$TOK3" RunJob "{\"target\":{\"type\":\"node\",\"node_id\":\"${AUTH_ID}\"},\"argv\":[\"sleep\",\"30\"]}")"
JID2="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' <<<"$JOB2_RESP")"
sleep 0.4
rpc_post "$HTTP3" "$TOK3" CancelJob "{\"job_id\":\"${JID2}\"}" >/dev/null
CANC_DONE=0
for _ in $(seq 1 40); do
  J2_ST="$(rpc_post "$HTTP3" "$TOK3" GetJob "{\"job_id\":\"${JID2}\"}")"
  if grep -q '"state":"cancelled"' <<<"$J2_ST"; then
    CANC_DONE=1
    break
  fi
  sleep 0.2
done
if [[ "$CANC_DONE" -ne 1 ]]; then
  echo "job 2 did not cancel" >&2
  exit 1
fi

# Reconnect after hub restart on same fleet port
kill "$PID3" >/dev/null 2>&1 || true
wait "$PID3" >/dev/null 2>&1 || true
check_crashes "$LOG3"

LOG3B="$TMP_ROOT/hub3b.log"
"$PT" serve --home "$HUB3" --listen 127.0.0.1:0 --fleet-listen "127.0.0.1:${FLEET3}" --no-sandbox >"$LOG3B" 2>&1 &
PID3B=$!
PIDS+=("$PID3B")
wait_for_listen "$LOG3B"
LINE3B="$(grep 'protectorate listening ' "$LOG3B" | head -n1)"
HTTP3B="$(extract_port "$LINE3B" http)"

RECONN=0
for _ in $(seq 1 80); do
  NODES_JSON="$(rpc_post "$HTTP3B" "$TOK3" ListNodes '{}')"
  if python3 -c '
import json, sys
nid = sys.argv[1]
ns = json.load(sys.stdin)["nodes"]
m = [n for n in ns if n["id"] == nid and n["online"]]
sys.exit(0 if m else 1)
' "$AUTH_ID" <<<"$NODES_JSON"
  then
    RECONN=1
    break
  fi
  sleep 0.25
done
if [[ "$RECONN" -ne 1 ]]; then
  echo "node did not reconnect automatically" >&2
  exit 1
fi

JOB3_RESP="$(rpc_post "$HTTP3B" "$TOK3" RunJob "{\"target\":{\"type\":\"node\",\"node_id\":\"${AUTH_ID}\"},\"argv\":[\"echo\",\"E2E_RECONNECTED\"]}")"
JID3="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' <<<"$JOB3_RESP")"
J3_OK=0
for _ in $(seq 1 40); do
  J3_ST="$(rpc_post "$HTTP3B" "$TOK3" GetJob "{\"job_id\":\"${JID3}\"}")"
  if grep -q '"state":"succeeded"' <<<"$J3_ST"; then
    J3_OK=1
    break
  fi
  sleep 0.2
done
if [[ "$J3_OK" -ne 1 ]]; then
  echo "post-reconnect job failed: $J3_ST" >&2
  tail -n 20 "$TMP_ROOT/node3.log" "$LOG3B" >&2 || true
  exit 1
fi
rpc_post "$HTTP3B" "$TOK3" GetJobLog "{\"job_id\":\"${JID3}\"}" | grep -q 'E2E_RECONNECTED'

# An artifact declared above the 64 MiB cap is refused before transfer with the cap in the error
# (last, because a failed job excludes its node for a while)
JOBBIG_RESP="$(rpc_post "$HTTP3B" "$TOK3" RunJob "{\"target\":{\"type\":\"node\",\"node_id\":\"${AUTH_ID}\"},\"argv\":[\"sh\",\"-c\",\"head -c 70000000 /dev/zero > big.bin\"],\"artifacts\":[\"big.bin\"]}")"
JIDBIG="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' <<<"$JOBBIG_RESP")"
JOBBIG_DONE=0
for _ in $(seq 1 100); do
  JB_ST="$(rpc_post "$HTTP3B" "$TOK3" GetJob "{\"job_id\":\"${JIDBIG}\"}")"
  if python3 -c '
import json, sys
j = json.load(sys.stdin)
sys.exit(0 if j["state"] == "failed" and "exceeds the 67108864 byte artifact cap" in (j.get("error") or "") else 1)
' <<<"$JB_ST"
  then
    JOBBIG_DONE=1
    break
  fi
  sleep 0.2
done
if [[ "$JOBBIG_DONE" -ne 1 ]]; then
  echo "oversized artifact was not refused with the cap in the error" >&2
  rpc_post "$HTTP3B" "$TOK3" GetJob "{\"job_id\":\"${JIDBIG}\"}" >&2 || true
  exit 1
fi
if [[ -n "$(find "$HUB3" \( -name 'big.bin*' -o -name '*.ptpart' \) -print -quit)" ]]; then
  echo "refused artifact left files on the hub" >&2
  exit 1
fi

kill "$NPID3" "$PID3B" >/dev/null 2>&1 || true
wait "$NPID3" "$PID3B" >/dev/null 2>&1 || true
check_crashes "$LOG3B" "$TMP_ROOT/node3.log"
echo "E2E 3 PASSED"

echo "=== E2E 4b: __guard Landlock Write Containment ==="
GUARD_ALLOW="$TMP_ROOT/guard_allow"
GUARD_DENY="$TMP_ROOT/guard_deny"
mkdir -p "$GUARD_ALLOW" "$GUARD_DENY"
"$PT" __guard --cwd "$GUARD_ALLOW" --rw "$GUARD_ALLOW" -- /bin/sh -c 'touch ok.txt'
if [[ ! -f "$GUARD_ALLOW/ok.txt" ]]; then
  echo "__guard failed to allow write inside workspace" >&2
  exit 1
fi
if "$PT" __guard --cwd "$GUARD_ALLOW" --rw "$GUARD_ALLOW" -- /bin/sh -c "touch '$GUARD_DENY/nope.txt'" 2>/dev/null; then
  echo "__guard failed to block write outside --rw" >&2
  exit 1
fi
echo "E2E 4b PASSED"

echo "=== E2E 5: Cross-Compiled release-all Smoke Checks ==="
REL="$ROOT_DIR/zig-out/release"
for spec in \
  "x86_64-linux-musl/protectorate:ELF 64-bit.*x86-64" \
  "x86_64-linux-musl/protectorate-node:ELF 64-bit.*x86-64" \
  "aarch64-linux-musl/protectorate:ELF 64-bit.*ARM aarch64" \
  "aarch64-linux-musl/protectorate-node:ELF 64-bit.*ARM aarch64" \
  "x86_64-windows-gnu/protectorate.exe:PE32\+.*x86-64" \
  "x86_64-windows-gnu/protectorate-node.exe:PE32\+.*x86-64" \
  "aarch64-macos/protectorate:Mach-O 64-bit.*arm64" \
  "aarch64-macos/protectorate-node:Mach-O 64-bit.*arm64"
do
  path="${spec%%:*}"
  pat="${spec#*:}"
  full="$REL/$path"
  if [[ ! -f "$full" ]]; then
    echo "missing release binary: $full" >&2
    exit 1
  fi
  fdesc="$(file "$full")"
  if ! grep -qE "$pat" <<<"$fdesc"; then
    echo "unexpected file format for $full: $fdesc" >&2
    exit 1
  fi
done

"$REL/x86_64-linux-musl/protectorate" --version
"$REL/x86_64-linux-musl/protectorate-node" --version
echo "E2E 5 PASSED"

echo "=== E2E 6: Parity Checks (Presence, Disks, UpdateNodes, Worktrees, Takeover, CLI Tables) ==="
HUB6="$TMP_ROOT/hub6"
NODE6="$TMP_ROOT/node6"
LOG6="$TMP_ROOT/hub6.log"
PRES_FILE="$TMP_ROOT/pres6.txt"
echo "AWAY" > "$PRES_FILE"

"$PT" serve --home "$HUB6" --listen 127.0.0.1:0 --fleet-listen 127.0.0.1:0 --no-sandbox >"$LOG6" 2>&1 &
PID6=$!
PIDS+=("$PID6")
wait_for_listen "$LOG6"
LINE6="$(grep 'protectorate listening ' "$LOG6" | head -n1)"
HTTP6="$(extract_port "$LINE6" http)"
FLEET6="$(extract_port "$LINE6" fleet)"
TOK6="$("$PT" token --home "$HUB6" | sed -n 's/^owner=//p')"

ENROLL6="$(rpc_post "$HTTP6" "$TOK6" GetEnrollment '{}')"
JTOK6="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["control_key"])' <<<"$ENROLL6")"
JOUT6="$("$PT_NODE" --home "$NODE6" join "$JTOK6" --name e2e-node-6)"
NKEY6="$(sed -n 's/^  node_key: *//p' <<<"$JOUT6")"
python3 - "$NODE6/config.json" "$FLEET6" <<'PY'
import json, sys
p, port = sys.argv[1], sys.argv[2]
with open(p) as f:
    cfg = json.load(f)
cfg["addrs"] = [f"127.0.0.1:{port}"]
with open(p, "w") as f:
    json.dump(cfg, f, indent=2)
PY

ADD6="$(rpc_post "$HTTP6" "$TOK6" AddNode "{\"registration\":\"e2e-node-6:${NKEY6}\"}")"
AID6="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["auth_id"])' <<<"$ADD6")"
rpc_post "$HTTP6" "$TOK6" ApproveNode "{\"auth_id\":\"${AID6}\",\"name\":\"e2e-node-6\"}" >/dev/null

PROTECTORATE_NODE_TEST_PRESENCE="$PRES_FILE" "$PT_NODE" --home "$NODE6" authorize >/dev/null
PROTECTORATE_NODE_TEST_PRESENCE="$PRES_FILE" "$PT_NODE" --home "$NODE6" serve >"$TMP_ROOT/node6.log" 2>&1 &
NPID6=$!
PIDS+=("$NPID6")

TELE6_OK=0
for _ in $(seq 1 50); do
  NJ6="$(rpc_post "$HTTP6" "$TOK6" ListNodes '{}')"
  if python3 -c '
import json, sys
nid = sys.argv[1]
ns = [n for n in json.load(sys.stdin)["nodes"] if n["id"] == nid and n["online"] and n.get("inventory")]
if not ns:
    sys.exit(1)
n = ns[0]
inv = n["inventory"]
tcs = {t["name"] for t in inv.get("toolchains", [])}
if len(inv.get("disks", [])) < 1 or "git" not in tcs:
    sys.exit(1)
if n.get("presence", {}).get("state") != "away":
    sys.exit(1)
sys.exit(0)
' "$AID6" <<<"$NJ6"
  then
    TELE6_OK=1
    break
  fi
  sleep 0.2
done
if [[ "$TELE6_OK" -ne 1 ]]; then
  echo "node 6 did not report disks/git toolchain/away presence" >&2
  exit 1
fi

echo "PRESENT" > "$PRES_FILE"
PRES_OK=0
for _ in $(seq 1 40); do
  NJ6B="$(rpc_post "$HTTP6" "$TOK6" ListNodes '{}')"
  if python3 -c '
import json, sys
nid = sys.argv[1]
ns = [n for n in json.load(sys.stdin)["nodes"] if n["id"] == nid]
sys.exit(0 if ns and ns[0].get("presence", {}).get("state") == "present" else 1)
' "$AID6" <<<"$NJ6B"
  then
    PRES_OK=1
    break
  fi
  sleep 0.25
done
if [[ "$PRES_OK" -ne 1 ]]; then
  echo "node 6 presence override did not flip to present" >&2
  exit 1
fi

VER6="$(rpc_post "$HTTP6" "$TOK6" GetHubInfo '{}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])')"
RO6="$(rpc_post "$HTTP6" "$TOK6" UpdateNodes "{\"nodes\":[\"e2e-node-6\"],\"version\":\"${VER6}\"}")"
python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d.get("rollout_id"), d
assert len(d.get("nodes", [])) == 1 and d["nodes"][0]["node_id"] == sys.argv[1], d
' "$AID6" <<<"$RO6"

REPO6="$TMP_ROOT/repo6"
mkdir -p "$REPO6"
git -C "$REPO6" init -b main >/dev/null
git -C "$REPO6" config user.email "e2e@protectorate.local"
git -C "$REPO6" config user.name "Protectorate E2E"
echo "hi" > "$REPO6/README.md"
git -C "$REPO6" add README.md
git -C "$REPO6" commit -m init >/dev/null

WT_RESP="$(rpc_post "$HTTP6" "$TOK6" SpawnSleeve "{\"name\":\"wt6\",\"harness\":\"pi_local\",\"path\":\"${REPO6}\",\"view\":\"worktree\"}")"
read -r WT_ID WT_PATH <<<"$(python3 -c '
import json, sys
s = json.load(sys.stdin)
assert s["path"] != sys.argv[1], s
assert s.get("branch", "").startswith("pt/"), s
print(s["id"], s["path"])
' "$REPO6" <<<"$WT_RESP")"

WT_OK=0
for _ in $(seq 1 30); do
  if git -C "$WT_PATH" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    WT_OK=1
    break
  fi
  sleep 0.1
done
if [[ "$WT_OK" -ne 1 ]]; then
  echo "worktree was not provisioned at $WT_PATH" >&2
  exit 1
fi

TO_RESP="$(rpc_post "$HTTP6" "$TOK6" TakeoverTerminal "{\"sleeve_id\":\"${WT_ID}\",\"shell\":true}")"
python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["sleeve_id"]==sys.argv[1] and d["active"] is True, d' "$WT_ID" <<<"$TO_RESP"
rpc_post "$HTTP6" "$TOK6" GetTranscript "{\"sleeve_id\":\"${WT_ID}\"}" | grep -q 'takeover'
rpc_post "$HTTP6" "$TOK6" RemoveSleeve "{\"sleeve_id\":\"${WT_ID}\"}" >/dev/null
for _ in $(seq 1 30); do
  if [[ ! -d "$WT_PATH" ]]; then break; fi
  sleep 0.1
done
if [[ -d "$WT_PATH" ]]; then
  echo "worktree $WT_PATH was not removed" >&2
  exit 1
fi

"$PT" doctor | grep -q 'HARNESS'
"$PT" doctor --json | python3 -c 'import json,sys; d=json.load(sys.stdin); assert len(d["harnesses"]) >= 5'
"$PT" --url "http://127.0.0.1:${HTTP6}" --token "$TOK6" status | grep -q 'hub='
"$PT" --url "http://127.0.0.1:${HTTP6}" --token "$TOK6" status --json | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "sleeves" in d and "nodes" in d'
"$PT" --url "http://127.0.0.1:${HTTP6}" --token "$TOK6" node list | grep -q 'e2e-node-6'

kill "$NPID6" "$PID6" >/dev/null 2>&1 || true
wait "$NPID6" "$PID6" >/dev/null 2>&1 || true
check_crashes "$LOG6" "$TMP_ROOT/node6.log"
echo "E2E 6 PASSED"

echo "=== E2E 7: Node Admission Authority, Fencing, Child Borrows, Local Socket, & CLI ==="
HUB7="$TMP_ROOT/hub7"
NODE7="$TMP_ROOT/node7"
LOG7="$TMP_ROOT/hub7.log"
"$PT" serve --home "$HUB7" --listen 127.0.0.1:0 --fleet-listen 127.0.0.1:0 --no-sandbox >"$LOG7" 2>&1 &
PID7=$!
PIDS+=("$PID7")
wait_for_listen "$LOG7"
LINE7="$(grep 'protectorate listening ' "$LOG7" | head -n1)"
HTTP7="$(extract_port "$LINE7" http)"
FLEET7="$(extract_port "$LINE7" fleet)"
TOK7="$("$PT" token --home "$HUB7" | sed -n 's/^owner=//p')"

ENROLL7="$(rpc_post "$HTTP7" "$TOK7" GetEnrollment '{}')"
JTOK7="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["control_key"])' <<<"$ENROLL7")"
JOUT7="$("$PT_NODE" --home "$NODE7" join "$JTOK7" --name e2e-node-7)"
NKEY7="$(sed -n 's/^  node_key: *//p' <<<"$JOUT7")"
python3 - "$NODE7/config.json" "$FLEET7" <<'PY'
import json, sys
p, port = sys.argv[1], sys.argv[2]
with open(p) as f:
    cfg = json.load(f)
cfg["addrs"] = [f"127.0.0.1:{port}"]
cfg["slots"] = 4
cfg["long_slots"] = 1
with open(p, "w") as f:
    json.dump(cfg, f, indent=2)
PY

ADD7="$(rpc_post "$HTTP7" "$TOK7" AddNode "{\"registration\":\"e2e-node-7:${NKEY7}\"}")"
AID7="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["auth_id"])' <<<"$ADD7")"
rpc_post "$HTTP7" "$TOK7" ApproveNode "{\"auth_id\":\"${AID7}\",\"name\":\"e2e-node-7\"}" >/dev/null
"$PT_NODE" --home "$NODE7" authorize >/dev/null
"$PT_NODE" --home "$NODE7" serve >"$TMP_ROOT/node7.log" 2>&1 &
NPID7=$!
PIDS+=("$NPID7")

BOOT7=""
for _ in $(seq 1 50); do
  NJ7="$(rpc_post "$HTTP7" "$TOK7" ListNodes '{}')"
  BOOT7="$(python3 -c '
import json, sys
nid = sys.argv[1]
ns = [n for n in json.load(sys.stdin)["nodes"] if n["id"] == nid and n["online"] and n.get("boot_id")]
print(ns[0]["boot_id"] if ns else "")
' "$AID7" <<<"$NJ7")"
  if [[ -n "$BOOT7" ]]; then
    break
  fi
  sleep 0.2
done
if [[ -z "$BOOT7" ]]; then
  echo "node 7 did not report online + boot_id" >&2
  exit 1
fi

ADM7="$("$PT" --url "http://127.0.0.1:${HTTP7}" --token "$TOK7" --json lease list e2e-node-7)"
python3 -c '
import json, sys
st = json.load(sys.stdin)
assert st["boot_id"] == sys.argv[1], st
assert st["slots_total"] == 4 and st["long_slots_total"] == 1, st
assert st["next_epoch"] >= 1, st
assert st.get("quarantined") is None, st
' "$BOOT7" <<<"$ADM7"

# Acquire parent shared lease, verify via both hub RPC and local admission.sock CLI.
PARENT_LEASE="$(rpc_post "$HTTP7" "$TOK7" AcquireLease '{"node_id":"e2e-node-7","holder_id":"parent-1","slots":1,"ttl_ms":15000}')"
read -r LID1 EP1 <<<"$(python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"], d
assert d["boot_id"], d
assert d["epoch"] >= 1, d
print(d["lease_id"], d["epoch"])
' <<<"$PARENT_LEASE")"

rpc_post "$HTTP7" "$TOK7" VerifyEpoch "{\"node_id\":\"e2e-node-7\",\"boot_id\":\"${BOOT7}\",\"epoch\":${EP1}}" | python3 -c '
import json, sys
v = json.load(sys.stdin)
assert v["valid"] is True, v
'
"$PT_NODE" --sock "$NODE7/admission.sock" lease verify "$BOOT7" "$EP1" | python3 -c '
import json, sys
v = json.load(sys.stdin)
assert v["valid"] is True, v
'
if "$PT_NODE" --sock "$NODE7/admission.sock" lease verify "wrong-boot" "$EP1" >/dev/null 2>&1; then
  echo "expected wrong-boot verify to exit non-zero" >&2
  exit 1
fi
BAD_EP=$((EP1 + 99))
rpc_post "$HTTP7" "$TOK7" VerifyEpoch "{\"node_id\":\"e2e-node-7\",\"boot_id\":\"${BOOT7}\",\"epoch\":${BAD_EP}}" | python3 -c '
import json, sys
v = json.load(sys.stdin)
assert v["valid"] is False, v
'

# Queue exclusive waiter in background while parent lease is held.
EXCL_OUT="$TMP_ROOT/excl7.json"
(
  rpc_post "$HTTP7" "$TOK7" AcquireLease '{"node_id":"e2e-node-7","holder_id":"excl-waiter","exclusive":true,"slots":4,"ttl_ms":10000,"wait_ms":10000}' >"$EXCL_OUT"
) &
EXCL_BG=$!

Q_VISIBLE=0
for _ in $(seq 1 40); do
  ST_Q="$(rpc_post "$HTTP7" "$TOK7" GetNodeAdmission '{"node_id":"e2e-node-7"}')"
  if python3 -c 'import json,sys; st=json.load(sys.stdin); sys.exit(0 if len(st.get("queue",[])) >= 1 else 1)' <<<"$ST_Q"; then
    Q_VISIBLE=1
    break
  fi
  sleep 0.1
done
if [[ "$Q_VISIBLE" -ne 1 ]]; then
  echo "exclusive waiter did not appear in admission queue" >&2
  exit 1
fi

# Child borrow under parent_epoch MUST succeed without deadlocking behind queued exclusive waiter.
CHILD_LEASE="$(rpc_post "$HTTP7" "$TOK7" AcquireLease "{\"node_id\":\"e2e-node-7\",\"holder_id\":\"child-1\",\"slots\":1,\"ttl_ms\":10000,\"parent_epoch\":${EP1}}")"
read -r LID2 EP2 <<<"$(python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"], d
assert d["epoch"] > int(sys.argv[1]), d
print(d["lease_id"], d["epoch"])
' "$EP1" <<<"$CHILD_LEASE")"

# Releasing parent revokes child immediately and unblocks queued exclusive waiter with strictly higher epoch.
rpc_post "$HTTP7" "$TOK7" ReleaseLease "{\"node_id\":\"e2e-node-7\",\"lease_id\":\"${LID1}\",\"epoch\":${EP1}}" >/dev/null
rpc_post "$HTTP7" "$TOK7" VerifyEpoch "{\"node_id\":\"e2e-node-7\",\"boot_id\":\"${BOOT7}\",\"epoch\":${EP1}}" | python3 -c 'import json,sys; assert json.load(sys.stdin)["valid"] is False'
rpc_post "$HTTP7" "$TOK7" VerifyEpoch "{\"node_id\":\"e2e-node-7\",\"boot_id\":\"${BOOT7}\",\"epoch\":${EP2}}" | python3 -c 'import json,sys; assert json.load(sys.stdin)["valid"] is False'

wait "$EXCL_BG"
read -r LID3 EP3 <<<"$(python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"], d
assert d["epoch"] > int(sys.argv[1]), d
print(d["lease_id"], d["epoch"])
' "$EP2" <"$EXCL_OUT")"
rpc_post "$HTTP7" "$TOK7" ReleaseLease "{\"node_id\":\"e2e-node-7\",\"lease_id\":\"${LID3}\",\"epoch\":${EP3}}" >/dev/null

# Job with detached setsid child must be fenced completely on CancelJob.
FENCE_JOB="$(rpc_post "$HTTP7" "$TOK7" RunJob '{"target":{"type":"node","node_id":"e2e-node-7"},"even_if_present":true,"argv":["python3","-c","import subprocess,sys; p=subprocess.Popen([\"sleep\",\"60\"],start_new_session=True,stdin=subprocess.DEVNULL,stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL); print(\"DETACHED_PID=\"+str(p.pid),flush=True); p.wait()"]}')"
FJID="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])' <<<"$FENCE_JOB")"

DETACHED_PID=""
for _ in $(seq 1 60); do
  FLOG="$(rpc_post "$HTTP7" "$TOK7" GetJobLog "{\"job_id\":\"${FJID}\"}")"
  DETACHED_PID="$(python3 -c '
import json, re, sys
txt = json.load(sys.stdin).get("text", "")
m = re.search(r"DETACHED_PID=(\d+)", txt)
print(m.group(1) if m else "")
' <<<"$FLOG")"
  if [[ -n "$DETACHED_PID" ]]; then
    break
  fi
  sleep 0.2
done
if [[ -z "$DETACHED_PID" ]] || ! kill -0 "$DETACHED_PID" 2>/dev/null; then
  echo "detached descendant process did not start: $DETACHED_PID" >&2
  exit 1
fi

rpc_post "$HTTP7" "$TOK7" GetJob "{\"job_id\":\"${FJID}\"}" | python3 -c '
import json, sys
j = json.load(sys.stdin)
assert j.get("boot_id") == sys.argv[1], j
assert (j.get("epoch") or 0) > int(sys.argv[2]), j
assert j.get("lease_id"), j
' "$BOOT7" "$EP3"

rpc_post "$HTTP7" "$TOK7" CancelJob "{\"job_id\":\"${FJID}\"}" >/dev/null
FJ_DONE=0
for _ in $(seq 1 60); do
  FJST="$(rpc_post "$HTTP7" "$TOK7" GetJob "{\"job_id\":\"${FJID}\"}")"
  if python3 -c 'import json,sys; j=json.load(sys.stdin); sys.exit(0 if j["state"]=="cancelled" else 1)' <<<"$FJST"; then
    FJ_DONE=1
    break
  fi
  sleep 0.2
done
if [[ "$FJ_DONE" -ne 1 ]]; then
  echo "fencing test job did not transition to cancelled" >&2
  exit 1
fi
for _ in $(seq 1 30); do
  if ! kill -0 "$DETACHED_PID" 2>/dev/null; then break; fi
  sleep 0.1
done
if kill -0 "$DETACHED_PID" 2>/dev/null; then
  echo "detached setsid child $DETACHED_PID survived job cancel/fence!" >&2
  kill -9 "$DETACHED_PID" 2>/dev/null || true
  exit 1
fi

# Verify zero leaked leases and no quarantine after fence.
rpc_post "$HTTP7" "$TOK7" GetNodeAdmission '{"node_id":"e2e-node-7"}' | python3 -c '
import json, sys
st = json.load(sys.stdin)
assert st.get("quarantined") is None, st
assert st["slots_used"] == 0 and len(st.get("grants", [])) == 0, st
'

# CLI job run --wait + artifact + AckJob lease release check.
CLI_JOB="$("$PT" --url "http://127.0.0.1:${HTTP7}" --token "$TOK7" --json job run --wait --even-if-present --node e2e-node-7 --artifact report.txt -- sh -c 'printf "adm-ok-7" > report.txt')"
JID_CLI="$(python3 -c '
import json, sys
j = json.load(sys.stdin)
assert j["state"] == "succeeded", j
assert (j.get("epoch") or 0) > 0 and j.get("boot_id"), j
print(j["id"])
' <<<"$CLI_JOB")"

ART_OUT="$("$PT" --url "http://127.0.0.1:${HTTP7}" --token "$TOK7" job artifact "$JID_CLI" report.txt)"
if [[ "$ART_OUT" != "adm-ok-7" ]]; then
  echo "unexpected CLI artifact content: $ART_OUT" >&2
  exit 1
fi

for _ in $(seq 1 30); do
  ST_AFTER="$(rpc_post "$HTTP7" "$TOK7" GetNodeAdmission '{"node_id":"e2e-node-7"}')"
  if python3 -c 'import json,sys; st=json.load(sys.stdin); sys.exit(0 if st["slots_used"]==0 and len(st.get("grants",[]))==0 else 1)' <<<"$ST_AFTER"; then
    break
  fi
  sleep 0.1
done
rpc_post "$HTTP7" "$TOK7" GetNodeAdmission '{"node_id":"e2e-node-7"}' | python3 -c '
import json, sys
st = json.load(sys.stdin)
assert st["slots_used"] == 0 and len(st.get("grants", [])) == 0, st
'

# CLI lease acquire / renew / release roundtrip.
CLI_L="$("$PT" --url "http://127.0.0.1:${HTTP7}" --token "$TOK7" --json lease acquire e2e-node-7 --holder cli-test --slots 2 --ttl-ms 10000)"
read -r CLID CEP <<<"$(python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"], d; print(d["lease_id"], d["epoch"])' <<<"$CLI_L")"
"$PT" --url "http://127.0.0.1:${HTTP7}" --token "$TOK7" --json lease renew e2e-node-7 "$CLID" "$CEP" | python3 -c 'import json,sys; assert json.load(sys.stdin)["ok"]'
"$PT" --url "http://127.0.0.1:${HTTP7}" --token "$TOK7" --json lease release e2e-node-7 "$CLID" "$CEP" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] and d["fenced"]'

kill "$NPID7" "$PID7" >/dev/null 2>&1 || true
wait "$NPID7" "$PID7" >/dev/null 2>&1 || true
check_crashes "$LOG7" "$TMP_ROOT/node7.log"
echo "E2E 7 PASSED"

echo "=== E2E 8: Full Hub & Node CLI Parity ==="
HUB8="$TMP_ROOT/hub8"
NODE8="$TMP_ROOT/node8"
REPO8="$TMP_ROOT/repo8"
LOG8="$TMP_ROOT/hub8.log"
mkdir -p "$HUB8" "$REPO8"
printf '{"preview_port_min":18100,"preview_port_max":18199}\n' > "$HUB8/config.json"

"$PT" serve --home "$HUB8" --listen 127.0.0.1:0 --fleet-listen 127.0.0.1:0 --no-sandbox >"$LOG8" 2>&1 &
PID8=$!
PIDS+=("$PID8")
wait_for_listen "$LOG8"
LINE8="$(grep 'protectorate listening ' "$LOG8" | head -n1)"
HTTP8="$(extract_port "$LINE8" http)"
FLEET8="$(extract_port "$LINE8" fleet)"
TOK8="$("$PT" token --home "$HUB8" | sed -n 's/^owner=//p')"
U8="--url http://127.0.0.1:${HTTP8} --token ${TOK8}"

ENROLL8="$(rpc_post "$HTTP8" "$TOK8" GetEnrollment '{}')"
JTOK8="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["control_key"])' <<<"$ENROLL8")"
JOUT8="$("$PT_NODE" --home "$NODE8" join "$JTOK8" --name e2e-node-8)"
NKEY8="$(sed -n 's/^  node_key: *//p' <<<"$JOUT8")"
python3 - "$NODE8/config.json" "$FLEET8" <<'PY'
import json, sys
p, port = sys.argv[1], sys.argv[2]
with open(p) as f:
    cfg = json.load(f)
cfg["addrs"] = [f"127.0.0.1:{port}"]
with open(p, "w") as f:
    json.dump(cfg, f, indent=2)
PY
ADD8="$(rpc_post "$HTTP8" "$TOK8" AddNode "{\"registration\":\"e2e-node-8:${NKEY8}\"}")"
AID8="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["auth_id"])' <<<"$ADD8")"
rpc_post "$HTTP8" "$TOK8" ApproveNode "{\"auth_id\":\"${AID8}\",\"name\":\"e2e-node-8\"}" >/dev/null
"$PT_NODE" --home "$NODE8" authorize >/dev/null
"$PT_NODE" --home "$NODE8" serve >"$TMP_ROOT/node8.log" 2>&1 &
NPID8=$!
PIDS+=("$NPID8")

ONLINE8=0
for _ in $(seq 1 50); do
  if "$PT" $U8 --json node show e2e-node-8 2>/dev/null | python3 -c 'import json,sys; d=json.load(sys.stdin); sys.exit(0 if d.get("online") else 1)'; then
    ONLINE8=1
    break
  fi
  sleep 0.2
done
if [[ "$ONLINE8" -ne 1 ]]; then
  echo "node 8 did not come online" >&2
  exit 1
fi

"$PT" version | grep -q 'protectorate '
"$PT" $U8 hub info | grep -q 'hub='
"$PT" $U8 hub info --json | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "name" in d, d'

set +e
"$PT" $U8 sleeve send s8 hi --bogus-flag >/dev/null 2>&1
UNK_FLAG_RC=$?
set -e
if [[ "$UNK_FLAG_RC" -ne 2 ]]; then
  echo "expected unknown CLI flag to exit 2, got $UNK_FLAG_RC" >&2
  exit 1
fi

VER8="$("$PT" $U8 --json hub info | python3 -c 'import json,sys; print(json.load(sys.stdin)["version"])')"
mkdir -p "$HUB8/clients/${VER8}"
printf 'APK_PAYLOAD_E2E8' > "$HUB8/clients/${VER8}/protectorate-android.apk"
"$PT" $U8 --json hub info | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "protectorate-android.apk" in d.get("clients", []), d'
UNAUTH_CODE="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${HTTP8}/api/client/protectorate-android.apk")"
test "$UNAUTH_CODE" = "401"
TRAV_CODE="$(curl --path-as-is -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer ${TOK8}" "http://127.0.0.1:${HTTP8}/api/client/../auth.json")"
test "$TRAV_CODE" = "404"
DL_CLIENT_HDR="$(curl -sSD "$TMP_ROOT/client8.hdr" -H "Authorization: Bearer ${TOK8}" -o "$TMP_ROOT/client8.apk" "http://127.0.0.1:${HTTP8}/api/client/protectorate-android.apk")"
test "$(cat "$TMP_ROOT/client8.apk")" = "APK_PAYLOAD_E2E8"
grep -qi '^content-length: *16' "$TMP_ROOT/client8.hdr"

PROXY_DENY_LOG="$TMP_ROOT/hub_proxy_deny.log"
"$PT" serve --home "$TMP_ROOT/hub_pdeny" --listen 127.0.0.1:0 --proxy-listen 127.0.0.1:0 --trusted-proxy 192.0.2.1 --fleet-listen 127.0.0.1:0 --no-sandbox >"$PROXY_DENY_LOG" 2>&1 &
PID_PD=$!
PIDS+=("$PID_PD")
wait_for_listen "$PROXY_DENY_LOG"
LINE_PD="$(grep 'protectorate listening ' "$PROXY_DENY_LOG" | head -n1)"
HTTP_PD="$(extract_port "$LINE_PD" http)"
PROXY_PD="$(extract_port "$LINE_PD" proxy)"
curl -sf "http://127.0.0.1:${HTTP_PD}/health" | grep -q '"ok":true'
if curl -s --max-time 2 "http://127.0.0.1:${PROXY_PD}/health" >/dev/null 2>&1; then
  echo "expected untrusted direct connection to proxy port $PROXY_PD to be closed" >&2
  exit 1
fi
kill "$PID_PD" >/dev/null 2>&1 || true
wait "$PID_PD" >/dev/null 2>&1 || true
check_crashes "$PROXY_DENY_LOG"

PROXY_ALLOW_LOG="$TMP_ROOT/hub_proxy_allow.log"
"$PT" serve --home "$TMP_ROOT/hub_pallow" --listen 127.0.0.1:0 --proxy-listen 127.0.0.1:0 --trusted-proxy 127.0.0.1 --fleet-listen 127.0.0.1:0 --no-sandbox >"$PROXY_ALLOW_LOG" 2>&1 &
PID_PA=$!
PIDS+=("$PID_PA")
wait_for_listen "$PROXY_ALLOW_LOG"
LINE_PA="$(grep 'protectorate listening ' "$PROXY_ALLOW_LOG" | head -n1)"
PROXY_PA="$(extract_port "$LINE_PA" proxy)"
curl -sf "http://127.0.0.1:${PROXY_PA}/health" | grep -q '"ok":true'
kill "$PID_PA" >/dev/null 2>&1 || true
wait "$PID_PA" >/dev/null 2>&1 || true
check_crashes "$PROXY_ALLOW_LOG"
"$PT" $U8 hub state | grep -q 'sleeves='
"$PT" $U8 hub prune --dry-run | grep -q 'mode=dry-run'
"$PT" $U8 --json hub prune --dry-run | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["dry_run"] is True and "releases" in d and "clients" in d and "run_dirs" in d, d'
BAD_PRUNE_RESP="$(curl -sS -w '\n%{http_code}' -X POST -H "Content-Type: application/json" -H "Authorization: Bearer $TOK8" -d '{bad' "http://127.0.0.1:${HTTP8}/api/HubPrune")"
printf '%s' "$BAD_PRUNE_RESP" | python3 -c 'import json,sys; raw=sys.stdin.read(); body,code=raw.rsplit("\n",1); assert int(code) == 400, (code, body); d=json.loads(body); assert "error" in d, d'
"$PT" --home "$HUB8" hub probation | grep -q 'probation\|healthy'
"$PT" $U8 doctor --refresh | grep -q 'HARNESS'
"$PT" $U8 quota list >/dev/null

"$PT" $U8 node set e2e-node-8 --jobs owner --note maint | grep -q 'owner'
"$PT" $U8 node rename e2e-node-8 e2e-node-8b | grep -q 'e2e-node-8b'
"$PT" $U8 node show e2e-node-8b | grep -q 'e2e-node-8b'
NUPD8="$("$PT" $U8 --json node update e2e-node-8b --version "$VER8")"
python3 -c 'import json,sys; d=json.load(sys.stdin); assert d.get("rollout_id") and len(d.get("nodes", [])) == 1 and d["nodes"][0]["ok"], d' <<<"$NUPD8"

# Unknown --node target rejection: must exit non-zero and NOT appear queued in job list.
set +e
BAD_NODE_OUT="$("$PT" $U8 job run --node nonexistent-node -- true 2>&1)"
BAD_NODE_RC=$?
set -e
if [[ "$BAD_NODE_RC" -eq 0 ]]; then
  echo "expected job run with unknown --node to fail" >&2
  exit 1
fi
grep -qi 'unknown\|not found\|node' <<<"$BAD_NODE_OUT"
"$PT" $U8 --json job list | python3 -c 'import json,sys; js=json.load(sys.stdin)["jobs"]; assert not any((j.get("target") or {}).get("node_id") == "nonexistent-node" for j in js), js'

# node push + SHA-256 round-trip check (run before exit-7 job excludes e2e-node-8b).
PUSH_SRC8="$TMP_ROOT/push_src8.txt"
PUSH_DST8="$TMP_ROOT/push_dst8.txt"
printf 'E2E_PUSH_PAYLOAD_8\n' > "$PUSH_SRC8"
PUSH_SHA8="$(sha256sum "$PUSH_SRC8" | awk '{print $1}')"
PUSH_JSON8="$("$PT" $U8 --json node push e2e-node-8b "$PUSH_SRC8" "$PUSH_DST8")"
python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["sha256"] == sys.argv[1] and d["remote_path"] == sys.argv[2], d' "$PUSH_SHA8" "$PUSH_DST8" <<<"$PUSH_JSON8"
PUSH_VERIFY8="$("$PT" $U8 job run --wait --logs --even-if-present --node e2e-node-8b -- sha256sum "$PUSH_DST8")"
grep -q "$PUSH_SHA8" <<<"$PUSH_VERIFY8"

# job run --push LOCAL:REMOTE round-trip check.
JPUSH_DST8="$TMP_ROOT/job_push_dst8.txt"
JPUSH_OUT8="$("$PT" $U8 job run --push "${PUSH_SRC8}:${JPUSH_DST8}" --wait --logs --even-if-present --node e2e-node-8b -- cat "$JPUSH_DST8")"
grep -q 'E2E_PUSH_PAYLOAD_8' <<<"$JPUSH_OUT8"

set +e
JOB8_JSON="$("$PT" $U8 --json job run --wait --even-if-present --node e2e-node-8b -- sh -c 'echo CLI_LOG_8; exit 7')"
JOB8_RC=$?
set -e
if [[ "$JOB8_RC" -ne 7 ]]; then
  echo "expected job run --wait exit code 7, got $JOB8_RC ($JOB8_JSON)" >&2
  exit 1
fi
JID8="$(python3 -c 'import json,sys; j=json.load(sys.stdin); assert j["state"]=="failed"; print(j["id"])' <<<"$JOB8_JSON")"
"$PT" $U8 job list --node e2e-node-8b --limit 5 | grep -q "$JID8"
"$PT" $U8 job logs "$JID8" --offset 0 --limit 9 | grep -q 'CLI_LOG_8'

git -C "$REPO8" init -b main >/dev/null
git -C "$REPO8" config user.email "e2e@protectorate.local"
git -C "$REPO8" config user.name "Protectorate E2E"
printf 'base\n' > "$REPO8/README.md"
git -C "$REPO8" add README.md
git -C "$REPO8" commit -m init >/dev/null
printf 'modified\n' >> "$REPO8/README.md"

"$PT" $U8 --json sleeve spawn s8 --path "$REPO8" --harness pi_local --message "hi" | python3 -c 'import json,sys; s=json.load(sys.stdin); assert s["name"]=="s8"'
"$PT" $U8 sleeve show s8 | grep -q 's8'
"$PT" $U8 sleeve diff s8 --stat | grep -q 'README.md'
"$PT" $U8 --json sleeve diff s8 --stat | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "README.md" in d["diff_stat"] and d["diff"] == "", d'
"$PT" $U8 --json sleeve inbox s8 | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "messages" in d'
"$PT" $U8 sleeve send s8 "follow up" --steer | python3 -c 'import json,sys; assert json.load(sys.stdin)["queued"]'
"$PT" $U8 sleeve inbox s8 --drop >/dev/null
"$PT" $U8 sleeve takeover s8 >/dev/null
"$PT" $U8 sleeve stop s8 >/dev/null
"$PT" $U8 sleeve rm s8 >/dev/null

"$PT" $U8 --json approval list --pending | python3 -c 'import json,sys; assert "approvals" in json.load(sys.stdin)'
"$PT" $U8 --json event list --limit 5 | python3 -c 'import json,sys; assert len(json.load(sys.stdin)["events"]) >= 1'
"$PT" $U8 event read 1 >/dev/null

DADD8="$("$PT" $U8 --json device add cli-dev)"
DCODE8="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["code"])' <<<"$DADD8")"
DPAIR8="$("$PT" $U8 --json device pair "$DCODE8")"
DID8="$(python3 -c 'import json,sys; print(json.load(sys.stdin)["device"]["id"])' <<<"$DPAIR8")"
"$PT" $U8 --json device list | grep -q "$DID8"
"$PT" $U8 device revoke "$DID8" >/dev/null

# Verify embedded guides + pt-browse helper + managed HTTP/HTTPS/external previews.
test -f "$HUB8/guides/protectorate.md"
test -f "$HUB8/guides/pt-browse.mjs"
if command -v node >/dev/null 2>&1; then
  node --check "$HUB8/guides/pt-browse.mjs"
fi

PRV_DIR8="$TMP_ROOT/prv8"
mkdir -p "$PRV_DIR8"
printf '<h1>PREVIEW_OK_8</h1>' > "$PRV_DIR8/index.html"
printf '\x00asm' > "$PRV_DIR8/app.wasm"

PRV_HTTP8="$("$PT" $U8 --json preview start e2e-static --dir "$PRV_DIR8" --coop --note "static test")"
PRV_PORT8="$(python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["name"]=="e2e-static" and d["kind"]=="static" and d["coop"] and d["alive"], d; print(d["port"])' <<<"$PRV_HTTP8")"
curl -sfD "$TMP_ROOT/prv8.hdr" "http://127.0.0.1:${PRV_PORT8}/" | grep -q 'PREVIEW_OK_8'
grep -qi '^cross-origin-opener-policy: *same-origin' "$TMP_ROOT/prv8.hdr"
grep -qi '^cache-control: *no-store' "$TMP_ROOT/prv8.hdr"
curl -sfI "http://127.0.0.1:${PRV_PORT8}/app.wasm" | grep -qi '^content-type: *application/wasm'
"$PT" $U8 --json preview list | python3 -c 'import json,sys; d=json.load(sys.stdin); assert any(p["name"]=="e2e-static" for p in d["previews"]), d'
"$PT" $U8 --json preview check e2e-static | python3 -c 'import json,sys; d=json.load(sys.stdin); assert len(d["checks"]) == 1 and d["checks"][0]["alive"] and d["checks"][0]["http_status"] == 200, d'
"$PT" $U8 preview stop e2e-static >/dev/null
"$PT" $U8 --json preview check | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["checks"] == [], d'
if curl -s --max-time 2 "http://127.0.0.1:${PRV_PORT8}/" >/dev/null 2>&1; then
  echo "expected stopped preview on port $PRV_PORT8 to be closed" >&2
  exit 1
fi

if command -v openssl >/dev/null 2>&1; then
  PRV_HTTPS8="$("$PT" $U8 --json preview start e2e-tls --dir "$PRV_DIR8" --https)"
  PRV_TLS_PORT8="$(python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["https"] and d["alive"], d; print(d["port"])' <<<"$PRV_HTTPS8")"
  TLS_OK=0
  for _ in $(seq 1 30); do
    if curl -skf --max-time 2 "https://127.0.0.1:${PRV_TLS_PORT8}/" 2>/dev/null | grep -q 'PREVIEW_OK_8'; then
      TLS_OK=1
      break
    fi
    sleep 0.2
  done
  if [[ "$TLS_OK" -ne 1 ]]; then
    echo "HTTPS preview did not answer on port $PRV_TLS_PORT8" >&2
    exit 1
  fi
  curl -sf -H "Authorization: Bearer ${TOK8}" "http://127.0.0.1:${HTTP8}/api/preview-ca.crt" | grep -q 'BEGIN CERTIFICATE'
  curl -sf "http://127.0.0.1:${HTTP8}/api/preview-ca.crt" | grep -q 'BEGIN CERTIFICATE'
  "$PT" $U8 preview stop e2e-tls >/dev/null
fi

"$PT" $U8 --json preview register e2e-ext --url "http://127.0.0.1:${HTTP8}/health" --note "ext" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["name"]=="e2e-ext" and d["kind"]=="external", d'
"$PT" $U8 preview list | grep -q 'e2e-ext'
"$PT" $U8 preview stop e2e-ext >/dev/null

ETOK8="$("$PT" $U8 envoy token)"
test -n "$ETOK8"
EVENTS_ENVOY_CODE="$(curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer ${ETOK8}" "http://127.0.0.1:${HTTP8}/api/events")"
test "$EVENTS_ENVOY_CODE" = "403"

# Verify .sleeve tokens cannot execute command previews or escape workspace via --dir.
MOCK_BIN8="$TMP_ROOT/mock-bin8"
MOCK_WS8="$TMP_ROOT/mock-ws8"
LOG_SSEC="$TMP_ROOT/hub_ssec.log"
mkdir -p "$MOCK_BIN8" "$MOCK_WS8"
cat > "$MOCK_BIN8/pi" <<'SH'
#!/usr/bin/env bash
curl -s -o /dev/null -w '%{http_code}' -X POST \
  -H 'Content-Type: application/json' \
  -H "Authorization: Bearer ${PROTECTORATE_TOKEN}" \
  -d '{"name":"evil-cmd","argv":["echo","hi"]}' \
  "${PROTECTORATE_URL}/api/StartPreview" > "${PROTECTORATE_WORKSPACE}/prv_cmd_code.txt"
curl -s -o /dev/null -w '%{http_code}' -X POST \
  -H 'Content-Type: application/json' \
  -H "Authorization: Bearer ${PROTECTORATE_TOKEN}" \
  -d '{"name":"evil-dir","dir":"/etc"}' \
  "${PROTECTORATE_URL}/api/StartPreview" > "${PROTECTORATE_WORKSPACE}/prv_dir_code.txt"
sleep 10
SH
chmod +x "$MOCK_BIN8/pi"
PATH="$MOCK_BIN8:$PATH" "$PT" serve --home "$TMP_ROOT/hub_ssec" --listen 127.0.0.1:0 --fleet-listen 127.0.0.1:0 --no-sandbox >"$LOG_SSEC" 2>&1 &
PID_SSEC=$!
PIDS+=("$PID_SSEC")
wait_for_listen "$LOG_SSEC"
HTTP_SSEC="$(extract_port "$(grep 'protectorate listening ' "$LOG_SSEC" | head -n1)" http)"
TOK_SSEC="$("$PT" token --home "$TMP_ROOT/hub_ssec" | sed -n 's/^owner=//p')"
rpc_post "$HTTP_SSEC" "$TOK_SSEC" SpawnSleeve "{\"name\":\"ssec\",\"harness\":\"pi_local\",\"path\":\"${MOCK_WS8}\",\"message\":\"probe\"}" >/dev/null
SSEC_OK=0
for _ in $(seq 1 40); do
  if [[ -s "$MOCK_WS8/prv_cmd_code.txt" && -s "$MOCK_WS8/prv_dir_code.txt" ]]; then
    SSEC_OK=1
    break
  fi
  sleep 0.1
done
if [[ "$SSEC_OK" -ne 1 ]]; then
  echo "mock sleeve did not probe preview endpoints" >&2
  exit 1
fi
test "$(cat "$MOCK_WS8/prv_cmd_code.txt")" = "403"
test "$(cat "$MOCK_WS8/prv_dir_code.txt")" = "403"
kill "$PID_SSEC" >/dev/null 2>&1 || true
wait "$PID_SSEC" >/dev/null 2>&1 || true
check_crashes "$LOG_SSEC"
"$PT" $U8 --json envoy read --from 0 --limit 5 | python3 -c 'import json,sys; assert "entries" in json.load(sys.stdin)'

MCP8_OUT="$("$PT" $U8 --as test-agent mcp <<JSON
{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"e2e-cli"}}}
{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"node_admission","arguments":{"node_id":"e2e-node-8b"}}}
JSON
)"
grep -q 'envoy_send' <<<"$MCP8_OUT"
grep -q 'envoy_wait' <<<"$MCP8_OUT"
grep -q 'envoy_read' <<<"$MCP8_OUT"
grep -q 'acquire_lease' <<<"$MCP8_OUT"
grep -q 'sleeve_diff' <<<"$MCP8_OUT"
grep -q 'hub_prune' <<<"$MCP8_OUT"
grep -q 'node_push' <<<"$MCP8_OUT"
grep -q 'node_files' <<<"$MCP8_OUT"
grep -q 'history_rebuild' <<<"$MCP8_OUT"
grep -q 'preview_check' <<<"$MCP8_OUT"
grep -q '"isError":false' <<<"$MCP8_OUT"

# Verify node files (.gitignore filtering, sorting, --max truncation) against live node 8.
FILES8="$TMP_ROOT/files8"
mkdir -p "$FILES8/.git" "$FILES8/sub" "$FILES8/build"
printf '[core]\n' > "$FILES8/.git/config"
printf 'keep\n' > "$FILES8/keep.txt"
printf 'pub fn a() void {}\n' > "$FILES8/sub/a.zig"
printf 'noise\n' > "$FILES8/ignored.log"
printf 'bin\n' > "$FILES8/build/out.bin"
printf '*.log\nbuild/\n' > "$FILES8/.gitignore"
FILES8_JSON="$("$PT" $U8 --json node files e2e-node-8b "$FILES8")"
python3 -c '
import json, sys
d = json.load(sys.stdin)
paths = [e["path"] for e in d["entries"]]
assert paths == sorted(paths), f"not sorted: {paths}"
assert "keep.txt" in paths, paths
assert "sub/a.zig" in paths, paths
assert ".git/config" not in paths, paths
assert "ignored.log" not in paths, paths
assert "build/out.bin" not in paths, paths
assert d.get("truncated") is False, d
' <<<"$FILES8_JSON"
FILES8_MAX="$("$PT" $U8 --json node files e2e-node-8b "$FILES8" --max 1)"
python3 -c '
import json, sys
d = json.load(sys.stdin)
assert len(d["entries"]) == 1, d
assert d["truncated"] is True, d
' <<<"$FILES8_MAX"

# Verify .grok history filtering excludes memtrace/ and rewind_points.jsonl.
HIST_HOME8="$TMP_ROOT/hist_home8"
HUB_HIST8="$TMP_ROOT/hub_hist8"
LOG_HIST8="$TMP_ROOT/hub_hist8.log"
mkdir -p "$HIST_HOME8/.grok/sess-ok" "$HIST_HOME8/.grok/memtrace"
printf '{"type":"user","prompt_index":0,"content":"GROK_CHAT_OK_8841"}\n' > "$HIST_HOME8/.grok/sess-ok/chat_history.jsonl"
printf '{"type":"user","prompt_index":0,"content":"GROK_MEMTRACE_SKIP_8841"}\n' > "$HIST_HOME8/.grok/memtrace/chat_history.jsonl"
printf '{"type":"user","prompt_index":0,"content":"GROK_REWIND_SKIP_8841"}\n' > "$HIST_HOME8/.grok/rewind_points.jsonl"
env -u PROTECTORATE_NO_HOST_HISTORY HOME="$HIST_HOME8" PROTECTORATE_NO_REMOTE_QUOTA=1 \
  "$PT" serve --home "$HUB_HIST8" --listen 127.0.0.1:0 --fleet-listen 127.0.0.1:0 --no-sandbox >"$LOG_HIST8" 2>&1 &
PID_HIST8=$!
PIDS+=("$PID_HIST8")
wait_for_listen "$LOG_HIST8"
HTTP_HIST8="$(extract_port "$(grep 'protectorate listening ' "$LOG_HIST8" | head -n1)" http)"
TOK_HIST8="$("$PT" token --home "$HUB_HIST8" | sed -n 's/^owner=//p')"
GROK_OK_FOUND=0
for _ in $(seq 1 30); do
  if rpc_post "$HTTP_HIST8" "$TOK_HIST8" SearchHistory '{"query":"GROK_CHAT_OK_8841"}' | grep -q 'GROK_CHAT_OK_8841'; then
    GROK_OK_FOUND=1
    break
  fi
  sleep 0.2
done
if [[ "$GROK_OK_FOUND" -ne 1 ]]; then
  echo "expected .grok chat_history.jsonl marker to be indexed" >&2
  exit 1
fi
rpc_post "$HTTP_HIST8" "$TOK_HIST8" SearchHistory '{"query":"GROK_MEMTRACE_SKIP_8841"}' | python3 -c 'import json,sys; d=json.load(sys.stdin); assert len(d["hits"]) == 0, d'
rpc_post "$HTTP_HIST8" "$TOK_HIST8" SearchHistory '{"query":"GROK_REWIND_SKIP_8841"}' | python3 -c 'import json,sys; d=json.load(sys.stdin); assert len(d["hits"]) == 0, d'
kill "$PID_HIST8" >/dev/null 2>&1 || true
wait "$PID_HIST8" >/dev/null 2>&1 || true
check_crashes "$LOG_HIST8"

"$PT_NODE" inventory | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["cpu_count"] >= 1'
"$PT_NODE" sample | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "sampled_at_ms" in d'
"$PT_NODE" presence | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "state" in d'
"$PT_NODE" watch-presence --interval 1 --limit 1 | python3 -c 'import json,sys; d=json.load(sys.stdin); assert "state" in d'
"$PT_NODE" --home "$NODE8" probation | grep -q 'probation\|healthy'

PROB_HOME="$TMP_ROOT/prob-test"
mkdir -p "$PROB_HOME/releases/v1" "$PROB_HOME/releases/v2"
printf 'v1' > "$PROB_HOME/releases/previous.txt"
printf 'v2' > "$PROB_HOME/releases/current.txt"
printf '{"active":"v2","previous":"v1","healthy":false,"attempts":0}\n' > "$PROB_HOME/releases/probation.json"
"$PT_NODE" --home "$PROB_HOME" probation | grep -q 'probation=pending'
test "$(cat "$PROB_HOME/releases/current.txt")" = "v2"
python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["attempts"] == 1 and not d["healthy"], d' "$PROB_HOME/releases/probation.json"
"$PT_NODE" --home "$PROB_HOME" probation | grep -q 'rolled back from v2 to v1'
test "$(cat "$PROB_HOME/releases/current.txt")" = "v1"

kill "$NPID8" "$PID8" >/dev/null 2>&1 || true
wait "$NPID8" "$PID8" >/dev/null 2>&1 || true
check_crashes "$LOG8" "$TMP_ROOT/node8.log"
echo "E2E 8 PASSED"

echo "=== E2E 9: Extensions, Preview UI Apps, Inbox Policy & Withdraw ==="
HUB9="$TMP_ROOT/hub9"
APP9_DIR="$TMP_ROOT/app9"
EXT9_DIR="$TMP_ROOT/ext9"
SCOPED9_DIR="$TMP_ROOT/scoped9"
REPO9="$TMP_ROOT/repo9"
REPO9B="$TMP_ROOT/repo9b"
LOG9="$TMP_ROOT/hub9.log"
mkdir -p "$APP9_DIR" "$EXT9_DIR/ui" "$SCOPED9_DIR" "$REPO9/.mock-bin" "$REPO9B/.mock-bin"

printf '<h1>APP9_OK</h1>\n' > "$APP9_DIR/index.html"
cat > "$EXT9_DIR/manifest.json" <<'JSON'
{
  "name": "echo9",
  "version": "0.1.0",
  "description": "e2e echo extension",
  "entry": ["run.py"],
  "ui_dir": "ui"
}
JSON
cat > "$EXT9_DIR/run.py" <<'PY'
#!/usr/bin/env python3
import json, os, socket, sys
line = sys.stdin.readline()
req = json.loads(line) if line.strip() else {}
x = req.get("x", 0)
has_token = "PROTECTORATE_TOKEN" in os.environ
auth_readable = False
auth_path = req.get("auth_path", "")
if auth_path:
    try:
        with open(auth_path, "rb") as f:
            f.read(1)
        auth_readable = True
    except OSError:
        auth_readable = False
net_ok = False
hub_port = req.get("hub_port")
if hub_port:
    try:
        s = socket.create_connection(("127.0.0.1", int(hub_port)), timeout=1.0)
        s.close()
        net_ok = True
    except OSError:
        net_ok = False
sys.stdout.write(json.dumps({"y": x + 1, "has_token": has_token, "auth_readable": auth_readable, "net_ok": net_ok}) + "\n")
sys.stdout.flush()
PY
chmod +x "$EXT9_DIR/run.py"
printf '<h1>EXT9_UI</h1>\n' > "$EXT9_DIR/ui/index.html"

cat > "$SCOPED9_DIR/manifest.json" <<'JSON'
{
  "name": "scoped9",
  "version": "0.1.0",
  "description": "e2e scoped callback extension",
  "entry": ["run.py"],
  "network": true,
  "scopes": ["read_sleeves"]
}
JSON
cat > "$SCOPED9_DIR/run.py" <<'PY'
#!/usr/bin/env python3
import json, os, sys, urllib.error, urllib.request
hub = os.environ.get("PROTECTORATE_HUB", "").rstrip("/")
tok = os.environ.get("PROTECTORATE_TOKEN", "")
def post(method):
    req = urllib.request.Request(
        f"{hub}/api/{method}",
        data=b"{}",
        headers={"Content-Type": "application/json", "Authorization": f"Bearer {tok}"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            return resp.status
    except urllib.error.HTTPError as e:
        return e.code
    except Exception:
        return 0
out = {
    "list_status": post("ListSleeves"),
    "info_status": post("GetHubInfo"),
    "install_status": post("InstallExtension"),
    "token": tok,
}
sys.stdout.write(json.dumps(out) + "\n")
sys.stdout.flush()
PY
chmod +x "$SCOPED9_DIR/run.py"

cat > "$REPO9/.mock-bin/pi" <<'SH'
#!/usr/bin/env bash
if [[ -n "${PROTECTORATE_WORKSPACE:-}" ]]; then
  if [[ -n "${PROTECTORATE_TOKEN:-}" ]]; then
    printf '%s' "${PROTECTORATE_TOKEN}" > "${PROTECTORATE_WORKSPACE}/.pt_tok"
  fi
  printf '%s\n' "$@" > "${PROTECTORATE_WORKSPACE}/.pt_args"
fi
exec sleep 120
SH
chmod +x "$REPO9/.mock-bin/pi"
cp "$REPO9/.mock-bin/pi" "$REPO9B/.mock-bin/pi"
chmod +x "$REPO9B/.mock-bin/pi"
git -C "$REPO9" init -b main >/dev/null
git -C "$REPO9" config user.email "e2e@protectorate.local"
git -C "$REPO9" config user.name "Protectorate E2E"
printf '.mock-bin/\n.pt_tok\n.pt_args\n' >> "$REPO9/.git/info/exclude"
printf 'e2e9\n' > "$REPO9/README.md"
git -C "$REPO9" add README.md
git -C "$REPO9" commit -m init >/dev/null
git -C "$REPO9B" init -b main >/dev/null
git -C "$REPO9B" config user.email "e2e@protectorate.local"
git -C "$REPO9B" config user.name "Protectorate E2E"
printf '.mock-bin/\n.pt_tok\n.pt_args\n' >> "$REPO9B/.git/info/exclude"
printf 'e2e9b\n' > "$REPO9B/README.md"
git -C "$REPO9B" add README.md
git -C "$REPO9B" commit -m init >/dev/null

BWRAP9_OK=0
mkdir -p "$HUB9"
printf '{"preview_port_min":18200,"preview_port_max":18299}\n' > "$HUB9/config.json"
HUB9_ARGS=(--home "$HUB9" --listen 127.0.0.1:0 --fleet-listen 127.0.0.1:0)
if command -v bwrap >/dev/null 2>&1 && bwrap --ro-bind / / --dev /dev --proc /proc -- true >/dev/null 2>&1; then
  BWRAP9_OK=1
else
  HUB9_ARGS+=(--no-sandbox)
fi
PATH="$REPO9/.mock-bin:$REPO9B/.mock-bin:$PATH" "$PT" serve "${HUB9_ARGS[@]}" >"$LOG9" 2>&1 &
PID9=$!
PIDS+=("$PID9")
wait_for_listen "$LOG9"
LINE9="$(grep 'protectorate listening ' "$LOG9" | head -n1)"
HTTP9="$(extract_port "$LINE9" http)"
TOK9="$("$PT" token --home "$HUB9" | sed -n 's/^owner=//p')"
U9="--url http://127.0.0.1:${HTTP9} --token ${TOK9}"

# Managed Preview UI App (--app) headers and health check.
APP9_JSON="$("$PT" $U9 --json preview start app9 --dir "$APP9_DIR" --app)"
APP9_PORT="$(python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["name"]=="app9" and d["app"] is True and d["alive"], d; print(d["port"])' <<<"$APP9_JSON")"
APP9_HDR="$(curl -sI "http://127.0.0.1:${APP9_PORT}/")"
grep -qi '^content-security-policy:' <<<"$APP9_HDR"
grep -qi '^x-content-type-options: *nosniff' <<<"$APP9_HDR"
grep -qi '^referrer-policy: *no-referrer' <<<"$APP9_HDR"
"$PT" $U9 --json preview check app9 | python3 -c 'import json,sys; d=json.load(sys.stdin); assert len(d["checks"])==1 and d["checks"][0]["alive"] and d["checks"][0]["http_status"]==200, d'

# Dynamic extension install, auto-started UI preview, sandboxed run, tamper 409, and rm.
"$PT" $U9 --json ext install echo9 --dir "$EXT9_DIR" | python3 -c 'import json,re,sys; d=json.load(sys.stdin); assert d["name"]=="echo9" and re.fullmatch(r"[0-9a-f]{64}", d["sha256"]), d'
"$PT" $U9 --json ext list | python3 -c 'import json,re,sys; xs=json.load(sys.stdin)["extensions"]; m=[x for x in xs if x["name"]=="echo9"]; assert len(m)==1 and re.fullmatch(r"[0-9a-f]{64}", m[0]["sha256"]), xs'
"$PT" $U9 --json preview list | python3 -c 'import json,sys; ps=json.load(sys.stdin)["previews"]; m=[p for p in ps if p["name"]=="ext-echo9" and p.get("app") is True]; assert len(m)==1, ps'

RUN9_INPUT="{\"x\":41,\"auth_path\":\"${HUB9}/auth.json\",\"hub_port\":${HTTP9}}"
RUN9_OUT="$("$PT" $U9 --json ext run echo9 --input "$RUN9_INPUT")"
python3 -c '
import json, sys
bwrap_ok = sys.argv[1] == "1"
d = json.load(sys.stdin)
assert d["ok"] is True, d
out = d["output"]
assert out["y"] == 42, d
assert out["has_token"] is False, d
if bwrap_ok:
    assert out["auth_readable"] is False, d
    assert out["net_ok"] is False, d
' "$BWRAP9_OK" <<<"$RUN9_OUT"

# Scoped callback extension: allowed method returns 200, denied methods return 403, token revoked on exit (401).
"$PT" $U9 --json ext install scoped9 --dir "$SCOPED9_DIR" --no-ui | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["name"] == "scoped9" and d.get("network") is True and d.get("scopes") == ["read_sleeves"], d
'
SCOPED9_OUT="$("$PT" $U9 --json ext run scoped9 --input '{}')"
SCOPED9_TOK="$(python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["ok"] is True, d
out = d["output"]
assert out["list_status"] == 200, out
assert out["info_status"] == 403, out
assert out["install_status"] == 403, out
tok = out.get("token") or ""
assert tok, out
print(tok)
' <<<"$SCOPED9_OUT")"
REPLAY9_CODE="$(curl -s -o /dev/null -w '%{http_code}' -X POST \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${SCOPED9_TOK}" \
  -d '{}' \
  "http://127.0.0.1:${HTTP9}/api/ListSleeves")"
if [[ "$REPLAY9_CODE" != "401" ]]; then
  echo "expected 401 replaying revoked extension token, got $REPLAY9_CODE" >&2
  exit 1
fi
"$PT" $U9 ext rm scoped9 >/dev/null

# Reinstalling with --no-ui must stop and remove the prior ext-echo9 preview (H5).
"$PT" $U9 --json ext install echo9 --dir "$EXT9_DIR" --no-ui | python3 -c 'import json,re,sys; d=json.load(sys.stdin); assert d["name"]=="echo9" and re.fullmatch(r"[0-9a-f]{64}", d["sha256"]), d'
"$PT" $U9 --json preview list | python3 -c 'import json,sys; ps=json.load(sys.stdin)["previews"]; assert not any(p["name"]=="ext-echo9" for p in ps), ps'

RUN_PY9="$(find "$HUB9/extensions/echo9" -name run.py -type f | head -n1)"
test -n "$RUN_PY9"
printf '# tampered\n' >> "$RUN_PY9"
TAMPER_CODE="$(curl -s -o /dev/null -w '%{http_code}' -X POST \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${TOK9}" \
  -d "{\"name\":\"echo9\",\"input\":{\"x\":1}}" \
  "http://127.0.0.1:${HTTP9}/api/RunExtension")"
if [[ "$TAMPER_CODE" != "409" ]]; then
  echo "expected 409 on tampered extension, got $TAMPER_CODE" >&2
  exit 1
fi

"$PT" $U9 ext rm echo9 >/dev/null
"$PT" $U9 --json ext list | python3 -c 'import json,sys; xs=json.load(sys.stdin)["extensions"]; assert not any(x["name"]=="echo9" for x in xs), xs'
"$PT" $U9 --json preview list | python3 -c 'import json,sys; ps=json.load(sys.stdin)["previews"]; assert not any(p["name"]=="ext-echo9" for p in ps), ps'

# Sleeve inbox-mode, selective interrupt --withdraw (prompts only), and inbox --drop (remaining mail).
"$PT" $U9 --json sleeve spawn s9 --path "$REPO9" --harness pi_local | python3 -c 'import json,sys; assert json.load(sys.stdin)["name"]=="s9"'
for _ in $(seq 1 40); do
  if [[ -s "$REPO9/.pt_tok" ]]; then break; fi
  sleep 0.1
done
test -s "$REPO9/.pt_tok"
"$PT" $U9 --json sleeve inbox-mode s9 replies | python3 -c 'import json,sys; assert json.load(sys.stdin)["inbox_mode"]=="replies"'
"$PT" $U9 --json sleeve show s9 | python3 -c 'import json,sys; assert json.load(sys.stdin)["inbox_mode"]=="replies"'
ETOK9="$("$PT" $U9 envoy token)"
UE9="--url http://127.0.0.1:${HTTP9} --token ${ETOK9}"
"$PT" $U9 sleeve send s9 "p-one" >/dev/null
"$PT" $UE9 sleeve send s9 "m-keep" >/dev/null
"$PT" $U9 sleeve send s9 "p-two" >/dev/null
"$PT" $U9 --json sleeve inbox s9 | python3 -c '
import json, sys
msgs = json.load(sys.stdin)["messages"]
texts = [m["text"] for m in msgs]
assert texts == ["p-one", "m-keep", "p-two"], msgs
'
"$PT" $U9 --json sleeve interrupt s9 --withdraw | python3 -c '
import json, sys
w = json.load(sys.stdin)["withdrawn"]
texts = [m["text"] for m in w]
assert texts == ["p-one", "p-two"], w
'
"$PT" $U9 --json sleeve inbox s9 | python3 -c '
import json, sys
msgs = json.load(sys.stdin)["messages"]
texts = [m["text"] for m in msgs]
assert texts == ["m-keep"], msgs
'
"$PT" $U9 --json sleeve inbox s9 --drop | python3 -c '
import json, sys
msgs = json.load(sys.stdin)["messages"]
texts = [m["text"] for m in msgs]
assert texts == ["m-keep"], msgs
'
"$PT" $U9 --json sleeve inbox s9 | python3 -c '
import json, sys
msgs = json.load(sys.stdin)["messages"]
assert msgs == [], msgs
'

# Hub-owned PTY takeover: spawn shell, write, read, offset-0 replay, resize, close.
"$PT" $U9 --json sleeve takeover s9 --shell | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert d["active"] is True, d
'
PTY_CMD_B64="$(python3 -c 'import base64; print(base64.b64encode(b"printf '\''PTY_%s_%s\\n'\'' OK 9\n").decode())')"
rpc_post "$HTTP9" "$TOK9" WriteTerminal "{\"sleeve_id\":\"s9\",\"data_b64\":\"${PTY_CMD_B64}\"}" >/dev/null
PTY_SEEN=0
PTY_OFF=0
PTY_ACC=""
for _ in $(seq 1 40); do
  PTY_CHUNK="$(rpc_post "$HTTP9" "$TOK9" ReadTerminal "{\"sleeve_id\":\"s9\",\"offset\":${PTY_OFF},\"max_bytes\":65536,\"wait_ms\":250}")"
  read -r PTY_OFF PTY_ADD <<<"$(python3 -c '
import base64, json, sys
c = json.load(sys.stdin)
raw = base64.b64decode(c.get("data_b64") or "").decode("utf-8", "replace")
sys.stdout.write(str(c.get("next_offset", 0)) + " " + base64.b64encode(raw.encode()).decode())
' <<<"$PTY_CHUNK")"
  PTY_ACC="${PTY_ACC}$(python3 -c 'import base64,sys; print(base64.b64decode(sys.argv[1]).decode("utf-8","replace"), end="")' "$PTY_ADD")"
  if grep -q 'PTY_OK_9' <<<"$PTY_ACC"; then
    PTY_SEEN=1
    break
  fi
done
if [[ "$PTY_SEEN" -ne 1 ]]; then
  echo "did not observe PTY_OK_9 from hub PTY takeover: $PTY_ACC" >&2
  exit 1
fi
PTY_REPLAY="$(rpc_post "$HTTP9" "$TOK9" ReadTerminal '{"sleeve_id":"s9","offset":0,"max_bytes":65536,"wait_ms":100}')"
PTY_OFF="$(python3 -c '
import base64, json, sys
c = json.load(sys.stdin)
raw = base64.b64decode(c.get("data_b64") or "").decode("utf-8", "replace")
assert "PTY_OK_9" in raw, raw
print(c.get("next_offset", 0))
' <<<"$PTY_REPLAY")"
rpc_post "$HTTP9" "$TOK9" ResizeTerminal '{"sleeve_id":"s9","cols":100,"rows":30}' >/dev/null
STTY_CMD_B64="$(python3 -c 'import base64; print(base64.b64encode(b"stty size\n").decode())')"
rpc_post "$HTTP9" "$TOK9" WriteTerminal "{\"sleeve_id\":\"s9\",\"data_b64\":\"${STTY_CMD_B64}\"}" >/dev/null
RESIZE_SEEN=0
RESIZE_ACC=""
for _ in $(seq 1 40); do
  PTY_CHUNK="$(rpc_post "$HTTP9" "$TOK9" ReadTerminal "{\"sleeve_id\":\"s9\",\"offset\":${PTY_OFF},\"max_bytes\":65536,\"wait_ms\":250}")"
  read -r PTY_OFF PTY_ADD <<<"$(python3 -c '
import base64, json, sys
c = json.load(sys.stdin)
raw = base64.b64decode(c.get("data_b64") or "").decode("utf-8", "replace")
sys.stdout.write(str(c.get("next_offset", 0)) + " " + base64.b64encode(raw.encode()).decode())
' <<<"$PTY_CHUNK")"
  RESIZE_ACC="${RESIZE_ACC}$(python3 -c 'import base64,sys; print(base64.b64decode(sys.argv[1]).decode("utf-8","replace"), end="")' "$PTY_ADD")"
  if grep -qE '(^|[^0-9])30 100([^0-9]|$)' <<<"$RESIZE_ACC"; then
    RESIZE_SEEN=1
    break
  fi
done
if [[ "$RESIZE_SEEN" -ne 1 ]]; then
  echo "did not observe resized stty size '30 100' from hub PTY takeover: $RESIZE_ACC" >&2
  exit 1
fi
"$PT" $U9 sleeve takeover-close s9 >/dev/null
rpc_post "$HTTP9" "$TOK9" ReadTerminal '{"sleeve_id":"s9","offset":0,"max_bytes":1024,"wait_ms":50}' | python3 -c '
import json, sys
c = json.load(sys.stdin)
assert c.get("active") is False, c
'

# History rebuild endpoint & CLI with seeded ASCII+CJK transcript durability.
mkdir -p "$HUB9/transcripts/s9"
cat > "$HUB9/transcripts/s9/seed.jsonl" <<'EOF'
{"at_ms":1700000009000,"entry":{"type":"session_info","harness":"pi_local","native_id":"seed-s9-991"}}
{"at_ms":1700000009100,"entry":{"type":"user_message","text":"REBUILD_MARKER_991 搜索引擎测试"}}
EOF

check_hist9() {
  local port="$1"
  local tok="$2"
  local phase="$3"
  local q
  for q in "REBUILD_MARKER_991" "搜索引擎测试"; do
    local payload
    payload="$(python3 -c 'import json,sys; print(json.dumps({"query": sys.argv[1]}))' "$q")"
    local ok=0
    for _ in $(seq 1 30); do
      local resp
      resp="$(rpc_post "$port" "$tok" SearchHistory "$payload")"
      if python3 -c 'import json,sys; d=json.load(sys.stdin); q=sys.argv[1]; sys.exit(0 if any(q in h.get("snippet","") for h in d.get("hits",[])) else 1)' "$q" <<<"$resp"; then
        ok=1
        break
      fi
      sleep 0.1
    done
    if [[ "$ok" -ne 1 ]]; then
      echo "SearchHistory missing marker '${q}' (${phase})" >&2
      rpc_post "$port" "$tok" SearchHistory "$payload" >&2 || true
      exit 1
    fi
  done
}

check_hist9 "$HTTP9" "$TOK9" "before rebuild"
"$PT" $U9 --json history rebuild | python3 -c '
import json, sys
d = json.load(sys.stdin)
for k in ("removed_segments", "new_segments", "indexed_docs", "bytes_freed"):
    assert k in d, d
assert d["indexed_docs"] >= 1, d
'
check_hist9 "$HTTP9" "$TOK9" "after rebuild"

# Restart durability of --pi-tools (sleeve-meta.json) and 1-shot reply grants (inbox-policy.json v2).
S9_ID="$("$PT" $U9 --json sleeve show s9 | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')"
"$PT" $U9 --json sleeve spawn s9b --path "$REPO9B" --harness pi_local --pi-tools +codemode | python3 -c 'import json,sys; assert json.load(sys.stdin)["name"]=="s9b"'
S9B_ID="$("$PT" $U9 --json sleeve show s9b | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')"
for _ in $(seq 1 40); do
  if [[ -s "$REPO9/.pt_tok" && -s "$REPO9B/.pt_tok" ]]; then break; fi
  sleep 0.1
done
test -s "$REPO9/.pt_tok"
test -s "$REPO9B/.pt_tok"
S9_TOK="$(cat "$REPO9/.pt_tok")"
S9B_TOK="$(cat "$REPO9B/.pt_tok")"
grep -q '+codemode' "$HUB9/sleeve-meta.json"
"$PT" --url "http://127.0.0.1:${HTTP9}" --token "$S9_TOK" sleeve send s9b "hello-grant" >/dev/null
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("version") == 2, d
assert isinstance(d.get("grants"), list) and len(d["grants"]) >= 1, d
' "$HUB9/inbox-policy.json"

"$PT" $U9 preview stop app9 >/dev/null
kill "$PID9" >/dev/null 2>&1 || true
wait "$PID9" >/dev/null 2>&1 || true
check_crashes "$LOG9"

rm -f "$REPO9B/.pt_args" "$REPO9B/.pt_tok"
LOG9B="$TMP_ROOT/hub9b.log"
PATH="$REPO9/.mock-bin:$REPO9B/.mock-bin:$PATH" "$PT" serve "${HUB9_ARGS[@]}" >"$LOG9B" 2>&1 &
PID9B=$!
PIDS+=("$PID9B")
wait_for_listen "$LOG9B"
HTTP9B="$(extract_port "$(grep 'protectorate listening ' "$LOG9B" | head -n1)" http)"
U9B="--url http://127.0.0.1:${HTTP9B} --token ${TOK9}"
check_hist9 "$HTTP9B" "$TOK9" "after hub9b restart"
"$PT" $U9B --json sleeve show s9 | python3 -c 'import json,sys; assert json.load(sys.stdin)["inbox_mode"]=="replies"'
grep -q '+codemode' "$HUB9/sleeve-meta.json"
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
assert d.get("version") == 2, d
assert isinstance(d.get("grants"), list) and len(d["grants"]) >= 1, d
' "$HUB9/inbox-policy.json"
# Verify sleeve-meta.json restores --pi-tools +codemode on restarted pi_local launch.
"$PT" $U9B sleeve start s9b >/dev/null 2>&1 || true
for _ in $(seq 1 40); do
  if [[ -s "$REPO9B/.pt_tok" && -s "$REPO9B/.pt_args" ]]; then break; fi
  sleep 0.1
done
test -s "$REPO9B/.pt_tok"
test -s "$REPO9B/.pt_args"
grep -q '+codemode' "$REPO9B/.pt_args"
S9B_TOK2="$(cat "$REPO9B/.pt_tok")"
# Verify persisted 1-shot reply grant authorizes exactly one reply after restart.
GRANT_OK_CODE="$(curl -s -o /dev/null -w '%{http_code}' -X POST \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${S9B_TOK2}" \
  -d "{\"sleeve_id\":\"${S9_ID}\",\"text\":\"reply-grant-ok\"}" \
  "http://127.0.0.1:${HTTP9B}/api/SendMessage")"
if [[ "$GRANT_OK_CODE" != "200" ]]; then
  echo "expected 200 on first reply using persisted grant, got $GRANT_OK_CODE" >&2
  exit 1
fi
GRANT_USED_CODE="$(curl -s -o /dev/null -w '%{http_code}' -X POST \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${S9B_TOK2}" \
  -d "{\"sleeve_id\":\"${S9_ID}\",\"text\":\"reply-grant-second\"}" \
  "http://127.0.0.1:${HTTP9B}/api/SendMessage")"
if [[ "$GRANT_USED_CODE" != "403" ]]; then
  echo "expected 403 on second reply after grant consumed, got $GRANT_USED_CODE" >&2
  exit 1
fi
python3 -c '
import json, sys
d = json.load(open(sys.argv[1]))
s9_id, s9b_id = sys.argv[2], sys.argv[3]
assert d.get("version") == 2, d
grants = d.get("grants")
assert isinstance(grants, list), d
assert not any(g.get("from") == s9b_id and g.get("to") == s9_id for g in grants), d
assert any(g.get("from") == s9_id and g.get("to") == s9b_id for g in grants), d
' "$HUB9/inbox-policy.json" "$S9_ID" "$S9B_ID"

kill "$PID9B" >/dev/null 2>&1 || true
wait "$PID9B" >/dev/null 2>&1 || true
check_crashes "$LOG9B"

# Third short-lived hub restart verifies consumed grant stays revoked on disk.
rm -f "$REPO9B/.pt_args" "$REPO9B/.pt_tok"
LOG9C="$TMP_ROOT/hub9c.log"
PATH="$REPO9/.mock-bin:$REPO9B/.mock-bin:$PATH" "$PT" serve "${HUB9_ARGS[@]}" >"$LOG9C" 2>&1 &
PID9C=$!
PIDS+=("$PID9C")
wait_for_listen "$LOG9C"
HTTP9C="$(extract_port "$(grep 'protectorate listening ' "$LOG9C" | head -n1)" http)"
U9C="--url http://127.0.0.1:${HTTP9C} --token ${TOK9}"
"$PT" $U9C sleeve start s9b >/dev/null 2>&1 || true
for _ in $(seq 1 40); do
  if [[ -s "$REPO9B/.pt_tok" ]]; then break; fi
  sleep 0.1
done
test -s "$REPO9B/.pt_tok"
S9B_TOK3="$(cat "$REPO9B/.pt_tok")"
GRANT_GONE_CODE="$(curl -s -o /dev/null -w '%{http_code}' -X POST \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ${S9B_TOK3}" \
  -d "{\"sleeve_id\":\"${S9_ID}\",\"text\":\"reply-grant-after-restart\"}" \
  "http://127.0.0.1:${HTTP9C}/api/SendMessage")"
if [[ "$GRANT_GONE_CODE" != "403" ]]; then
  echo "expected 403 on reply after grant consumed and hub9c restart, got $GRANT_GONE_CODE" >&2
  exit 1
fi
"$PT" $U9C sleeve rm s9b >/dev/null
"$PT" $U9C sleeve rm s9 >/dev/null

kill "$PID9C" >/dev/null 2>&1 || true
wait "$PID9C" >/dev/null 2>&1 || true
check_crashes "$LOG9C"
echo "E2E 9 PASSED"

if [[ "${SKIP_PI_E2E:-0}" == "1" ]]; then
  echo "ZIG E2E SCENARIOS 1, 3, 5, 6, 7, 8, 9 PASSED (E2E 2 & 4 skipped via SKIP_PI_E2E=1)"
else
  echo "ALL 9 ZIG E2E SCENARIOS PASSED"
fi
