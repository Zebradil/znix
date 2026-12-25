---
name: grafana-sandbox
description: Test a Grafana dashboard in the live homelab Grafana (grafana.zebradil.dev) with `grafana-sandbox` - upload a draft from a JSON file, screenshot it, delete it. Use when creating or changing a homelab dashboard, or before starting a local Grafana to preview one.
allowed-tools: Bash(grafana-sandbox *)
---

# grafana-sandbox

Drafts go to the "Agent sandbox" folder, the only place the tool can write.
Provisioned dashboards come from git and stay untouched. If the command is
missing, the host has not enabled `znix.grafanaSandbox`; tell the user.

## Loop

1. `grafana-sandbox push dashboard.json` uploads the file as `sandbox-<UID>`,
   overwriting the previous draft, and prints its URL.
2. `grafana-sandbox shot <uid> draft.png` renders it. Read the PNG and check the
   panels for missing data, wrong units and unreadable labels.
3. Edit the file and repeat until the screenshot is right.
4. `grafana-sandbox delete <uid>` removes the draft. The JSON file belongs in
   git, under its real UID.

## Screenshots

Arguments after the PNG path are dashboard URL parameters:

- another time range: `from=now-1h to=now`
- one panel: `viewPanel=<panel id>`
- another tab of a schema v2 dashboard: `dtab=<tab title slug>`
- a variable: `var-<name>=<value>`
- the full page: `height=-1`

## Limits

Use a local Grafana only for version upgrades, plugins, `grafana.ini` and
sidecar provisioning. A file with import placeholders such as
`${DS_PROMETHEUS}` is uploaded as is, so replace them first.
