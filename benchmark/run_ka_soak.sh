#!/usr/bin/env bash
# Keep-alive soak against a blog (or any) server on :8080.
# Prerequisite: server started with force_connection_close=false
#   (blog-single: ZF_FORCE_CONNECTION_CLOSE=0 zig build run-blog -Doptimize=ReleaseSafe)
# Does NOT flip the framework default — see doc/reverse_proxy.md §9.
#
# Exit 0 = soak green (enough evidence to *discuss* a default flip; still need
# CI/docs steps in §9). Captures loadavg so dirty runs are labelled.
set -euo pipefail

HOST="${1:-http://127.0.0.1:8080}"
N="${N:-5000}"
C="${C:-32}"
ROUNDS="${ROUNDS:-3}"
MALFORMED_N="${MALFORMED_N:-50}"

if ! command -v ab >/dev/null 2>&1; then
  echo "ab (apachebench) required" >&2
  exit 1
fi
if ! command -v nc >/dev/null 2>&1; then
  echo "nc (netcat) required" >&2
  exit 1
fi

# Parse host/port for raw TCP probes (default 127.0.0.1:8080).
TCP_HOST=127.0.0.1
TCP_PORT=8080
if [[ "$HOST" =~ ^https?://([^/:]+)(:([0-9]+))? ]]; then
  TCP_HOST="${BASH_REMATCH[1]}"
  TCP_PORT="${BASH_REMATCH[3]:-8080}"
fi

if ! curl -sf -o /dev/null "$HOST/api/posts"; then
  echo "server not up at $HOST — start with ZF_FORCE_CONNECTION_CLOSE=0" >&2
  exit 1
fi

LOAD="$(sysctl -n vm.loadavg 2>/dev/null || cat /proc/loadavg 2>/dev/null || echo unknown)"
echo "=== KA soak meta ==="
echo "host=$HOST tcp=${TCP_HOST}:${TCP_PORT} n=$N c=$C rounds=$ROUNDS malformed=$MALFORMED_N"
echo "load=$LOAD"
echo "zig=$(zig version 2>/dev/null || true)"
echo "date=$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# --- 1) Pipelined keep-alive GETs (ab -k), repeated ---
for r in $(seq 1 "$ROUNDS"); do
  echo "=== ab GET /api/posts -k round $r/$ROUNDS ==="
  ab -n "$N" -c "$C" -k "$HOST/api/posts" | tee "/tmp/zfinal-ka-soak-ab-r${r}.txt"
  grep -E 'Failed requests:\s+0' "/tmp/zfinal-ka-soak-ab-r${r}.txt"
  grep -E 'Complete requests:' "/tmp/zfinal-ka-soak-ab-r${r}.txt"
  curl -sf -o /dev/null "$HOST/api/posts"
done

# --- 2) Mixed method keep-alive (GET + POST with body) ---
echo "=== ab POST /api/posts -k (JSON body) ==="
BODY='{"title":"ka-soak","content":"x"}'
printf '%s' "$BODY" >/tmp/zfinal-ka-soak-body.json
# Blog may reject create without auth — we only care the process stays up and
# every request gets a response (2xx/4xx both OK; Failed requests must be 0).
ab -n 500 -c 16 -k -p /tmp/zfinal-ka-soak-body.json -T 'application/json' \
  "$HOST/api/posts" | tee /tmp/zfinal-ka-soak-ab-post.txt || true
# If the route 405s, ab still counts Complete; require Failed=0 when present.
if grep -q 'Failed requests:' /tmp/zfinal-ka-soak-ab-post.txt; then
  grep -E 'Failed requests:\s+0' /tmp/zfinal-ka-soak-ab-post.txt
fi
curl -sf -o /dev/null "$HOST/api/posts"

# --- 3) Malformed / assert-regression probes (no CL/TE, chunked junk, Expect) ---
probe_still_up() {
  curl -sf -o /dev/null "$HOST/api/posts" || {
    echo "server died after: $1" >&2
    exit 1
  }
}

echo "=== malformed POST no CL/TE ×${MALFORMED_N} ==="
for _ in $(seq 1 "$MALFORMED_N"); do
  printf 'POST /api/users HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n' |
    nc -w 2 "$TCP_HOST" "$TCP_PORT" >/dev/null 2>&1 || true
done
probe_still_up "malformed no CL/TE"

echo "=== Transfer-Encoding: chunked with junk ==="
printf 'POST /api/users HTTP/1.1\r\nHost: localhost\r\nTransfer-Encoding: chunked\r\nConnection: keep-alive\r\n\r\n5\r\nhello\r\n0\r\n\r\n' |
  nc -w 2 "$TCP_HOST" "$TCP_PORT" >/dev/null 2>&1 || true
probe_still_up "chunked"

echo "=== Expect: 100-continue then abort ==="
printf 'POST /api/users HTTP/1.1\r\nHost: localhost\r\nContent-Length: 4\r\nExpect: 100-continue\r\nConnection: keep-alive\r\n\r\n' |
  nc -w 1 "$TCP_HOST" "$TCP_PORT" >/dev/null 2>&1 || true
probe_still_up "expect-continue abort"

echo "=== oversized-ish Content-Length header (no body) ==="
printf 'POST /api/users HTTP/1.1\r\nHost: localhost\r\nContent-Length: 999999999\r\nConnection: keep-alive\r\n\r\n' |
  nc -w 2 "$TCP_HOST" "$TCP_PORT" >/dev/null 2>&1 || true
probe_still_up "huge CL"

echo "=== KA soak OK ==="
echo "label this run dirty if loadavg 1m > ~5; append notes to benchmark/BASELINE.md"
