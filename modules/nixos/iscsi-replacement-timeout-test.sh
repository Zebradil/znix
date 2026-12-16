#!/usr/bin/env bash
# Runs the generated iscsi-replacement-timeout unit script against a stubbed
# iscsiadm and a fake /sys/class/iscsi_session.
# Usage: <this> <script> <timeout>
# Conditions are single-quoted on purpose: check() evals them after each run,
# which is also the only reader of the variables run() sets.
# shellcheck disable=SC2016,SC2034
set -uo pipefail
src=$1
want=$2
fails=0

setup() {
  R=$(mktemp -d)
  mkdir -p "$R/bin" "$R/sys"
  sed "s#/sys/class/iscsi_session#$R/sys#g" "$src" >"$R/run.sh"
  chmod +x "$R/run.sh"
  cat >"$R/bin/iscsiadm" <<EOF
#!$BASH
echo "iscsiadm \$*" >>"$R/log"
exit "\$(cat "$R/rc" 2>/dev/null || echo 0)"
EOF
  chmod +x "$R/bin/iscsiadm"
  : >"$R/log"
}

session() { # name
  mkdir -p "$R/sys/$1"
  echo 120 >"$R/sys/$1/recovery_tmo"
}

# Through its shebang, which sets -e as the unit does.
run() {
  PATH="$R/bin:$PATH" "$R/run.sh" >"$R/out" 2>&1
  rc=$?
}

check() { # name condition
  if (eval "$2"); then echo "ok   $1"; else echo "FAIL $1"; fails=1; sed 's/^/     /' "$R/log" "$R/out"; fi
}

setup; session session1; session session7; run
check "saved records and live sessions updated" '[[ $rc == 0 ]] &&
  grep -qx "iscsiadm -m node -o update -n node.session.timeo.replacement_timeout -v $want" "$R/log" &&
  [[ $(<"$R/sys/session1/recovery_tmo") == "$want" && $(<"$R/sys/session7/recovery_tmo") == "$want" ]]'

setup; echo 21 >"$R/rc"; run
check "no saved records and no sessions is fine" '[[ $rc == 0 ]]'

# A session that logged out between the glob and the write: its link points
# into a directory that no longer exists.
setup; session session1; session session7; mkdir "$R/sys/session2"
ln -s "$R/gone/recovery_tmo" "$R/sys/session2/recovery_tmo"; run
check "a vanished session is skipped and later ones still updated" '[[ $rc == 0 ]] &&
  [[ $(<"$R/sys/session1/recovery_tmo") == "$want" && $(<"$R/sys/session7/recovery_tmo") == "$want" ]]'

setup; session session1; mkdir -p "$R/sys/session3/recovery_tmo"; session session7; run
check "a failed write fails the unit after updating the rest" '[[ $rc != 0 ]] &&
  [[ $(<"$R/sys/session1/recovery_tmo") == "$want" && $(<"$R/sys/session7/recovery_tmo") == "$want" ]]'

setup; echo 15 >"$R/rc"; session session1; run
check "other iscsiadm failure fails the unit" '[[ $rc != 0 ]]'

exit $fails
