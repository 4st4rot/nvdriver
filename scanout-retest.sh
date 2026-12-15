#!/usr/bin/env bash
# scanout-retest.sh - one display gate for the nvidia_rs clean-room driver.
#
# What it answers: on this tree, with the driver that is loaded right now, does
# an atomic modeset plus a run of page flips complete on a real connector? The
# oracle and validate_all tests cover RM/UVM controls; they cannot tell whether
# KMS puts pixels out, so this gate is the missing per-tree evidence.
#
# The gate never loads, unloads or rebinds a module, stops no service, kills no
# process and writes no host configuration. It takes over scanout on the chosen
# card for the duration of the flip stage, so run it after whatever owned the
# display was stopped, and expect a blank screen until that owner repaints.
#
# The verdict is deliberately narrow. Flips are confirmed by the driver's
# page-flip events, not by reading the display engine back, so a pass means
# "the driver completed the flips". A connector the driver fabricated because
# no physical output was found is reported as pass-virtual-only: it exercises
# the KMS path but never reaches a display engine. A commit the driver rejects
# while still delivering the event, which the shipped driver only logs as a
# rate-limited warning, is invisible here; that is a driver bug, not a gate
# result, and this script never claims more than it saw.
#
# Exit codes:
#   0  probe and flip stage passed with a complete kernel log window
#   1  a verdict failed, or the log window could not back a pass
#   2  usage or host tooling problem
#   3  no card owned by the expected driver
#   4  probe failed (no connected connector with modes)
#   5  the helpers could not be built

set -uo pipefail
umask 077

PROG=${0##*/}
REPO_DIR=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
TOOLS_DIR=$REPO_DIR/tools

CARD=""
EXPECT_DRIVER=nvidia_rs
CONNECTOR=""
FRAMES=120
HOLD_MS=5000
PROBE_ONLY=0
FORCE=0
WORK=""
WORK_EXPLICIT=0
CC=${CC:-cc}

usage() {
  cat <<EOF
usage: $PROG [options]

  --card PATH          DRM node to test (default: the card owned by --expect-driver)
  --expect-driver NAME driver the card must belong to (default: $EXPECT_DRIVER)
  --connector NAME     connector to drive, e.g. DP-1 (default: first connected one)
  --frames N           page flips to issue (default: $FRAMES)
  --hold-ms N          keep the test pattern up after the flips (default: $HOLD_MS)
  --probe-only         read-only connector and display-mask probe, no modeset
  --work DIR           absolute, empty or missing directory for the helpers and
                       logs; must be private and exec-capable
                       (default: \${XDG_CACHE_HOME:-\$HOME/.cache}/nvdriver/scanout-gate/run.<random>)
  --force              run even when other processes hold the card open
  -h, --help           this text

Verdict lines go to stdout and to <work>/verdict.txt; the helpers, the raw
stage output and the kernel log window stay in <work>.
EOF
}

die() {
  local code=$1
  shift
  printf '%s: %s\n' "$PROG" "$*" >&2
  exit "$code"
}

while [ $# -gt 0 ]; do
  case $1 in
    --card) [ $# -ge 2 ] || die 2 "--card needs a value"; CARD=$2; shift 2 ;;
    --expect-driver) [ $# -ge 2 ] || die 2 "--expect-driver needs a value"; EXPECT_DRIVER=$2; shift 2 ;;
    --connector) [ $# -ge 2 ] || die 2 "--connector needs a value"; CONNECTOR=$2; shift 2 ;;
    --frames) [ $# -ge 2 ] || die 2 "--frames needs a value"; FRAMES=$2; shift 2 ;;
    --hold-ms) [ $# -ge 2 ] || die 2 "--hold-ms needs a value"; HOLD_MS=$2; shift 2 ;;
    --work) [ $# -ge 2 ] || die 2 "--work needs a value"; WORK=$2; WORK_EXPLICIT=1; shift 2 ;;
    --probe-only) PROBE_ONLY=1; shift ;;
    --force) FORCE=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage >&2; die 2 "unknown argument: $1" ;;
  esac
done

case $FRAMES in ''|*[!0-9]*) die 2 "--frames must be a number" ;; esac
case $HOLD_MS in ''|*[!0-9]*) die 2 "--hold-ms must be a number" ;; esac

# --- work directory -------------------------------------------------------
#
# The helpers are executed from here, so the directory must be canonical (no
# symlink in the path we exec through), owned by us, not writable by anybody
# else, and on a filesystem that allows execution. tmpfs mounted noexec is a
# real configuration, and a silent failure there looks like a broken build.
prepare_work_dir() {
  local dir=$1 owner mode comp prefix rest base

  if [ "$WORK_EXPLICIT" -eq 1 ]; then
    # An explicit path is caller input, so resolve it without trusting any
    # symlink component. The owner/mode check below runs on the canonical
    # directory, and a symlink to a root-owned 0755 directory such as /etc
    # would pass it while sending verdict.txt and build.log somewhere else.
    case $dir in
      /*) ;;
      *) die 2 "--work must be an absolute path: $dir" ;;
    esac
    prefix=
    rest=${dir#/}
    while [ -n "$rest" ]; do
      comp=${rest%%/*}
      rest=${rest#*/}
      case $comp in
        ''|.) continue ;;
        ..) die 2 "--work must not contain .. components: $dir" ;;
      esac
      prefix=$prefix/$comp
      [ -L "$prefix" ] && die 2 "--work path contains a symlink: $prefix"
      [ -e "$prefix" ] || break
    done
    if [ -e "$dir" ]; then
      [ -d "$dir" ] || die 2 "--work is not a directory: $dir"
      [ -z "$(ls -A -- "$dir")" ] || die 2 "--work must be empty: $dir"
      chmod 700 -- "$dir" || die 2 "cannot make $dir private"
    else
      mkdir -m 700 -- "$dir" || die 2 "cannot create work directory: $dir"
    fi
  else
    base=${XDG_CACHE_HOME:-$HOME/.cache}/nvdriver/scanout-gate
    mkdir -p -m 700 -- "$base" || die 2 "cannot create $base"
    dir=$(mktemp -d -- "$base/run.XXXXXX") ||
      die 2 "cannot create a work directory under $base"
  fi

  WORK=$(cd -P -- "$dir" && pwd -P) || die 2 "cannot enter work directory: $dir"
  owner=$(stat -c %u -- "$WORK") || die 2 "cannot stat $WORK"
  [ "$owner" = "$(id -u)" ] ||
    die 2 "$WORK is owned by uid $owner, not by $(id -u); refusing to exec helpers from it"
  mode=$(stat -c %a -- "$WORK") || die 2 "cannot stat $WORK"
  if (( 0$mode & 022 )); then
    die 2 "$WORK is writable by group or others (mode $mode); refusing to exec helpers from it"
  fi
  printf '#!/bin/sh\nexit 0\n' >"$WORK/.exec-probe" || die 2 "cannot write in $WORK"
  chmod +x -- "$WORK/.exec-probe" || die 2 "cannot chmod in $WORK"
  "$WORK/.exec-probe" 2>/dev/null || die 2 "$WORK cannot execute files (noexec mount?)"
  rm -f -- "$WORK/.exec-probe"
  VERDICT_FILE=$WORK/verdict.txt
  : >"$VERDICT_FILE" || die 2 "cannot write $VERDICT_FILE"
}

say() {
  printf '%s\n' "$*" | tee -a "$VERDICT_FILE"
}

note() {
  printf '%s: %s\n' "$PROG" "$*" >&2
}

prepare_work_dir "${WORK:-}"

# --- card selection -------------------------------------------------------

driver_of() {
  local link=/sys/class/drm/${1##*/}/device/driver

  [ -e "$link" ] || return 1
  basename -- "$(readlink -f -- "$link")"
}

resolve_card() {
  local node driver

  if [ -n "$CARD" ]; then
    [ -e "$CARD" ] || die 3 "no such DRM node: $CARD"
    driver=$(driver_of "$CARD") || die 3 "$CARD is not bound to any driver"
    [ "$driver" = "$EXPECT_DRIVER" ] ||
      die 3 "$CARD is owned by $driver, not by $EXPECT_DRIVER"
    CARD_DRIVER=$driver
    return 0
  fi
  for node in /dev/dri/card[0-9]*; do
    [ -e "$node" ] || continue
    driver=$(driver_of "$node") || continue
    if [ "$driver" = "$EXPECT_DRIVER" ]; then
      CARD=$node
      CARD_DRIVER=$driver
      return 0
    fi
  done
  die 3 "no DRM card owned by $EXPECT_DRIVER (module not loaded, or it registered none)"
}

resolve_card

# --- DRM clients ----------------------------------------------------------
#
# Taking the card while a display server holds it means the flips land on a
# CRTC that another client is configuring, and the run says nothing about this
# driver. Any open file descriptor counts, including one kept after the client
# dropped master: DRM hands out master when nobody else has it, so a silent
# fd-holder is enough to make the evidence ambiguous.
drm_clients() {
  ls -l /proc/[0-9]*/fd 2>/dev/null |
    awk -v node="$1" '
      /^\/proc\/[0-9]+\/fd:$/ { pid = $0; sub(/^\/proc\//, "", pid); sub(/\/fd:$/, "", pid); next }
      $NF == node { print pid }
    ' | sort -u | grep -vx "$$" || true
}

CLIENTS=$(drm_clients "$CARD")
CLIENT_COUNT=$(printf '%s' "$CLIENTS" | grep -c . || true)
if [ "$CLIENT_COUNT" -gt 0 ] && [ "$FORCE" -eq 0 ]; then
  note "these processes hold $CARD open: $(printf '%s ' $CLIENTS)"
  die 2 "the card is in use; stop the owner first, or pass --force to accept ambiguous evidence"
fi

say "CARD $CARD driver=$CARD_DRIVER clients=$CLIENT_COUNT"
say "WORK $WORK"
[ "$CLIENT_COUNT" -gt 0 ] && say "CLIENTS forced=1 pids=$(printf '%s ' $CLIENTS)"

# --- build helpers --------------------------------------------------------

command -v "$CC" >/dev/null || die 2 "no C compiler: $CC"
command -v pkg-config >/dev/null || die 2 "pkg-config not found"
pkg-config --exists libdrm || die 2 "libdrm development files not found"

: >"$WORK/build.log"
build_helper() {
  local src=$1 out=$2

  shift 2
  "$CC" -O2 -Wall -Wextra -o "$out" "$src" "$@" 2>>"$WORK/build.log" ||
    die 5 "cannot build $src (see $WORK/build.log)"
}

HELPER=$WORK/kms-scanout
PROBE=$WORK/nv_conn_probe

build_helper "$TOOLS_DIR/kms-scanout.c" "$HELPER" $(pkg-config --cflags --libs libdrm)
build_helper "$TOOLS_DIR/nv_conn_probe.c" "$PROBE"

# --- kernel log window ----------------------------------------------------
#
# An unanchored window is worthless: a ring-buffer wrap during the flips would
# silently truncate it and a failure logged before the wrap would vanish. The
# last line of the initial read is the anchor; if it is not still present after
# the run, the window is incomplete and no pass is claimed from it.
read_log() {
  dmesg >"$1" 2>/dev/null && [ -s "$1" ]
}

LOG_ANCHOR=""
if read_log "$WORK/dmesg.before"; then
  LOG_ANCHOR=$(tail -n 1 -- "$WORK/dmesg.before")
fi
[ -n "$LOG_ANCHOR" ] || note "kernel log not readable; the run cannot show a log window"

log_window() {
  LOG_STATE=unavailable
  LOG_ERRORS=0
  [ -n "$LOG_ANCHOR" ] || return 0
  read_log "$WORK/dmesg.after" || return 0
  if ! grep -Fxq -- "$LOG_ANCHOR" "$WORK/dmesg.after"; then
    LOG_STATE=incomplete
    return 0
  fi
  # The anchor is the last line of the initial read, so its LAST occurrence in
  # the second read is the boundary: identical kernel lines repeat.
  awk -v anchor="$LOG_ANCHOR" '
    { lines[NR] = $0 }
    $0 == anchor { last = NR }
    END { for (i = last + 1; i <= NR; i++) print lines[i] }
  ' "$WORK/dmesg.after" >"$WORK/dmesg.window" || {
    LOG_STATE=incomplete
    return 0
  }
  LOG_STATE=complete
  LOG_ERRORS=$(grep -cE 'nvidia_rs[a-z_]*: .*(\*ERROR\*|[Rr]eject|[Ff]ail|[Tt]imeout)' \
    "$WORK/dmesg.window" 2>/dev/null)
  : "${LOG_ERRORS:=0}"
}

# --- probe ----------------------------------------------------------------

if "$HELPER" --card "$CARD" --list >"$WORK/probe.log" 2>&1; then
  CONNECTED=$(grep -cE '^CONNECTOR [^ ]+ connected modes=[1-9]' "$WORK/probe.log" || true)
else
  CONNECTED=0
fi
if [ "${CONNECTED:-0}" -eq 0 ]; then
  cat "$WORK/probe.log" >&2
  say "PROBE fail reason=no-connected-connector"
  say "VERDICT fail-probe"
  exit 4
fi
PROBE_LINE=$(grep -m 1 -E '^CONNECTOR [^ ]+ connected modes=[1-9]' "$WORK/probe.log")
say "PROBE ${PROBE_LINE#CONNECTOR }"

# The display mask comes from the driver's own NV0073 ioctl, so it is only
# meaningful while nvidia_rs owns the card: another driver's ioctl space
# would answer with whatever lives at that number.
if [ "$CARD_DRIVER" != nvidia_rs ]; then
  say "DISPLAY_MASK not-applicable driver=$CARD_DRIVER"
elif "$PROBE" --card "$CARD" >"$WORK/display.log" 2>&1; then
  say "DISPLAY_MASK $(grep -m 1 '^SUPPORTED_MASK=' "$WORK/display.log" || echo 'unparsed')"
else
  say "DISPLAY_MASK unavailable"
fi

if [ "$PROBE_ONLY" -eq 1 ]; then
  log_window
  say "LOG $LOG_STATE errors=$LOG_ERRORS"
  say "VERDICT probe-ok"
  exit 0
fi

# --- flip stage -----------------------------------------------------------
#
# The helper runs in the background so a signal can be forwarded to it: with
# the pattern on the CRTC, the child is the only thing that can take it down,
# and a hold of a few seconds is long enough to be interrupted.
CHILD=""
forward_signal() {
  if [ -n "$CHILD" ]; then
    kill -TERM "$CHILD" 2>/dev/null
    wait "$CHILD" 2>/dev/null
  fi
  note "interrupted; the helper was asked to remove the test pattern"
  exit 143
}
trap forward_signal INT TERM HUP

run_helper() {
  local rc

  "$@" >"$WORK/stage1.log" 2>&1 &
  CHILD=$!
  wait "$CHILD"
  rc=$?
  CHILD=""
  return "$rc"
}

STAGE_RC=0
CONNECTOR_ARGS=()
[ -n "$CONNECTOR" ] && CONNECTOR_ARGS=(--connector "$CONNECTOR")
run_helper "$HELPER" --card "$CARD" ${CONNECTOR_ARGS[@]+"${CONNECTOR_ARGS[@]}"} \
  --frames "$FRAMES" --hold-ms "$HOLD_MS" || STAGE_RC=$?
trap - INT TERM HUP

log_window

STAGE1=error
STAGE1_REASON="rc=$STAGE_RC"
case $STAGE_RC in
  0)
    if grep -q '^RESULT pass ' "$WORK/stage1.log"; then
      if grep -q 'virtual=1' "$WORK/stage1.log"; then
        STAGE1=pass-virtual-only
      else
        STAGE1=pass
      fi
      STAGE1_REASON=$(grep -m 1 '^RESULT pass ' "$WORK/stage1.log")
      STAGE1_REASON=${STAGE1_REASON#RESULT pass }
    else
      STAGE1=fail
      STAGE1_REASON="pass reported without a flip count"
    fi ;;
  2) STAGE1=fail; STAGE1_REASON="no usable connector or mode" ;;
  3) STAGE1=fail; STAGE1_REASON="atomic commit rejected" ;;
  4) STAGE1=fail; STAGE1_REASON="page-flip event timed out" ;;
  5) STAGE1_REASON="helper setup error" ;;
  6) STAGE1=fail; STAGE1_REASON="the test pattern could not be removed from the CRTC" ;;
  7) STAGE1=interrupted; STAGE1_REASON="interrupted by a signal" ;;
esac
say "STAGE1 $STAGE1 $STAGE1_REASON"
grep -E '^(TEARDOWN|RESULT) ' "$WORK/stage1.log" | sed 's/^/  /' | tee -a "$VERDICT_FILE"
say "LOG $LOG_STATE errors=$LOG_ERRORS"

# --- verdict --------------------------------------------------------------
#
# A pass needs a complete log window with no driver errors in it, because the
# helper cannot see a commit the driver rejected and quietly logged.
case $STAGE1 in
  pass|pass-virtual-only) ;;
  interrupted)
    say "VERDICT interrupted"
    exit 130 ;;
  *) say "VERDICT fail"; exit 1 ;;
esac
case $LOG_STATE in
  complete) ;;
  *) say "VERDICT ${STAGE1}-with-log-${LOG_STATE}"; exit 1 ;;
esac
if [ "$LOG_ERRORS" -gt 0 ]; then
  say "VERDICT fail-driver-errors"
  exit 1
fi
say "VERDICT $STAGE1"
