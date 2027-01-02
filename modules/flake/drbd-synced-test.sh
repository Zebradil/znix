#!/usr/bin/env bash
# Runs the built drbd-synced rollout hooks (the pre hook and the preReboot one)
# and the drain hook against a stubbed kubectl and sleep.
# Usage: <this> <hook> <pre-reboot-hook> <drain-hook>
# The stubbed cluster: Piraeus installed, satellites on d1, d2 and junior, one
# LINSTOR PV `pvc-1`. Each test edits files under $R to break one thing.
# Conditions are single-quoted on purpose: check() evals them after each run,
# which is also the only reader of the variables run() sets.
# shellcheck disable=SC2016,SC2034
set -uo pipefail
src=$1
before_reboot=$2
drain=$3
REAL_SLEEP=$(command -v sleep)
REAL_JQ=$(command -v jq)
export REAL_SLEEP REAL_JQ
fails=0

# One satellite report: resource pvc-1 with the given disk and connection state.
report() { # disk-state [connection-state]
  printf '[{"name":"pvc-1","devices":[{"volume":0,"disk-state":"%s"}],"connections":[{"name":"peer","connection-state":"%s"}]}]\n' "$1" "${2:-Connected}"
}

use() { # hook
  # The hook's own PATH would put the real kubectl first; the budget (DL,
  # default 3), kill grace and cleanup reserve shrink so failing cases end in
  # seconds.
  sed -e "/^export PATH=/d" -e 's/SECONDS + \(1500\|840\)/SECONDS + ${DL:-3}/' \
    -e 's/^grace=5$/grace=1/' -e 's/end - 60/end - 3/' "$1" >"$R/run.sh"
}

setup() { # [hook]
  R=$(mktemp -d)
  mkdir -p "$R/bin"
  use "${1:-$src}"
  cat >"$R/bin/kubectl" <<EOF
#!$BASH
a="\$*"
R=$R
[[ -f \$R/slow ]] && "\$REAL_SLEEP" "\$(<"\$R/slow")"
case "\$a" in
  *" get crd "*)
    [[ -f \$R/crd-fails ]] && { echo "connection refused" >&2; exit 1; }
    echo customresourcedefinition.apiextensions.k8s.io/certificates.cert-manager.io
    [[ -f \$R/no-piraeus ]] || echo customresourcedefinition.apiextensions.k8s.io/linstorsatellites.piraeus.io ;;
  *" get linstorsatellites"*) printf 'd1 d2 junior' ;;
  *" get node "*"--ignore-not-found"*)
    [[ -f \$R/node-lookup-fails ]] && { echo "connection refused" >&2; exit 1; }
    [[ -f \$R/not-joined ]] || echo node/d1 ;;
  *" get node "*"unschedulable"*) [[ ! -f \$R/cordoned ]] || printf true ;;
  *" get node "*"annotations"*) [[ ! -f \$R/ours ]] || printf true ;;
  *" annotate "*)
    echo "annotate \${a##* }" >>"\$R/log"
    case "\$a" in *-) rm -f "\$R/ours" ;; *=true) touch "\$R/ours" ;; esac ;;
  *" drain "*) echo "drain" >>"\$R/log" ;;
  *" get pv "*) cat "\$R/pvs" ;;
  *" cordon "*) echo "cordon" >>"\$R/log" ;;
  *" get pods "*"kind=job"*)
    [[ -f \$R/jobs-fail ]] && exit 1
    [[ ! -f \$R/jobs ]] || cat "\$R/jobs"
    [[ -f \$R/jobs-stuck ]] || rm -f "\$R/jobs" ;;
  *" get pods "*)
    n=\${a##*spec.nodeName=}; n=\${n%%,*}
    [[ ! -f \$R/pods-\$n ]] || cat "\$R/pods-\$n" ;;
  *" exec "*)
    p=\${a##*exec pod/sat-}; n=\${p%% *}
    cat "\$R/status-\$n"
    [[ -f \$R/exec-hang-\$n ]] && "\$REAL_SLEEP" 30
    [[ -f \$R/exec-ignore-term-\$n ]] && { trap '' TERM; "\$REAL_SLEEP" 30; }
    exit "\$(cat "\$R/exec-rc-\$n" 2>/dev/null || echo 0)" ;;
  *" uncordon "*)
    [[ -f \$R/uncordon-ignores-term ]] && { trap '' TERM; "\$REAL_SLEEP" 30; }
    echo "uncordon \${a##* }" >>"\$R/log" ;;
  *) echo "unexpected kubectl \$a" >&2; exit 2 ;;
esac
EOF
  printf '#!%s\necho "sleep $*" >>%s/log\n' "$BASH" "$R" >"$R/bin/sleep"
  cat >"$R/bin/jq" <<EOF
#!$BASH
[[ -f $R/slow-jq ]] && "\$REAL_SLEEP" "\$(<"$R/slow-jq")"
exec "\$REAL_JQ" "\$@"
EOF
  chmod +x "$R/bin/kubectl" "$R/bin/sleep" "$R/bin/jq"
  : >"$R/log"
  echo '{"items":[{"spec":{"csi":{"driver":"linstor.csi.linbit.com","volumeHandle":"pvc-1"}}},{"spec":{"csi":{"driver":"csi.san.synology.com","volumeHandle":"lun"}}}]}' >"$R/pvs"
  for n in d1 d2 junior; do echo "pod/sat-$n" >"$R/pods-$n"; done
  report UpToDate >"$R/status-d1"
  report UpToDate >"$R/status-d2"
  report Diskless >"$R/status-junior"
}

run() { # extra env assignments...
  local start=$SECONDS
  env "$@" SCRY_REBOOT="${REBOOT:-1}" SCRY_HOST=d1 PATH="$R/bin:$PATH" bash "$R/run.sh" >"$R/out" 2>&1
  rc=$?
  took=$((SECONDS - start))
}

check() { # name condition
  if (eval "$2"); then echo "ok   $1"; else echo "FAIL $1"; fails=1; sed 's/^/     /' "$R/out"; fi
}

setup; REBOOT=0; rm "$R/status-d1"; run; REBOOT=1
check "switch without reboot skips the check" '[[ $rc == 0 ]]'

setup; touch "$R/no-piraeus"; run
check "passes when Piraeus is not installed" '[[ $rc == 0 ]]'

setup; touch "$R/crd-fails"; run
check "failed CRD listing fails" '[[ $rc != 0 ]] && grep -q "cannot list CRDs" "$R/out"'

setup; run
check "two UpToDate replicas and a tiebreaker pass" '[[ $rc == 0 ]]'

setup; report Diskless >"$R/status-d2"; run
check "peer Diskless while Connected fails" '[[ $rc != 0 ]] && grep -q "pvc-1: UpToDate on 1 node" "$R/out"'

setup; echo 1 >"$R/exec-rc-d2"; run
check "valid JSON from a failed exec does not count" '[[ $rc != 0 ]] && grep -q "d2: drbdsetup status failed" "$R/out"'

setup; touch "$R/exec-hang-d2"; run
check "valid JSON from a timed-out exec does not count" '[[ $rc != 0 ]] && grep -q "d2: drbdsetup status failed" "$R/out" && ((took < 5))'

setup; : >"$R/status-d2"; run
check "empty status fails" '[[ $rc != 0 ]] && grep -q "d2: drbdsetup status is not one JSON array" "$R/out"'

setup; for n in d1 d2 junior; do echo '[]' >"$R/status-$n"; done; run
check "volume no satellite reports counts as zero" '[[ $rc != 0 ]] && grep -q "pvc-1: UpToDate on 0 node" "$R/out"'

setup; report Diskless >"$R/status-d2"; { report UpToDate; report UpToDate; } >"$R/status-d1"; run
check "two documents from one satellite are rejected" '[[ $rc != 0 ]] && grep -q "d1: drbdsetup status is not one JSON array" "$R/out"'

setup; rm "$R/pods-d2"; run
check "missing satellite pod fails" '[[ $rc != 0 ]] && grep -q "d2: expected one running satellite, found: none" "$R/out"'

setup; printf 'pod/sat-d2\npod/sat-d2-old\n' >"$R/pods-d2"; run
check "two satellite pods on a node fail" '[[ $rc != 0 ]] && grep -q "d2: expected one running satellite" "$R/out"'

setup; report UpToDate Connecting >"$R/status-d2"; run
check "unconnected peer fails" '[[ $rc != 0 ]] && grep -q "d2 pvc-1: peer peer Connecting" "$R/out"'

setup; touch "$R/exec-ignore-term-d2"; run
check "a probe that ignores SIGTERM is killed by the deadline" '[[ $rc != 0 ]] && grep -q "d2: drbdsetup status failed" "$R/out" && ((took < 5))'

setup; echo 3 >"$R/slow"; run DL=2
check "slow API stops at the deadline" '[[ $rc != 0 ]] && ((took < 4))'

setup; report Inconsistent >"$R/status-d2"; run DL=3
check "waits between rounds" '[[ $rc != 0 ]] && grep -q "^sleep" "$R/log"'

setup; report Diskless >"$R/status-d2"; run
check "check before the drain leaves the cordon to scry" '[[ $rc != 0 ]] && ! grep -q "^uncordon" "$R/log"'

setup "$before_reboot"; touch "$R/ours"; run DL=6
check "recheck before the reboot passes without uncordoning" '[[ $rc == 0 ]] && ! grep -q "^uncordon" "$R/log"'

setup "$before_reboot"; touch "$R/ours"; report Diskless >"$R/status-d2"; run DL=6
check "failed recheck lifts the rollout's cordon" '[[ $rc != 0 ]] && grep -qx "uncordon d1" "$R/log" &&
  grep -qx "annotate znix.zebradil.dev/rollout-cordon-" "$R/log"'

setup "$before_reboot"; touch "$R/ours" "$R/crd-fails"; run DL=6
check "API failure before the reboot lifts the rollout's cordon" '[[ $rc != 0 ]] && grep -qx "uncordon d1" "$R/log"'

setup "$before_reboot"; report Diskless >"$R/status-d2"; run DL=6
check "failed recheck keeps an operator's cordon" '[[ $rc != 0 ]] && ! grep -q "^uncordon" "$R/log"'

setup "$before_reboot"; touch "$R/ours" "$R/uncordon-ignores-term"; report Diskless >"$R/status-d2"; run DL=6
check "cleanup that ignores SIGTERM stays within the budget" '[[ $rc != 0 ]] && ((took <= 7))'

setup "$drain"; run
check "drain marks a cordon of its own" '[[ $rc == 0 ]] &&
  [[ $(<"$R/log") == $'"'"'annotate znix.zebradil.dev/rollout-cordon=true\ncordon\ndrain'"'"' ]]'

setup "$drain"; touch "$R/not-joined"; run
check "drain skips a node that has not joined yet" '[[ $rc == 0 && ! -s $R/log ]]'

setup "$drain"; touch "$R/node-lookup-fails"; run
check "a failed node lookup fails without draining" '[[ $rc != 0 && ! -s $R/log ]]'

setup "$drain"; touch "$R/cordoned"; run
check "drain leaves an operator's cordon unmarked" '[[ $rc == 0 ]] && [[ $(<"$R/log") == $'"'"'cordon\ndrain'"'"' && ! -f $R/ours ]]'

setup "$drain"; touch "$R/cordoned"; echo pod/job-1 >"$R/jobs"; run
check "drain waits for a running CI job after the cordon" '[[ $rc == 0 ]] &&
  [[ $(<"$R/log") == $'"'"'cordon\nsleep 15\ndrain'"'"' ]]'

setup "$drain"; echo pod/job-1 >"$R/jobs"; touch "$R/jobs-stuck"; run DL=1
check "a CI job that outlasts the wait fails without draining" '[[ $rc != 0 ]] &&
  grep -q "CI jobs still running" "$R/out" && ! grep -qx drain "$R/log"'

setup "$drain"; touch "$R/jobs-fail"; run
check "a failed CI job listing fails without draining" '[[ $rc != 0 ]] && ! grep -qx drain "$R/log"'

# A retry after a run that failed between the drain and the reboot finds the
# node still cordoned and marked; its failed recheck must still lift the cordon.
setup "$drain"; touch "$R/cordoned" "$R/ours"; run
use "$before_reboot"; report Diskless >"$R/status-d2"; run DL=6
check "a retry still lifts the rollout's cordon" '[[ $rc != 0 ]] && grep -qx "uncordon d1" "$R/log"'

setup; echo 2 >"$R/slow-jq"; run
check "a verdict parsed after the deadline is not taken" '[[ $rc != 0 ]] && ((took <= 4))'

exit $fails
