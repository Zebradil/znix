---
name: gha-security-audit
description: "Audit a repository's GitHub Actions workflows for security weaknesses — script injection, pwn-request triggers, cross-step/cross-action secret exposure, over-broad GITHUB_TOKEN permissions, unpinned actions, self-hosted runner exposure — and report each finding with its attack scenario and a concrete fix (such as splitting untrusted steps into a separate job). Use when the user asks to audit, review or assess the security of GitHub Actions workflows, CI pipelines or `.github/workflows`, or invokes /gha-security-audit."
---

# GitHub Actions security audit

Read-only review of a repository's GitHub Actions configuration. Find the weaknesses an attacker could use to steal
secrets, escalate the `GITHUB_TOKEN`, or run their own code with your repository's trust, and give each a concrete fix.
**Change nothing** unless the user asks you to apply a fix afterwards.

## Scope

Audit, in the target repo (default: current working directory):

- `.github/workflows/*.yml` and `*.yaml` — the workflows.
- `action.yml` / `action.yaml` anywhere — composite and Docker actions in this repo.
- Reusable workflows called via `uses:` and local composite actions — follow them; a weakness there is inherited by
  every caller.

For each workflow, pull out: **triggers** (`on:`), top-level and per-job **`permissions:`**, each job's **runner**
(`runs-on`), every **`uses:`** reference, every **`${{ … }}`** expression, and every place a **secret** or
`GITHUB_TOKEN` is read. Those five facts drive the whole catalog below.

## Process

1. **Discover.** `fd -HI -e yml -e yaml . .github/workflows` and `fd -HI 'action\.ya?ml$'`. List what you found.
2. **Read every file.** Do not sample. A single unquoted `${{ github.event.* }}` is a critical bug; you cannot find it
   by skimming.
3. **Check each workflow against the catalog.** A finding is real only when the preconditions actually combine in
   *this* file (e.g. a `pull_request_target` trigger **and** a checkout of the PR head **and** a secret or write token
   in scope). Do not flag a pattern in isolation — state the specific lines that together make it exploitable.
4. **For a large repo** (many workflows, or reusable workflows across repos), fan out: one sub-agent per workflow or
   per theme, each returning only its findings. Keep raw file dumps out of your own context.
5. **Rank and report** (format below). Rank by exploitability, not by catalog order.

## The catalog

Grouped by what the attacker gains. Each: the weakness, why it bites, how to spot it, the fix.

### A. Attacker runs their own code with your repository's trust (highest severity)

- **Pwn request — `pull_request_target` / `workflow_run` that checks out untrusted code.** These triggers run in the
  **base** repository's context: full read/write `GITHUB_TOKEN` and access to repository secrets, even for a pull
  request from a fork. If the job then checks out the PR head (`ref: ${{ github.event.pull_request.head.sha }}` or
  `github.event.workflow_run.head_branch`) and builds, tests, or runs any script from it, attacker-controlled code runs
  with your secrets and token. Spot: `on: pull_request_target` or `on: workflow_run` combined with an `actions/checkout`
  of a head ref, or any `run:`/build of checked-out code.
  **Fix:** do not check out and execute untrusted code in a privileged trigger. Split the work: an **unprivileged**
  `pull_request` job (no secrets, read-only token) builds/tests the fork code and uploads results as an artifact; a
  separate `workflow_run`/`pull_request_target` job — holding the secrets but **checking out nothing from the fork** —
  consumes that artifact to comment, label, or deploy. This is the canonical "split into two jobs so untrusted code and
  secrets never share a job."

- **Self-hosted runner on a public repo.** `runs-on: self-hosted` (or a custom label) on a repo that accepts fork pull
  requests lets a fork's workflow run arbitrary code on your infrastructure, and the runner's filesystem/network often
  outlive the job. Spot: `self-hosted` runner + any fork-reachable trigger (`pull_request`). **Fix:** ephemeral,
  isolated (one-job-per-VM/pod) runners; require approval for fork PRs; never put long-lived credentials on the runner.

### B. Attacker injects shell commands (critical, very common)

- **Script injection via untrusted expression in `run:`.** Any `${{ … }}` that carries attacker-controllable text —
  `github.event.pull_request.title`, `.body`, `.head.ref` (branch name), `github.event.issue.title`/`.body`,
  `github.event.comment.body`, `github.event.*.commit.message`, `github.head_ref` — interpolated **directly** into a
  `run:` block is evaluated as shell before the script runs. A branch named `$(curl …|sh)` or a PR title with
  `"; …` executes. Spot: `run:` containing `${{ github.event.* }}`, `${{ github.head_ref }}`, or any input derived
  from them. **Fix:** never interpolate untrusted input into a shell. Bind it to an `env:` var and reference the shell
  variable quoted: `env: TITLE: ${{ github.event.pull_request.title }}` then `run: echo "$TITLE"`. For logic, use
  `actions/github-script` with `context`, which never shells out the value.

- **The same for composite-action inputs.** A composite action that puts `${{ inputs.foo }}` straight into `run:` is
  injectable through every caller. Same fix.

### C. Attacker reads secrets they were not given (the cross-step / cross-action channel)

- **Secrets visible to every step and action in the same job.** All steps in a job run as the same user on the same
  runner. A secret given to one step via `env:`, or inlined as `${{ secrets.X }}` in a `run:`, is readable by any other
  step of that job — and by any third-party action that step calls — through the process environment, `/proc`, and the
  runner's expanded script files. GitHub's log masking does **not** stop this; a step reshapes the bytes and prints
  them. Spot: a job that holds a secret **and** calls an unvetted third-party action or runs untrusted/forked code.
  **Fix:** keep secret-bearing work and untrusted/third-party steps in **separate jobs** (separate runners); give each
  job only the secrets it needs; prefer short-lived **OIDC** tokens over stored secrets. Treat every third-party action
  in a secret-bearing job as able to read those secrets.

- **Inlined secrets in `run:`.** `run: deploy --token ${{ secrets.TOKEN }}` writes the expanded secret into a script
  file under `RUNNER_TEMP` that later steps can read. Spot: `${{ secrets.* }}` inside a `run:` block. **Fix:** pass via
  `env:` and read `"$TOKEN"`; do not interpolate secrets into the command line.

- **`persist-credentials` left on.** `actions/checkout` stores the token in `.git/config` by default, where every later
  step can use it. If the job runs untrusted code after checkout, set `persist-credentials: false`.

### D. Attacker escalates the `GITHUB_TOKEN` (high)

- **Over-broad token permissions.** A workflow with no top-level `permissions:` block can get a broadly-scoped
  `GITHUB_TOKEN` (write to contents, packages, deployments, etc.), and `permissions: write-all` grants everything. Any
  code that runs in the job — including a compromised action — inherits it, enough to push commits, publish packages, or
  tamper with releases. Spot: missing top-level `permissions:`, or `write-all`, or per-job permissions wider than the
  job needs. **Fix:** set `permissions: {}` (or `contents: read`) at the top level and grant the minimum per job.

### E. Supply chain (high)

- **Unpinned action references.** `uses: owner/action@v4` or `@main` follows a mutable tag/branch; whoever controls that
  action can change what runs under your token and secrets at any time. Spot: any `uses:` with a tag, branch, or
  `@vN` instead of a 40-character commit SHA. **Fix:** pin to a full commit SHA (keep the human tag in a trailing
  comment), and let Dependabot/Renovate bump the SHAs. Flag unpinned third-party actions as higher risk than unpinned
  first-party (`actions/*`) ones.

- **Untrusted artifact / cache consumption.** Downloading an artifact produced by a fork's workflow, or a cache a fork
  could poison, and then executing it in a trusted job. Spot: `actions/download-artifact` or cache restore in a
  `workflow_run`/`pull_request_target` job. **Fix:** validate or treat as untrusted; do not execute.

### F. Lower severity but worth noting

- Dangerous trigger surface in general (`issue_comment`, `workflow_run`, `fork`) running with secrets.
- Secrets or tokens echoed, written to files committed to the repo, or exported to step outputs.
- Workflows with no concurrency control that a fork can spam to exhaust runners (DoS), on self-hosted especially.

## Report format

Produce a ranked list, most exploitable first. For each finding:

- **Title** — the weakness in a few words.
- **Severity** — critical / high / medium / low, by what the attacker gains and how reachable it is.
- **Location** — `file:line` (the specific lines that combine to make it exploitable).
- **Attack** — one concrete scenario: what an attacker does, what they get.
- **Fix** — the specific change, with a minimal before/after snippet when it clarifies (e.g. the two-job split, the
  `env:` indirection, the SHA pin).

End with a short **summary**: counts by severity, and the two or three changes that would remove the most risk. If you
found nothing exploitable, say so plainly and list the good practices already in place. Offer to apply the fixes; do not
edit workflows until the user agrees.

## Self-check

Before reporting, re-read each critical/high finding and confirm the preconditions truly co-occur in the cited file —
an isolated `pull_request_target` with no untrusted checkout, or a `${{ github.sha }}` (not attacker-controlled) in a
`run:`, is **not** a finding. Drop anything you cannot tie to specific lines.
