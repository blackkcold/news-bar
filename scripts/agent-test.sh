#!/usr/bin/env bash
set -euo pipefail

# Background checks for agents and CI. Nothing here launches a visible App
# window or touches the store of a running NewsBar: tests use TestIsolation and
# the launch probe runs with a prohibited activation policy.

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
cd "$PROJECT_DIR"

TIER="headless"
JSON=0
NO_BUILD=0

usage() {
    cat <<'TEXT'
Usage: scripts/agent-test.sh [--tier headless|search|render|launch|all] [--json] [--no-build]

  headless   Logic + parser + cache + controller tests and CLI checks.
             Opens no window. This is the default.
  search     The reader-search suite: QuickSearch, ReaderAutoSearch and the
             ReaderSearch class family, plus the related reader rail rendering
             and search provider tests. Windows stay off-screen and are never
             made key. No pre-build step is run; swift test builds itself.
  render     Reader/monitor snapshots plus the off-screen render-reader.
             Windows stay off-screen and are never made key.
  launch     Runs the packaged app entry through --launch-probe and proves the
             main actor is still schedulable while AppKit's run loop runs.
  all        Full swift test suite once, plus the headless CLI, render-reader
             and launch-probe checks (no repeated filtered XCTest groups).

  --json     Print one JSON report at the end.
  --no-build Skip the initial swift build and use .build/debug/NewsBar as is.

Exit code 0 means every step passed.
TEXT
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --tier)
            TIER="${2:-}"
            shift 2
            ;;
        --json)
            JSON=1
            shift
            ;;
        --no-build)
            NO_BUILD=1
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage
            exit 2
            ;;
    esac
done

case "$TIER" in
    headless|search|render|launch|all) ;;
    *)
        echo "Unknown tier: $TIER" >&2
        usage
        exit 2
        ;;
esac

# In --json mode stdout is reserved for the single final JSON document.
# Keep a duplicate of the original stdout on fd 3 and route all progress,
# warnings and failure tails to stderr.
if [[ "$JSON" -eq 1 ]]; then
    exec 3>&1
    exec 1>&2
fi

STAMP="$(date +%Y%m%d-%H%M%S)"
mkdir -p "$PROJECT_DIR/.build/agent-test"
LOG_DIR="$(mktemp -d "$PROJECT_DIR/.build/agent-test/${STAMP}-XXXXXX")"
STEPS_FILE="$LOG_DIR/steps.tsv"
BIN="$PROJECT_DIR/.build/debug/NewsBar"
AGENT_BIN="$PROJECT_DIR/.build/debug/NewsBarAgent"
FIXTURE="$PROJECT_DIR/Tests/NewsBarHeadlessTests/Fixtures/reader.json"
: > "$STEPS_FILE"

# Isolate any agent queue. The v3.4.1 app no longer exposes --agent; the
# variable stays so the v3.4.2 agent executable inherits the same convention.
export NEWSBAR_AGENT_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/newsbar-agent.XXXXXX")"
export NEWSBAR_TEST_HEADLESS=1
trap 'rm -rf "$NEWSBAR_AGENT_ROOT"' EXIT

RUNNING="$(pgrep -x NewsBar 2>/dev/null | wc -l | tr -d ' ' || true)"
echo "NewsBar instances running: $RUNNING (left untouched)"

FAILED=0

record_step() {
    local name="$1"
    local status="$2"
    local tests="$3"
    local log="$4"

    printf '%s\t%d\t%s\t%s\n' "$name" "$status" "$tests" "$log" >>"$STEPS_FILE"

    if [[ "$status" -ne 0 ]]; then
        FAILED=1
        echo "  ✗ exit $status"
        tail -25 "$log"
    else
        if [[ -n "$tests" ]]; then
            echo "  ✓ $tests tests"
        else
            echo "  ✓"
        fi
    fi
}

run_step() {
    local name="$1"
    shift
    local log="$LOG_DIR/$name.log"
    local status=0
    local tests=""

    echo "▶ $name"
    "$@" >"$log" 2>&1 || status=$?
    tests="$(grep -Eo 'Executed [0-9]+ tests?' "$log" | tail -1 | grep -Eo '[0-9]+' || true)"
    record_step "$name" "$status" "$tests" "$log"
}

run_test_step() {
    local name="$1"
    shift
    local log="$LOG_DIR/$name.log"
    local status=0
    local tests=""

    echo "▶ $name"
    "$@" >"$log" 2>&1 || status=$?
    tests="$(grep -Eo 'Executed [0-9]+ tests?' "$log" | tail -1 | grep -Eo '[0-9]+' || true)"
    if [[ "$status" -eq 0 && ( -z "$tests" || "$tests" -eq 0 ) ]]; then
        echo "No XCTest cases executed: the filter matched nothing or the runner emitted no test summary." >>"$log"
        status=1
    fi
    record_step "$name" "$status" "$tests" "$log"
}

BUILD_FAILED=0
if [[ "$TIER" != "search" && "$NO_BUILD" -eq 0 ]]; then
    run_step build swift build
    if [[ "$FAILED" -ne 0 ]]; then
        BUILD_FAILED=1
        echo "Build failed; skipping remaining steps so stale binaries cannot produce cascading failures." >&2
    fi
fi

HEADLESS_FILTER='AgentHeadlessTests|WeiboCommentControllerTests|WeiboCommentCacheTests|WeiboCommentParserTests|FollowingFeedModelTests|WeiboCommentServiceTests'
SEARCH_FILTER='QuickSearch|ReaderAutoSearch|ReaderSearch|ReaderAuxiliaryRailRenderingTests|SearchFailoverTests|ManualSearchGatewayTests|AISearchTests'
RENDER_FILTER='FollowingReaderRenderingTests|WeiboMonitorRenderingTests'

if [[ "$BUILD_FAILED" -eq 0 ]]; then

if [[ "$TIER" == "search" ]]; then
    # Everything the reader search touches: ranking, web relevance, the
    # auto-search session budget, the ReaderSearch class family and the real
    # NSSearchField input path. swift test builds its own targets.
    run_test_step search-tests swift test --filter "$SEARCH_FILTER"
fi

if [[ "$TIER" == "headless" || "$TIER" == "all" ]]; then
    if [[ "$TIER" == "headless" ]]; then
        run_test_step headless-tests swift test --filter "$HEADLESS_FILTER"
    fi
    run_step agent-check "$AGENT_BIN" check
    run_step agent-store-summary "$AGENT_BIN" store-summary
    run_step agent-doctor "$AGENT_BIN" doctor
    run_step agent-reader-tabs "$AGENT_BIN" reader-tabs
    run_step recommend-cli bash scripts/check-recommend-cli.sh
fi

if [[ "$TIER" == "render" || "$TIER" == "all" ]]; then
    if [[ "$TIER" == "render" ]]; then
        run_test_step render-tests swift test --filter "$RENDER_FILTER"
    fi
    run_step render-modern "$AGENT_BIN" render-reader "$FIXTURE" \
        --out "$LOG_DIR/reader-modern-zh.png"
    run_step render-retro "$AGENT_BIN" render-reader "$FIXTURE" \
        --theme retroEditorial --out "$LOG_DIR/reader-retro-zh.png"
    run_step render-narrow "$AGENT_BIN" render-reader "$FIXTURE" \
        --width 579 --height 860 --out "$LOG_DIR/reader-960-modern-zh.png"
fi

if [[ "$TIER" == "launch" || "$TIER" == "all" ]]; then
    # 45s covers a cold debug launch; the alarm remains active across exec.
    run_step launch-probe \
        perl -e 'alarm 45; exec @ARGV' -- \
        "$BIN" --launch-probe "$LOG_DIR/launch-probe.json"
    run_step launch-probe-assert \
        bash scripts/check-launch-probe.sh "$LOG_DIR/launch-probe.json"
fi

if [[ "$TIER" == "all" ]]; then
    run_test_step full-tests swift test
fi

fi

if [[ "$JSON" -eq 1 ]]; then
    python3 - "$TIER" "$FAILED" "$RUNNING" "$STEPS_FILE" "$LOG_DIR" <<'PY' >&3
import json
import sys

tier, failed, running, steps_path, log_dir = sys.argv[1:6]
steps = []
with open(steps_path, encoding="utf-8") as handle:
    for line in handle:
        name, exit_code, tests, log = line.rstrip("\n").split("\t")
        steps.append({
            "name": name,
            "exit": int(exit_code),
            "tests": int(tests) if tests else None,
            "log": log,
        })
print(json.dumps({
    "tier": tier,
    "ok": failed == "0",
    "runningInstances": int(running),
    "logDirectory": log_dir,
    "steps": steps,
}, indent=2))
PY
else
    echo
    echo "Tier: $TIER"
    echo "Logs: $LOG_DIR"
    if [[ "$FAILED" -eq 0 ]]; then
        echo "Result: PASS"
    else
        echo "Result: FAIL"
    fi
fi

exit "$FAILED"
