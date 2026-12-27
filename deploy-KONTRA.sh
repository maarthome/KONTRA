#!/usr/bin/env bash
#
# deploy-KONTRA.sh - send the built KONTRA artifacts to the devices that can
# actually run them.
#
# Device table is carried in this script (see DEVICES below), not sourced from
# anywhere, so this file stands on its own.
#
# The Zynthian is the only device: it hosts CLAP, and gets KONTRA.clap.
# The pi-Stomp and the PiPedal host LV2 only and KONTRA has no LV2 target,
# so neither is a device here. The dev Pi 5 is the build machine.
#
# Run with -? for all options and the full path table.

set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$REPO_DIR"

REPO_NAME="KONTRA"
TARGET_PI5="aarch64-unknown-linux-gnu"
BUNDLE_DIR="target/bundles/$TARGET_PI5"
STANDALONE_BIN="target/$TARGET_PI5/release/kontra-standalone"

SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=6 -o StrictHostKeyChecking=accept-new)

# name|host|clap_dir|standalone_dir|formats
DEVICES=(
    "zynthian|root@zynthian.local|/usr/local/lib/clap|/usr/local/bin|clap,standalone"
)

# Devices deployed to when no device arguments are given.
DEFAULT_DEVICES="zynthian"

DRY_RUN=0
WANT_DEVICES=""
WANT_STANDALONE=0

START_TS=$(date +%s)
declare -a SKIPPED=()
declare -a DEPLOYED=()

# --- output helpers -----------------------------------------------------
if [ -t 1 ]; then
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'
    C_GREEN=$'\033[32m'; C_YELLOW=$'\033[33m'; C_RED=$'\033[31m'; C_BLUE=$'\033[36m'
else
    C_RESET=""; C_BOLD=""; C_GREEN=""; C_YELLOW=""; C_RED=""; C_BLUE=""
fi

step() { printf '\n%s==>%s %s%s%s\n' "$C_BLUE" "$C_RESET" "$C_BOLD" "$*" "$C_RESET"; }
info() { printf '    %s\n' "$*"; }
ok()   { printf '    %s[ok]%s %s\n' "$C_GREEN" "$C_RESET" "$*"; }
warn() { printf '    %s[skip]%s %s\n' "$C_YELLOW" "$C_RESET" "$*"; }
die()  { printf '\n%s[error]%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; exit 1; }

fmt_elapsed() {
    local s=$(( $(date +%s) - START_TS ))
    printf '%02d:%02d' $(( s / 60 )) $(( s % 60 ))
}

bar() {
    local done=$1 total=$2 width=30 pct filled
    pct=$(( total > 0 ? done * 100 / total : 0 ))
    filled=$(( pct * width / 100 ))
    printf '\r    [%s%s] %3d%%  %s' \
        "$(printf '%*s' "$filled" '' | tr ' ' '=')" \
        "$(printf '%*s' $(( width - filled )) '')" \
        "$pct" "$(fmt_elapsed)"
}

device_field() {
    local want="$1" field="$2" entry
    for entry in "${DEVICES[@]}"; do
        IFS='|' read -r name host clapd sad formats <<<"$entry"
        [ "$name" = "$want" ] || continue
        case "$field" in
            host) echo "$host" ;; clap) echo "$clapd" ;;
            standalone) echo "$sad" ;; formats) echo "$formats" ;;
        esac
        return 0
    done
    return 1
}

usage() {
    cat <<EOF
${C_BOLD}deploy-${REPO_NAME}.sh${C_RESET} - deploy KONTRA to the Pi devices

  Run with no arguments to deploy to the Zynthian, the only device that can
  run KONTRA. If it cannot be reached it is skipped and the script exits
  non-zero, so a failed deploy is never silent.

${C_BOLD}OPTIONS${C_RESET}
  -?, -h, --help    This help and the path table below.
  zynthian          Deploy to the Zynthian. This is the default and the
                    only device, so plain './deploy-${REPO_NAME}.sh' does it.
  --standalone      Also copy the standalone application.
  --dry-run         Show what would be copied, copy nothing.

${C_BOLD}WHAT GOES WHERE${C_RESET}

  ${C_BOLD}Zynthian${C_RESET} (root@zynthian.local)
    CLAP plugin      /usr/local/lib/clap/KONTRA.clap
    standalone app   /usr/local/bin/kontra-standalone
    (LV2 plugins on this device live in /zynthian/zynthian-plugins/lv2,
     but KONTRA produces no LV2 - nothing is written there.)

${C_BOLD}NOT DEVICES FOR THIS REPO${C_RESET}
  pi-Stomp (pistomp@pistomp.local) and PiPedal (pipedal@pipedal.local) both
  host LV2 only. KONTRA has no LV2 target, so nothing it builds would ever
  show up in MOD-UI or PiPedal. Add them to DEVICES above if that changes.

  The dev Pi 5 is the build machine, not a deploy target. Test locally
  straight out of target/bundles/${TARGET_PI5}/.

${C_BOLD}WHY NO LV2${C_RESET}
  moose removed its LV2 backend in 7.0.0; KONTRA pins moose 7.2.1. The old
  backend is not in the public moose mirror, and no CLAP-to-LV2 wrapper
  exists. LV2 here means writing one.

${C_BOLD}SEE ALSO${C_RESET}
  ./build-${REPO_NAME}.sh -?
EOF
}

# --- arguments ----------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        "-?"|-h|--help) usage; exit 0 ;;
        --standalone)   WANT_STANDALONE=1 ;;
        --dry-run)      DRY_RUN=1 ;;
        zynthian)        WANT_DEVICES="$WANT_DEVICES $1" ;;
        local)           die "the dev Pi 5 is not a deploy target - build output stays in target/" ;;
        pistomp|pipedal) die "$1 hosts LV2 only and KONTRA has no LV2 target - see -?" ;;
        *)              die "unknown option: $1  (try -?)" ;;
    esac
    shift
done

[ -n "$WANT_DEVICES" ] || WANT_DEVICES="$DEFAULT_DEVICES"

# --- artifacts ----------------------------------------------------------
step "$REPO_NAME deploy"
info "repo    $REPO_DIR"
info "branch  $(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo '?')"
info "targets$(printf ' %s' $WANT_DEVICES)"
[ "$DRY_RUN" -eq 1 ] && info "mode    DRY RUN - nothing will be copied"

CLAP_SRC="$BUNDLE_DIR/KONTRA.clap"
have_clap=0; have_standalone=0
[ -e "$CLAP_SRC" ] && have_clap=1
[ -x "$STANDALONE_BIN" ] && have_standalone=1

if [ "$have_clap" -eq 1 ]; then
    ok "CLAP bundle  $CLAP_SRC ($(du -sh "$CLAP_SRC" | awk '{print $1}'))"
else
    warn "no CLAP bundle at $CLAP_SRC - run ./build-$REPO_NAME.sh first"
fi
if [ "$WANT_STANDALONE" -eq 1 ]; then
    if [ "$have_standalone" -eq 1 ]; then
        ok "standalone   $STANDALONE_BIN ($(du -sh "$STANDALONE_BIN" | awk '{print $1}'))"
    else
        warn "no standalone at $STANDALONE_BIN - build with ./build-$REPO_NAME.sh --standalone"
    fi
fi

if [ "$have_clap" -eq 0 ] && { [ "$WANT_STANDALONE" -eq 0 ] || [ "$have_standalone" -eq 0 ]; }; then
    die "nothing to deploy"
fi

# --- helpers ------------------------------------------------------------
reachable() {
    local host="$1"
    [ "$host" = "-" ] && return 0
    ssh "${SSH_OPTS[@]}" "$host" true >/dev/null 2>&1
}

push_dir() {   # push_dir <host> <src-dir> <dest-dir>
    local host="$1" src="$2" dest="$3"
    if [ "$DRY_RUN" -eq 1 ]; then info "would copy $src -> ${host}:${dest}/"; return 0; fi
    local leaf; leaf="$(basename "$src")"
    [ -n "$leaf" ] && [ "$leaf" != "/" ] || { warn "refusing to deploy an empty bundle name"; return 1; }
    if [ "$host" = "-" ]; then
        mkdir -p "$dest"
        rm -rf "${dest:?}/${leaf:?}"
        cp -a "$src" "$dest/"
    else
        ssh "${SSH_OPTS[@]}" "$host" "mkdir -p '${dest:?}' && rm -rf '${dest:?}/${leaf:?}'"
        rsync -a -e "ssh ${SSH_OPTS[*]}" "$src" "$host:$dest/" 2>/dev/null \
            || scp -r -q "$src" "$host:$dest/"
    fi
}

push_file() {  # push_file <host> <src-file> <dest-dir>
    local host="$1" src="$2" dest="$3"
    if [ "$DRY_RUN" -eq 1 ]; then info "would copy $src -> ${host}:${dest}/"; return 0; fi
    if [ "$host" = "-" ]; then
        mkdir -p "$dest"; cp -a "$src" "$dest/"
    else
        ssh "${SSH_OPTS[@]}" "$host" "mkdir -p '$dest'"
        scp -q "$src" "$host:$dest/"
    fi
}

# --- deploy -------------------------------------------------------------
read -r -a device_list <<<"$WANT_DEVICES"
total=${#device_list[@]}
done_n=0

for dev in "${device_list[@]}"; do
    host="$(device_field "$dev" host)" || { warn "$dev: unknown device"; SKIPPED+=("$dev (unknown)"); continue; }
    formats="$(device_field "$dev" formats)"

    step "Device: $dev  ($( [ "$host" = "-" ] && echo "this machine" || echo "$host" ))"
    bar "$done_n" "$total"; printf '\n'

    if ! reachable "$host"; then
        warn "$dev: not reachable over ssh - carrying on"
        SKIPPED+=("$dev (unreachable)")
        done_n=$(( done_n + 1 ))
        continue
    fi

    pushed=0

    if [ "$have_clap" -eq 1 ] && [[ ",$formats," == *",clap,"* ]]; then
        clap_dir="$(device_field "$dev" clap)"
        if [ "$clap_dir" != "-" ]; then
            info "CLAP -> $clap_dir"
            if push_dir "$host" "$CLAP_SRC" "$clap_dir"; then
                ok "KONTRA.clap deployed"; pushed=1
            else
                warn "$dev: CLAP copy failed"; SKIPPED+=("$dev (clap copy failed)")
            fi
        fi
    elif [ "$have_clap" -eq 1 ]; then
        info "no CLAP host on this device - skipping the bundle"
    fi

    if [ "$WANT_STANDALONE" -eq 1 ] && [ "$have_standalone" -eq 1 ] \
       && [[ ",$formats," == *",standalone,"* ]]; then
        sa_dir="$(device_field "$dev" standalone)"
        info "standalone -> $sa_dir"
        if push_file "$host" "$STANDALONE_BIN" "$sa_dir"; then
            ok "kontra-standalone deployed"; pushed=1
        else
            warn "$dev: standalone copy failed"; SKIPPED+=("$dev (standalone copy failed)")
        fi
    fi

    if [ "$pushed" -eq 1 ]; then
        DEPLOYED+=("$dev")
    else
        warn "$dev: nothing this device can use was available"
        SKIPPED+=("$dev (nothing applicable)")
    fi

    done_n=$(( done_n + 1 ))
done

bar "$done_n" "$total"; printf '\n'

# --- report -------------------------------------------------------------
step "Summary  ($(fmt_elapsed))"
if [ ${#DEPLOYED[@]} -gt 0 ]; then
    for d in "${DEPLOYED[@]}"; do ok "deployed to $d"; done
else
    info "nothing was deployed"
fi

if [ ${#SKIPPED[@]} -gt 0 ]; then
    printf '\n'
    for s in "${SKIPPED[@]}"; do warn "$s"; done
    printf '\n%s%d device(s) skipped%s\n' "$C_YELLOW" "${#SKIPPED[@]}" "$C_RESET"
    exit 1
fi

printf '\n%sall devices done%s\n' "$C_GREEN" "$C_RESET"
