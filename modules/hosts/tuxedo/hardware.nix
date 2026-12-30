{ inputs, ... }:
{
  flake-file.inputs.hardware.url = "github:NixOS/nixos-hardware";

  flake.modules.nixos.tuxedo-hardware =
    { pkgs, ... }:
    {
      imports = [ inputs.hardware.nixosModules.tuxedo-infinitybook-pro14-gen9-amd ];

      hardware = {
        enableRedistributableFirmware = true;

        # - ashell uses org.freedesktop.UPower.PowerProfiles — the power-profiles-daemon D-Bus API
        # - tailord exposes com.tux.Tailor.Performance — its own separate D-Bus API
        #
        # They are incompatible. Switching from power-profiles-daemon to tailord would break ashell's power profile indicator and toggle.
        # tuxedo-rs.enable = true;
        # tuxedo-rs.tailor-gui.enable = true;
        tuxedo-drivers.enable = true;

        # Load amdgpu in initrd alongside thunderbolt. Otherwise thunderbolt
        # discovers a dock attached at boot before amdgpu's DP IN adapters are
        # ready, tears down the firmware DP tunnel and fails to allocate a new
        # one ("failed to allocate DP resource"), so external displays stay
        # dark until the dock is replugged.
        amdgpu.initrd.enable = true;
      };

      boot = {
        kernelPackages = pkgs.linuxKernel.packages.linux_xanmod_latest;
        kernelParams = [
          # Fix external monitor flickering via USB4/Thunderbolt dock (DPIA AUX failures).
          # Disabling scatter-gather display buffers prevents link training resets.
          "amdgpu.sg_display=0"

          # --- AMD Display Flicker Mitigations ---

          # 1. Disable Adaptive Backlight Management (ABM)
          # Fixes split-second brightness changes/pulses when switching between
          # light and dark windows. ABM dynamically dims the backlight while boosting
          # pixel brightness to save battery, but transitions can be jarring.
          # "amdgpu.abmlevel=0"

          # 2. Disable Panel Self Refresh (PSR)
          # Uncomment if you still experience micro-stutters or flickers when the
          # screen wakes up from a static state (e.g., when moving the mouse).
          # Add bit 0x10 to the dcdebugmask below; a second dcdebugmask= overrides the first.

          # 3. Disable FreeSync / Variable Refresh Rate (VRR) LFC Flicker
          # Uncomment if you use VRR and experience brightness flickers caused by
          # Low Framerate Compensation (LFC) suddenly altering the panel's voltage.
          # "amdgpu.freesync_video=0"

          # dcdebugmask is a bitmask; every bit goes into this one value:
          # 0x800 disables DCN 3.5 IPS: fixes external-DP black flashes on Strix over Thunderbolt.
          # 0x400 disables Panel Replay: kernel 7.2 logs handle_hpd_irq_replay_sink DPCD read
          #       failures on eDP, suspected cause of periodic backlight dips.
          "amdgpu.dcdebugmask=0xc00"

          # Blank text consoles after 60 s without input. The LUKS passphrase prompt
          # has no idle daemon and would otherwise keep the screen lit indefinitely.
          "consoleblank=60"
        ];
        initrd = {
          availableKernelModules = [
            "nvme"
            "xhci_pci"
            "thunderbolt"
            "usb_storage"
            "sd_mod"
          ];
          kernelModules = [ "kvm-amd" ];
        };
      };

      # Firmware for the Thunderbolt dock comes from LVFS.
      services.fwupd.enable = true;

      services.udev.extraRules = ''
        # Let Vial WebHID access Vial keyboards from browser.
        KERNEL=="hidraw*", SUBSYSTEM=="hidraw", ATTRS{serial}=="*vial:f64c2b3c*", MODE="0660", GROUP="users", TAG+="uaccess", TAG+="udev-acl"
        # Let Keychron Launcher WebHID access Keychron devices from browser. Matches the vendor only,
        # because the receiver and a cabled mouse have different product IDs.
        KERNEL=="hidraw*", SUBSYSTEM=="hidraw", ATTRS{idVendor}=="3434", MODE="0660", GROUP="users"
      '';
    };
}
