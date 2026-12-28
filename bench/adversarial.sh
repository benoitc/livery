#!/usr/bin/env bash
#
# Out-of-process adversarial benchmark runner for Livery.
#
# Boots `livery_adversarial:serve/3` in one BEAM VM, samples OS RSS via
# `ps`, and drives all adversarial scenarios from a second BEAM VM via
# `livery_adversarial:run_external/1`. Saves structured JSON (or term)
# stats cleanly without touching the git working tree, prints a unified
# summary table, and exits non-zero if any scenario fails (or regresses
# against BASELINE when provided).
#
# Usage:
#   bench/adversarial.sh                               # h1 + h2, 3s each
#   PROTO=h1 DUR=2 bench/adversarial.sh
#   PROTO=h2 SCENARIO=malformed_flood bench/adversarial.sh
#   OUT=/tmp/adv_baseline.json bench/adversarial.sh
#   BASELINE=/tmp/adv_baseline.json bench/adversarial.sh

set -euo pipefail
cd "$(dirname "$0")/.."

PROTO="${PROTO:-all}"
DUR="${DUR:-3}"
SCENARIO="${SCENARIO:-all}"
GOOD_CONNS="${GOOD_CONNS:-16}"
OUT="${OUT:-/tmp/livery_adversarial_$(date -u +%Y%m%dT%H%M%SZ).json}"
BASELINE="${BASELINE:-}"

for tool in erl rebar3 ps; do
    command -v "$tool" >/dev/null 2>&1 || { echo "missing required tool: $tool" >&2; exit 1; }
done

case "$PROTO" in
    all) PROTOS=(h1 h2) ;;
    h1|h2|h2tls) PROTOS=("$PROTO") ;;
    *)
        echo "invalid PROTO=$PROTO (expected h1, h2, h2tls, or all)" >&2
        exit 2
        ;;
esac

echo "Compiling bench profile..."
rebar3 as bench compile >/dev/null
BENCH_LIBS="$PWD/_build/bench/lib"
BENCH_PA="$BENCH_LIBS/livery/bench"

TMP="$(mktemp -d)"
SERVER_PID=""

cleanup() {
    if [ -n "${SERVER_PID:-}" ]; then
        kill "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
        SERVER_PID=""
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT

start_server() { # proto
    local proto="$1"
    local log="$TMP/server_${proto}.log"
    : >"$log"
    ERL_LIBS="$BENCH_LIBS" erl -noshell -pa "$BENCH_PA" \
        -eval "livery_adversarial:serve(${proto}, 0, 0)" >"$log" 2>&1 &
    SERVER_PID=$!
    for _ in $(seq 1 100); do
        if grep -q "^READY " "$log" 2>/dev/null; then
            return 0
        fi
        if ! kill -0 "$SERVER_PID" 2>/dev/null; then
            echo "server ($proto) exited early:" >&2
            cat "$log" >&2
            return 1
        fi
        sleep 0.1
    done
    echo "server ($proto) timed out waiting for READY:" >&2
    cat "$log" >&2
    return 1
}

stop_server() {
    if [ -n "${SERVER_PID:-}" ]; then
        kill "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
        SERVER_PID=""
    fi
}

DUR_MS=$((DUR * 1000))
PROTO_FILES=()

for p in "${PROTOS[@]}"; do
    echo "Starting external $p server (scenario=$SCENARIO, dur=${DUR}s)..."
    start_server "$p"
    read -r _tag _rproto PORT CTRL_PORT OS_PID < <(grep -m1 "^READY " "$TMP/server_${p}.log")
    PROTO_OUT="$TMP/result_${p}.term"
    echo "Driving $p scenarios against 127.0.0.1:$PORT (ctrl=$CTRL_PORT, pid=$OS_PID)..."
    ERL_LIBS="$BENCH_LIBS" erl -noshell -pa "$BENCH_PA" \
        -eval "
            _ = livery_adversarial:run_external(#{
                protocol => ${p},
                host => \"127.0.0.1\",
                port => ${PORT},
                control_port => ${CTRL_PORT},
                server_os_pid => \"${OS_PID}\",
                scenario => ${SCENARIO},
                duration_ms => ${DUR_MS},
                good_connections => ${GOOD_CONNS},
                quiet => true,
                out => \"${PROTO_OUT}\"
            }),
            halt(0).
        "
    PROTO_FILES+=("$PROTO_OUT")
    stop_server
done

# Build Erlang list literal of per-protocol result files.
ERL_LIST="["
for idx in "${!PROTO_FILES[@]}"; do
    [ "$idx" -gt 0 ] && ERL_LIST+=", "
    ERL_LIST+="\"${PROTO_FILES[$idx]}\""
done
ERL_LIST+="]"

ERL_LIBS="$BENCH_LIBS" erl -noshell -pa "$BENCH_PA" \
    -eval "
        {ok, Merged} = livery_adversarial:merge_files(${ERL_LIST}, \"${OUT}\"),
        livery_adversarial:report(Merged),
        io:format(\"Saved stats: ~s~n\", [\"${OUT}\"]),
        Verdict = maps:get(verdict, maps:get(summary, Merged)),
        BaselinePath = \"${BASELINE}\",
        CmpOk =
            case BaselinePath of
                \"\" ->
                    true;
                _ ->
                    Cmp = livery_adversarial:compare(BaselinePath, Merged),
                    livery_adversarial:report(Cmp),
                    element(1, Cmp) =:= ok
            end,
        case Verdict =:= pass andalso CmpOk of
            true -> halt(0);
            false -> halt(1)
        end.
    "
