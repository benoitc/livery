#!/usr/bin/env bash
#
# Cross-server benchmark: livery vs cowboy vs roadrunner vs bandit, over HTTP/1.1
# (cleartext, wrk) and HTTP/2 (over TLS, h2load), across a few realistic
# workloads:
#
#   tiny       GET  /            tiny JSON response
#   bytes1k    GET  /bytes/1024  1 KiB body
#   bytes10k   GET  /bytes/10240 10 KiB body
#   bytes100k  GET  /bytes/102400  100 KiB body
#   echo       POST /echo        decode + echo a small JSON body
#   form       POST /form        4 KiB URL-encoded form decode
#   gzip       GET  /gzip        4 KiB JSON compressed with gzip
#   post1m     POST /post1m      1 MiB streaming POST body
#
# Each server runs out of process on its own port; an external client
# drives it, so all four are treated identically and the load generator
# never shares a VM with the server. Livery, cowboy, and roadrunner boot
# under one BEAM (livery_bench:serve/3); bandit boots under Elixir
# (Mix.install on first run, needs network). H3 is livery only (external
# h3 load tools do not interoperate with the QUIC listener), so it is
# reported separately via livery's in-VM quic_h3 driver.
#
# Usage:
#   bench/compare.sh                       # full matrix, 4t/64c/10s
#   DUR=20 CONN=128 bench/compare.sh
#   SERVERS="livery roadrunner" DUR=5 bench/compare.sh
#   SWEEP=1 bench/compare.sh               # also run a concurrency sweep
#
# Requires: wrk, h2load, curl, rebar3 (and elixir when bandit is included).

set -euo pipefail
cd "$(dirname "$0")/.."

DUR="${DUR:-10}"
CONN="${CONN:-64}"
THREADS="${THREADS:-4}"
STREAMS="${STREAMS:-32}"
SWEEP="${SWEEP:-0}"
PORT_BASE="${PORT_BASE:-19100}"
SERVERS_STR="${SERVERS:-livery cowboy roadrunner bandit}"
read -r -a SERVER_LIST <<<"$SERVERS_STR"
CERT="$PWD/test/certs/cert.pem"
KEY="$PWD/test/certs/key.pem"

# name:method:path for each workload. echo/form/post1m carry bodies, gzip sets Accept-Encoding.
WORKLOADS=(
    "tiny:GET:/"
    "bytes1k:GET:/bytes/1024"
    "bytes10k:GET:/bytes/10240"
    "bytes100k:GET:/bytes/102400"
    "echo:POST:/echo"
    "form:POST:/form"
    "gzip:GET:/gzip"
    "post1m:POST:/post1m"
)
ECHO_BODY='{"name":"ada","tags":["one","two","three"],"n":42,"ok":true}'

for tool in wrk h2load curl rebar3; do
    command -v "$tool" >/dev/null 2>&1 || { echo "missing required tool: $tool" >&2; exit 1; }
done
if [[ " $SERVERS_STR " == *" bandit "* ]]; then
    command -v elixir >/dev/null 2>&1 || { echo "missing required tool: elixir" >&2; exit 1; }
fi

echo "Compiling bench profile..."
rebar3 as bench compile >/dev/null
BENCH_LIBS="$PWD/_build/bench/lib"
BENCH_PA="$BENCH_LIBS/livery/bench"

TMP="$(mktemp -d)"
RESULTS="$TMP/results"
: >"$RESULTS"
printf '%s' "$ECHO_BODY" >"$TMP/body.json"
cat >"$TMP/post.lua" <<LUA
wrk.method = "POST"
wrk.body   = [[$ECHO_BODY]]
wrk.headers["Content-Type"] = "application/json"
LUA

# Generate ~4 KiB URL-encoded form body matching livery_bench:ref_form_body/0.
FORM_BODY=""
for i in $(seq 1 90); do
    [ "$i" -gt 1 ] && FORM_BODY+="&"
    FORM_BODY+="field_${i}=hello+world%21+item%2F${i}%20bench+value+$((i * 17))"
done
printf '%s' "$FORM_BODY" >"$TMP/body.form"
cat >"$TMP/form.lua" <<LUA
wrk.method = "POST"
wrk.body   = [[$FORM_BODY]]
wrk.headers["Content-Type"] = "application/x-www-form-urlencoded"
LUA

# 1 MiB body for POST /post1m (streaming body read).
dd if=/dev/zero bs=1024 count=1024 2>/dev/null | tr '\0' 'x' >"$TMP/body.1m"
cat >"$TMP/post1m.lua" <<LUA
wrk.method = "POST"
wrk.body   = string.rep("x", 1048576)
wrk.headers["Content-Type"] = "application/octet-stream"
LUA

cleanup() { [ -n "${SERVER_PID:-}" ] && kill "$SERVER_PID" 2>/dev/null || true; rm -rf "$TMP"; }
trap cleanup EXIT
SERVER_PID=""

serve_proto() { case "$1" in h1) echo h1 ;; h2) echo h2tls ;; esac; }

wait_ready() { # mode port
    local url
    case "$1" in h1) url="http://127.0.0.1:$2/" ;; h2) url="https://127.0.0.1:$2/" ;; esac
    for _ in $(seq 1 100); do curl -fskS "$url" >/dev/null 2>&1 && return 0; sleep 0.2; done
    return 1
}

# Run one workload and echo "req/s" (a bare number), printing the raw line.
drive_rps() { # mode port name method path conns
    local mode="$1" port="$2" name="$3" method="$4" path="$5" conns="$6" out rps
    if [ "$mode" = h1 ]; then
        case "$name" in
            echo)
                out=$(wrk -t"$THREADS" -c"$conns" -d"${DUR}s" -s "$TMP/post.lua" "http://127.0.0.1:$port$path" 2>&1) ;;
            form)
                out=$(wrk -t"$THREADS" -c"$conns" -d"${DUR}s" -s "$TMP/form.lua" "http://127.0.0.1:$port$path" 2>&1) ;;
            post1m)
                out=$(wrk -t"$THREADS" -c"$conns" -d"${DUR}s" -s "$TMP/post1m.lua" "http://127.0.0.1:$port$path" 2>&1) ;;
            gzip)
                out=$(wrk -t"$THREADS" -c"$conns" -d"${DUR}s" -H "Accept-Encoding: gzip" "http://127.0.0.1:$port$path" 2>&1) ;;
            *)
                out=$(wrk -t"$THREADS" -c"$conns" -d"${DUR}s" "http://127.0.0.1:$port$path" 2>&1) ;;
        esac
        rps=$(printf '%s\n' "$out" | grep -oE 'Requests/sec: *[0-9.]+' | grep -oE '[0-9.]+$' | head -1)
    else
        case "$name" in
            echo)
                out=$(h2load -t"$THREADS" -c"$conns" -m"$STREAMS" -D"$DUR" -d "$TMP/body.json" -H "content-type: application/json" "https://127.0.0.1:$port$path" 2>&1) ;;
            form)
                out=$(h2load -t"$THREADS" -c"$conns" -m"$STREAMS" -D"$DUR" -d "$TMP/body.form" -H "content-type: application/x-www-form-urlencoded" "https://127.0.0.1:$port$path" 2>&1) ;;
            post1m)
                out=$(h2load -t"$THREADS" -c"$conns" -m"$STREAMS" -D"$DUR" -d "$TMP/body.1m" -H "content-type: application/octet-stream" "https://127.0.0.1:$port$path" 2>&1) ;;
            gzip)
                out=$(h2load -t"$THREADS" -c"$conns" -m"$STREAMS" -D"$DUR" -H "accept-encoding: gzip" "https://127.0.0.1:$port$path" 2>&1) ;;
            *)
                out=$(h2load -t"$THREADS" -c"$conns" -m"$STREAMS" -D"$DUR" "https://127.0.0.1:$port$path" 2>&1) ;;
        esac
        rps=$(printf '%s\n' "$out" | grep -oE '[0-9.]+ req/s' | grep -oE '^[0-9.]+' | head -1)
    fi
    echo "${rps:-0}"
}

start_server() { # mode server port
    case "$2" in
        bandit)
            case "$1" in
                h1) elixir bench/servers/bandit_server.exs "$3" >/dev/null 2>&1 & ;;
                h2) elixir bench/servers/bandit_server.exs "$3" "$CERT" "$KEY" >/dev/null 2>&1 & ;;
            esac ;;
        *)
            ERL_LIBS="$BENCH_LIBS" erl -noshell -pa "$BENCH_PA" \
                -eval "livery_bench:serve($2, $(serve_proto "$1"), $3)" >/dev/null 2>&1 & ;;
    esac
    SERVER_PID=$!
}

stop_server() { kill "$SERVER_PID" 2>/dev/null || true; wait "$SERVER_PID" 2>/dev/null || true; SERVER_PID=""; }

run_matrix() { # mode servers...
    local mode="$1"; shift
    local base="$PORT_BASE"; [ "$mode" = h2 ] && base=$((PORT_BASE + 10))
    local i=0 server port wl name method path rps
    for server in "$@"; do
        port=$((base + i)); i=$((i + 1))
        start_server "$mode" "$server" "$port"
        if ! wait_ready "$mode" "$port"; then echo "$server ($mode) not ready" >&2; stop_server; continue; fi
        for wl in "${WORKLOADS[@]}"; do
            name="${wl%%:*}"; method="$(echo "$wl" | cut -d: -f2)"; path="${wl##*:}"
            rps=$(drive_rps "$mode" "$port" "$name" "$method" "$path" "$CONN")
            printf '%-8s %-10s %-10s %12s req/s\n' "$mode" "$server" "$name" "$rps"
            echo "$mode $server $name $rps" >>"$RESULTS"
        done
        stop_server
    done
}

echo
echo "##### HTTP/1.1 cleartext (wrk), ${THREADS}t/${CONN}c/${DUR}s #####"
run_matrix h1 "${SERVER_LIST[@]}"
echo
echo "##### HTTP/2 over TLS (h2load, ${STREAMS} streams/conn) #####"
run_matrix h2 "${SERVER_LIST[@]}"

echo
echo "##### HTTP/3 (livery only, in-VM quic_h3) #####"
echo "=== livery (h3, ${DUR}s) ==="
ERL_LIBS="$BENCH_LIBS" erl -noshell -pa "$BENCH_PA" \
    -eval "livery_bench:run(#{protocol => h3, connections => $CONN, duration_ms => $((DUR * 1000)), warmup_ms => 500})" \
    -eval "halt()" 2>/dev/null | grep -E "throughput|latency p50|latency p99"

if [ "$SWEEP" = 1 ]; then
    echo
    echo "##### Concurrency sweep (tiny GET, HTTP/1.1, wrk) #####"
    for server in "${SERVER_LIST[@]}"; do
        start_server h1 "$server" $((PORT_BASE + 40))
        if wait_ready h1 $((PORT_BASE + 40)); then
            for c in 16 64 256 1024; do
                rps=$(drive_rps h1 $((PORT_BASE + 40)) tiny GET / "$c")
                printf '%-10s c=%-5s %12s req/s\n' "$server" "$c" "$rps"
            done
        fi
        stop_server
    done
fi

# Summary tables, one per protocol: rows = servers, columns = workloads.
echo
echo "##### Summary (req/s) #####"
awk -v sorder="$SERVERS_STR" '
{ rps[$1","$2","$3]=$4; servers[$2]=1; wl[$3]=1; modes[$1]=1 }
END {
    norder="tiny bytes1k bytes10k bytes100k echo form gzip post1m"; nw=split(norder, W, " ")
    ns=split(sorder, S, " ")
    morder="h1 h2"; nm=split(morder, M, " ")
    for (mi=1; mi<=nm; mi++) {
        m=M[mi]; if (!(m in modes)) continue
        printf "\n[%s]\n", (m=="h1" ? "HTTP/1.1" : "HTTP/2 over TLS")
        printf "%-11s", "server"
        for (wi=1; wi<=nw; wi++) printf "%11s", W[wi]
        printf "\n"
        for (si=1; si<=ns; si++) {
            s=S[si]; printf "%-11s", s
            for (wi=1; wi<=nw; wi++) { k=m","s","W[wi]; printf "%11s", (k in rps ? rps[k] : "-") }
            printf "\n"
        }
    }
}' "$RESULTS"
