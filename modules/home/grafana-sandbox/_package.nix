# `env` tells the script how to reach Grafana, see grafana-sandbox.sh.
{
  writeShellApplication,
  coreutils,
  curl,
  jq,
  env,
}:
writeShellApplication {
  name = "grafana-sandbox";
  runtimeInputs = [
    coreutils
    curl
    jq
  ];
  runtimeEnv = env;
  text = builtins.readFile ./grafana-sandbox.sh;
}
