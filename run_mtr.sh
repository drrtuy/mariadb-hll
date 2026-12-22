#!/bin/bash

set -e
set -o pipefail

SCRIPT_LOCATION=$(dirname "$0")
source "$SCRIPT_LOCATION/utils.sh"

HLL_SOURCE_PATH=$(realpath "$SCRIPT_LOCATION")
MARIADB_PREFIX="/usr"
MTR_PATH=""
VARDIR="$HLL_SOURCE_PATH/build/mtr-var"
SUITE="type_hll"
SUITE_DIR="$HLL_SOURCE_PATH/mysql-test"

# ─── Defaults ───────────────────────────────────────────────────────────────────

TEST_NAME=""
RECORD=false
EXTERN=false
EXTERN_SOCKET=""
RUN_ALL=false
SKIP_DISABLED=false
PARALLEL=4
EXTRA_MTR_ARGS=()

# ─── Usage ──────────────────────────────────────────────────────────────────────

usage() {
    echo "Usage: $0 [options] [test_name]"
    echo ""
    echo "Modes:"
    echo "  <test_name>       Run a single test (without .test extension)"
    echo "  -a, --all         Run all tests in the suite"
    echo ""
    echo "Options:"
    echo "  --mariadb-prefix <dir>  MariaDB installation (default: $MARIADB_PREFIX)"
    echo "  --mtr-dir <dir>   Installed mariadb-test dir (default: <prefix>/share/mariadb/mariadb-test)"
    echo "  -r, --record      Record test result (update .result file)"
    echo "  -e, --extern      Use externally running MariaDB (auto-detects socket)"
    echo "  --socket <path>   Socket path for extern (default: auto-detect)"
    echo "  -s, --skip-dis    Skip disabled tests"
    echo "  -j <N>            Parallel threads (default: $PARALLEL)"
    echo "  -v, --verbose     Verbose MTR output"
    echo "  -d, --debug       Run test under debugger (--debug)"
    echo "  --force            Continue on failure (--force)"
    echo "  --retry=N          Retry failed tests N times"
    echo "  -h, --help        Show this help"
    echo ""
    echo "Examples:"
    echo "  $0 type_hll                     # run one test"
    echo "  $0 -r type_hll                  # run and record"
    echo "  $0 -a                           # run all tests"
    echo "  $0 -a -e                        # run all against extern server"
    echo "  $0 -e type_hll                  # single test against extern server"
    exit 0
}

# ─── Parse args ─────────────────────────────────────────────────────────────────

while [[ $# -gt 0 ]]; do
    case "$1" in
        --mariadb-prefix) MARIADB_PREFIX=$(realpath -m "$2"); shift 2 ;;
        --mtr-dir)      MTR_PATH=$(realpath -m "$2"); shift 2 ;;
        -a|--all)       RUN_ALL=true; shift ;;
        -r|--record)    RECORD=true; shift ;;
        -e|--extern)    EXTERN=true; shift ;;
        --socket)       EXTERN_SOCKET="$2"; shift 2 ;;
        -s|--skip-dis)  SKIP_DISABLED=true; shift ;;
        -j)             PARALLEL="$2"; shift 2 ;;
        -v|--verbose)   EXTRA_MTR_ARGS+=("--verbose"); shift ;;
        -d|--debug)     EXTRA_MTR_ARGS+=("--debug"); shift ;;
        --force)        EXTRA_MTR_ARGS+=("--force"); shift ;;
        --retry=*)      EXTRA_MTR_ARGS+=("$1"); shift ;;
        -h|--help)      usage ;;
        -*)             warn "Unknown option: $1"; usage ;;
        *)              TEST_NAME="$1"; shift ;;
    esac
done

# ─── Validate ───────────────────────────────────────────────────────────────────

MTR_PATH="${MTR_PATH:-$MARIADB_PREFIX/share/mariadb/mariadb-test}"
MTR="$MTR_PATH/mtr"
SUITE_PATH="plugin/type_hll/$SUITE"
INSTALLED_SUITE_DIR="$MTR_PATH/$SUITE_PATH"

if [[ ! -x "$MTR" ]]; then
    fail "MTR not found at $MTR. Install the MariaDB test package or pass --mtr-dir"
fi
if [[ ! -d "$INSTALLED_SUITE_DIR" ]]; then
    fail "Suite not installed at $INSTALLED_SUITE_DIR. Install first with build.sh"
fi

cp -rT "$SUITE_DIR/$SUITE" "$INSTALLED_SUITE_DIR"

if [[ "$RUN_ALL" == false && -z "$TEST_NAME" ]]; then
    mapfile -t available_tests < <(
        find "$SUITE_DIR/$SUITE" -maxdepth 1 -name "*.test" -printf "%f\n" | sed 's/\.test$//' | sort
    )
    if [[ ${#available_tests[@]} -eq 0 ]]; then
        fail "No tests found in $SUITE_DIR/$SUITE/"
    fi
    menu_choice "Select test to run:" available_tests
    TEST_NAME="$MENU_RESULT"
fi

# ─── Resolve extern early (affects parallel) ────────────────────────────────────

if [[ "$EXTERN" == true ]]; then
    if [[ -z "$EXTERN_SOCKET" ]]; then
        EXTERN_SOCKET=$(mariadb -BNe "SELECT @@socket" 2>/dev/null || echo "/run/mysqld/mysqld.sock")
    fi
    if [[ ! -S "$EXTERN_SOCKET" ]]; then
        fail "Socket not found: $EXTERN_SOCKET. Is MariaDB running?"
    fi
    PARALLEL=1
fi

# ─── Build MTR command ──────────────────────────────────────────────────────────

MTR_CMD=("perl" "$MTR"
    --suite="$SUITE_PATH"
    --parallel="$PARALLEL"
    --force
    --max-test-fail=0
    --vardir="$VARDIR"
)

if [[ "$RECORD" == true ]]; then
    MTR_CMD+=("--record")
fi

if [[ "$EXTERN" == true ]]; then
    MTR_CMD+=("--extern" "socket=$EXTERN_SOCKET")
fi

if [[ "$SKIP_DISABLED" == true ]]; then
    MTR_CMD+=("--skip-disabled")
fi

MTR_CMD+=("${EXTRA_MTR_ARGS[@]}")

if [[ "$RUN_ALL" == false && -n "$TEST_NAME" ]]; then
    TEST_NAME="${TEST_NAME%.test}"
    TEST_NAME="${TEST_NAME#"$SUITE".}"
    MTR_CMD+=("$TEST_NAME")
fi

# ─── Print summary ──────────────────────────────────────────────────────────────

header "HLL MTR Test Runner"
if [[ "$RUN_ALL" == true ]]; then
    info "Mode:       ${_CLR_YELLOW}all tests"
else
    info "Test:       ${_CLR_YELLOW}$TEST_NAME"
fi
if [[ "$RECORD" == true ]]; then
    warn "Recording:  ${_CLR_YELLOW}ON (will update .result files)"
fi
if [[ "$EXTERN" == true ]]; then
    info "Server:     ${_CLR_YELLOW}extern ($EXTERN_SOCKET)"
else
    info "Server:     ${_CLR_YELLOW}MTR-managed"
fi
info "Parallel:   ${_CLR_YELLOW}$PARALLEL"
info "Suite dir:  ${_CLR_YELLOW}$SUITE_DIR/$SUITE"
info "MTR dir:    ${_CLR_YELLOW}$MTR_PATH"
separator
echo ""

# ─── Run ────────────────────────────────────────────────────────────────────────

info "Running: ${_CLR_DARKGRAY}${MTR_CMD[*]}"
echo ""

set +e
cd "$MTR_PATH"
"${MTR_CMD[@]}"
rc=$?
set -e

if [[ "$RECORD" == true ]]; then
    cp "$INSTALLED_SUITE_DIR"/*.result "$SUITE_DIR/$SUITE/"
fi

echo ""
if [[ $rc -eq 0 ]]; then
    success "All tests passed"
else
    error "Tests failed (exit code $rc)"
    if [[ -d "$VARDIR/log" ]]; then
        info "Logs: ${_CLR_YELLOW}$VARDIR/log/"
    fi
    exit $rc
fi
