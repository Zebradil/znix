---
name: docs-write
description: Write docs pages and fix README passages to close the ready gaps from the docs-audit report (docs/.audit.md), every claim grounded in the code, one commit per gap in a single PR. Use when asked to write docs, fix docs gaps, close the next docs gap, or run docs-write on gap IDs such as G3 G5.
---

# docs-write

Close the ready gaps from `docs/.audit.md` in the consuming project (the current repository): for each gap, write or extend its `target`, update the gap, and commit; then open one PR for the whole run, or add to the open bootstrap PR. One commit per gap lets the reviewer read the PR commit by commit. The report format, field meanings included, is [../docs-audit/report-format.md](../docs-audit/report-format.md).

The page is **grounded**: every statement of behavior, default, flag, path, or number traces to a source read this run (code, tests, help output, existing docs, ADRs). A claim with no source, or a command you could not run, goes in an aside, never into plain prose:

```markdown
:::caution[Unverified]
What you believe and why it is unconfirmed, e.g. "not run: needs S3 credentials".
:::
```

## 1. Pick the gaps

Read `docs/.audit.md` from the main checkout. No report: say so, suggest `docs-audit`, stop.

A gap is **ready** when `fix-by` is `docs-write`, `status` is `open` or `partial`, and every `depends-on` gap is `resolved`, or is resolved earlier in this run.

- **Named** (`G3 G5`): take each ready one. Skip the others, naming the reason for each.
- **Not named**: take every ready gap.

Order them so each gap follows its `depends-on` gaps, then by highest severity, then lowest ID.

Nothing qualifies: say what blocks the candidates (e.g. every page gap `depends-on` an open `docs-bootstrap` gap), suggest `docs-bootstrap` or `docs-audit`, stop.

A `partial` gap: its `resolution` says what is left; that is its scope in this run.

Work in one git worktree on one feature branch for the whole run:

- **Bootstrap PR open**: a taken gap `depends-on` a gap whose `resolution` names a branch with an open PR (`gh pr list --head <branch> --state open`). Use that branch, in its existing worktree when it has one; its PR is this run's PR.
- **Otherwise**: a new branch from the default branch. Follow the project's `AGENTS.md`/`CLAUDE.md` for worktree location and branch naming; default branch name `docs/write-<yyyymmdd>`.

Then run steps 2 to 5 for each gap in order; a gap is done when its commit exists.

## 2. Read the sources

Done when you have read every `evidence` path and every seed the `action` names, the code behind each behavior the page will describe, and its tests. Then read the project voice: README, `CONTEXT.md` (use its terms, avoid its _Avoid_ words), and the existing pages nearest the target.

Build the CLI into a temp dir as in [docs-audit check 3](../docs-audit/SKILL.md#checks) and read `--help` for every command the page names.

## 3. Write

The gap's `area` sets the page's mode:

| Area | Mode | Shape |
|---|---|---|
| `getting-started` | tutorial | One path from nothing to a visible result; every step runnable; no options or alternatives |
| `guides` | how-to | Title names the task; prerequisites, then numbered steps; assumes the reader knows the basics |
| `concepts` | explanation | How it works and why; prose and tables, no step lists; link the ADRs for rationale |
| `readme`, `site.yaml` | fix in place | Edit only the lines or fields the evidence cites; revalidate `site.yaml` as in docs-audit check 1 |

New page: Starlight front matter with `title` and a one-sentence `description`, then body without an H1. Existing target: extend it; keep the hand-written sections and correct a false sentence in place.

- Concise and task-oriented: short sections, commands in fenced blocks with a language tag, defaults in tables.
- Link the generated reference for flag lists instead of copying them. `reference/` is generated: link it, leave it untouched, and leave `site.yaml` alone unless the gap's `target` is `site.yaml`.
- Link only pages that exist, with relative URLs ending in `/` (from `concepts/x.md`: `../../reference/cli/kasha-gc/`); the site is served under `/<project>/`. Files outside the site, such as ADRs, link by `<repo>/blob/main/<path>` with `repo` from `site.yaml`.
- Match the voice you read: person, tense, heading case, code-block style.
- Where the code and existing docs disagree, the code wins. Name the disagreement in the gap's PR section, with the gap that covers it when one exists; the page states only the code's behavior.

## 4. Verify

Done when:

- every command or snippet on the page was run in a temp dir (`mktemp -d`) with output matching what the page says, or sits in an Unverified aside naming why it was not run (credentials, network, another OS). Nothing runs against the user's real config, store, or remote. Behavior you cannot run is grounded by running the tests that cover it (build output in the temp dir);
- every behavior sentence has a source from step 2; list those sources as `path:line` in the gap's PR section;
- `docs/package.json` present: the site builds in the worktree with the new page.

## 5. Update the gap and commit

In the gap: set `status` to `resolved`, or `partial` when part of the `action` is unwritten or stated only inside an Unverified aside, and add `- resolution: branch <branch>; <what is left, when partial>`. `docs/.audit.md` tracked by git: edit it in the worktree and commit it with the page. Untracked: edit the main checkout's copy after opening the PR.

One commit per gap, holding that gap's changes only, Conventional Commits unless the project says otherwise: `docs: <what the page adds>`, with the gap ID in the body.

## 6. Ship

After the last gap's commit, push. New branch: open one PR with `gh pr create`. Bootstrap PR: append to its body with `gh pr edit <n> --body-file`. Sections: one per gap, in commit order, headed `G<n>: <title>`, with what the change covers, its sources, what is Unverified and why, and code-versus-docs disagreements. End the body with the `Closes` or `Refs` line the [`issue` field](../docs-audit/report-format.md#structure) prescribes, replacing any such line already there.

Reply with the PR URL and each gap ID with its new status, plus each skipped gap and why.
