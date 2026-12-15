#!/usr/bin/env bash
#
# Start one worker: a git worktree with its own herdr workspace, running a
# Claude session named RUN/ITEM that reads its brief and reports back to the
# orchestrator with SendMessage.
#
#   dispatch.sh RUN_DIR ITEM [--model MODEL] [--base REF] [--branch NAME]
#
# RUN_DIR   the run directory holding plan.md and briefs/ITEM.md
# ITEM      short slug, [a-z0-9-], at most 24 chars
# --model   worker model (default: opus)
# --base    ref to branch from (default: origin's default branch)
# --branch  branch name (default: work/ITEM)
#
# Run from the orchestrator's pane, inside the repository, after writing the
# orchestrator's session name to RUN_DIR/orchestrator. Prints the worker
# record (also saved as RUN_DIR/workers/ITEM.json).

set -euo pipefail

die() { printf 'dispatch: %s\n' "$*" >&2; exit 1; }

[[ ${HERDR_ENV:-} == 1 ]] || die "not inside a herdr pane"
(($# >= 2)) || die "usage: dispatch.sh RUN_DIR ITEM [--model M] [--base REF] [--branch NAME]"

run_dir=$(realpath "$1"); item=$2; shift 2
model=opus base='' branch="work/$item"
while (($#)); do
    case $1 in
        --model)  model=$2; shift 2 ;;
        --base)   base=$2; shift 2 ;;
        --branch) branch=$2; shift 2 ;;
        *) die "unknown option: $1" ;;
    esac
done

[[ $item =~ ^[a-z0-9][a-z0-9-]{0,23}$ ]] || die "item must match [a-z0-9-], max 24 chars: $item"
brief="$run_dir/briefs/$item.md"
[[ -f $brief ]] || die "missing brief: $brief"
[[ -e $run_dir/workers/$item.json ]] && die "worker $item already dispatched (see $run_dir/workers/$item.json)"

root=$(git rev-parse --show-toplevel) || die "not in a git repository"
git -C "$root" fetch --quiet origin || die "git fetch failed"
if [[ -z $base ]]; then
    base=$(git -C "$root" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null) || base=origin/main
fi
wt_path="$root-wt/$item"

# The orchestrator records its own session name (as `ListAgents` shows it)
# before the first dispatch; workers message it there.
orch=$(cat "$run_dir/orchestrator" 2>/dev/null) \
    || die "write this session's name (from ListAgents) to $run_dir/orchestrator first"

# The name doesn't always resolve from a worker's session (18 Nov: ListAgents in workers didn't list the
# orchestrator, so pr-up reports never arrived). The orchestrator's socket always does: it is
# /tmp/cc-socks/<pid>.sock of the Claude process this script runs under. Walk up the process tree to find it.
orch_addr=""
pid=$$
for _ in 1 2 3 4 5 6 7 8 9 10; do
    pid=$(ps -o ppid= -p "$pid" | tr -d ' ')
    [ -n "$pid" ] && [ "$pid" -gt 1 ] || break
    if [ -S "/tmp/cc-socks/$pid.sock" ]; then orch_addr="uds:/tmp/cc-socks/$pid.sock"; break; fi
done
[ -n "$orch_addr" ] || die "no Claude socket in /tmp/cc-socks for an ancestor of this shell: run dispatch from the orchestrator's session"
echo "$orch_addr" > "$run_dir/orchestrator-address"
# Keep the Mac awake while the orchestrator lives: a sleeping machine hung an e2e run for 11 h (15 Dec) and stalled
# every worker overnight. One caffeinate per orchestrator, tied to its pid, so it ends with the session.
if command -v caffeinate >/dev/null 2>&1 && ! pgrep -f "caffeinate -i -w $pid\$" >/dev/null; then
    nohup caffeinate -i -w "$pid" >/dev/null 2>&1 &
fi
worker="w-$item"
run=$(basename "$run_dir")
session="$run/$item"   # unique Claude session name, as ListAgents shows it

# Standing instructions for the worker, kept out of the conversation so they
# survive compaction.
mkdir -p "$run_dir/workers"
protocol="$run_dir/workers/$item.protocol.md"
cat >"$protocol" <<PROTO
# You are a worker in an orchestrated run

- Run: \`$run_dir\` (the plan is \`plan.md\` there). Your item: **$item**.
- Your brief: \`$brief\`. It defines the goal, scope and what "done" means.
- You work only in this worktree (\`$wt_path\`, branch \`$branch\`, based on \`$base\`). Do not touch other worktrees or the main checkout.
- The orchestrator is the Claude session \`$orch\` (name and [ref], exactly as ListAgents shows it).
- Your session is named \`$session\`. It holds the full context of the run, answers your questions or takes them to the user, and reviews your PR.

## Reporting state changes

Report every state change, and nothing else, with the \`SendMessage\` tool, \`to\`: \`$orch_addr\` (the orchestrator's socket; copy it exactly). If that send fails, try the name \`$orch\`, then the \`from\` address of the orchestrator's most recent message to you. Never stay silent: if neither works, write the report into \`$run_dir/workers/$item.report.md\` (append, with a timestamp), where the orchestrator also looks. Start every message with \`[$run/$item] <state>:\`.

Your first report (\`started\`) must also say who you are: run \`ListAgents\` and include the \`This session is <name> [<ref>]\` value, so the orchestrator replies to the right session.

| state | when |
|---|---|
| \`started\` | you have read the brief and the code and have a plan; include the plan in one line |
| \`needs-input\` | you need a decision; ask one precise question with the options you see, then stop and wait for the answer |
| \`pr-up\` | the PR is open (send it right away, while CI runs, so review overlaps CI); include the PR URL and which checks are still running |
| \`ci-green\` / \`ci-failed\` | once every check finished: green, or failed with what you are fixing (then push, and report again when green) |
| \`needs-update\` | the orchestrator asked you to merge the default branch in; report what conflicted and how you resolved it, then wait for CI and report \`pr-up\` |
| \`done\` | review feedback is addressed and there is nothing left for you to do |
| \`failed\` | you cannot finish; say why and what you tried |

Answers and review feedback come back as messages from \`$orch\`, tagged \`[$run/$item]\`. If a message is not tagged for your item, do not act on it; reply to its sender that it was misrouted. Do not report progress chatter.

## Finishing

1. When the change is ready, review it before any PR:
   - run the checks the brief names, and have the \`checker\` agent try to break the change;
   - if the repository defines its own review agents (\`.claude/agents/*reviewer*.md\`, e.g. an architecture or a style reviewer), run each of them on your diff too. They are loaded when a session starts: if one was added to the repo after you started, read its file and follow it, or say so in your report.
   - Fix what they find, or say in the PR why you didn't.
   - Never sit in front of a long command. Run e2e suites, eval runs, screenshot runs and real-model trials in the background (run_in_background) and keep working while they run: start the review agents in parallel, write the PR body and docs, open the PR. Collect results when they notify you; one long command at a time per kind, not a queue of the same suite.
   - Don't repeat checks a hook just ran: run the repository's full lint once before opening the PR, and let the push hook run its own tests. Run only the checks your change affects (the repository's changed-only modes), never a full suite by reflex; a flaky test gets at most 3 repeats, then add diagnostics instead of looping.
2. Always open a PR; never leave finished work only on a branch. Commit with clear messages, push the branch, and open a PR into \`${base#origin/}\` with \`gh pr create\`. Never merge, not even with green checks: merging is the orchestrator's or the user's (plan.md, "Merge policy"). Never push with \`--no-verify\` or force-push; if a hook blocks you, report \`needs-input\`.
3. Wait for the PR's CI checks with one background command (\`gh pr checks <n> --watch\`, run in the background) and stay idle until it notifies you; never poll with sleep or until loops, and don't wait for a second CodeRabbit round. If one fails, read it (\`gh run view <run> --log-failed\`), fix it, push, and wait again. A failure your change didn't cause (it also fails on the base branch) is \`needs-input\`, with the evidence.
4. Report \`pr-up\` as soon as the PR is open, then watch CI and report \`ci-green\` (or \`ci-failed\` and fix it). The orchestrator may send review feedback meanwhile: address it, push, and report again.
5. Always report the result of every slow check you ran (e2e, screenshot suites, evals, real-model trials), pass or fail, with the commit it ran on, without being asked: \`ci-green\` means CI is green AND the slow suite passed on that same head. If a run was superseded or killed, say so and rerun once on the new head.
6. If a push fails because the connection dropped while a hook ran (SSH idle), push again with a keepalive (\`git -c core.sshCommand='ssh -o ServerAliveInterval=15 -o ServerAliveCountMax=8' push\`) or over HTTPS (\`git -c 'credential.helper=!gh auth git-credential' push https://github.com/<owner>/<repo>.git <branch>:<branch>\`); never loop the same push.

Never deploy, apply infrastructure, or change shared external state unless the brief explicitly says so. If the brief is ambiguous on something that matters, report \`needs-input\` rather than guess.
PROTO

created=$(herdr worktree create --cwd "$root" --branch "$branch" --base "$base" \
    --path "$wt_path" --label "$item" --no-focus) || die "herdr worktree create failed"
workspace=$(jq -r '.result.workspace.workspace_id' <<<"$created")
pane=$(jq -r '.result.root_pane.pane_id' <<<"$created")

herdr agent start "$worker" --kind claude --pane "$pane" --timeout 90000 -- \
    --model "$model" --permission-mode auto -n "$session" \
    --append-system-prompt-file "$protocol" >/dev/null \
    || die "worker agent did not start in $pane (workspace $workspace was created; inspect it)"

herdr agent prompt "$worker" "Read your brief at $brief and carry it out. Report state changes to $orch_addr as your system prompt describes." >/dev/null \
    || die "could not send the first prompt to $worker"

jq -n --arg item "$item" --arg worker "$worker" --arg workspace "$workspace" --arg pane "$pane" \
    --arg branch "$branch" --arg base "$base" --arg path "$wt_path" --arg model "$model" \
    --arg session "$session" --arg brief "$brief" --arg at "$(date +%Y-%m-%dT%H:%M:%S%z)" \
    '{item:$item, worker:$worker, workspace:$workspace, pane:$pane, branch:$branch, base:$base, path:$path, model:$model, session:$session, brief:$brief, dispatched_at:$at}' \
    | tee "$run_dir/workers/$item.json"
