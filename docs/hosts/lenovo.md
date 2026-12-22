# lenovo — ThinkPad T480s (family laptop)

Alis's laptop for video calls and browsing: GNOME, Chrome, Firefox, Zoom, Telegram, LibreOffice, the home Brother
printer. Administered over SSH as `suok` and deployed with colmena (tag `desktop`). Replaced an Arch install.

## Hardware

i7-8550U, 16 GB RAM, 512 GB Samsung NVMe, Intel 8265 WiFi, UEFI. The fingerprint reader (06cb:009a) and the LTE modem
are not configured. The battery holds about half its design capacity.

## Layout and state

- Disk: ESP + LUKS + btrfs (`/root`, `/home`, `/nix`), zram swap. No impermanence: the root is persistent.
- Host SSH key is pre-generated: private half in `secrets/hosts/lenovo/ssh_host_ed25519.key` (encrypted to the
  `zebradil` key only), public half beside it. Its age key is the `lenovo` recipient in `.sops.yaml`.
- `secrets/hosts/lenovo.yaml` holds `alis-password`, the hash carried over from the Arch install.
- WiFi: `DUST`, from the `wireless` key in `secrets/hosts/common.yaml`.
- Reachable as `lenovo.local` (avahi publishes it); the router's `lenovo.lan` follows whichever lease it saw last.

## Install

Back up everything worth keeping first: the install wipes the disk. Pick a time when the laptop is not needed.

1. Give the installer root on the Arch system: put the `zebradil` public key into `/root/.ssh/authorized_keys` and
   allow root key login in sshd, or give `zebradil` passwordless sudo.
2. Stage the host key and the LUKS passphrase (outside the extra-files tree):

   ```bash
   tmp=$(mktemp -d)
   install -d -m 755 "$tmp/root/etc/ssh"
   sops -d secrets/hosts/lenovo/ssh_host_ed25519.key > "$tmp/root/etc/ssh/ssh_host_ed25519_key"
   chmod 600 "$tmp/root/etc/ssh/ssh_host_ed25519_key"
   cp secrets/hosts/lenovo/ssh_host_ed25519.key.pub "$tmp/root/etc/ssh/ssh_host_ed25519_key.pub"
   read -rs 'pass?LUKS passphrase: ' && printf %s "$pass" > "$tmp/disk.key" && unset pass
   ```

3. Install. `--build-on remote` builds in the kexec environment on the laptop itself, so the closure is not built on
   macOS. Target the IP, not `lenovo.lan`: the kexec installer takes a new DHCP lease under the hostname
   `nixos-installer`, so the router's name for the laptop disappears mid-run.

   ```bash
   nix run github:nix-community/nixos-anywhere -- \
     --flake .#lenovo --build-on remote \
     --extra-files "$tmp/root" \
     --disk-encryption-keys /tmp/disk.key "$tmp/disk.key" \
     --target-host root@<ip>
   rm -rf "$tmp"
   ```

   The installer's own address can differ from the one used for kexec; find it in the router's lease list. If a run
   dies after kexec, the disk is still untouched: rerun against the installer's address with
   `--phases disko,install,reboot`.

4. After the first boot, restore her files into `/home/alis` (owned by `alis`), then let her sign in to Chrome,
   Telegram and Zoom.

## Updates

lenovo updates itself (`modules/nixos/pull-upgrade.nix`). CI builds `ciBuilds.x86_64-linux.lenovo-build` on main and
kasha publishes its manifest; an hourly timer reads kasha's latest alias for that attr
(`/latest/github.com/zebradil/znix/-/main/ciBuilds.x86_64-linux.lenovo-build.json`) from the LAN box `kasha.lan.zebradil.dev` first, then from
`znix.zebradil.dev` when away from home, and substitutes the one
`nixos-system-lenovo-*` path it lists. It never evaluates the flake or builds: a cache miss fails the run, and the next
run retries.

- On battery a run only refreshes the metrics. On a metered connection it skips too, checked again before each fetch
  round and before the download. Missed runs catch up (`Persistent=true`). A calendar event missed during suspend runs right on resume, often before
  Wi-Fi is back, so the manifest fetch tries both URLs up to six times, 10 s apart.
- Applied live only while no graphical session is active and unlocked, checked after the download and right before
  activation; otherwise, or when logind does not answer, staged for the next boot, and a later run while the laptop is
  locked or idle switches to it. A failed staging is retried. It never reboots.
- Never steps back to a generation older than the one it applied last; manifests carry the commit time, so a re-run of
  an old commit's CI does not look newer.
- Needs the realized toplevel in the cache, not only its `.drv`: CI realizes `lenovo-build` through nix-ci's
  `realize-filter`. The updater refuses a manifest without it.
- Enabled per host with `znix.pullUpgrade.enable`; `checks.x86_64-linux.pull-upgrade-script` runs the updater against
  stubs.
- Status: `systemctl status pull-upgrade`, `journalctl -u pull-upgrade`, and the `znix_pull_upgrade_*` metrics,
  pushed by vmagent:
  - last run, skips included;
  - last success: up to date, switched, or booted into the staged system (absent until the first);
  - consecutive failures: failed attempts in a row. A success or a successful staging resets it; battery and metered
    skips, an already staged system and an older published generation leave it as it is;
  - pending boot: a system the bootloader took waits for the next boot, and since when. The clock keeps running while
    newer generations are staged on top and restarts after a boot;
  - up to date: the running system is the last published target seen.

  Counters and timestamps live in `/var/lib/pull-upgrade`, so they survive reboots. myks-homelab's `vmks-pull-upgrade`
  rules alert on them.

Until lenovo leaves the colmena hive, `colmena apply --on lenovo` (targets `lenovo.local`) still works for a manual push.

## Printer

Brother DCP-L2530DW at `socket://192.168.1.35:9100`, declared with the `brlaser` DCP-L2537DW PPD; brlaser has no entry
for the L2530DW itself. The address comes from the router's DHCP pool, so pin it there. Avahi is on, so GNOME also
offers the printer driverlessly if it advertises AirPrint.
