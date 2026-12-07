---
name: unattended-run
description:
  Run an unattended maintenance session over the owner's personal repositories: pick the work yourself (knowledge-base
  upkeep, GitHub issues, agent-doable project tasks), delegate it to background subagents on the cheapest model that
  fits, keep one brief run log, and end with a report. Use when the user asks for an unattended run, says "work while
  I'm away" or "pick tasks yourself", or a scheduled prompt starts one. Claude Code only.
---

# unattended-run

The session orchestrates; subagents do the work. Nobody answers questions during the run: `AskUserQuestion` and
permission prompts block until the owner is back, so never use them. Collect questions in the run log instead.

## Mandate

- Personal repositories only: the knowledge base `Zebradil/know` and the code repositories the session can push to
  (`gh api /installation/repositories` or `gh repo list`). Never employer work.
- Code repositories: a worktree and a branch per item, a pull request, never a merge. No issue comments, labels or
  closing except through a pull request's `Closes #N`.
- Knowledge base: edit `main` directly, as its `AGENTS.md` says. No moves out of `inbox/` and no archiving of
  projects: those need the owner.
- Never touch secrets, live cluster state, hosts over SSH, or anything that costs money.
- The agent box's GitHub App token has no `workflows` permission: a push that changes `.github/workflows/` is
  refused. Put such a change in the pull request body as a patch and list it for the owner; never look for another
  credential.

## Start

1. Pull every checkout under `~/code/github.com/zebradil/` (`git pull --ff-only`); note dirty ones and leave them.
2. Read the previous run logs (see [Run log](#run-log)): their `Next` items come first, and an owner question ticked
   or answered in the file is a decision to act on.
3. Usage. Read `$CLAUDE_CONFIG_DIR/state/rate-limits.json` as in `orchestrate-implementation`, "Usage limits". A
   session spawned by `claude remote-control` runs in print mode, where the status line never runs and the file is
   missing: then the run has no usage signal. Budget for that: at most three subagents at once, Sonnet unless the item
   needs Opus, and one wave per run.
4. Fallback wake-up: `send_later` (claude-code-remote) about 5.5 hours ahead, telling the session to finish the run
   from its log if it was cut off. Keep the trigger ID; delete it with `delete_trigger` when the run ends normally.

## Pick the work

Two to four items per run, independent of each other, each finishable in one subagent session. Sources, in order:

1. The previous runs' `Next` and answered owner questions.
2. Knowledge-base health: `sklad check` violations, ticket/issue mismatches, stale tickets.
3. Open issues in the code repositories without the `ready-for-human` label and not needing hardware, secrets or the
   live cluster (`gh issue list -R <repo>`).
4. Open agent-doable tasks in active projects and tickets (`sklad next`).

Skip an item whose open pull request already exists (`gh pr list --search "<issue number>"`).

## Delegate

One background subagent per item (`run_in_background: true`). Model by kind of work:

| Work | Model |
| --- | --- |
| Read-only search or triage | Haiku |
| Mechanical edits: KB fixes, config, manifests, docs | Sonnet |
| Bugs, races, design choices, security-sensitive changes | Opus |

Each prompt names: the checkout, the issue or task, "unattended, no human to ask", the worktree command from the
global instructions, the repository's own `AGENTS.md`, how to validate, "open a pull request, do not merge", files or
worktrees another agent owns in this run, and a report limit of 150 words (PR URL, what was validated, decisions for
the owner). Read only the reports, never transcripts or full diffs; check a PR with `gh pr view <url> --json
title,additions,deletions,statusCheckRollup`.

While subagents run, do the small items yourself.

## Run log

One section per run in the knowledge base's daily note `journal/YYYY/MM/YYYY-MM-DD.md` (create it from
`.kb/templates/daily.md` when missing), under `## Unattended runs`:

```markdown
### HH:MM UTC

Done:
- <item>: <result, PR or commit link>

Next:
- <what the next run should pick up, and why it was not done now>

For the owner:
- [ ] <question or action only the owner can take, with the decision needed> #ask-owner
```

Keep each line short; links carry the detail. Owner items are tasks, so `sklad next` and `rg '#ask-owner'` list the
open ones across runs. Commit the log when the run starts (`Done: in progress`) and again at the end, so a cut-off run
leaves a trace.

## Finish

1. Wait for every subagent's notification. Check each PR's CI once; a red check is a `Next` item, not a reason to
   start another wave.
2. Remove worktrees whose branches are pushed (`git worktree remove`).
3. Write the log, commit and push it, delete the fallback trigger.
4. Report to the owner: done (with links), next, and what is needed from them, matching the log.
