# Claude Code Guidelines for znix

## Architecture

This is a unified Nix configuration using the **dendritic pattern** with flake-parts.

- **Every `.nix` under `modules/`** is a flake-parts module auto-imported via `importTree`
- Modules register into `flake.nixosModules.*`, `flake.darwinModules.*`, or `flake.homeManagerModules.*`
- Hosts in `hosts/` are thin compositions that pull all modules from the appropriate namespace
- Users in `users/` wire system-level config + home-manager

### Shared AI agent assets (`ai/`)

The tool-agnostic agent asset tree lives at the repo root in `ai/` (`AGENTS.md`, `skills/`, `agents/`, `commands/`,
`statusline-command.sh`) — it is **not** owned by any single tool's module. Claude, OpenCode, Codex, and Cursor consume it via
the `znix.claude.assetsRoot` option, which defaults to `inputs.self + "/ai"`. `AGENTS.md` is the global instructions
file: Claude symlinks it to each profile's `CLAUDE.md`; OpenCode and Codex read it as `AGENTS.md`; Cursor renders it as an
always-on local-plugin rule. Vendored skills wire in separately via `znix.claude.extraSkillRoots` (see
`docs/vendored-skills.md`); a profile adds its own via `profiles.<name>.extraSkillRoots`. Private company skill repos
must never be referenced from this public repo — company flakes vendor them and extend these options.
MCP servers reach every Claude profile, opencode, Codex, and Cursor through `znix.mcpServers` (see
`docs/mcp-servers.md`).

## Key Patterns

### Adding a module

Create a `.nix` file under the appropriate `modules/` subdirectory. It must be a flake-parts module:

```nix
{ ... }: {
  flake.nixosModules.my-feature = { config, lib, ... }: { /* NixOS config */ };
}
```

### Optional NixOS features

Use `znix.<name>.enable` with `lib.mkEnableOption` + `lib.mkIf`.

### Module namespaces

- `modules/shared/` -> registers both `nixosModules` AND `darwinModules`
- `modules/darwin/` -> registers `darwinModules` only
- `modules/nixos/` -> registers `nixosModules` only
- `modules/home/` -> registers `homeManagerModules`
- `modules/flake/` -> `perSystem` (devShell, formatter, overlays)

## Commands

```bash
nix flake check                    # Validate
nix develop                        # Dev shell
nix fmt                            # Format with nixfmt-tree
nix build .#nixosConfigurations.tuxedo.config.system.build.toplevel
nh home switch . -c zebradil@tuxedo  # Activate this host's home
```

### Activation

Builds and evaluations are allowed. Run an activation command only after the user explicitly requests it in the current
conversation. Activation includes `nh home switch`, `home-manager switch`, `darwin-rebuild switch`, `nixos-rebuild
switch`, and `colmena apply`; do not infer consent from a configuration change or a successful build. Remote deploys
use colmena (`nix develop` provides the CLI). Hosts are registered in `modules/flake/colmena.nix`. See
`docs/adr/0003-colmena-deploy.md`.

## Secrets

Managed with sops-nix. See `docs/secrets.md`. Never commit unencrypted secrets.

## Workarounds

Temporary fixes for upstream breakage (a package pin or override, or a NixOS/darwin/Home Manager module fragment) are
entries under `modules/flake/workarounds/`, one per file, each with a probe that builds once the fix is no longer
needed. A weekly workflow probes against the updated lock and opens the removal PR. Never inline a temporary fix in the
module that consumes it. The framework is exported as `flakeModules.workarounds`; see `docs/workarounds.md`.

## Project constraints

### Claude Code marketplace independence

The Claude Code profile machinery here is also consumed by downstream flakes whose profiles are restricted to a
private marketplace with a limited plugin set — the official `claude-plugins-official` marketplace is unavailable
to them.

So any Claude Code feature that depends on a marketplace must be provided in a **marketplace-independent** way, or it
silently won't work there. The LSP wiring follows this: a local `znix-lsp@skills-dir` plugin (no marketplace)
rendered from `znix.lsp.servers`. Prefer uniform, marketplace-independent mechanisms, and provision all agent tool
binaries via Nix store paths (no tool-side auto-install).

## Agent skills

### Issue tracker

Issues tracked in GitHub Issues (`gh` CLI). External PRs are also a triage surface. See `docs/agents/issue-tracker.md`.

### Triage labels

Default label vocabulary (`needs-triage`, `needs-info`, `ready-for-agent`, `ready-for-human`, `wontfix`). See
`docs/agents/triage-labels.md`.

### Domain docs

Single-context: `CONTEXT.md` + `docs/adr/` at repo root. See `docs/agents/domain.md`.
