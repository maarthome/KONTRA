#!/usr/bin/env bash
#
# build-KONTRA.sh - build KONTRA plugin bundles for the Raspberry Pi 5 (aarch64).
#
# KONTRA is a Rust workspace on the moose framework. The plugin bundles are
# produced by cargo-moose, which is installed from the moose revision pinned
# in Cargo.lock, so the build always matches the locked framework.
#
# Formats: clap, vst3, standalone.  There is NO LV2 target: moose dropped its
# LV2 backend in 7.0.0 and KONTRA pins 7.2.1.  See -? for what that means for
# each device.
#
# Run with -? for all options.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_DIR"

REPO_NAME="KONTRA"
TARGET_PI5="aarch64-unknown-linux-gnu"
STATE_DIR="$REPO_DIR/.build-state"
LOG_DIR="$REPO_DIR/build-logs"

# --- defaults -----------------------------------------------------------
JOBS="${JOBS:-4}"          # JOBS=2 if the linker gets OOM-killed on a 4GB Pi
LTO="${LTO:-off}"          # off keeps peak memory down; thin matches upstream release
FORMATS="clap"
DO_CLEAN=0
DO_STANDALONE=0
SKIP_TOOL_CHECK=0

START_TS=$(date +%s)

# --- output helpers -----------------------------------------------------
if [ -t 1 ]; then
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'
    C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'; C_BLUE=$'\033[36m'
else
    C_RESET=""; C_BOLD=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_BLUE=""
fi

step()  { printf '\n%s==>%s %s%s%s\n' "$C_BLUE" "$C_RESET" "$C_BOLD" "$*" "$C_RESET"; }
info()  { printf '    %s\n' "$*"; }
ok()    { printf '    %s[ok]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn()  { printf '    %s[warn]%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
die()   { printf '\n%s[error]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

fmt_elapsed() {
    local s=$(( $(date +%s) - START_TS ))
    printf '%02d:%02d:%02d' $(( s / 3600 )) $(( (s % 3600) / 60 )) $(( s % 60 ))
}

# Progress bar driven by the number of crates cargo reports as compiled.
# The total is learned from the previous successful run and cached, so the
# first build of a given format shows a count and later ones show a percentage.
progress_bar() {
    local done=$1 total=$2 width=40 pct filled bar
    if [ "$total" -gt 0 ]; then
        pct=$(( done * 100 / total ))
        [ "$pct" -gt 100 ] && pct=100
    else
        pct=0
    fi
    filled=$(( pct * width / 100 ))
    bar="$(printf '%*s' "$filled" '' | tr ' ' '=')$(printf '%*s' $(( width - filled )) '')"
    if [ "$total" -gt 0 ]; then
        printf '\r    [%s] %3d%%  %d/%d crates  %s' "$bar" "$pct" "$done" "$total" "$(fmt_elapsed)"
    else
        printf '\r    [%s] %d crates  %s' "$bar" "$done" "$(fmt_elapsed)"
    fi
}

# run_tracked <state-key> <logfile> <command...>
# Streams the command's output to the log, shows a progress bar on the way,
# and prints the tail of the log if it fails.
run_tracked() {
    local key="$1" log="$2"; shift 2
    local total_file="$STATE_DIR/$key.total"
    local total=0 done=0 status_file line

    mkdir -p "$STATE_DIR" "$(dirname "$log")"
    [ -r "$total_file" ] && total=$(cat "$total_file" 2>/dev/null || echo 0)
    [[ "$total" =~ ^[0-9]+$ ]] || total=0

    status_file="$(mktemp)"
    info "logging to ${log/#$REPO_DIR\//}"
    progress_bar 0 "$total"

    # errexit must be off across this pipeline: if the command fails, the
    # left-hand subshell would otherwise abort before writing its status and
    # the whole script would die here without reporting anything.
    local had_errexit=0
    case $- in *e*) had_errexit=1 ;; esac
    set +e
    {
        "$@" 2>&1
        echo "__BUILD_EXIT:$?" >"$status_file"
    } | while IFS= read -r line; do
            printf '%s\n' "$line" >>"$log"
            case "${line#"${line%%[![:space:]]*}"}" in
                Compiling\ *|Building\ *|Fresh\ *|Installing\ *)
                    done=$(( done + 1 ))
                    progress_bar "$done" "$total"
                    echo "$done" >"$STATE_DIR/$key.running"
                    ;;
            esac
        done
    [ "$had_errexit" -eq 1 ] && set -e

    local exit_code=1
    if [ -r "$status_file" ]; then
        exit_code="$(sed -n 's/^__BUILD_EXIT:\([0-9]*\)$/\1/p' "$status_file" | tail -1)"
        [ -n "$exit_code" ] || exit_code=1
    fi
    rm -f "$status_file"

    printf '\n'
    if [ "$exit_code" -ne 0 ]; then
        warn "last 25 lines of $log:"
        tail -25 "$log" | sed 's/^/      /'
        die "$key failed (exit $exit_code) - full log: $log"
    fi

    [ -r "$STATE_DIR/$key.running" ] && mv "$STATE_DIR/$key.running" "$total_file"
    return 0
}

usage() {
    cat <<EOF
${C_BOLD}build-KONTRA.sh${C_RESET} - build KONTRA bundles for the Raspberry Pi 5 (aarch64)

  Run with no arguments to build the CLAP bundle for the Pi 5.

${C_BOLD}OPTIONS${C_RESET}
  -?, -h, --help      This help.
  --clap              Build the CLAP bundle. (default)
  --vst3              Build the VST3 bundle as well.
  --all               Build CLAP and VST3.
  --standalone        Also build the standalone JACK/ALSA application.
  --clean             Remove target/bundles and the cached progress totals
                      before building. Does not wipe the whole target dir.
  --jobs N            Parallel cargo jobs. Same as JOBS=N.
  --skip-tool-check   Do not verify/install cargo-moose. Faster on repeat runs.

${C_BOLD}ENVIRONMENT${C_RESET}
  JOBS=N              Parallel jobs (default ${JOBS}). Use JOBS=2 if the linker
                      is OOM-killed; this Pi has 4GB and the plugin links big.
  LTO=off|thin|fat    Link-time optimisation (default ${LTO}). 'off' builds
                      fastest and lightest; 'thin' matches upstream releases.

${C_BOLD}OUTPUT${C_RESET}
  target/bundles/${TARGET_PI5}/KONTRA.clap
  target/bundles/${TARGET_PI5}/KONTRA.vst3
  target/${TARGET_PI5}/release/kontra-standalone

${C_BOLD}PI 4${C_RESET}
  Not supported by this repo. The Pi 4 device here is the PiPedal, which
  hosts LV2 only, and KONTRA has no LV2 target - moose removed its LV2
  backend in 7.0.0 and KONTRA pins 7.2.1. Nothing this script builds will
  load there. See deploy-${REPO_NAME}.sh -? for the per-device picture.

${C_BOLD}NOTES${C_RESET}
  The 'compat' feature carries the Kontakt/UVI format crates and stays on;
  without it you get the plugin shell with no library loading.
EOF
}

# --- arguments ----------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        "-?"|-h|--help)     usage; exit 0 ;;
        --clap)             FORMATS="clap" ;;
        --vst3)             FORMATS="clap vst3" ;;
        --all)              FORMATS="clap vst3" ;;
        --standalone)       DO_STANDALONE=1 ;;
        --clean)            DO_CLEAN=1 ;;
        --jobs)             shift; [ $# -gt 0 ] || die "--jobs needs a number"; JOBS="$1" ;;
        --jobs=*)           JOBS="${1#*=}" ;;
        --skip-tool-check)  SKIP_TOOL_CHECK=1 ;;
        --pi4)              die "KONTRA has no Pi 4 target - see -? (PiPedal is LV2-only)" ;;
        *)                  die "unknown option: $1  (try -?)" ;;
    esac
    shift
done

[[ "$JOBS" =~ ^[0-9]+$ ]] || die "JOBS must be a number, got '$JOBS'"
case "$LTO" in off|thin|fat|true|false) ;; *) die "LTO must be off, thin or fat" ;; esac

# --- preflight ----------------------------------------------------------
step "KONTRA build - Raspberry Pi 5 ($TARGET_PI5)"
info "repo      $REPO_DIR"
info "branch    $(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
info "commit    $(git rev-parse --short HEAD 2>/dev/null || echo '?')"
info "formats   $FORMATS$( [ "$DO_STANDALONE" -eq 1 ] && echo ' + standalone')"
info "jobs      $JOBS"
info "lto       $LTO"

[ "$(uname -m)" = "aarch64" ] || warn "host is $(uname -m), not aarch64 - this script builds natively for the Pi 5"
command -v cargo >/dev/null || die "cargo not found - install rustup and a toolchain first"
info "rustc     $(rustc --version 2>/dev/null | awk '{print $2}')"

avail_mb=$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
swap_mb=$(awk '/SwapTotal/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)
info "memory    ${avail_mb}MB available, ${swap_mb}MB swap"
if [ "$avail_mb" -lt 1500 ] && [ "$JOBS" -gt 2 ]; then
    warn "under 1.5GB available with JOBS=$JOBS - consider JOBS=2 if the link is killed"
fi

if [ "$DO_CLEAN" -eq 1 ]; then
    step "Cleaning bundles and cached totals"
    rm -rf "target/bundles" "$STATE_DIR"
    ok "removed target/bundles and $(basename "$STATE_DIR")"
fi

# --- cargo-moose --------------------------------------------------------
if [ "$SKIP_TOOL_CHECK" -eq 0 ]; then
    step "cargo-moose (from the revision locked in Cargo.lock)"
    MOOSE_REV="$(python3 .github/scripts/locked_moose_revision.py Cargo.lock)"
    [ -n "$MOOSE_REV" ] || die "could not read the moose revision from Cargo.lock"
    info "moose revision $MOOSE_REV"

    need_install=1
    if command -v cargo-moose >/dev/null && [ -r "$STATE_DIR/moose.rev" ]; then
        [ "$(cat "$STATE_DIR/moose.rev")" = "$MOOSE_REV" ] && need_install=0
    fi

    if [ "$need_install" -eq 1 ]; then
        info "installing cargo-moose - this takes a few minutes the first time"
        run_tracked "cargo-moose" "$LOG_DIR/cargo-moose.log" \
            cargo install --locked --git https://github.com/Matari-Audio/moose \
                          --rev "$MOOSE_REV" cargo-moose
        mkdir -p "$STATE_DIR"
        echo "$MOOSE_REV" >"$STATE_DIR/moose.rev"
        ok "cargo-moose installed"
    else
        ok "cargo-moose already matches the locked revision"
    fi
else
    command -v cargo-moose >/dev/null || die "cargo-moose not found and --skip-tool-check was given"
fi

# --- build --------------------------------------------------------------
moose_flags=()
for f in $FORMATS; do moose_flags+=( "--$f" ); done

# cargo-moose rejects any flag it does not know, and it has no --jobs.
# Parallelism and LTO therefore go through the environment, which it passes
# down to the cargo it invokes.
export CARGO_BUILD_JOBS="$JOBS"
export CARGO_PROFILE_RELEASE_LTO="$LTO"

step "Building bundles: $FORMATS"
info "this is the long part - several hundred crates on first run"
run_tracked "bundles-$(echo "$FORMATS" | tr ' ' '-')" "$LOG_DIR/bundles.log" \
    cargo moose build "${moose_flags[@]}" \
        -p kontra-plugin \
        --target "$TARGET_PI5" \
        --target-cpu baseline
ok "bundles built"

if [ "$DO_STANDALONE" -eq 1 ]; then
    step "Building standalone application"
    run_tracked "standalone" "$LOG_DIR/standalone.log" \
        cargo build --release --locked \
            -p kontra-plugin --features standalone --bin kontra-standalone \
            --target "$TARGET_PI5"
    ok "standalone built"
fi

# --- report -------------------------------------------------------------
step "Artifacts"
found=0
bundle_dir="target/bundles/$TARGET_PI5"
if [ -d "$bundle_dir" ]; then
    while IFS= read -r art; do
        printf '    %s%-44s%s %s\n' "$C_GREEN" "${art#./}" "$C_RESET" \
            "$(du -sh "$art" 2>/dev/null | awk '{print $1}')"
        found=1
    done < <(find "$bundle_dir" -maxdepth 1 -name '*.clap' -o -maxdepth 1 -name '*.vst3' | sort)
fi
sa="target/$TARGET_PI5/release/kontra-standalone"
if [ -x "$sa" ]; then
    printf '    %s%-44s%s %s\n' "$C_GREEN" "$sa" "$C_RESET" "$(du -sh "$sa" | awk '{print $1}')"
    found=1
fi
[ "$found" -eq 1 ] || warn "no artifacts found - check $LOG_DIR"

step "Done in $(fmt_elapsed)"
info "deploy with: ./deploy-$REPO_NAME.sh        (-? for devices and paths)"
