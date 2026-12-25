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
          (pkgs.writeShellApplication {
            name = "grafana-sandbox";
            runtimeInputs = [
              pkgs.coreutils
              pkgs.curl
              pkgs.jq
            ];
            runtimeEnv.GRAFANA_SANDBOX_TOKEN_FILE = token.path;
            text = builtins.readFile ./grafana-sandbox/grafana-sandbox.sh;
          })
        ];
      };
    };
}
