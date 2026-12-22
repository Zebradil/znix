#!/usr/bin/env bash
# Runs the generated pull-upgrade script against stubbed loginctl, nix-store,
# nix-env, curl, busctl, sleep, systemd-ac-power and switch-to-configuration.
# Usage: <this> <script>
# Conditions are single-quoted on purpose: check() evals them after each run,
# which is also the only caller of metric().
# shellcheck disable=SC2016,SC2034,SC2329
set -uo pipefail
src=$1
H=abcdefghijklmnopqrstuvwxyz012345
NEW=/nix/store/${H/a/b}-nixos-system-lenovo-27.05.20261201.bbb
fails=0

setup() {
  # Canonical, so paths written into state match what readlink -f returns.
  R=$(readlink -f "$(mktemp -d)")
  mkdir -p "$R/bin" "$R/state" "$R/textfile" "$R/store"
  ln -s "$R/store/old" "$R/current"
  ln -s "$R/store/old" "$R/profile"
  mkdir -p "$R/store/old"
  # Paths the script hardcodes, moved under $R; the toplevel's own switch
  # becomes a stub on PATH.
  sed -e "s#/run/current-system#$R/current#g" \
      -e "s#/nix/var/nix/profiles/system#$R/profile#g" \
      -e "s#/run/node-exporter-textfile#$R/textfile#g" \
      -e 's#"$target/bin/switch-to-configuration"#switch-to-configuration#' \
      -e "/^export PATH=/d" "$src" >"$R/run.sh"
  # readlink -f on the fake paths returns $R/store/old; map the store names.
  cat >"$R/bin/nix-store" <<EOF
#!/usr/bin/env bash
echo "nix-store \$*" >>"$R/log"
[[ -f "$R/unlock-during-realise" ]] && touch "$R/session-active"
exit 0
EOF
  cat >"$R/bin/nix-env" <<EOF
#!/usr/bin/env bash
echo "nix-env \$*" >>"$R/log"
[[ \$1 == -p && \$3 == --set ]] && ln -sfn "\$4" "\$2"
exit 0
EOF
  cat >"$R/bin/switch-to-configuration" <<EOF
#!/usr/bin/env bash
echo "switch \$1" >>"$R/log"
[[ \$1 == boot && -f "$R/boot-fails" ]] && exit 1
exit 0
EOF
  # NMMetered 4 (guess-no) until a test marks the connection metered.
  cat >"$R/bin/busctl" <<EOF
#!/usr/bin/env bash
if [[ -f "$R/metered" ]]; then echo "u 1"; else echo "u 4"; fi
EOF
  cat >"$R/bin/curl" <<EOF
#!/usr/bin/env bash
echo "curl" >>"$R/log"
if [[ -f "$R/curl-fails" ]]; then
  n=\$(<"$R/curl-fails")
  if ((n > 0)); then echo \$((n - 1)) >"$R/curl-fails"; exit 6; fi
fi
[[ -f "$R/metered-after-curl" ]] && touch "$R/metered"
cat "$R/manifest"
EOF
  cat >"$R/bin/sleep" <<EOF
#!/usr/bin/env bash
echo "sleep \$1" >>"$R/log"
[[ -f "$R/metered-after-sleep" ]] && touch "$R/metered"
exit 0
EOF
  cat >"$R/bin/systemd-ac-power" <<EOF
#!/usr/bin/env bash
[[ ! -f "$R/on-battery" ]]
EOF
  cat >"$R/bin/loginctl" <<EOF
#!/usr/bin/env bash
[[ -f "$R/loginctl-fails" ]] && exit 1
case \$1 in
  list-sessions) echo "     2 1000 alis seat0 tty2" ;;
  show-session)
    if [[ -f "$R/session-active" ]]; then
      printf 'Class=user\nType=wayland\nActive=yes\nLockedHint=no\nIdleHint=no\n'
    else
      printf 'Class=user\nType=wayland\nActive=yes\nLockedHint=yes\nIdleHint=yes\n'
    fi ;;
esac
EOF
  # The Nix build sandbox has no /usr/bin/env.
  sed -i "1s|.*|#!$BASH|" "$R/bin/"*
  chmod +x "$R/bin/"*
}

manifest() { # closure entries...
  jq -nc --arg flake "${FLAKE:-github.com/zebradil/znix}" --args '{version:3,flake:$flake,gen:"g",branch:"main",attr:"ciBuilds.x86_64-linux.lenovo-build",timestamp:"2026-12-06T00:00:00Z",closure:$ARGS.positional}' "$@" >"$R/manifest"
}

run() {
  STATE_DIRECTORY=$R/state PATH="$R/bin:$PATH" bash "$R/run.sh" >>"$R/out" 2>&1
  echo $?
}

metric() { # name -> value in the textfile, empty when absent
  sed -n "s/^znix_pull_upgrade_$1 //p" "$R/textfile/pull-upgrade.prom"
}

check() { # name condition
  # A subshell, so a malformed value (an arithmetic error) fails this check, not the whole run.
  if (eval "$2"); then echo "ok   $1"; else echo "FAIL $1"; fails=1; sed 's/^/     /' "$R/log" "$R/out" 2>/dev/null; fi
}

# 1: a manifest with only the .drv recipe must not activate anything.
setup; manifest "$NEW.drv" "/nix/store/${H}-hello"
rc=$(run)
check "drv-only manifest rejected" '[[ $rc != 0 ]] && ! grep -q switch "$R/log" 2>/dev/null'

# 1a: a manifest of another flake id is rejected with a message, not a silent jq exit.
setup; FLAKE=znix manifest "$NEW"
rc=$(run)
check "foreign flake id rejected loudly" '[[ $rc != 0 ]] && grep -q "manifest is not znix main" "$R/out" && ! grep -q "^switch" "$R/log" 2>/dev/null'

# 1b: recipe and realized toplevel together: the realized one is chosen.
setup; manifest "$NEW.drv" "$NEW"
rc=$(run)
check "realized toplevel picked over drv" "[[ \$rc == 0 ]] && grep -qx 'nix-store --realise $NEW --option max-jobs 0 --option builders ' \"\$R/log\""

# 2: unlocked during the download -> boot, not switch.
setup; manifest "$NEW"; touch "$R/unlock-during-realise"
rc=$(run)
check "session unlocked during download stages for boot" '[[ $rc == 0 ]] && grep -qx "switch boot" "$R/log" && ! grep -qx "switch switch" "$R/log"'

# 2b: loginctl failing -> boot.
setup; manifest "$NEW"; touch "$R/loginctl-fails"
rc=$(run)
check "loginctl failure stages for boot" '[[ $rc == 0 ]] && grep -qx "switch boot" "$R/log"'

# 2c: locked session -> switch.
setup; manifest "$NEW"
rc=$(run)
check "locked session switches live" '[[ $rc == 0 ]] && grep -qx "switch switch" "$R/log"'

# 3: failed boot staging is retried while the session stays active.
setup; manifest "$NEW"; touch "$R/session-active" "$R/boot-fails"
rc=$(run)
check "failed staging exits non-zero" '[[ $rc != 0 ]] && [[ ! -f $R/state/staged ]]'
rm "$R/boot-fails"; : >"$R/log"
rc=$(run)
check "failed staging retried next run" '[[ $rc == 0 ]] && grep -qx "switch boot" "$R/log" && [[ $(<"$R/state/staged") == "$NEW" ]]'
: >"$R/log"
rc=$(run)
check "successful staging not repeated" '[[ $rc == 0 ]] && ! grep -q "^switch" "$R/log"'

# 4: an older timestamp than the applied one is skipped.
setup; manifest "$NEW"; echo 2026-12-07T00:00:00Z >"$R/state/applied-timestamp"
rc=$(run)
check "older generation skipped" '[[ $rc == 0 ]] && ! grep -q "^switch" "$R/log" 2>/dev/null'

# 5: network not back yet after resume: both URLs fail once, the retry applies.
setup; manifest "$NEW"; echo 2 >"$R/curl-fails"
rc=$(run)
check "manifest fetch retried after a failed round" '[[ $rc == 0 ]] && [[ $(grep -c "^curl" "$R/log") == 3 ]] && [[ $(grep -c "^sleep" "$R/log") == 1 ]] && grep -qx "switch switch" "$R/log"'

# 5b: still offline after every round: no activation, no failure.
setup; manifest "$NEW"; echo 99 >"$R/curl-fails"
rc=$(run)
check "unreachable manifest gives up quietly" '[[ $rc == 0 ]] && [[ $(grep -c "^curl" "$R/log") == 12 ]] && [[ $(grep -c "^sleep" "$R/log") == 5 ]] && ! grep -q "^switch" "$R/log"'

# 6: the connection turns metered while the run waits for the network.
setup; manifest "$NEW"; echo 2 >"$R/curl-fails"; touch "$R/metered-after-sleep"
rc=$(run)
check "metered after a retry sleep stops the run" '[[ $rc == 0 ]] && grep -q "metered connection" "$R/out" && [[ $(grep -c "^curl" "$R/log") == 2 ]] && ! grep -q "^nix-store" "$R/log" && ! grep -q "^switch" "$R/log"'

# 6b: metered between the manifest fetch and the download.
setup; manifest "$NEW"; touch "$R/metered-after-curl"
rc=$(run)
check "metered before the download stops the run" '[[ $rc == 0 ]] && grep -q "metered connection" "$R/out" && ! grep -q "^nix-store" "$R/log" && ! grep -q "^switch" "$R/log"'

# 7: on battery the run only refreshes the metrics.
setup; manifest "$NEW"; touch "$R/on-battery"
rc=$(run)
check "battery run writes metrics only" '[[ $rc == 0 ]] && ! grep -q "^curl" "$R/log" 2>/dev/null && [[ -n $(metric last_run_timestamp_seconds) && $(metric consecutive_failures) == 0 ]]'

# 8: failed attempts count up, skips leave the count, a success resets it.
setup; manifest "$NEW"; echo 99 >"$R/curl-fails"
rc=$(run); rc=$(run)
check "failed attempts counted" '[[ $(metric consecutive_failures) == 2 ]]'
check "no last success before the first one" '[[ -z $(metric last_success_timestamp_seconds) ]]'
touch "$R/on-battery"; rc=$(run)
check "battery skip keeps the count" '[[ $(metric consecutive_failures) == 2 ]]'
rm "$R/on-battery" "$R/curl-fails"; rc=$(run)
check "success resets the count" '[[ $rc == 0 && $(metric consecutive_failures) == 0 && -n $(metric last_success_timestamp_seconds) ]]'

# 8b: a reboot pending on its own is not a failure.
setup; manifest "$NEW"; touch "$R/session-active"
rc=$(run); rc=$(run)
check "already staged is not a failure" '[[ $(metric consecutive_failures) == 0 ]] && grep -q "already staged" "$R/out"'

# 9: the pending-boot clock starts once, survives later runs, restarts after a boot; booting into
# the staged system clears it and counts as a success, also on battery.
setup; mkdir "$R/store/new"; ln -sfn "$R/store/new" "$R/profile"; echo "$R/store/new" >"$R/state/staged"
touch "$R/on-battery"
rc=$(run)
check "pending boot since recorded" '[[ $(metric pending_boot) == 1 && $(metric pending_boot_since_timestamp_seconds) -gt 0 ]]'
echo "123 $R/store/old" >"$R/state/pending-since"; rc=$(run)
check "pending boot since kept" '[[ $(metric pending_boot_since_timestamp_seconds) == 123 ]]'
echo "123 /nix/store/previously-running" >"$R/state/pending-since"; rc=$(run)
check "pending boot since restarts after a boot" '[[ $(metric pending_boot) == 1 && $(metric pending_boot_since_timestamp_seconds) -gt 123 ]]'
ln -sfn "$R/store/new" "$R/current"; rc=$(run)
check "boot into it clears pending" '[[ $(metric pending_boot) == 0 && $(metric pending_boot_since_timestamp_seconds) == 0 && ! -f $R/state/pending-since ]]'
check "boot into it is a success, also on battery" '[[ -n $(metric last_success_timestamp_seconds) && ! -f $R/state/staged ]]'

# 10: a failed staging moved the profile but did not start the reboot clock.
setup; manifest "$NEW"; touch "$R/session-active" "$R/boot-fails"
rc=$(run)
check "failed staging is not a pending boot" '[[ $rc != 0 && $(metric pending_boot) == 0 && $(metric pending_boot_since_timestamp_seconds) == 0 && $(metric consecutive_failures) == 1 ]]'

# 11: skips leave the failure streak alone.
setup; manifest "$NEW"; echo 11 >"$R/state/failures"; echo 2026-12-07T00:00:00Z >"$R/state/applied-timestamp"
rc=$(run)
check "older generation keeps the failure count" '[[ $rc == 0 && $(metric consecutive_failures) == 11 ]]'
setup; manifest "$NEW"; echo 11 >"$R/state/failures"; echo "$NEW" >"$R/state/staged"; touch "$R/session-active"
rc=$(run)
check "already staged keeps the failure count" '[[ $rc == 0 && $(metric consecutive_failures) == 11 ]] && grep -q "already staged" "$R/out"'

# 12: up_to_date follows the advertised target even when the rollback guard skips it.
setup; manifest "$NEW"; echo "$R/store/old" >"$R/state/target"; echo 2026-12-07T00:00:00Z >"$R/state/applied-timestamp"
rc=$(run)
check "older advertised target is not up to date" '[[ $(metric up_to_date) == 0 && $(<"$R/state/target") == "$NEW" ]]'
touch "$R/on-battery"; rc=$(run)
check "battery run keeps that" '[[ $(metric up_to_date) == 0 ]]'

exit $fails
