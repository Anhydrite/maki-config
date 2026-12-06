---
name: metronome-engine
description: "MUST USE when you drive Metronome's pipeline from a plain harness: reading the task plan, starting agents in their own tmux sessions, and reporting where every task stands. Triggers: 'run the plan', 'what is the pipeline doing', 'start the next task', 'retry T-…', 'board', 'tick'. The engine is a binary and a JSON plan; no plugin and no model wrapper is required."
license: MIT
compatibility: any harness with a shell, git and tmux
allowed-tools: "Bash,Read,Edit,Write"
---

# Driving the Metronome engine

## You never edit the code yourself

In a project bound to Metronome (a `.metronome/plan.json` exists) you are the
conductor, not a hand. Even for a one-line change, even when you can see exactly
which file to touch: **you write the sheet and dispatch it.**

```bash
metronome dispatch "the row says ISO in one word, not the whole sentence"
```

That single command asks the qualifier for one sheet, appends it to the plan,
refuses it if `plan check` would (rolled back, nothing dispatched), and calls
`tick`. One sentence in, one agent out, no file touched by you. Then you report
the board and stop -- see below.

Reasons this is a rule and not a preference:

- A change you make by hand has no sheet, no checks report, no review and no
  deployment record. The board cannot show it, so the next reader cannot trust
  it.
- Two sessions editing the same tree produce uncommitted duplicates of work the
  pipeline already merged. That has happened: the same row was merged twice.
- `dispatch` is one call. Editing by hand is `grep`, `read`, `edit`, `test`,
  `git` -- a dozen calls. The cheap path and the honest path are the same path.

`metronome init` writes that rule into the repository's `AGENTS.md`, so a session
reads it at start whether or not it loaded this skill. You edit a file directly
only when the human asks for the engine itself, in a project that has no
`.metronome/`, or when they explicitly say "just do it here".

## Dispatch, then stop

The agents run in their own tmux sessions. Your turn does not have to survive
theirs, and it must not wait for them. One pass starts the work; the work
continues whether you are here or not, and the human comes back to the board.

```
dispatch, report the board as it stands, stop. That is the whole job.
```

**Never wait for a task.** The following are forbidden in your turn, every one
of them, because each one makes the human wait for a machine:

- `sleep`, in any form: `sleep 10`, `while …; do sleep …; done`,
  `for i in $(seq 1 28); do sleep 10; … done`, `timeout … sleep …`.
- `metronome status --watch`, `metronome daemon`, or any loop that re-reads the
  board until a phase changes.
- a second `metronome tick` called only to see whether the first one finished.

After `metronome tick`, run `metronome board` **once**, report the rows exactly
as they are (`running`, `queued`, `blocked`, `done`), say that the agents keep
going without you, and end the turn. "Running" is a complete answer: it is not
an invitation to wait. A `tick --deliver-merge` already pushes, opens and merges
what is green; a later `tick` picks up whatever finished in the meantime, and
only a new human message should make you call it.

You do not write pipeline code and you do not hold the state in your head. The
engine holds it: a plan in the repository, one annex per agent, one tmux session
per agent. Your job is to call the engine and tell the truth it returns.

```bash
metronome init                       # make this checkout a project: plan + config
metronome doctor                     # is a fresh session enough? every gap is named
metronome plan check                 # is .metronome/plan.json sound?
metronome board                      # where is every task? (text)
metronome board --json               # the same, for a script
metronome wait --task T-…            # for a human: returns when the task stops
metronome status --watch --interval 2   # the board again and again, read-only
metronome dispatch "one sentence"    # sentence -> sheet -> plan check -> tick
metronome tick --max-parallel 2      # one drain pass: start, dead, wait
metronome tick --deliver             # the same pass, plus push what is green
metronome daemon --interval 15       # the loop, if you are not the loop
metronome annex report --task T-… --phase blocked --progress "…"
metronome config show                # where every setting comes from
metronome checks run --task T-…      # re-run the task's own checks
metronome converge check --task T-… --repo PATH  # did the diff stay inside the plan?
metronome send --task T-… --message "…"   # wake a parked session for one more turn
metronome run --task T-… --repo PATH      # one turn in the task's own worktree
metronome deliver --task T-… --repo PATH  # push the branch and open the PR
```

Any session that can run a shell drives it: Vibe, maki, a script. No plugin and no
server sit in between -- the plan is a file, the work is tmux sessions, and every
answer is a command. The contract is `docs/agent-sessions.md`; the build is
`scripts/test-engine.sh`.

## Choosing the backend

`[engine].backend` is the command one agent turn runs, with the task prompt on
its standard input. Two that work, and their traps:

```toml
# Vibe: the flag is --output (not --output-format), and a headless session
# refuses bash unless the policy says otherwise.
backend = "vibe -p --approval-policy auto-approve --output text --max-turns 20"

# maki: stream-json, so the turn's token usage lands in the annex.
backend = "maki -p --output-format stream-json"
```

Vibe's text output carries no usage, so `tokens` stays 0 on the board; maki's
`stream-json` lets the engine read it. Neither prints a review verdict for you:
a reviewer command must end with the `REVIEW: pass|fail …` line itself, because
the engine reads the **last** line of the log. Grep the verdict out and echo it,
so extra chatter or a `Stopped: turn_limit` line cannot bury it.

## Opening a session

`metronome init` writes the plan and the config (refusing a non-git directory, and
never overwriting without `--force`); `metronome doctor` then names every gap that
would stop a session -- no tmux, no plan, a backend missing from PATH, no skill --
and its exit code is the verdict. It writes nothing.

## The whole job, from one sentence

A human says what they want and nothing else. You do the rest, in this order, and
you report what the board says:

1. **Is the project bound?** No `.metronome/` yet -> `metronome init`, then
   `metronome doctor`. A gap doctor names is fixed before anything is dispatched.
2. **Read the project, not the human.** `README`, the test command, how it deploys.
   Write `.metronome/config.toml`: `[engine].backend`, `[checks].default` (the
   project's real suite -- the one `init` guessed is this repository's, not theirs),
   `[deploy].command` (what "deployed" means here). Say what you chose.
3. **Turn the sentence into sheets**: `metronome dispatch "<their sentence>"` does
   it in one call -- one task per change, disjoint files, an acceptance line per
   promise, a check that proves it. Anything you cannot decide is a question to
   the human, not a guess, and `dispatch` reports it as one instead of inventing
   a file.
4. **`metronome plan check`**, then `metronome tick --max-parallel N`. Do not sleep:
   `tick` again, or read `metronome status`.
5. **Answer what blocks**: a row with `[? …]` waits on the human. Ask it in your
   reply, then `metronome answer --task T-… --text "…"` with their words.
6. **Close the loop**: `metronome review --task T-… --repo .` once per task,
   `metronome tick --deliver-merge`, `metronome deploy` (from the checkout), then report the
   board's `[review: pass]` and `[deploy: ok]`.

You never ask the human to edit a file: the plan, the config and the deploy command
are yours to write, and every choice you made is in the report.

## Dispatching what a human asked for

A human states intentions; you turn them into sheets and run the pipeline. One
intention is one task, and two tasks must not declare the same file -- that is
what keeps the merges conflict-free.

1. Write `.metronome/plan.json`: one task per change, each with the files it will
   touch, what done means, and a check that proves it (a `grep`, a `test -f`, the
   real suite).
2. `metronome plan check` -- a blocking finding is answered by editing the sheet,
   never by dispatching anyway.
3. `metronome tick --max-parallel 4 --deliver-merge --gh <cmd>` -- starts, waits
   for checks and review, pushes, opens and merges. Repeat it; it never sleeps.
4. `metronome deploy` -- once, from the checkout: the repository's `[deploy]` command
   on the merged base, then `metronome board` to show `[review: pass]` and
   `[deploy: ok]` for every row.

Report what the board says, not what you hoped: `queued`, `blocked` and `dead` are
answers, and a task with a question is `blocked` until a human answers it.

## What to do, in order

0. **Before anything**, run `metronome config show`. It prints each setting with
   its source: `project.max_parallel`, `project.base_ref`, `engine.backend` and
   every `roles.<name>.model`. A value marked `(default)` is not in the file —
   say so before you change behaviour. A flag you pass (`--max-parallel`,
   `--command`) wins over the file for that one command; anything lasting belongs
   in `.metronome/config.toml`, which is committed with the code.
1. **Before you start a plan**, run `metronome plan check`. A `FAIL` line names the
   task and the defect. Do not "fix" it in your head: edit the plan (or the task),
   re-run the check, and only then dispatch. A blocking finding means the dispatch
   would give an agent a sheet with no file to change, no acceptance, no check, an
   unknown dependency, or a dependency cycle.
2. **To move work**, run `metronome tick --deliver`. It starts whatever is ready, marks dead
   what lost its session, and prints what waits for a slot. Re-run it; do not sleep
   in a loop hoping time passes.
3. **To answer "where are we"**, run `metronome board` (or `--json` when you need
   to parse). Report the rows as they are: `queued` is not "in progress", `dead`
   is not "running", and a token count of `0` means the backend reported none, not
   that the turn was free. `metronome status --watch` refreshes the same board
   without deciding or writing anything, and exits 0 on `Ctrl-C`/`SIGTERM`.
4. **To prove a task**, run `metronome checks run --task T-…`. It runs the
   task's declared `checks` and writes `<state>/checks/<task>.json`; a red report
   exits non-zero and names the failing command with its last printed line. A
   `run` turn does this for you: a backend that finished but a check that failed
   leaves the annex `blocked`, never `done`. Never report `done` from a backend's
   own claim.
5. **To steer one task**, report the phase you actually know:
   `metronome annex report --task T-… --phase blocked --progress "the check
   tests/docs.sh fails: <the last line>"`. Use `blocked` when a human must decide,
   `done` only when the task's own checks are green.

## Delivery refuses before it acts

`metronome deliver --task T-… --repo PATH` pushes the task branch and opens the
pull request (`--gh` names the command, `--merge` merges it). It refuses, by name,
when the worktree holds no commit the base does not have, when the checks report
is missing, or when it is red -- and a refusal never calls `gh`. Report a red
refusal as what it is: the task is not deliverable, not "the PR failed".

## Nothing lands on the base branch

A task with a repository runs in its own worktree, `<state>/worktrees/<task>`, on
the branch `metronome/<task>`: its own tree, its own branch, committed only when
the turn changed something. `tick` gives the session the repository it was started
in whenever that is a git work tree, so a pass launched from a checkout isolates
the turn without an explicit `--repo`. The base branch stays untouched until a
merge. If a turn "succeeded" but the commit is `-`, nothing changed -- say so
instead of inventing progress.

## One branch, and nothing merged into it

A turn owns its branch: the base plus its own commits. Do not merge, rebase onto or
cherry-pick from another branch, even to reach a file you need -- say which file is
missing instead. The engine parks the task `blocked` naming any merge above the
base (`git log --merges base..HEAD`), and no checks can turn that back into `done`.

## A session parks; a message wakes it

`tick` starts `metronome serve` in `metronome/<task>`: it runs one turn, then
**parks** on its channel instead of dying, so the transcript and the context are
still there when the next step arrives. To hand it the next step:

```bash
metronome send --task T-… --message "tests/docs.sh is yours now, not the follower's"
```

The message is queued first and then announced, so a lost wake-up costs one park
(the loop re-reads its inbox every few seconds) and never loses the instruction.
`send` exits non-zero when no session is listening — the message stays queued and
`tick` is about to call the task `dead`; do not pretend it was delivered.

## Ask, do not guess

When a decision is not yours, ask, and stop:

```bash
metronome ask --task T-… --question "which currency should the invoice use?"
```

The task parks `blocked` and the board shows the question (`[? …]`). A human
answers with `metronome answer --task T-… --text "EUR"`, and the next turn's prompt
carries the answer. Never invent the answer, and never report progress while a
question is open: an unanswered question is the task's state.

## An operation is not a change

Some intentions are not code: rename a customer's machine, rotate a secret, drain a
node, debug a live host. Nothing to diff, nothing to review, nothing to merge --
so they get `kind: "ops"`, a `command`, and no `files` and no `checks`:

```json
{"id": "T-ops-20261206-0001", "title": "rename bernard's machine asd to olivier",
 "kind": "ops",
 "acceptance": ["the machine answers as olivier and its old name is gone"],
 "command": "anhywhere rename asd olivier"}
```

`dispatch` chooses the lane for you: a sentence about the running system (a
maintenance, a stuck service, a repair) becomes an `ops` sheet with a command; a
sentence about the code becomes a `code` sheet with files and checks. You do not
pick, and you do not ask the human to pick.

- `plan check` accepts it without files or checks, and refuses an ops task with
  no `command`, or an unknown `kind`, by name.
- `tick` gives it **no worktree and no branch**: the turn runs in the repository
  as it stands, and the prompt says so -- an operation does not commit.
- The `command` is the proof. The engine runs it after the turn and records its
  output as the evidence (`<state>/checks/<task>.json`), green or red, exactly
  like a code task's checks.
- `review`, `deliver` and `converge check` refuse it by name: there is no diff to
  read and no branch to push. A green report is the end of the task.
- The board marks the row `[ops]` so nobody waits for a merge that will not come.

An ops task earns its sheet the same way a code task does: one operation, one
acceptance a human would recognise, and a command whose exit code is the truth.
If the operation cannot be undone, ask first -- `metronome ask` parks it until a
human answers.

## When the human wants to be told

Nothing calls back into a session, and nothing should: a turn that waits on a
machine is a session held hostage. What a human needs is a command *they* run in
*their* terminal, which returns when the answer exists:

```bash
metronome wait --task T-… --timeout 600   # prints each phase change, exits on done/blocked
```

Exit `0` means done, `1` means blocked (the question is printed) or dead, `2` means
still moving at the timeout. It sleeps inside the process, never in your turn: an
agent uses it to fake nothing, a human uses it to stop refreshing a board.

## One review, then deployment

```bash
metronome review --task T-… --repo .    # one cycle per task; a second is refused
metronome deploy                        # runs [deploy] on the merged base, from here
```

The reviewer's last `REVIEW: pass|fail …` line is the verdict, wherever in the
transcript it sits. `deploy` fetches and fast-forwards the base first, so the
command proves the merged state; a dirty tracked tree is refused. Run
`metronome deploy` **standing in the checkout**: it defaults to `--repo .` and
records under the reserved name `deploy`, so shipping a whole site needs no task
id. Pass `--task T-…` only to attach the shipment to one task.

## What you must never do

- **Never invent a plan field.** `files`, `acceptance` and `checks` come from a
  human decision; an empty list is a blocking finding, not something to fill in.
- **Never report `done` for a task whose checks you have not seen pass.** The
  annex is what every other reader trusts.
- **Never call a turn finished because its checks are green.** The checks prove the
  behaviour; `converge check` proves the blast radius. A green run that touched a
  file the plan never declared is a `blocked` task, named by the file.
- **Never restart a `blocked` or `dead` task yourself.** Its typed `failure`
  decides: a `quota`/`timeout`/`network` cause carries `next_attempt_at` and `tick`
  wakes the parked session then; `unknown`, `blocked` and `dead` mean a human --
  say what you changed before you touch it.
- **Never wait for the pipeline.** No `sleep`, no `for i in $(seq …)`, no
  `status --watch`, no `daemon` in a turn you were asked to dispatch from: `board`
  answers instantly, and
  the loop is `tick`/`daemon`'s business, not yours.
- **Never kill a session to "free" a slot.** `tick` declares a vanished session
  `dead` and frees the slot, which is the only path that keeps the annex honest.

## Reading a task in the plan

```json
{
  "id": "T-20261202-bbbb",
  "title": "…", "depends_on": ["T-…"],
  "files": ["…"], "may_change": ["…"], "unchanged_files": ["…"],
  "acceptance": ["…"], "checks": ["…"], "role": "implementer"
}
```

`files` must change, `may_change` may, `unchanged_files` must not; `acceptance` is
what a human wanted, `checks` is what proves it. When they disagree with the diff,
the diff is the evidence and the plan is wrong — say so instead of adjusting the
plan to the work.

## The prompts the repository owns

`.metronome/prompts.json` frames every turn: `prefix` and `suffix` apply to all
turns, `roles.<role>.prefix/suffix` to one role. It frames, it never replaces, the
contract the engine renders. `metronome prompt --task T-… [--role R]` prints the
exact string an agent would receive.

## Where the truth lives

| Question | Command | File |
| --- | --- | --- |
| What work exists? | `plan check` | `.metronome/plan.json` |
| Where is one task? | `board` | `<state>/agents/<task>.json` |
| Which sessions are live? | `tmux ls -F '#{session_name} #{@metronome_phase}'` | tmux server |
| What did a turn print? | — | `<state>/runs/<task>/turn-<epoch>.log` |

If the engine is missing, say so and stop: inventing a pipeline is worse than
reporting that the binary is not installed.
