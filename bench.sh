#!/usr/bin/env bash
# RPC Plane benchmarks — naive client vs. RPC Plane, against a real RPC provider.
#
# The scenario (intentionally the proxy's best case — see DISCLAIMER in the
# README): a client that opens a fresh connection per request, so it pays the
# full TLS + round-trip handshake to the remote provider *every* request. The
# same client pointed at a local RPC Plane sidecar pays that handshake once —
# the proxy keeps a warm, pooled (optionally HTTP/3) connection to the provider
# and reuses it for every request.
#
# Both paths use the *same* naive client (--disable-keepalive). The only thing
# that changes is whether RPC Plane sits in front. We deliberately do not let
# the proxy path "cheat" with client-side keep-alive.
#
# Usage:
#   RPC_URL="https://mainnet.helius-rpc.com/?api-key=XXXX" ./bench.sh
#   RPC_URL=... REQUESTS=300 CONCURRENCY=10 ./bench.sh
#
# Defaults to the public mainnet-beta endpoint with a small request count so it
# stays polite. Point RPC_URL at your own provider for representative numbers.

set -euo pipefail

# ── Config (all env-overridable) ───────────────────────────────────────────────
RPC_URL="${RPC_URL:-https://api.mainnet-beta.solana.com}"
REQUESTS="${REQUESTS:-200}"
CONCURRENCY="${CONCURRENCY:-8}"
# Optional queries-per-second cap. Leave unset for your own provider (its rate
# limit is high). Set it (e.g. QPS=2) for shared/public endpoints that throttle
# hard — this turns the run into a clean per-request latency test, not a
# throughput test.
QPS="${QPS:-}"
# getHealth is the lightest call — kindest to a shared endpoint, and the latency
# we care about (connection setup) is independent of the method anyway.
BODY="${BODY:-{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"getHealth\"}}"
PROXY_PORT="${PROXY_PORT:-9400}"
METRICS_PORT="${METRICS_PORT:-9401}"
RESULTS_DIR="${RESULTS_DIR:-results}"

# ── Locate the proxy binary ─────────────────────────────────────────────────────
RPC_PLANE_BIN="${RPC_PLANE_BIN:-}"
if [ -z "$RPC_PLANE_BIN" ]; then
    if command -v rpc-plane &>/dev/null; then
        RPC_PLANE_BIN="$(command -v rpc-plane)"
    elif [ -x "../rpc-plane/target/release/rpc-plane" ]; then
        RPC_PLANE_BIN="../rpc-plane/target/release/rpc-plane"
    else
        echo "error: rpc-plane binary not found." >&2
        echo "  install:  curl -sSf https://rpcplane.dev/install.sh | sh" >&2
        echo "  or set:   RPC_PLANE_BIN=/path/to/rpc-plane" >&2
        exit 1
    fi
fi

command -v oha &>/dev/null || { echo "error: oha not found — 'cargo install oha'" >&2; exit 1; }

mkdir -p "$RESULTS_DIR"

# ── Proxy config: a single provider = RPC_URL ───────────────────────────────────
TMPCONFIG=$(mktemp /tmp/rpcplane-bench-XXXXXX.toml)
cat >"$TMPCONFIG" <<TOML
[server]
listen         = "127.0.0.1:${PROXY_PORT}"
metrics_listen = "127.0.0.1:${METRICS_PORT}"

[[providers]]
name = "provider"
url  = "${RPC_URL}"
TOML

# ── Start the proxy ─────────────────────────────────────────────────────────────
echo "==> Starting RPC Plane ($("$RPC_PLANE_BIN" --version 2>/dev/null || echo rpc-plane)) on :${PROXY_PORT}"
"$RPC_PLANE_BIN" run -c "$TMPCONFIG" &>"$RESULTS_DIR/proxy.log" &
PROXY_PID=$!
trap 'kill "$PROXY_PID" 2>/dev/null || true; rm -f "$TMPCONFIG"' EXIT

for _ in $(seq 1 50); do
    curl -sf "http://127.0.0.1:${PROXY_PORT}/health" &>/dev/null && break
    sleep 0.2
done

OHA=(--no-tui -m POST -H 'content-type: application/json' -d "$BODY")
THROTTLE=(); [ -n "$QPS" ] && THROTTLE=(-q "$QPS")

# Warm the proxy's connection pool to the provider, then let the 1s health probe
# keep it warm. The direct path is deliberately NOT warmed — that's the point.
echo "==> Warming proxy pool..."
oha "${OHA[@]}" "${THROTTLE[@]}" -n 12 -c 3 "http://127.0.0.1:${PROXY_PORT}" &>/dev/null || true
sleep 1

host="${RPC_URL#*://}"; host="${host%%/*}"
echo ""
echo "  Provider:    ${host}"
echo "  Requests:    ${REQUESTS}  |  Concurrency: ${CONCURRENCY}  |  Method: ${BODY}"
echo ""

# ── 1. DIRECT — naive client, fresh connection (full TLS handshake) per request ─
echo "════════════════════════════════════════════════════════════════"
echo "  DIRECT — naive client → provider (new connection every request)"
echo "════════════════════════════════════════════════════════════════"
oha "${OHA[@]}" "${THROTTLE[@]}" --disable-keepalive -n "$REQUESTS" -c "$CONCURRENCY" "$RPC_URL" \
    | tee "$RESULTS_DIR/direct.txt"

# ── 2. VIA PROXY — same naive client → local RPC Plane → warm pooled provider ──
echo ""
echo "════════════════════════════════════════════════════════════════"
echo "  VIA RPC PLANE — same naive client → local proxy → warm pool"
echo "════════════════════════════════════════════════════════════════"
oha "${OHA[@]}" "${THROTTLE[@]}" --disable-keepalive -n "$REQUESTS" -c "$CONCURRENCY" "http://127.0.0.1:${PROXY_PORT}" \
    | tee "$RESULTS_DIR/proxy.txt"

# ── Summary ─────────────────────────────────────────────────────────────────────
p50()  { grep -E '^\s*50.00%' "$1" | grep -oE '[0-9.]+ ?(ms|sec)' | head -1; }
echo ""
echo "════════════════════════════════════════════════════════════════"
echo "  SUMMARY (p50)"
echo "    Direct (naive client):  $(p50 "$RESULTS_DIR/direct.txt")"
echo "    Via RPC Plane:          $(p50 "$RESULTS_DIR/proxy.txt")"
echo "════════════════════════════════════════════════════════════════"
echo "Raw output: ${RESULTS_DIR}/direct.txt, ${RESULTS_DIR}/proxy.txt"
