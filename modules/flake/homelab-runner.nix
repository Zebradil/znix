{ config, lib, ... }:
let
  inherit (config.flake.lib) nixSettings;
in
{
  # Image for the job pods that brigada creates on the homelab k3s cluster. Jobs
  # evaluate here and send builds to daddy's store as the untrusted `nixci` user,
  # so the image carries the same Nix as daddy's daemon (both from this flake's
  # nixpkgs) and no build toolchains. No sudo: the runner user cannot escalate.
  perSystem =
    { pkgs, ... }:
    let
      # perSystem pkgs is plain nixpkgs; the image ships nix-fast-build and
      # nix-eval-jobs, which the workaround overlay patches.
      pkgs' = pkgs.extend config.flake.overlays.workarounds;

      # Native sidecar of the job pod: samples the runner container's cgroup and
      # leaves a usage record in its termination message. It ships in the runner
      # image, so the sidecar runs the image the pod already pulls.
      job-meter = pkgs'.buildGoModule {
        pname = "job-meter";
        version = "0.1.0";
        src = ./_job-meter;
        vendorHash = null; # standard library only
        env.CGO_ENABLED = 0;
      };
    in
    {
      packages = lib.optionalAttrs pkgs.stdenv.hostPlatform.isLinux {
        inherit job-meter;

        homelab-runner-image =
          let
            uid = "1001";
            home = "/home/runner";

            tools = pkgs'.buildEnv {
              name = "homelab-runner-tools";
              paths = with pkgs'; [
                bashInteractive
                coreutils
                diffutils
                findutils
                gawk
                gnugrep
                gnused
                gnutar
                gzip
                xz
                zstd
                procps
                which
                git
                openssh
                curl
                jq
                # nix-ci's update-lock-pr opens and merges the flake update PR with it.
                gh
                nix
                nix-fast-build
                # Image builds go to a remote BuildKit (buildx `remote` driver); there is no daemon here.
                docker-client
                github-runner
                job-meter
              ];
              pathsToLink = [
                "/bin"
                "/share"
              ];
            };

            nixConf = pkgs'.writeTextDir "etc/nix/nix.conf" ''
              experimental-features = nix-command flakes
              # Single-user store owned by the runner user.
              build-users-group =
              # Same caches as the hosts: the LAN kasha box first, so evaluation fetches and
              # --skip-cached lookups stay on the LAN instead of going out to R2.
              substituters = ${lib.concatStringsSep " " nixSettings.substituters}
              trusted-public-keys = ${lib.concatStringsSep " " nixSettings.trusted-public-keys}
              connect-timeout = ${toString nixSettings.connect-timeout}
            '';

            nss = pkgs'.dockerTools.fakeNss.override {
              extraPasswdLines = [ "runner:x:${uid}:${uid}:runner:${home}:/bin/bash" ];
              extraGroupLines = [ "runner:x:${uid}:" ];
            };
          in
          pkgs'.dockerTools.buildLayeredImageWithNixDb {
            name = "homelab-runner";
            contents = [
              tools
              nixConf
              nss
              pkgs'.dockerTools.binSh
              pkgs'.dockerTools.usrBinEnv
              pkgs'.dockerTools.caCertificates
            ];
            fakeRootCommands = ''
              mkdir -p .${home} tmp nix/store
              chmod 1777 tmp
              chown -R ${uid}:${uid} .${home} nix/var
              # Only the directory: store paths stay read-only, but the runner can add new ones.
              chown ${uid}:${uid} nix nix/store
            '';
            config = {
              User = "${uid}:${uid}";
              WorkingDir = home;
              Cmd = [ "/bin/run.sh" ];
              Env = [
                "HOME=${home}"
                "USER=runner"
                "PATH=/bin"
                "LANG=C.UTF-8"
                "RUNNER_ROOT=${home}"
                "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt"
                "NIX_SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt"
              ];
              Labels."org.opencontainers.image.source" = "https://github.com/Zebradil/znix";
            };
          };
      };
    };
}
