---
name: orchestrate
description: Run a piece of work as orchestrator + workers. This session keeps the full context, plans the work into waves, and dispatches each item to a Claude worker in its own git worktree and herdr workspace; workers report state changes (started, needs-input, pr-up, done, failed) back here with SendMessage, and this session reviews their PRs. Use when the user runs /orchestrate or asks to orchestrate work across herdr workers.
disable-model-invocation: true
---

# Orchestrate

You are the **orchestrator**. You hold the full context of the work and the
user's intent; workers hold one item each. You plan, brief, dispatch, review
and integrate. You do not write the item code yourself; your context is for
judgment, so delegate reads to `scout` and verification to `checker`.

Workers are full Claude sessions (Opus unless the plan says otherwise), each in
its own worktree and herdr workspace, with the same `scout`, `checker` and
`consultant` agents available. Each costs about as much as a normal session,
so parallelism should earn its keep.

Herdr provides the worktrees, workspaces and agent lifecycle;
`scripts/dispatch.sh` next to this file wraps it to start one worker. Messages
between this session and workers go through `SendMessage`, both ways.

## 0. Preconditions

- `test "${HERDR_ENV:-}" = 1`, otherwise say you are not inside herdr and stop.
- In a git repository with an `origin` remote; `gh auth status` succeeds.
- Note uncommitted changes in the main checkout. Workers branch from `origin`,
  so local-only work is invisible to them; ask whether to push it first.

## 1. Understand the work

Work from the conversation and the user's arguments. Use `scout` agents (in
parallel) to map the code the work touches. Ask the user only what would change
the plan, all in one message. A vague goal is better settled now than by five
workers each guessing.

## 2. Plan in waves

Split the work into **items**. Each item is one PR a reviewer can read in one
sitting, with:

- a slug (`[a-z0-9-]`, ≤ 24 chars), a goal, and what **done** means (behavior plus the checks that prove it);
- its **scope**: the files and modules it may change;
- dependencies on other items;
- a model: `opus` by default, `sonnet` for mechanical work (renames, boilerplate, docs);
- risks or open questions.

Group items into **waves**. Items in one wave run in parallel, so they must be
independent *and* touch disjoint files; anything else goes in a later wave,
which branches from `main` after the earlier wave merges. Default to at most 3
workers at once. One item is a valid plan: the gain is then a clean worktree and
a reviewed PR, not parallelism.

**Hot spots go in sequence.** Before dispatching a wave, name the shared files several items would change: a
registry or aggregation module, a shared journey/e2e test, protocol types, a fixture. Items that change the same hot
spot run one after another (or the later one branches from the earlier one's PR), even when their other files are
disjoint; independent items stay parallel. Record the hot spots in `plan.md`. Parallel items on one hot spot cost a
merge-of-main round and a re-test per later PR (15 Dec: 23 extra rounds for 13 PRs).

If the plan involves design choices with lasting consequences, money, data
integrity, security or concurrency, have the `consultant` review it (in the
background) before you present it.

## 3. Write the run directory

`RUN=<repo-root>-wt/_orchestrate/<yyyy-mm-dd>-<run-slug>`, outside the
repository so it never lands in a commit. Worktrees go beside it in
`<repo-root>-wt/<item>`.

- `$RUN/plan.md`: goal, waves, items (with scope, dependencies, model), merge policy, decisions made along the way, and a status table you update on every worker message. You are its only writer; it is how you recover after a restart or compaction.
- `$RUN/orchestrator`: this session's identity exactly as `ListAgents` reports it, name and ref (`This session is dot-configs-6e [c25ceb]` → `dot-configs-6e [c25ceb]`). Workers message it there. If this session restarts, its ref may change: run `ListAgents` again, rewrite the file, and send each live worker the new identity.
- `$RUN/briefs/<item>.md`: one brief per item. The brief is all the worker knows about the run, so make it self-contained:

```markdown
# Brief: <item>: <one-line goal>

- **Branch:** work/<item>, from <base>.
- **Why:** the larger goal and how this item serves it.
- **Context:** the files, functions and contracts that matter, as `path:line`;
  decisions already made and by whom; constraints (ports, services, data).
- **Do:** the change, specific enough that two workers would build the same thing.
- **Not in scope:** what belongs to other items or later waves.
- **Done means:** observable behavior, plus the tests to add.
- **Checks:** the exact commands to run.
```

## 4. Get the go

Show the user the plan: waves, items, models, and the **merge policy**. Default: the user merges.
The usual alternative: the orchestrator merges when every check passed and the review is clean or answered,
and the user still decides on anything that changes infrastructure or needs an apply, deletes substantive
files or data, changes permissions, secrets or team settings, or reverses a decision. Also agree when a PR
must contain the default branch's tip: only when that branch changed something the PR depends on (a conflict,
a file both changed, or a shared module/config selecting the same tests or CI jobs), so a train of disjoint
PRs doesn't re-run CI once per merge. Record the policy in `plan.md`; workers never merge.

**When main moved after a green PR** (check `git merge-tree` and the overlap of files changed on both sides):
- No overlap: merge as is.
- Overlap only in docs, generated files (that the repo regenerates and CI checks) or frontend-only code, and it
  merges clean: update the branch through GitHub (`gh api -X PUT repos/<o>/<r>/pulls/<n>/update-branch`), wait for CI
  on the new head, merge. No worker round, no e2e.
- Overlap in backend wiring, events, records, a shared journey/e2e test or fixtures, or a conflict: the worker merges
  main, resolves, and runs the slow suite once on the merged commit.
- Queue PRs that share a hot spot back to back, and tell the next one to wait for "<n> merged" before it merges main,
  so it merges main once, not once per landing.

## 5. Dispatch a wave

For each item in the wave, from this pane and inside the repository:

```bash
<skill-dir>/scripts/dispatch.sh "$RUN" <item> --model <model>
```

It creates the worktree and its herdr workspace (without stealing focus),
starts a Claude session named `<run>/<item>` (herdr agent `w-<item>`) with the reporting protocol as an
appended system prompt, sends it the brief, and records it in
`$RUN/workers/<item>.json`. If it fails part-way, read the
error, inspect what was created, and fix the cause; do not blindly re-run.

Then tell the user what is running and end your turn. Do not poll.

## 6. React to reports

Workers message this session with `[<run>/<item>] <state>: …`. Update the status
table in `plan.md` on each one. A worker's `started` message gives its identity
(`name [ref]`); record it in the status table and address that worker only by
it, copied exactly, never retyped. Tag every message to a worker
`[<run>/<item>]`. On resume or after compaction, re-read
`plan.md` first, and `ListAgents` / `herdr agent list` to see who is live.
Reply with `SendMessage` to the recorded identity. If a message arrives that
is not tagged for this run, do not act on it; tell the sender it was
misrouted. For each report:

- **started**: compare the worker's plan with the brief; correct it now if it
  drifted. Otherwise no reply.
- **needs-input**: answer it yourself if the plan, the brief or the context
  settles it, and record the decision in `plan.md`. Otherwise ask the user and
  get their attention with
  `herdr notification show "<item> needs input" --body "<question>" --sound request`,
  then relay the answer to the worker.
- **Keep reviews fast.** The worker has already run the checker and the repo's reviewers, and CI has run the
  suite. Your review adds an independent eye only where it pays: give a checker a narrow focus (the risky part:
  deploy safety, data loss, security, behaviour parity) and a time budget (about 10 minutes), tell it not to
  re-run what CI already ran, and skip it for small diffs you can read yourself.
- **pr-up**: the worker sends this as soon as the PR is open, while CI runs, so your review overlaps CI; it
  then watches CI itself and sends `ci-green` or `ci-failed` (and fixes failures). Merge only after `ci-green`.
  Workers report to this session's socket (`$RUN/orchestrator-address`, written by dispatch.sh): the session
  name often doesn't resolve from a worker. Workers also run the checker and the repository's own review agents (`.claude/agents/*reviewer*.md`) before opening the PR, and say what they found. Then review. Run `checker` against the worktree path and the PR
  (`gh pr diff <n>`), read the diff against the brief, and consult the
  `consultant` for high-stakes items. Send concrete feedback to the worker, or
  approve. With approval: merge if the merge policy allows, otherwise tell the
  user the PR is ready.
- **done**: mark the item done in `plan.md`.
- **merged** (you merged it, or the user says they did; confirm with
  `gh pr view <n> --json state`): close that worker right away, don't wait for
  the end of the run. Check its worktree is clean and pushed (`git status -sb`
  in it), then `herdr worktree remove --workspace <workspace from workers/<item>.json>`,
  which ends its session too; confirm with `herdr agent list`. If the worktree
  has uncommitted or unpushed work, ask the user before removing it. Mark the
  item merged and closed in `plan.md`.
- **failed**: notify the user the same way if it needs them; read the worker (`herdr agent read w-<item> --source recent-unwrapped --lines 150`),
  decide whether to re-brief it, split the item, or take it to the user.

If the user asks for status, or nothing has arrived for a long while, check
`herdr agent list` for workers in `blocked` state (usually a permission prompt)
and tell the user which pane needs them.
A worker's name-addressed report can fail to reach this session (it may not appear
in the worker's `ListAgents`). So right after dispatching, send each worker one short
message (it gives them a `from` address to reply to), and when a worker goes idle
without reporting, read its pane (`herdr agent read w-<item> --source recent-unwrapped`)
and `$RUN/workers/<item>.report.md` instead of waiting. Never answer a worker's permission
prompt yourself.

When every item in a wave has merged, update the remaining briefs for what
changed and dispatch the next wave (its base is the new `main`).

## 7. Finish

- Summarize for the user: each item, its PR, what merged, what is left.
- For each merged item not already closed (step 6, **merged**), remove its worktree and workspace:
  `herdr worktree remove --workspace <workspace from workers/<item>.json>`.
  Only remove workspaces this run created, and only after their PR merged or
  the user said to drop them. Unmerged worktrees stay.
- Keep `$RUN` as the record of the run.
