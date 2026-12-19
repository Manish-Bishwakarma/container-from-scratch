#!/usr/bin/env bash
# verify.sh - one regression sweep over every stage of containers-from-scratch.
#
#   go build -o containers-from-scratch .
#   sudo ./verify.sh              # everything except the fork bomb
#   sudo ./verify.sh --with-bomb  # also runs the fork-bomb test
#
# Needs root (namespaces) and the rootfs from setup-rootfs.sh.
# Every check prints PASS or FAIL. The exit status is 1 if anything failed.
#
# The fork bomb is opt-in: it is only harmless while the cgroup limit works,
# so it runs only after pids.max=20 has been seen on a live container.
set -u

BIN=${BIN:-./containers-from-scratch}
ROOTFS=/container-fs
CG=${CGROUP_DIR:-/sys/fs/cgroup/demo-container}
WITH_BOMB=0; [[ "${1:-}" == "--with-bomb" ]] && WITH_BOMB=1
pass=0; fail=0; LIMIT_OK=0

ok()      { printf 'PASS  %s\n' "$1"; pass=$((pass+1)); }
bad()     { printf 'FAIL  %s\n      %s\n' "$1" "${2:-}"; fail=$((fail+1)); }
eq()      { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1" "expected [$3], got [$2]"; fi; }
section() { printf '\n== %s\n' "$1"; }
child_pid() { pgrep -f "^/proc/self/exe child $1" | head -1; }

# ---------------------------------------------------------------- preflight
[[ $EUID -eq 0 ]]  || { echo "Run as root: sudo $0" >&2; exit 1; }
[[ -x $BIN ]]      || { echo "$BIN not found. Build it: go build -o containers-from-scratch ." >&2; exit 1; }
[[ -x $ROOTFS/bin/bash && -d $ROOTFS/proc ]] || { echo "No rootfs at $ROOTFS. Run: sudo ./setup-rootfs.sh" >&2; exit 1; }
[[ -z $(pgrep -f '^/proc/self/exe child') ]] || { echo "A container is already running; stop it first." >&2; exit 1; }
echo "INFO  cgroup filesystem: $(stat -fc %T /sys/fs/cgroup)"
echo "INFO  root subtree_control: $(cat /sys/fs/cgroup/cgroup.subtree_control 2>/dev/null || echo n/a)"
if ! startup=$("$BIN" run /bin/bash -c true 2>&1 >/dev/null); then
  echo "A container cannot start at all:"; echo "  $startup"; exit 1
fi

# ------------------------------------------------------------------ Stage 0
section "Stage 0: usage and argument handling"
"$BIN" --help >/dev/null 2>&1;  eq "--help exits 0" "$?" 0
"$BIN" >/dev/null 2>&1;         eq "no arguments: usage, exit 2" "$?" 2
"$BIN" run >/dev/null 2>&1;     eq "run without a command: exit 2" "$?" 2
"$BIN" child >/dev/null 2>&1;   eq "child without a command: exit 2" "$?" 2

# ------------------------------------------- one container, many questions
HOST_HOSTNAME=$(hostname)
HOST_PASSWD=$(cksum </etc/passwd)
MARKER=$(mktemp /tmp/verify-marker.XXXXXX); export MARKER
trap 'rm -f "$MARKER"' EXIT

# Only tools that exist in the rootfs are used inside (bash builtins, coreutils, ps).
INSIDE=$(HOSTNAME=inherited-host-name "$BIN" run /bin/bash -c '
echo "hostname=$(hostname)"
echo "uname=$(uname -n)"
echo "prochostname=$(cat /proc/sys/kernel/hostname)"
echo "envhostname=$HOSTNAME"
echo "pid=$$"
echo "pid1arg=$(tr "\0" "\n" </proc/1/cmdline | head -2 | tail -1)"
echo "pscount=$(ps -e -o pid= | wc -l)"
echo "psfirst=$(( $(ps -e -o pid= | head -1) ))"
echo "passwd=$(cksum </etc/passwd)"
if [ -e "$MARKER" ]; then echo marker=visible; else echo marker=hidden; fi
if [ -e /container-fs ]; then echo rootfsdir=visible; else echo rootfsdir=hidden; fi
case "$(cat /proc/self/cgroup)" in */demo-container*) echo cgroup=joined;; *) echo cgroup=missing;; esac
' 2>&1 | grep -v '^Running ')
get() { sed -n "s/^$1=//p" <<<"$INSIDE" | head -1; }

section "Stages 1-2: UTS namespace (hostname)"
eq "hostname inside is 'container'"               "$(get hostname)"     container
eq "uname -n inside"                              "$(get uname)"        container
eq "/proc/sys/kernel/hostname inside"             "$(get prochostname)" container
eq "\$HOSTNAME overrides an inherited value"      "$(get envhostname)"  container
eq "host hostname unchanged"                      "$(hostname)"         "$HOST_HOSTNAME"

section "Stage 3: PID namespace"
pid=$(get pid)
if [[ $pid =~ ^[0-9]+$ ]] && (( pid > 1 && pid < 200 )); then ok "shell PID inside is small and not 1 ($pid)"
else bad "shell PID inside is small and not 1" "got [$pid]"; fi
eq "PID 1 inside is the re-exec'd 'child'"        "$(get pid1arg)"      child

section "Stage 4: mount namespace, chroot, private /proc"
psc=$(get pscount)
if [[ $psc =~ ^[0-9]+$ ]] && (( psc >= 2 && psc <= 8 )); then ok "ps lists only container processes ($psc)"
else bad "ps lists only container processes" "got [$psc]"; fi
eq "ps starts at PID 1"                           "$(get psfirst)"      1
eq "a host file is invisible inside"              "$(get marker)"       hidden
eq "/container-fs is not visible inside (it is /)" "$(get rootfsdir)"   hidden
if [[ "$(get passwd)" != "$HOST_PASSWD" ]]; then ok "/etc/passwd inside is the rootfs's, not the host's"
else bad "/etc/passwd inside is the rootfs's" "checksum equals the host's"; fi

section "Stages 3-5 from the host's point of view (container running 'sleep 5')"
"$BIN" run sleep 5 >/dev/null 2>&1 &
RUNPID=$!
CH=""; for _ in $(seq 1 30); do CH=$(child_pid "sleep 5"); [[ -n $CH ]] && break; sleep 0.1; done
if [[ -z $CH ]]; then bad "container started" "no child process found"
else
  sleep 0.5
  eq "child is PID 1 in its own namespace (NSpid)" "$(awk '/^NSpid/{print $NF}' /proc/$CH/status)" 1
  eq "child's root directory is the rootfs"        "$(readlink /proc/$CH/root)" "$ROOTFS"
  for ns in uts pid mnt; do
    if [[ "$(readlink /proc/$CH/ns/$ns)" != "$(readlink /proc/self/ns/$ns)" ]]; then ok "separate $ns namespace"
    else bad "separate $ns namespace" "same id as the host's"; fi
  done
  eq "host sees no container mounts"               "$(grep -c "$ROOTFS" /proc/self/mountinfo)" 0
  limit=$(cat "$CG/pids.max" 2>/dev/null); eq "cgroup pids.max is 20" "$limit" 20
  [[ "$limit" == 20 ]] && LIMIT_OK=1
  if grep -qx "$CH" "$CG/cgroup.procs" 2>/dev/null; then ok "child is a member of the cgroup"
  else bad "child is a member of the cgroup" "pid $CH not in $CG/cgroup.procs"; fi
fi
wait "$RUNPID" 2>/dev/null
if [[ ! -e $CG ]]; then ok "cgroup directory removed after exit"; else bad "cgroup directory removed after exit" "$CG still exists"; fi
eq "no container mounts left after exit"          "$(grep -c "$ROOTFS" /proc/self/mountinfo)" 0

section "Exit codes, failures and cleanup"
"$BIN" run /bin/bash -c 'exit 3' >/dev/null 2>&1;      eq "exit status passes through (3)" "$?" 3
"$BIN" run /bin/bash -c 'kill -9 $$' >/dev/null 2>&1;  eq "killed by SIGKILL reports 137"  "$?" 137
err=$("$BIN" run /bin/nope 2>&1 >/dev/null); rc=$?
eq "unknown command exits 1"                      "$rc" 1
if [[ $err == *"no such file"* ]]; then ok "unknown command: readable error"; else bad "unknown command: readable error" "got [$err]"; fi
if [[ ! -e $CG ]]; then ok "cgroup removed after a failed run"; else bad "cgroup removed after a failed run" "$CG exists"; fi
eq "no mounts left after a failed run"            "$(grep -c "$ROOTFS" /proc/self/mountinfo)" 0

section "Self-heal: a stale cgroup from a killed run"
mkdir -p "$CG"
out=$("$BIN" run /bin/bash -c 'echo ok' 2>&1 | grep -v '^Running ' | grep -v 'setlocale')
eq "run succeeds with a stale cgroup present"     "$out" ok
if [[ ! -e $CG ]]; then ok "stale cgroup was cleaned up"; else bad "stale cgroup was cleaned up" "$CG exists"; fi

# ---------------------------------------------------------------- fork bomb
section "Stage 5: fork bomb (opt-in)"
if (( ! WITH_BOMB )); then
  echo "SKIP  fork bomb (run with --with-bomb)"
elif (( ! LIMIT_OK )); then
  echo "SKIP  fork bomb: pids.max=20 was not proven above, so it is not safe to run"
else
  CUR=$(mktemp); trap 'rm -f "$MARKER" "$CUR"' EXIT
  ( sleep 1.5; cat "$CG/pids.current" >"$CUR" 2>/dev/null ) &
  START=$SECONDS
  # Inside: start the bomb, busy-wait 3s with a builtin, then 'exit 7' (a builtin: needs no fork).
  timeout 60 "$BIN" run /bin/bash -c ':(){ :|:& };: ; SECONDS=0; while [ $SECONDS -lt 3 ]; do x=1; done; exit 7' >/dev/null 2>&1
  rc=$?; wait
  eq "the shell could still exit, with its own status (7)" "$rc" 7
  if (( SECONDS - START < 30 )); then ok "container ended promptly ($((SECONDS-START))s)"; else bad "container ended promptly" "took $((SECONDS-START))s"; fi
  cur=$(cat "$CUR")
  if [[ $cur =~ ^[0-9]+$ ]] && (( cur >= 15 && cur <= 20 )); then ok "pids.current stayed at the limit during the bomb ($cur of 20)"
  else bad "pids.current stayed at the limit during the bomb" "sampled [$cur]"; fi
  if [[ ! -e $CG ]]; then ok "cgroup removed after the bomb"; else bad "cgroup removed after the bomb" "$CG exists"; fi
  eq "no container processes left"                "$(pgrep -fc '^/proc/self/exe child')" 0
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
exit $(( fail > 0 ))
