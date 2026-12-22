_: {
  # Unattended pull upgrades for a host that is often offline or in use (a
  # family laptop), instead of colmena pushing to it. CI builds the host's
  # `ciBuilds.x86_64-linux.<host>-build` toplevel on main and kasha publishes the
  # generation manifest; kasha's latest alias names the newest one at a fixed
  # URL. The host only substitutes that toplevel: it never evaluates the flake
  # and never builds, so a cache miss is a failed run that the next one retries.
  #
  # The new system is switched to only while nobody uses the machine (no
  # active, unlocked, non-idle graphical session), checked right before
  # activation; otherwise, or when logind cannot tell, it is staged for the
  # next boot, and a later idle run switches to it. It never reboots.
  #
  # CI realizes the toplevel only for attrs in znix's `realize-filter`
  # (.github/workflows/ci.yaml); a host enabling this must be listed there.
  flake.modules.nixos.pull-upgrade =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      cfg = config.znix.pullUpgrade;
      host = config.networking.hostName;
      attr = "ciBuilds.x86_64-linux.${host}-build";
      # The LAN box answers first: it has new generations before they reach
      # R2. Away from home its name does not resolve, so R2 answers.
      urls = map (base: "${base}/latest/github.com/zebradil/znix/-/main/${attr}.json") [
        "https://kasha.lan.zebradil.dev"
        "https://znix.zebradil.dev"
      ];
      textfileDir = "/run/node-exporter-textfile";

      pull-upgrade = pkgs.writeShellApplication {
        name = "pull-upgrade";
        runtimeInputs = [
          config.nix.package
          config.systemd.package
          pkgs.coreutils
          pkgs.curl
          pkgs.gnugrep
          pkgs.jq
        ];
        text = ''
          state="$STATE_DIRECTORY"
          now=$(date +%s)
          current=$(readlink -f /run/current-system)
          target=""

          # Outcome of this run for the failure counter: fail from the fetch on
          # until a path below ends it as ok; reset to empty by the skips that
          # are neither (battery, metered connection, already staged, older
          # published generation), which leave the count as it is.
          result=""

          # The textfile collector reads whatever is there, so every exit path
          # leaves a complete file. It lives in /run; what must outlive a
          # reboot is kept in $state.
          write_metrics() {
            local running profile staged="" since="" since_running="" pending=0 pending_since=0 up_to_date=0 failures=0 known_target=""
            running=$(readlink -f /run/current-system)
            profile=$(readlink -f /nix/var/nix/profiles/system)
            [[ -f $state/failures ]] && failures=$(<"$state/failures")
            case $result in
              fail) failures=$((failures + 1)) ;;
              ok) failures=0 ;;
            esac
            echo "$failures" >"$state/failures"
            # Pending only once the bootloader took the profile: the staged
            # marker is written after that. The clock keeps the running system
            # it started under, so staging a newer generation keeps it and a
            # boot restarts it.
            [[ -f $state/staged ]] && staged=$(<"$state/staged")
            if [[ -n $staged && $staged == "$profile" && $profile != "$running" ]]; then
              pending=1
              [[ -f $state/pending-since ]] && read -r since since_running <"$state/pending-since"
              if [[ -z $since || $since_running != "$running" ]]; then
                since=$now
                echo "$since $running" >"$state/pending-since"
              fi
              pending_since=$since
            else
              rm -f "$state/pending-since"
            fi
            [[ -f $state/target ]] && known_target=$(<"$state/target")
            [[ -n $known_target && $known_target == "$running" ]] && up_to_date=1
            metric() {
              printf '# HELP znix_pull_upgrade_%s %s\n# TYPE znix_pull_upgrade_%s gauge\nznix_pull_upgrade_%s %s\n' \
                "$1" "$2" "$1" "$1" "$3"
            }
            tmp=$(mktemp -p ${textfileDir})
            {
              metric last_run_timestamp_seconds "Start of the last run, battery and metered skips included." "$now"
              metric consecutive_failures "Upgrade attempts in a row that failed; skips do not count." "$failures"
              metric pending_boot "1 while a staged system waits for the next boot." "$pending"
              metric pending_boot_since_timestamp_seconds "First run that saw the pending boot, 0 when none." "$pending_since"
              metric up_to_date "1 when the running system is the last published target seen." "$up_to_date"
              # Absent until the first success: 0 would read as 1970.
              if [[ -f $state/last-success ]]; then
                metric last_success_timestamp_seconds "Last run that reached the published target." "$(<"$state/last-success")"
              fi
            } >"$tmp"
            chmod 0644 "$tmp"
            mv "$tmp" ${textfileDir}/pull-upgrade.prom
          }
          trap write_metrics EXIT

          # Booting into the staged system completes that upgrade, and a run
          # on battery may be the first to see it.
          if [[ -f $state/staged && $(<"$state/staged") == "$current" ]]; then
            rm -f "$state/staged"
            echo "$now" >"$state/last-success"
          fi

          # The unit runs on battery too, only to keep the metrics current
          # after a boot on battery; the upgrade itself waits for AC.
          if ! systemd-ac-power; then
            echo "on battery, skipping"
            exit 0
          fi

          # NMMetered: 1 yes, 3 guess-yes. A phone hotspot is the case to avoid.
          # Checked before every fetch round and again before the download:
          # the connection can change while a run waits for the network.
          skip_if_metered() {
            local metered
            metered=$(busctl get-property org.freedesktop.NetworkManager /org/freedesktop/NetworkManager \
              org.freedesktop.NetworkManager Metered 2>/dev/null | cut -d' ' -f2 || true)
            if [[ $metered == 1 || $metered == 3 ]]; then
              echo "metered connection, skipping"
              result=""
              exit 0
            fi
          }

          # A calendar event missed during suspend runs right on resume, often
          # before Wi-Fi and DNS are back (network-online.target only gates
          # boot), so the whole URL list is retried for about a minute.
          # Retrying each URL on its own would stall every run away from home
          # on the unresolvable LAN name.
          result=fail
          manifest=""
          for attempt in 1 2 3 4 5 6; do
            skip_if_metered
            for url in ${lib.escapeShellArgs urls}; do
              if manifest=$(curl -fsS --connect-timeout 5 --max-time 60 "$url"); then
                echo "latest manifest from $url"
                break 2
              fi
            done
            if ((attempt < 6)); then sleep 10; fi
          done
          if [[ -z $manifest ]]; then
            echo "latest manifest unreachable, retrying next run"
            exit 0
          fi

          # Exactly one realized toplevel of this host: a signed toplevel of
          # another host would substitute just as well, and its .drv recipe
          # (also in the manifest) would need building. A manifest for
          # anything else is an error that names what it got, not jq's silent
          # exit 4 of an empty select.
          target=$(jq -er --arg attr ${lib.escapeShellArg attr} --arg host ${lib.escapeShellArg host} '
            if .version == 3 and .flake == "github.com/zebradil/znix" and .branch == "main" and .attr == $attr then .
            else error("manifest is not znix main \($attr): version \(.version), flake \(.flake), branch \(.branch), attr \(.attr)") end
            | [.closure[] | select(test("^/nix/store/[0-9a-z]{32}-nixos-system-\($host)-[0-9][^/]*$") and (endswith(".drv") | not))]
            | if length == 1 then .[0] else error("want one toplevel, got \(length)") end
          ' <<<"$manifest")
          stamp=$(jq -r .timestamp <<<"$manifest")
          echo "$target" >"$state/target"

          # RFC 3339 UTC timestamps compare as strings. Never step back to an
          # older generation, whatever the alias says.
          if [[ -f $state/applied-timestamp && $stamp < $(<"$state/applied-timestamp") ]]; then
            echo "published generation $stamp is older than the applied one, skipping"
            result=""
            exit 0
          fi

          if [[ $target == "$current" ]]; then
            rm -f "$state/staged"
            echo "$now" >"$state/last-success"
            echo "up to date: $target"
            result=ok
            exit 0
          fi

          # Succeeds only when logind answers and no graphical session is
          # active, unlocked and not idle; an error counts as in use.
          machine_free() {
            local sessions id props
            sessions=$(loginctl list-sessions --no-legend) || return 1
            while read -r id _; do
              [[ -n $id ]] || continue
              props=$(loginctl show-session "$id" -p Class -p Type -p Active -p LockedHint -p IdleHint) || return 1
              if grep -qx Class=user <<<"$props" \
                && grep -qxE 'Type=(x11|wayland)' <<<"$props" \
                && grep -qx Active=yes <<<"$props" \
                && grep -qx LockedHint=no <<<"$props" \
                && grep -qx IdleHint=no <<<"$props"; then
                return 1
              fi
            done <<<"$sessions"
          }

          skip_if_metered
          echo "realising $target"
          nix-store --realise "$target" --option max-jobs 0 --option builders "" >/dev/null

          # Decided after the download, which can take long enough for
          # someone to sit down at the machine.
          op=boot
          if machine_free; then op=switch; fi
          staged=""
          [[ -f $state/staged ]] && staged=$(<"$state/staged")
          if [[ $op == boot && $staged == "$target" ]]; then
            echo "already staged for next boot: $target"
            result=""
            exit 0
          fi

          nix-env -p /nix/var/nix/profiles/system --set "$target"
          echo "switch-to-configuration $op"
          "$target/bin/switch-to-configuration" "$op"
          echo "$stamp" >"$state/applied-timestamp"
          if [[ $op == boot ]]; then
            # Written only once the bootloader took it, so a failed staging
            # is retried.
            echo "$target" >"$state/staged"
          else
            rm -f "$state/staged"
            echo "$now" >"$state/last-success"
          fi
          result=ok
        '';
      };
    in
    {
      options.znix.pullUpgrade.enable = lib.mkEnableOption "unattended upgrades pulled from the CI-built toplevel";

      config = lib.mkIf cfg.enable {
        services.prometheus.exporters.node.extraFlags = [ "--collector.textfile.directory=${textfileDir}" ];
        systemd.tmpfiles.rules = [ "d ${textfileDir} 0755 root root -" ];

        systemd.services.pull-upgrade = {
          description = "Pull and apply the newest CI-built system";
          # The switch it runs would otherwise restart this very unit mid-run.
          restartIfChanged = false;
          stopIfChanged = false;
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          serviceConfig = {
            Type = "oneshot";
            ExecStart = lib.getExe pull-upgrade;
            StateDirectory = "pull-upgrade";
            Nice = 19;
            IOSchedulingClass = "idle";
          };
        };

        systemd.timers.pull-upgrade = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = "hourly";
            # Catch up after days asleep or offline.
            Persistent = true;
            RandomizedDelaySec = "15min";
          };
        };
      };
    };
}
