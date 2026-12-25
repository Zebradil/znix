_: {
  flake.modules.homeManager.grafana-sandbox =
    {
      config,
      lib,
      pkgs,
      ...
    }:
    let
      token = config.sops.secrets.grafana-sandbox-token;
    in
    {
      options.znix.grafanaSandbox.enable = lib.mkEnableOption "`grafana-sandbox`, which uploads dashboard drafts to the homelab Grafana";

      config = lib.mkIf config.znix.grafanaSandbox.enable {
        # sops-nix home import + age.keyFile come from the shared home `sops` module.
        sops.secrets.grafana-sandbox-token = {
          sopsFile = ../../secrets/homelab-grafana.yaml;
          key = "token";
        };

        home.packages = [
          (pkgs.callPackage ./grafana-sandbox/_package.nix {
            env.GRAFANA_SANDBOX_TOKEN_FILE = token.path;
          })
        ];
      };
    };
}
