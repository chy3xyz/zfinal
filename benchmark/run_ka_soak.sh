#!/usr/bin/env bash
# Keep-alive soak against a blog (or any) server on :8080.
# Prerequisite: server started with force_connection_close=false
#   (blog-single: ZF_FORCE_CONNECTION_CLOSE=0 zig build run-blog -Doptimize=ReleaseSafe)
# Does NOT flip the framework default — see doc/reverse_proxy.md §9.
set -euo pipefail

HOST="${1:-http://127.0.0.1:8080}"
N="${N:-5000}"
C="${C:-32}"

if ! curl -sf -o /dev/null "$HOST/api/posts"; then
  echo "server not up at $HOST — start with ZF_FORCE_CONNECTION_CLOSE=0" >&2
  exit 1
fi

echo "=== KA soak meta ==="
echo "host=$HOST n=$N c=$C load=$(sysctl -n vm.loadavg 2>/dev/null || true)"
echo "zig=$(zig version 2>/dev/null || true)"

# Pipelined-ish keep-alive GETs (ab -k). Fail if any non-2xx.
echo "=== ab GET /api/posts -k ==="
ab -n "$N" -c "$C" -k "$HOST/api/posts" | tee /tmp/zfinal-ka-soak-ab.txt
grep -E 'Failed requests:\s+0' /tmp/zfinal-ka-soak-ab.txt
grep -E 'Complete requests:' /tmp/zfinal-ka-soak-ab.txt

# Malformed POST without CL/TE should not crash the process (Connection: close path).
echo "=== malformed POST (no CL/TE) ==="
printf 'POST /api/users HTTP/1.1\r\nHost: localhost\r\nConnection: keep-alive\r\n\r\n' |
  nc -w 2 127.0.0.1 8080 >/tmp/zfinal-ka-soak-malformed.txt || true
curl -sf -o /dev/null "$HOST/api/posts"
echo "server still answering after malformed POST"

echo "=== KA soak OK ==="
