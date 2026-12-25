# `env` tells the script how to reach Grafana, see grafana-sandbox.sh.
{
  writeShellApplication,
  curl,
  jq,
  env,
}:
writeShellApplication {
  name = "grafana-sandbox";
  runtimeInputs = [
    curl
    jq
  ];
  runtimeEnv = env;
  text = builtins.readFile ./grafana-sandbox.sh;
}
