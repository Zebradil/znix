_: {
  workarounds.nix-eval-jobs-resolver-store = {
    file = "modules/flake/workarounds/nix-eval-jobs-resolver-store";
    package = "nix-eval-jobs";
    # The homelab runner pods are the only place it bites: nix-fast-build's
    # --skip-cached runs nix-eval-jobs --check-cache-status there.
    systems = [ "x86_64-linux" ];
    reason = "With --check-cache-status and no --eval-store, nix-eval-jobs opens the local store twice in one process and intermittently dies with SIGBUS in SQLite's WAL index; NixOS/nix-eval-jobs#481 fixed the same double open in the workers but not in the cache-status resolver (fix proposed in NixOS/nix-eval-jobs#486).";
    override = _pkgs: old: {
      patches = (old.patches or [ ]) ++ [ ./_resolver-store.patch ];
    };
    # The crash is intermittent at runtime, so a successful build proves
    # nothing; look for the double open in the source instead. An upstream fix
    # worded differently from the worker fix also clears this, and the patch
    # then stops applying, so the removal PR is the one to merge.
    fixed =
      pkgs:
      pkgs.runCommand "nix-eval-jobs-resolver-opens-store-once" { } ''
        src=${pkgs.nix-eval-jobs.src}/src/nix-eval-jobs.cc
        if grep -zq 'openStore(args\.evalStoreUrl),[[:space:]]*nix_eval_jobs::openStore()' "$src"; then
          echo "$src: makeCacheStatusResolver still opens the store twice" >&2
          exit 1
        fi
        touch $out
      '';
  };
}
