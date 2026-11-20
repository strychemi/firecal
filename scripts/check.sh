#!/usr/bin/env bash
# Local checks, run before opening a pull request. Nothing here uses the network except package
# installs, and no data leaves this machine.
#
#   1. web      type-check and build the frontend
#   2. api      build the Rust API
#   3. sample   run the whole pipeline on a small local sample (pipeline/tests/fixture, git-ignored),
#               compare the Rust API with the Python reference on it, and run the browser tests
#               (web/e2e) against the API serving the built app
#   4. full     the same comparison and browser tests on the full published data (data/gold)
#   5. global   the same on a small sample of the published global data (pipeline/tests/fixture_global, cut
#               from data/global/gold by make_sample.py; skipped without it)
#
# Usage: scripts/check.sh [--fresh-sample] [--quick]
#   --fresh-sample  rebuild the sample from data/
#   --quick         stages 1-3 only (mise run check:quick), for while working; run all five before merging
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
FIXTURE="$ROOT/pipeline/tests/fixture"
API="$ROOT/api/target/release/firecal-api"
FRESH=0
QUICK=0
for arg in "$@"; do
    case "$arg" in
        --fresh-sample) FRESH=1 ;;
        --quick) QUICK=1 ;;
        *) echo "Unknown option: $arg"; exit 2 ;;
    esac
done

step() { printf '\n\033[1m== %s\033[0m\n' "$1"; }
api_pid=""
stop_api() {  # always succeeds: a killed process's exit status must not trip `set -e`
    if [[ -n "$api_pid" ]]; then kill "$api_pid" 2>/dev/null || true; wait "$api_pid" 2>/dev/null || true; fi
    api_pid=""
}
trap stop_api EXIT

# A port no one is using, from the system. A fixed port let two check runs at once (two sessions)
# test each other's server: on macOS both could bind it, so the check below did not catch it.
free_port() { python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }

# Start the API on a free port for the data root in $1, serving the built app, and run the parity test
# and the browser tests against it.
against() {
    local root="$1" log
    PORT="$(free_port)"
    if curl -sf "http://127.0.0.1:$PORT/api/meta" > /dev/null; then
        echo "Something already answers on 127.0.0.1:$PORT; not testing it."
        exit 1
    fi
    log="$(mktemp)"
    FIRECAL_ROOT="$root" FIRECAL_WEB="$ROOT/web/build" FIRECAL_BIND="127.0.0.1:$PORT" "$API" > "$log" 2>&1 &
    api_pid=$!
    local ready=0
    for _ in $(seq 1 60); do
        kill -0 "$api_pid" 2>/dev/null || break  # exited, e.g. the port is taken
        curl -sf "http://127.0.0.1:$PORT/api/meta" > /dev/null && { ready=1; break; }
        sleep 1
    done
    # Fail unless the API answering is the one started here: another server already on $PORT would
    # otherwise be tested in its place.
    if [[ $ready == 0 ]] || ! kill -0 "$api_pid" 2>/dev/null; then
        echo "The API did not start on 127.0.0.1:$PORT (is the port in use?). Its log:"
        cat "$log"
        exit 1
    fi
    (cd "$ROOT/pipeline" && FIRECAL_ROOT="$root" uv run python tests/test_api_parity.py "http://127.0.0.1:$PORT" \
        | grep -v '^ok') || { cat "$log"; exit 1; }
    (cd "$ROOT/web" && FIRECAL_URL="http://127.0.0.1:$PORT" pnpm exec playwright test --reporter=dot) || { cat "$log"; exit 1; }
    stop_api
    rm -f "$log"
}

step "1/5 web: type-check and build"
(cd "$ROOT/web" && pnpm install --frozen-lockfile --silent && pnpm exec playwright install chromium > /dev/null \
    && pnpm check && pnpm build > /dev/null)

step "2/5 api: build and unit tests"
cargo build --release --locked --quiet --manifest-path "$ROOT/api/Cargo.toml"
cargo test --release --locked --quiet --manifest-path "$ROOT/api/Cargo.toml"

step "3/5 sample: pipeline, parity, browser tests"
if [[ $FRESH == 1 || ! -d "$FIXTURE/raw" ]]; then
    [[ -d "$ROOT/data/bronze" ]] || { echo "No data/bronze: build the full data first (README)."; exit 1; }
    (cd "$ROOT/pipeline" && uv run python -I tests/fixture/make_sample.py)
fi
rm -rf "$FIXTURE/out" && mkdir -p "$FIXTURE/out" && cp -r "$FIXTURE/raw/firms_api" "$FIXTURE/out/"
for s in ingest cells fit publish; do
    (cd "$ROOT/pipeline" && FIRECAL_ROOT="$FIXTURE" uv run python -m firecal_pipeline "$s" > /dev/null)
done
against "$FIXTURE"

if [[ $QUICK == 1 ]]; then
    printf '\n\033[1mQuick checks passed\033[0m (stages 4-5 skipped; run mise run check before merging).\n'
    exit 0
fi

step "4/5 full: parity and browser tests on the published data"
if [[ -f "$ROOT/data/gold/CURRENT" ]]; then
    against "$ROOT"
else
    echo "skipped: no data/gold yet"
fi

step "5/5 global: parity and browser tests on a sample of the global data"
if [[ -f "$ROOT/data/global/gold/CURRENT" ]]; then
    (cd "$ROOT/pipeline" && uv run python -I tests/fixture_global/make_sample.py)
    against "$ROOT/pipeline/tests/fixture_global"
else
    echo "skipped: no data/global/gold yet"
fi

printf '\n\033[1mAll checks passed.\033[0m\n'
