#!/usr/bin/env bash
# Runs the built drbd-synced rollout hooks (before and after the drain) against
# a stubbed kubectl and sleep.
# Usage: <this> <hook> <after-drain-hook>
# The stubbed cluster: Piraeus installed, satellites on d1, d2 and junior, one
# LINSTOR PV `pvc-1`. Each test edits files under $R to break one thing.
# Conditions are single-quoted on purpose: check() evals them after each run,
# which is also the only reader of the variables run() sets.
# shellcheck disable=SC2016,SC2034
set -uo pipefail
src=$1
after=$2
REAL_SLEEP=$(command -v sleep)
export REAL_SLEEP
fails=0

# One satellite report: resource pvc-1 with the given disk and connection state.
report() { # disk-state [connection-state]
  printf '[{"name":"pvc-1","devices":[{"volume":0,"disk-state":"%s"}],"connections":[{"name":"peer","connection-state":"%s"}]}]\n' "$1" "${2:-Connected}"
}

setup() { # [hook]
  R=$(mktemp -d)
  mkdir -p "$R/bin"
  # The hook's own PATH would put the real kubectl first; the deadline shrinks
  # so failing cases end in seconds (DL, default 2).
  sed -e "/^export PATH=/d" -e 's/SECONDS + 1500/SECONDS + ${DL:-2}/' "${1:-$src}" >"$R/run.sh"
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
  *" get pv "*) cat "\$R/pvs" ;;
  *" get pods "*)
    n=\${a##*spec.nodeName=}; n=\${n%%,*}
    [[ ! -f \$R/pods-\$n ]] || cat "\$R/pods-\$n" ;;
  *" exec "*)
    p=\${a##*exec pod/sat-}; n=\${p%% *}
    cat "\$R/status-\$n"
    [[ -f \$R/exec-hang-\$n ]] && "\$REAL_SLEEP" 30
    exit "\$(cat "\$R/exec-rc-\$n" 2>/dev/null || echo 0)" ;;
  *" uncordon "*) echo "uncordon \${a##* }" >>"\$R/log" ;;
  *) echo "unexpected kubectl \$a" >&2; exit 2 ;;
esac
EOF
  printf '#!%s\necho "sleep $*" >>%s/log\n' "$BASH" "$R" >"$R/bin/sleep"
  chmod +x "$R/bin/kubectl" "$R/bin/sleep"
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

setup; echo 3 >"$R/slow"; run DL=1
check "slow API stops at the deadline" '[[ $rc != 0 ]] && ((took < 4))'

setup; report Inconsistent >"$R/status-d2"; run DL=3
check "waits between rounds" '[[ $rc != 0 ]] && grep -q "^sleep" "$R/log"'

setup; report Diskless >"$R/status-d2"; run
check "check before the drain leaves the cordon to scry" '[[ $rc != 0 ]] && ! grep -q "^uncordon" "$R/log"'

setup "$after"; run
check "recheck after the drain passes without uncordoning" '[[ $rc == 0 ]] && ! grep -q "^uncordon" "$R/log"'

setup "$after"; report Diskless >"$R/status-d2"; run
check "failed recheck after the drain uncordons the node" '[[ $rc != 0 ]] && grep -qx "uncordon d1" "$R/log"'

setup "$after"; touch "$R/crd-fails"; run
check "API failure after the drain uncordons the node" '[[ $rc != 0 ]] && grep -qx "uncordon d1" "$R/log"'

exit $fails
