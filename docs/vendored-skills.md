# Vendored AI Skills

External agent skills ([mattpocock/skills](https://github.com/mattpocock/skills),
[DietrichGebert/ponytail](https://github.com/DietrichGebert/ponytail),
[stablyai/orca](https://github.com/stablyai/orca),
[Zebradil/docs-kit](https://github.com/Zebradil/docs-kit)) are vendored
into the repo with [vendir](https://carvel.dev/vendir/) rather than pulled as
flake inputs. The synced files are committed, so every upstream update lands as a
reviewable diff instead of an opaque lock bump.

## Layout

```
vendir.yml            Declares sources, include/exclude paths
vendir.lock.yml       Pins the resolved commit SHA (do not edit by hand)
vendor/
  mattpocock-skills/
    engineering/<skill>/
    productivity/<skill>/
  ponytail/
    hooks/ skills/ commands/ .opencode/ .cursor/
  orca-skills/<skill>/
  docs-kit/<skill>/
```

## How it wires in

`vendir.yml` strips the upstream `skills/` prefix (`newRootPath`) so each skill
bundle lands directly under `engineering/` or `productivity/`. The
`znix.claude.extraSkillRoots` option (in `modules/home/claude/claude.nix`)
defaults to those two directories plus `vendor/orca-skills`. Claude, OpenCode, Codex, and Cursor symlink bundles
into their native skill locations. Claude honours per-profile `excludeAssets.skills`.

`docs-kit` is personal-only: `mkPersonalProfile` adds it through the per-profile
`profiles.<name>.extraSkillRoots`, so neither company profiles nor OpenCode,
Codex, and Cursor see it.

No `.nix` change is needed to add or drop a skill from an already-vendored
source — `vendir sync` rewrites the tree and the modules pick it up. Cursor
excludes skills without compatible runtime support; see issue #113.

Cursor loads the local `znix` plugin from `~/.cursor/plugins/local/znix`; reload
or restart Cursor after a Home Manager switch. The CLI is Grok Build (`grok`,
also installed as `agent` and `cursor-agent`). It reads `~/.cursor/skills` and
`~/.cursor/mcp.json` directly, the plugin's rules through the `~/.cursor/rules`
link, and its own copies of the agent and command under `~/.grok`.

`ponytail` is consumed differently: `modules/home/{claude,opencode}/ponytail.nix`
and `modules/home/cursor.nix` reference `inputs.self + "/vendor/ponytail/..."`
directly. Cursor uses upstream `.cursor/rules/ponytail.mdc` and skill bundles;
Claude/OpenCode retain their native dynamic integrations. Its Claude hooks
register `SessionStart`, `UserPromptSubmit` and `SubagentStart` (see
`mkPonytailHooks` in `claude/claude.nix`), and the per-addon
statusline badges are stacked by `modules/home/claude/statusline.nix` rather than
by either addon. The opencode plugin (`.opencode/plugins/ponytail.mjs`) resolves
its siblings via realpath-relative requires, so the whole `vendor/ponytail`
subtree is vendored intact and only the `.mjs` is symlinked. `modules/home/codex.nix`
links the skill bundles into `~/.codex/skills` and registers the same three hooks in
`~/.codex/hooks.json`, exporting `PLUGIN_DATA` so the scripts emit Codex's hook schema.

Caveman ([JuliusBrussee/caveman](https://github.com/JuliusBrussee/caveman)) is
not vendir-managed. Its terse response style is a section of `ai/AGENTS.md`, and
the `caveman-commit` / `caveman-review` skills were copied from v1.10.0 into
`ai/skills/` (MIT license beside each) and are maintained in-repo. Later upstream
releases add a proxy server this setup has no use for.

## Updating

```bash
nix develop                            # vendir is in the dev shell
vendir sync                            # re-resolves every source
vendir sync --directory vendor/ponytail # or bump a single source
git add vendor vendir.lock.yml
```

`stablyai/orca` has refs differing only in case, so on a case-insensitive
filesystem (macOS default) its fetch fails with "references that only differ in
casing". Sync it with reftable ref storage:

```bash
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=init.defaultRefFormat GIT_CONFIG_VALUE_0=reftable \
  vendir sync --directory vendor/orca-skills
```

The orca skills are thin stubs that call the `orca` binary (`orca skills get
...`), which comes from the Orca desktop app, not from Nix.

`vendir sync` (no flag) re-resolves *all* sources, so a bare sync bumps every
pinned SHA. Use `--directory vendor/<name>` to update one source in isolation
and keep the others pinned.

Review the resulting diff before committing — these are prompts that steer agent
behaviour, so changes are worth reading. New files must be staged before Nix
evaluates them (untracked files are invisible to flakes).

## Adding a source

Add a directory entry to `vendir.yml`. Use `includePaths` / `excludePaths` to
select what to vendor and `newRootPath` to flatten, then point a consumer at it
(e.g. extend `extraSkillRoots`). Example exclusions in the current config:

- `skills/**/README.md` — category docs, not skills.

## Verify

```bash
nix flake check
hmf=$(nix build '.#darwinConfigurations.<host>.config.home-manager.users.<user>.home-files' \
  --no-link --print-out-paths)
ls "$hmf/.config/personal-claude/skills"     # Claude
ls "$hmf/.config/opencode/skills"            # opencode
ls "$hmf/.codex/skills"                      # Codex
ls "$hmf/.cursor/skills"                     # Cursor
```
