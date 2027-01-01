---
name: project-start
description: Execute a planned project hands-off in parallel. Reads `.handoffs/<slug>/tickets.yaml`, builds a DAG from explicit depends_on edges plus auto-sequenced file-surface conflicts, then spawns up to N (default 3) background /start agents — releasing dependents as tickets merge. Pauses individual tickets as needs input without halting others. On all-done, calls /project-retro.
---

# /project-start

Take a project that's been `/project-plan`ned and execute it end-to-end, parallel, hands-off.

## Preconditions

- **Spawn every child with `isolation: "worktree"`.** This is the single most important line in the skill. Pass `isolation: "worktree"` on every `Agent` call. The child is then already in its own harness-provided worktree — its `/start` prompt must tell it **not** to call `EnterWorktree`, and just to work in its cwd.
  - Why, and read this before "fixing" it: children **cannot** self-isolate. `EnterWorktree` refuses from a subagent with a cwd override ("it would mutate the parent session's process-wide working directory"), and the manual `git worktree add` fallback gets its first `Write` **rejected** by the bg-isolation guard, which is not path-scoped — it blocks the child's writes wholesale whenever the *parent* session is sitting on the shared checkout. Both remedies the guard names (`isolation: "worktree"`, or the parent isolating) are things only the **caller** can do.
  - The old advice here — "must NOT run from inside a worktree, so children can self-isolate" — was **exactly backwards** and cost two full agent lifecycles on the multi-calendar project before it was diagnosed. Exiting the worktree is what *causes* the children's writes to be blocked. Do not restore it.
  - The `pwd`-not-in-`.claude/worktrees/` check still holds, but for a different reason: `/project-start` should orchestrate from the main checkout so `.handoffs/` and `main` resolve normally. If `main` is checked out in another worktree, don't switch the user's branch — read the bundle from `origin/main` with `git show origin/main:.handoffs/<slug>/tickets.yaml`. Children branch from `origin/main` regardless.
- A `.handoffs/<project-slug>/tickets.yaml` exists. If not: pause `needs input: no handoff bundle for <project>, run /project-plan first`.
- The Linear project is in `Backlog` or `Planned`. If it's already `In Progress`, ask whether to resume or restart.
- **The project does not carry a `planned` label.** That label hands the project to the repo's unattended factory, which works the same tickets. If it is there, pause `needs input: <project> is being run by the factory (planned label) — remove the label to run it here`, and don't start until what the factory has in flight is merged.
- **The evergreen "Manual tasks" project is never an execution target.** It has no handoff bundle, its tickets have no file surface, and it is permanently `In Progress` by design. If asked to run it, refuse and point at `/manual-tasks`. Never mark it Completed — step 7.4 does not apply to it.

## Input

The project slug, name, or Linear project id. Resolve to a slug via `mcp__claude_ai_Linear__list_projects` + match.

## Steps

### 1. Load the contract

- Read `.handoffs/<slug>/tickets.yaml`.
- Validate every ticket has an id (filled in during `/project-plan`). If any are missing, pause `needs input: ticket(s) without Linear id — was /project-plan completed?`.
- Read the `concurrency` field. Default `3`.
- **Refuse to run on a stale copy of these skills.** For each workflow skill this run will invoke (`project-start`, `start`, `ship`, `project-retro`), compare the copy that is actually loaded against the skills repo's `origin/main`: `git -C <skills repo> fetch -q && git -C <skills repo> diff --quiet origin/main -- skills/<name>/ <loaded copy dir>` (or `diff -rq`). If any differs, pause `needs input: <name> skill is behind the skills repo (<n> commits) — sync it before running`. Why: Starred signups ran on copies that predated a merged retro PR (#18), so its CI waiter and its decision rule were absent, and both problems recurred as if never fixed. A retro mechanism that never reaches the running copy is a wish.
- **Assert the shared checkout is at `origin/main` before the first spawn.** `git -C <shared checkout> rev-list --count HEAD..origin/main`; if non-zero and the checkout is on `main` with no local changes, `git pull --ff-only origin main` there. Why: `core.hooksPath` (and anything else resolved by absolute path) points at the *shared* checkout, so every child worktree runs the shared checkout's copy of `pre-push`, not its own branch's. On i18n-readiness the shared checkout was 42 commits behind and still carried the old full-gate hook; every agent paid a ~10-minute `verify:ci` under load 100–230 for two hours after the repo had already switched the hook to deps-check-only. One command at DAG-build time. If the checkout is on another branch or dirty, don't touch it — surface it and tell the children the hook they will get.

### 1a. Reconcile with Linear (resume support)

The orchestrator may be resuming a project that's partially shipped (e.g. a previous run shipped some tickets, hit a bug, you fixed it, now you re-run). Query Linear status for each ticket via `mcp__claude_ai_Linear__get_issue` and classify:

- **`Done` / `Completed`** → mark as already-merged in local DAG state. Do NOT spawn `/start` for it. Dependents that only blocked on this ticket are immediately releasable.
- **`In Progress` / `In Review`** → another session (or a previous run that didn't exit cleanly) may still be working it. Treat as **paused** for this run — do NOT spawn `/start` (would collide on branch + PR). Surface to the user: "<TICKET-ID> is <status> in Linear — skipping. If stale, flip it back to Backlog and re-run."
- **`Backlog` / `Todo`** → normal candidate; eligible for the ready set per the DAG.
- **`Canceled`** → treat as merged for DAG purposes (dependents released). The ticket was deliberately removed from scope.

Surface a one-line resume summary before continuing:

```
[project-start] resuming <project-slug> — N done, M in-flight (skipped), K backlog/todo (eligible), P canceled
```

If every ticket is already Done, jump straight to `/project-retro` and mark the project Completed — there's nothing to spawn.

**Also list the project's tickets that are not in `tickets.yaml`** (`list_issues` with the project, minus the bundle's ids). Step 7.2 refuses to complete the project while any of them is open, so a ticket left out of the bundle decides when the run ends. For each one, surface what it waits on in the same summary line. If the bundle excluded it as human-only (an operator's credentials, another repo), test that claim now: for example `gcloud auth list` or `gh auth status` shows whether the operator's identity is in this session. On Node 24 LTS, SIGN-1880 was excluded because it "needs Gabe's gcloud". `gcloud auth list` showed his account all along, so the project halted at closeout. It shipped only after a second human round trip, `Run 1880`.

### 1b. Refuse to spawn tickets carrying unresolved acceptance criteria

Scan each eligible ticket's acceptance criteria — in `tickets.yaml` **and** on the Linear ticket — for unresolved-decision markers: `OPEN`, `TBD`, `needs a call`, `decide before build`, `do not guess`, `RESOLVE FIRST`.

A ticket carrying one of these **will** pause the instant its `/start` agent reads it. Spawning it burns a full agent lifecycle, a worktree, and a human round-trip to learn what you already knew at DAG-build time.

Surface them all up front instead, and let the human clear them in one pass:

```
needs input: N ticket(s) have unresolved acceptance criteria — resolve before I spawn them:
  - <TICKET-ID>: <the open question>
  - <TICKET-ID>: <the open question>
```

**Also refuse a ticket whose `decisions:` entry (see `/project-plan`, "Every folded decision names who sees something different") lacks `who_changes` or `they_lose`.** Run the same check on any folded decision you can see in an AC ("fresh signups get the same screen", "one X for every Y") that has no entry at all. List them in the same `needs input:` and let the human confirm each consequence before spawning. On "Just add it" both mid-run product pauses were folded decisions with an unnamed loser. Each one cost an agent pause, a reviewer and a human round trip after the code was written.

**Phrase each open question as what the user will see, not in ticket vocabulary.** The question and every option describe the rendered artifact: the on-screen text, the behaviour. The ticket id goes only in the header or label. Evidence: Message catalog Phase 3 asked "SIGN-1650 wording?" with options naming Message Keys and got "I don't understand what this means"; re-asked as "the button that deletes your profile photo just says Remove — change it?", it was answered in one round.

Evidence from the Public org events catalog run: SIGN-340 and SIGN-342 each paused mid-flight on an unresolvable criterion. SIGN-344 *also* carried an open question — but it was traced and resolved **before** spawning, and it shipped without pausing. Same class of ticket, two very different costs. Resolve first, spawn second.

### 1c. Find open PRs outside the project that touch its declared files

`gh pr list --state open --limit 200 --json number,title,headRefName,files`, then keep every PR that touches a path in any ticket's `files:` and isn't one of this project's branches. If `project.md` doesn't already say adopt / supersede / ignore for a hit (see `/project-plan`), raise it before spawning the tickets it overlaps, as a question about what's in the PR, not about ticket ids. Unrelated tickets can spawn meanwhile. Record the answer as a scope correction at the top of the overlapping ticket. Evidence: P-SIGN-106's plan missed #2031, an open green PR that had done most of the Next 16 ticket. One question before spawning turned a from-scratch rebuild into a cherry-pick.

### 1d. Ask for every held merge once, before spawning

Run `bun ~/.claude/skills/project-plan/check-bundle.ts <tickets.yaml>`. For each `HOLD` line, tell the person which PR will wait for them, why, and what it changes for users, all in one message. Spawn meanwhile: a hold blocks the merge, not the build. An approval given here covers the named ticket's PR only, and only once its review is clean and the held files are the ones that were named. `arm-pr.sh` still decides at arm time, so a PR that touches a held path nobody declared stops there.

Why: on Organization brand color two reviewed, green PRs sat for 2h and 6h20m waiting for a yes that could have been asked for at the start or avoided by naming.

**Re-read every unfinished ticket with a `GONE` line before spawning it.** The same command prints `GONE` for a declared file that was on the default branch when the bundle was last edited and has since been removed. Someone else changed that surface, so the ticket may already be done, or may describe code that no longer exists. Read what replaced the file, then close the ticket, rewrite it, or drop the path, and commit the bundle. Skip tickets that are already finished.

Why: Item scope paused for four and a half months. In that time another project rebuilt the Review page and deleted the file one ticket was written to edit. That ticket was already done, and nothing said so until a person re-read the whole plan by hand.

### 2. Build the DAG

For each ticket:

- **Explicit edges:** every entry in `depends_on` is a hard edge (same-project).
- **External edges:** every entry in `external_depends_on` is a hard edge against a ticket in *another* Linear project. These behave like `depends_on` but resolve via Linear status (the external ticket must be in a Done-type state). Check via `mcp__claude_ai_Linear__get_issue` once at DAG-build time; cache the result. If any `external_depends_on` ticket is not Done, the dependent ticket starts in the **external-blocked** set, not the ready set — it stays blocked until the external dep moves to Done (the orchestrator re-polls these at each completion-checkpoint, since the external project might be running in parallel and shipping while this one runs).
- **Implicit edges (auto-sequenced):** if ticket A and ticket B both list overlapping paths in `files` and neither depends on the other, add the implicit edge `B depends_on A` (or vice versa — pick the one with lower ticket-id number for determinism). Log the auto-sequence to the user so they can override.
- Detect cycles. If a cycle exists, pause `needs input: dependency cycle detected: <cycle>`.

Compute the ready set: tickets with no unresolved dependencies (internal or external).

If the initial ready set is empty AND tickets exist in the external-blocked set, surface this: `needs input: nothing ready to run — N tickets blocked on external deps: <list of {ticket → external dep status}>. Resolve those before resuming.`

### 3. Flip the project to In Progress

- `mcp__claude_ai_Linear__save_project` → status `In Progress`, `startedAt` = now.

### 4. Schedule and run

This is the parallel-execution loop. Conceptually:

```
running = []
ready = initial ready set

while ready or running:
  while len(running) < concurrency and ready:
    ticket = ready.pop()
    spawn `/start <ticket.id>` as a BACKGROUND subagent
    running.append(ticket)

  wait for any running subagent to complete (you'll be notified — don't poll)

  for each completed:
    if result == merged:
      mark ticket Done in our local state
      for each dependent whose remaining deps are now empty:
        re-read its description against the merged diff; patch stale premises in Linear BEFORE releasing it
        release it into `ready`
    elif result == needs_input:
      mark ticket Paused — surface the reason to the user inline
      its dependents stay queued; they will not run until this ticket completes
    elif result == failed:
      same as needs_input — pause it, keep moving
```

**Re-read dependents against the merged diff before releasing them.** A merge changes the world its dependents were planned in, and a `/start` agent reads its ticket as truth. On i18n-readiness, SIGN-1318 deleted a helper that SIGN-1312 was scoped to delete, and SIGN-1306's scanner disproved the per-file counts SIGN-1308's description quoted; SIGN-1310's reviewer measured exactly which sites remained for SIGN-1311. In each case the orchestrator patched the dependent's Linear description (a "Scope correction" paragraph at the top) before spawning, and no agent lost a lifecycle to a stale premise. Concretely, at each merge: `gh pr diff <N> --name-only`, then for every ticket it unblocks, check whether the diff touched a file, helper, count, or line number that ticket's description names; if so, patch the description and say what changed and why. The subagent's "stop and report if a premise is already fixed" rule is the backstop; this step is what keeps it from firing.

**Also check every identifier a dependent names still exists under that name.** A merged ticket can ship its API under different names than its own AC used, and every downstream ticket written from the plan still says the old name. On Hosting agenda, SIGN-1692's AC said `attentionFlags(row, now)`; it shipped as `rowFlags` / `heroFlags` / `laterDateFlags`, and SIGN-1694, 1696 and 1697 all still cited `attentionFlags` — caught by a reviewer, not by this step, because the diff-names check above looks at files, not symbols. Mechanically, at each merge, for each unblocked ticket: extract the backticked identifiers from its description (`grep -oE '\`[A-Za-z_][A-Za-z0-9_]*' | tr -d '\`' | sort -u`) and `git grep -qw <name> origin/main -- src` each one; any that no longer resolves is a stale premise to patch before release.

**Implementation notes:**
- Use the `Agent` tool with the `general-purpose` subagent type (or a dedicated agent if available) for each `/start` spawn. Pass `run_in_background: true` so they run concurrently.
- **Pick each child's `model` per ticket — a judgment, not a rule.** Children otherwise inherit the orchestrator's model, and a week of Opus-everything measured ~$35–85 API-equivalent per `/start` lifecycle (200–400 calls at 100–300k context), with `/start` children at two-thirds of all spend. Default to `model: "sonnet"` when the ticket is pattern-following: a sweep, a mechanical migration, a rename, a guard/lint rule, a test migration, copy — the i18n-readiness sweeps are the reference (15 PRs, 0.27 review fix rounds). Keep the strongest model when the ticket's *diff* changes who can reach what (auth, tenancy, IAM grants), introduces a seam or abstraction later tickets build on (usually a DAG root), carries a "no behaviour change" claim that has to be re-derived, or has already failed once on Sonnet. On One Actor the webhook-secret widening was exactly that kind of ticket. Merely *touching* a credentialed or security-relevant system is not a trust boundary. On self-hosted-ci-runners, reading "trust boundary" that broadly put 5 of 6 authors on Opus, while every blocking defect (16 across 5 PRs) was found by the Opus reviewer, not by the author's model. When unsure, pick Sonnet: the independent Opus review gate below is what makes a cheaper author safe, and escalation (below) recovers a wrong pick from the pushed branch. Pick the stronger model on a tie only when no independent review will run. Name the pick and its one-line reason in the spawn status line so the retro can check the calls. Escalate by resuming the ticket on the stronger model when a child returns `needs input: escalate model` (see `/start` step 6) or when a Sonnet-built PR takes a BLOCKING review finding that is a design fix rather than a patch. `/start` pushes its red-tests branch before implementing, so the respawn continues from that branch.
- Each subagent prompt should start with an **imperative that forces action, not restatement**: "Begin now by invoking `/start <TICKET-ID>`. This is a real work assignment — actually execute it, don't restate it. Your first action should be a Bash call." One participant-flow-repair spawn opened with "Execute `/start …`", consumed its own setup reminder as if it were the task, replied "the user wants me to invoke /start", and exited with **0 tool uses** — a dud launch that looks completed but did nothing. Verify a fresh spawn actually started (it reported In Progress / pushed a branch); a return with near-zero tool use is a dud — re-spawn it.
- **Make the `/start` prompt include a worktree self-check as its first action:** "Run `git rev-parse --show-toplevel`; if it is not under `.claude/worktrees/`, you are NOT isolated — create a real worktree per the /start fallback and use `git -C`, never mutate the shared checkout's HEAD." `isolation: "worktree"` occasionally fails silently — one agent ran in the shared main checkout and its `git checkout -b` moved the shared HEAD before it detected and recovered. The self-check catches it.
- **Tell every `/start` prompt to `git fetch` and branch from the fetched `origin/main`, and to stop-and-report if a premise is already fixed** (a valued outcome, not a failure). This is the execution-time half of the planner's fetch-first rule and it is what catches a stale plan before it ships wrong code.
- **Tell every `/start` prompt which test lanes it can run locally — and verify that claim yourself before relaying it.** On participant-questions the orchestrator's briefs said `*.db.test.ts` "needs Postgres and runs in CI only" because the project doc said so. It was false: every agent that tried ran the db suites locally on the repo's PGlite harness. Two of the four first-push CI reds (#1430's `toEqual` on a widened row shape, #1432's hand-built mock lacking a new procedure) were in suites the agents had skipped on the strength of that sentence. So: before the first spawn, run one db-lane test yourself (`bunx vitest run <one *.db.test.ts>`); put the true answer in every brief; and when a ticket widens a shared shape or adds a tRPC procedure, require the agent to run every suite that mocks or `toEqual`s that shape before pushing. Had the reds been in the genuinely CI-only lane (Playwright), this would not be the fix.
- **Every fact in a brief or ruling carries the command that produced it, run against `origin/main` at brief time.** This is `/project-plan`'s derive-don't-assert rule, applied to the orchestrator's own writing: the scope notes, rulings and premise patches posted mid-run. On Message catalog the orchestrator's briefs carried five factual errors:
  - a 35-site undercount;
  - two directories said not to exist that did exist;
  - a directory named as scope that had been deleted;
  - "`ungrouped-counts` guards every namespace", when it guards 3.

  Separately, ICU ruling #1 was broadcast to 10 tickets and disproved by a sweep hours later. Three rules follow:
  - **Existence comes from the filesystem.** `git ls-tree -r --name-only origin/main <dir>` answers "does X exist?". A census answers "which files have violations", and inferring absence from it is how "doesn't exist" was wrong twice.
  - **Coverage claims name the guard's config line.** "Guard G covers every N" quotes G's scope or `files:` glob, never its docblock.
  - **A ruling that reaches more than one ticket is executed before it is broadcast**: render the ICU, run the lint, diff the output, and paste the result into the ruling. Broadcasting it first and letting the sweeps test it multiplies one wrong premise by N lifecycles.

  Following this still depends on the orchestrator, so expect it to partly recur until briefs are generated from commands rather than written.
- **Keep `.handoffs/<slug>/runtime.log`: append one line per event and never rewrite it.** Sometimes the shared checkout rejects the orchestrator's writes; the background-session isolation guard does this when the orchestrator is not itself in a worktree. In that case write the log and the `prompts/` to `~/.claude/handoffs/<repo>/<slug>/` instead, which outlives the session. Say so in the first status line, and copy both files into the bundle's PR at closeout. Never route around the guard with shell redirection. A job's tmp dir is not durable either: it is deleted with the job. Both Next 16 and Node 24 kept their logs in such places.
  - `spawn <ticket> agent=<description> worktree=<path> branch=<branch> model=<m> prompt=.handoffs/<slug>/prompts/<ticket>.md`. Write the full prompt to that file before spawning.
  - `review <PR> <blocking|should-fix|clean> by=<reviewer>`.
  - `merge <PR> <sha>`, `paused <ticket> <reason>`, `killed <ticket> <cause>`.

  Three rules use the log:
  1. **Merge gate.** The merge step refuses a PR that has no `review` line. On Message catalog, 2 of 19 PRs had no findable independent review, after six retros had called review mandatory.
  2. **Clear/exit gate.** Before answering "safe to clear / exit / close this session?", list every `spawn` with no matching `merge`. Those agents die with this session: a removed or cleared orchestrator kills its background children, and one did exactly that to a SIGN-1349 agent 10 minutes into its run.
  3. **Recovery.** A killed agent is resumed from its log line: same worktree, same prompt file, plus a preamble naming its last commit. Don't reconstruct it from transcripts. Rebuilding that SIGN-1349 agent meant searching a 15 MB JSONL for the prompt and a `.meta.json` for the worktree.

  The log also gives `/project-retro` the pause, parallelism and review numbers it otherwise has to mark n/a.
- **A subagent killed by an API rate limit before its first push lost everything.** Two SIGN-1303 lifecycles died that way on participant-questions; the third started from zero. The harness reports it as an agent error naming `rate_limit` / HTTP 429. Do not respawn into the same limit — that burns another lifecycle for the same result; pause, report the limit to the user, and resume when it clears (a model switch cleared it there). The `/start`-side mitigation is a WIP push right after the red-tests commit, so a killed agent's branch is on the remote for the respawn to continue from. **After the first rate-limit kill in a run, drop concurrency to 1 for the rest of the run**, and tell every brief to commit and push the moment anything goes green. Rate limits are a burn-rate signal, and parallel authors plus reviewers are what hits them. When a killed agent had uncommitted work, resume it (SendMessage) and tell it to `git diff --stat` and continue rather than reset. On self-hosted-ci-runners three agents were killed mid-fix and all three resumed with nothing lost that way.
- **Run the orchestrator itself on Sonnet** (`/model` before `/project-start`). It reads reports, patches tickets, writes briefs and runs `gh`. It is the longest-lived context in the run, and every turn re-reads all of it, so an Opus/1M orchestrator can out-spend any single child. Its judgement calls (adjudicating a review, picking a fix option) are bounded by the reviewer's evidence.
- **NITs from an independent review default to follow-up tickets, not the fix round.** Send the owning agent only BLOCKING findings, plus NITs that are one-line and on lines it is already changing. Each fix round resumes the author, reloading a 200–350k transcript, so folding a dozen NITs in multiplies that cost. File the rest as one follow-up ticket per PR, listing the NITs with file:line, in the evergreen follow-up flow or the project's backlog.
- When notified that a background subagent completes, parse its final message for `result:`, `needs input:`, or `failed:` and act accordingly.
- Never poll. The harness notifies you when a background subagent finishes.

**Verify every subagent's merge claim via `gh` — don't trust the report alone. This is mandatory, not belt-and-suspenders.** The `/start` subagent's final message is meant to end with `result: shipped <TICKET-ID> — PR #<N> merged`, but in practice subagents return without merging, without reviewing, or without knowing they failed. The orchestrator can't tell merged from "almost merged" from the text alone. So after each subagent returns:

1. Extract the branch name (per the configured `branch.format` from `.claude/conventions.yaml` — `{user}` there is the GitHub login, `gh api user --jq .login` — or pull from Linear ticket's `gitBranchName`).
2. Run `gh pr list --head <branch> --state all --json number,state,mergedAt --limit 1`. Parse:
   - `state: "MERGED"` (and `mergedAt` populated) → confirmed merged. Mark Done, release dependents.
   - `state: "OPEN"` → **belt-and-suspenders auto-merge — but only if the subagent reported `result:` (merge intended, delivery fumbled).** Arm defensively through `arm-pr.sh`, never a bare `gh pr merge` (retry once with 2s backoff on the transient `enablePullRequestAutoMerge` GraphQL error). Then wait briefly (~10s) and re-check state. If now MERGED → mark Done. If still OPEN → **pause** with note "<TICKET-ID> subagent returned without merge; PR #<N> still open. Auto-merge queued; check CI."

     **Never defensively arm a PR whose subagent returned `needs input:` or `failed:`.** As of the `/ship` fix, auto-merge is armed *after* reviews return clean — so an un-armed open PR may mean the reviews found something, not that the agent forgot. Arming it here would merge exactly the code a reviewer just objected to, and it would look like a recovery. If the subagent paused, leave the PR open and keep it paused. The whole point of moving auto-merge behind the reviews is lost if the orchestrator arms it anyway.
   - `state: "CLOSED"` (and no `mergedAt`) → closed without merge. Treat as **failed** with the PR's close reason.
   - No PR found → treat as **failed** (subagent didn't even push).
3. Independently confirm the Linear ticket's status via `mcp__claude_ai_Linear__get_issue`. If Linear says Done but gh says not-merged (or vice versa), surface the inconsistency to the user and pause that ticket — don't release dependents from a contradictory state.

The verification cost is two cheap reads + one defensive merge call. The cost of trusting an unverified merge claim is dependents getting unblocked into a broken parent — much harder to recover from. Across projects #2 and #3, 5 of 21 subagent returns required this fallback — about 25%. Not optional.

### The green-but-open stall — nudge the owner, don't bare-merge

The single most common delivery failure on participant-flow-repair (it hit most tickets) was not a crash: the `/start` agent pushed, handed off, set its *own* background CI monitor, and went **idle** — CI then went fully green and the PR sat OPEN forever because the monitor exited without waking the agent. The agent never returns a `needs input:`; it just reports "waiting on CI" and stops. Nothing in the DAG moves.

**Treat "agent returns without a `result:` line" as the EXPECTED path, not an anomaly — and do not try to instruct it away.** On "Monetize the AI creation flow", 3 of 10 agents pushed a PR and ended their turn *without arming auto-merge*, and a 4th armed then idled re-reporting CI. One of the three was told **explicitly, in its spawn prompt**, not to stall — and stalled at exactly the same point anyway. The stall is structural: the agent's turn ends right after it emits the review, which is the step just before arming. Prompt wording does not fix it. The orchestrator-side watch + resume is the *only* mitigation that has ever worked. So budget for it: every ticket's normal lifecycle is "subagent returns having done the work but not closed delivery → orchestrator verifies via `gh` → orchestrator resumes the owning agent (or, under the review gate above, runs the independent review and then arms). Do not read a missing `result:` as failure; read it as the handoff point where the orchestrator takes over.

Two defenses, used together:
- **Arm your own per-PR merge/stall monitor as the default, not a fallback — and arm it the moment the PR exists, not when the agent tells you about it.** Run a background `Monitor` that polls the PR and emits on exactly three terminal states: `MERGED`, `CI-FAILED`, and **`GREEN-but-still-OPEN`**. The third is the stall signal, and only an orchestrator-level watch reliably catches it — the agents' own monitors don't.

  This used to say "after a subagent reports its PR is up-and-in-CI." That waits on a signal that frequently never arrives cleanly. **Across three consecutive projects, 7 of 7 `/start` agents ended their turns idle-waiting on CI rather than confirming a merge** — several pinged "waiting on build" four or five times without ever reporting terminal state. Do not gate your watch on their report. Poll `gh pr list --head <branch>` yourself once a branch is pushed, and arm the monitor as soon as a PR number exists.

  Concretely, a monitor covering several PRs at once works well and costs one tool call:

  ```bash
  declare -A fin
  while true; do
    for p in <pr numbers>; do
      [ -n "${fin[$p]}" ] && continue
      st=$(gh pr view $p --json state --jq '.state' 2>/dev/null) || continue
      [ "$st" = "MERGED" ] && { echo "PR #$p MERGED"; fin[$p]=1; continue; }
      [ "$st" = "CLOSED" ] && { echo "PR #$p CLOSED without merge"; fin[$p]=1; continue; }
      f=$(gh pr checks $p --json name,state 2>/dev/null | jq -r '[.[]|select(.state=="FAILURE" or .state=="ERROR")]|length' 2>/dev/null || echo 0)
      [ "${f:-0}" -gt 0 ] && { echo "PR #$p CI FAILED"; fin[$p]=1; }
    done
    # ...break when all terminal
    sleep 30
  done
  ```

  Evidence this is load-bearing, not belt-and-suspenders: on the Behavioral/Calendar runs the orchestrator monitor caught **every** merge, and caught the one PR that was genuinely stranded (#651 — all checks green, auto-merge never armed, would have sat open indefinitely). Without it nothing in the DAG would have moved.

  **But the `Monitor`-tool watch has itself been observed to go silent — treat it as best-effort, not the authoritative merge-detector.** On the Event-cover-images run, two persistent `Monitor`s over merged PRs never emitted, and the orchestrator idled **~7h between waves** until a human "stuck?" nudge; every merge had actually landed and been findable by a plain `gh pr view`. The reliable primitive is a **bounded `Bash run_in_background` until-loop that exits when all watched PRs are terminal** (one guaranteed completion notification), plus a `gh pr view` on each armed PR at every agent-completion checkpoint. Make the bounded waiter the primary merge-detector; the `Monitor` is at most a redundant tap.

  **Arm and wait with the shipped scripts, not hand-rolled commands.** Arm with `REPO_DIR=<repo> ~/.claude/skills/project-start/arm-pr.sh <PR> <head-sha>`, never a bare `gh pr merge --auto`: it refuses (exit 3, "HELD for a person") a PR touching `merge.human_paths`, and (exit 4, "NOT VERIFIED") one touching `merge.verify_paths` whose body has no current `## Verification` section, both read from the default branch's conventions at the moment of arming. On exit 4, resume the owning agent to run `/start` step 8 and record what it saw; never write the section for it. Then wait with `REPO_DIR=<repo> ~/.claude/skills/project-start/wait-pr.sh <PR>`, with `run_in_background`, one per armed PR. The waiter:
  - re-runs a runner-cancelled job ("The operation was canceled." or "A task was canceled.") once its run completes;
  - skips aggregator gates that only mirror another job, and non-GitHub checks whose annotations 404 (`AGGREGATOR_RE`);
  - under strict branch protection, refreshes an armed PR that falls BEHIND main (`gh pr update-branch`, a merge, never a rebase) and re-arms it through `arm-pr.sh`;
  - exits on DIRTY (a conflict with main: CI won't run until the owning agent merges main in), on HELD, and on NOT VERIFIED;
  - polls every 90s.

  Why the policy check lives in a script: on P-SIGN-102 the repo's merge policy (`merge.human_paths`, `merge.require_up_to_date`) landed on main mid-run, after the orchestrator had loaded this skill. The orchestrator acted on the half it happened to notice (strict branches) and auto-merged three PRs touching human paths (an auth helper, a migration with its schema change, and a billing test), because the step telling it not to arrived in a skill update it never re-read. Prose read at session start can't protect a run that outlives it; a script read at arm time can. Separately, two green PRs sat BEHIND for 3.5h because the old waiter didn't treat BEHIND as a state at all.

  On "Just add it", the hand-rolled loop drifted to a 45s poll with an annotation fetch per check. Together with every author's own CI monitor, that hit a GitHub 403 secondary rate limit. It also misread the "CI gate failed" and "e2e concluded failure" aggregators as real failures 3 times.

  Children briefed to stop before arming must not run their own CI monitor (see `/start`). Never edit the script while a copy is running: bash re-reads the file.

  ```bash
  # bounded waiter — one guaranteed notification when all PRs go terminal
  # (terminal = merged, closed, OR dirty: a base conflict queues no CI at all)
  for i in $(seq 1 80); do            # 80 * 30s = 40min cap
    done=1
    for p in <pr numbers>; do
      st=$(gh api repos/<owner>/<repo>/pulls/$p --jq '"\(.merged) \(.state) \(.mergeable_state)"' 2>/dev/null || echo '? ? ?')
      case "$st" in "true "*|*" closed "*) ;; *" dirty") echo "PR #$p DIRTY — base conflict, no CI will run"; exit 0;; *) done=0;; esac
    done
    [ "$done" = 1 ] && { echo "all terminal"; exit 0; }
    sleep 30
  done
  echo "TIMEOUT — some PRs still open"
  ```

  **A waiter that knows only MERGED/CLOSED will sit out a conflict.** When a PR's base conflicts (`mergeable_state: dirty`), GitHub queues **no** CI run and auto-merge waits forever — nothing fails, so nothing emits. On Hosting agenda, #1873 sat armed ~1h with only the two Vercel checks present, because main had moved under it and `route-picks.generated.ts` conflicted; the waiter timed out rather than reporting it. Read `merged` from the REST API (a second waiter on the same PR missed its merge while polling `gh pr view --json state`, cause not established) and treat `dirty` as terminal. **A `TIMEOUT` is never neutral:** inspect `gh api .../pulls/<N> --jq .mergeable_state` and the check list before re-arming a waiter. A conflict confined to `*.generated.*` files is orchestrator-fixable (merge `origin/main`, regenerate, prove the result differs from `git merge-tree --write-tree` only in generated files, re-arm on the new head).

  **"Main CI green between merges" keys on main's head SHA, not on the branch.** Resolve the head with `gh api repos/{owner}/{repo}/commits/main --jq .sha`, then read that SHA's runs with `gh api "repos/{owner}/{repo}/actions/runs?head_sha=<sha>"`. Never use `gh run list --branch main`: it returned a completed run whose SHA was not on main, and queued runs vanished from it. Re-read the head on every loop, because outside merges land while you wait; under a saturated self-hosted runner pool main CI queued 40+ min. A vitest shard "cancelled" by runner shutdown is infra: `gh run rerun <id> --failed`. Keep each call a plain single command, since some agent sandboxes reject `gh` inside compound loops. Evidence: Message catalog Phase 3.
- **On a green-but-open stall, resume the *owning* agent (`SendMessage`), don't merge it yourself bare.** The owning agent holds the review record; a message resumes it from its transcript and it completes review-confirmation + merge in one step. A bare `gh pr merge` from the orchestrator is correctly **blocked** when the PR has no documented review (see below) — and it should be. Reserve the orchestrator's own merge for when you have *first* produced the review record (e.g. via a dedicated review-then-merge agent), which is the right recovery when the owning agent is truly dead rather than merely idle.

**Do not merge a PR on CI-green alone.** A green build is not a passed review. If a subagent's delivery stalled such that `/code-review` + `/security-review` never completed (common when the *delivery* sub-agent dies, e.g. during an infra outage), the PR has green CI and **no review record** — merging it there skips the one gate every other PR passed. The host may block the bare merge; that block is correct. Route it through an agent that runs the reviews scoped to `origin/main...<branch>` first, then merges.

### The delivery hand-off is untrusted by default

Mobile-responsive-fixes ran 15 tickets through the delivery agent. It failed in **five distinct ways**, and every failure was caught only by checking `gh`/Linear directly rather than believing the report:

1. **Returned without producing `/code-review` or `/security-review` output** (×3) — "it ran" is not "it passed."
2. **Died mid-response** on an API error, after queueing the merge but before reporting.
3. **Stopped before arming auto-merge.** PR #528 sat OPEN with green CI and would have waited forever. Nothing in the DAG would have moved.
4. **Let Linear drift out of sync** with a merged PR (×3) — tickets stuck in `In Review` while their code was on `main`. Closeout would have refused to complete the project.
5. **Reviewed a stale merge-base** — diffed 168 files instead of 9, so its "review" never looked at the PR's actual code at all.

Failure modes 3 and 5 are the dangerous ones: a silently stranded PR blocks the whole DAG, and a review of the wrong diff is worse than no review because it *reads* like assurance. (In this run, mode 5 nearly let a runtime no-op ship — the `/start` agent discarded the bogus review and re-ran it correctly.)

So, for every ticket, the orchestrator does all three of these — no exceptions, no "the agent said it was fine":

- **Auto-merge armed?** `gh pr view <N> --json autoMergeRequest`. If null and the PR is open, arm it yourself. A subagent's "done" does not imply a queued merge.
- **Linear matches GitHub?** `mcp__claude_ai_Linear__get_issue` vs `gh pr view --json state`. Reconcile drift to whatever GitHub says — the merge is the ground truth, the ticket status is bookkeeping.
- **Review artifacts exist and targeted the right diff?** If the hand-off came back without them, or its diff doesn't match `gh pr diff <N> --name-only`, treat the review as **not done** and re-run it scoped explicitly to `origin/main...<branch>`.

Also brief every `/start` subagent that the delivery agent is unreliable, so it doesn't accept an empty hand-off either. In this run the subagents caught most of these themselves once told to expect them — the defense works best at both layers.

### Gate every PR on an INDEPENDENT review before arming the merge — the orchestrator is the only layer that can do this

A `/start` subagent has **no sub-agent tool**. So when a project configures `delivery.agent` (e.g. `code-delivery-orchestrator`), that agent frequently *cannot be spawned at all* from inside the subagent — the subagent silently falls back to reviewing **its own diff inline**. Self-review is structurally weaker than independent review: an author checking their own code shares the author's blind spots, and will confirm the very property they're violating.

This is not hypothetical. On the "Monetize the AI creation flow" project, the delivery agent was **never once spawnable** across 10 tickets; every ticket self-reviewed. Independent review was then applied to 3 of the 10 PRs and found a **BLOCKING defect in all 3** — an untagged share URL that violated the repo's mandatory UTM convention (unrecoverable attribution loss), a counter that painted a stale value because the *test's* mock was synchronous where real react-query is not, and an e2e guard that was inert because its waiter was satisfied six UI steps too early. Self-review found **zero** blocking defects across all 10. In each case the author had explicitly reasoned about the property being violated. **A 3/3 hit rate on the reviewed subset means the unreviewed PRs should be assumed to carry comparable defects.**

The orchestrator *does* hold the Agent tool. So the orchestrator — not the subagent — spawns the independent reviewer, and gates the merge on it:

1. When a `/start` subagent reports its PR is up with the gate green, do **not** let it arm auto-merge as the final step. Instruct subagents (in their spawn prompt) to push, open the PR, run the gate, set Linear In Review, and **stop without arming** — then report the PR number.
2. Spawn a **fresh** `general-purpose` agent (NOT `run_in_background`-coupled to the author; a clean context that did not write the code) on the strongest model, whatever the author ran on, as a read-only reviewer: "you did not write this, find what its author missed." This gate is what makes cheaper authors safe, so don't downgrade it. Point it at the PR's actual risk surface and tell it to distinguish BLOCKING from "I'd have done it differently." Have it end with a single `VERDICT:` line. **"Read-only" includes the CLIs it runs.** Name the forbidden forms in the brief: `vercel link`, `vercel curl --yes` (or any `--yes`/`--confirm`) in an unlinked directory, `gh pr comment`, `gh pr review`. Give it the safe form for the job, e.g. `vercel curl --deployment` run from the repo's linked root, or the Vercel MCP fetch. On P-SIGN-106 a reviewer's `vercel curl --yes` in `/tmp` silently created and linked an empty Vercel project in the team, and it had to be found and deleted. This is prompt text, so it will recur until a PreToolUse hook blocks those commands.

   **Brief the reviewer on the NEIGHBOURS, not just the diff.** This is the part that does the work, and it is the orchestrator's alone — only it knows what the other twelve tickets did. A reviewer confined to the diff re-checks what the author already checked; the defects that survive self-review live in the *seams*. Put in the brief:

   - **What downstream tickets consume from this PR**, and what they'll assume about it — the shape, the units, the invariants.
   - **What this PR consumes from already-merged tickets**, with the contract stated so the reviewer can catch a violated assumption rather than re-derive it.
   - **Any control this PR unlocks whose storage or consumer lands in a different ticket** — the classic gap, because the diff is correct and the product is wrong.
   - **Claims the author volunteered** ("this is unreachable", "behaviour identical", "I verified X"), each marked *verify, don't accept*. Authors are usually right and occasionally wrong in exactly the place they felt the need to reassure you.
   - **Anything you told the author that turned out to be wrong**, so the reviewer can adjudicate rather than inherit your error.
   - **Every "no behaviour change" / "no widening" claim, checked against the NARROWEST path that reaches the operation today** — *re-derive, don't accept*. On One Actor the orchestrator's own scope note said "any membership is a superset of owner — no widening"; true of the router it had read, false of the id-keyed procedures, which on `main` were reachable *only* through the caller's personal org. The result was a plain org member able to rotate a team org's webhook signing secret. Before writing such a claim — and when reviewing one — enumerate current reachability *per Transport, per operation* ("who can reach this today, through what"), not per helper.
   - **Every "N doors/writers/callers" count the ticket or PR body states, with the grep that enumerates it** — *re-run, don't accept*. On Access Token two such counts were wrong (7 callers → 8; 2 writers → 3) and the reviewer's re-run is what found the third writer.
   - **Every claim about what a RED run proved, checked against what the RED run could structurally produce** — *re-derive, don't accept*. On Dashboard Actor a PR body listed three failure causes for its red-before-green run; one occurred **zero** times and could not occur, because on the parent the Actor lands in the `input` position, so the old helper threw its own `NOT_FOUND` before ever reaching the `FORBIDDEN` being claimed. The run proved the call-shape change and two closed oracles; it proved nothing about the refusal displacement, which was demonstrated elsewhere. Ask of every RED proof: *which of these failures is the mechanism under test, and which is the harness failing earlier?* A red suite is evidence of **a** break, not of **the** break.
   - **Every mutant the PR adds, checked that the mutated tree still compiles and runs** — a mutant whose `replace` introduces an identifier that does not exist crashes the file, fails every test in it, satisfies its RED expectation, and proves nothing. Three such mutants were found on one project. **The tell: a crashing mutant fails its *positive* cases too, which a behavioural mutant never does.** Ask for the failure count and the named case, not just "RED".
   - **Every guard, ratchet or scanner the PR ships, attacked rather than read** — write your own evasion probes and report which the guard catches. The house set, all of which a real guard survived: the call split across a line break, `const { name } = obj` destructuring, template-literal and computed access, a `.tsx` file, a directory the project never touched, a re-export, a **near-name file trying to inherit the self-exemption**, and narrowing the guard's own ignore list. An evasion a plausible future author would actually write is a finding; deliberate obfuscation is a NIT.
   - **The PR's `## Verification` section, read against the ticket's acceptance criteria.** Is there an observed result for each criterion, on a commit no later behaviour change overtook? Does "what you saw" actually show the criterion, or only that a page loaded? Is a `Nothing to run` reason true of the diff? A criterion nobody watched is BLOCKING. Judge the evidence; don't repeat the run unless it looks wrong.
   - **Every environment-dependent test (TZ, locale, clock, env vars), checked that its protection actually runs in CI's environment** — rerun its mutants under CI's settings (e.g. `TZ=UTC`). Evidence: SIGN-1659's timezone test caught its mutants only on a developer laptop; under CI's UTC neither went red.

   Evidence this is the load-bearing half: on cover-image-cropper all three BLOCKING defects were **correct from inside their own file surface**. A `panOf` helper returned a saturated pan for float-noise inputs — fine in isolation, poison to the two tickets that persist and replay it. A ratio picker shipped live while its storage was still a bare string in a *different* ticket, so choosing 4:3 uploaded that crop and silently re-cropped it to 16:9. A preview painted one colour while the save stored another. Diff-scoped review finds none of these. Neighbour-scoped review found all three.

   Corollary: when the reviewer's finding contradicts something you told the author, **say so plainly and carry the correction forward**. Twice on that run the orchestrator's own briefing was the wrong half — an assumed type-system guarantee that didn't exist, and a "functionally harmless" framing of a comment that was in fact taking the entire stylesheet down.
3. **Verify the fix, don't trust the report.** If the reviewer finds a blocking defect, `SendMessage` the *owning* agent with the finding; when it reports fixed, read the diff yourself before arming. A fix that changes behaviour also needs a fresh `## Verification` result.
4. Only arm auto-merge (through `arm-pr.sh`) once the independent review is clean **or** its findings are fixed and verified. This deliberately serializes review before merge instead of merging-then-reviewing.
5. **Refresh before merging when main changed since the PR's CI ran, in a way that can interact.** A green PR proves its code against the base its CI ran on. Without "require branches up to date" (`strict: false`), it merges into a newer main unchecked. Just before merging (a watcher that merges on green does this step too):
   - Run `git fetch origin`, set `B=$(git merge-base <PR head> origin/main)`, then list main's new files with `git diff --name-only $B origin/main`.
   - **Refresh** (`gh pr update-branch <N>`, then wait for CI on the new head) if either:
     - (a) a listed file matches `merge_refresh_paths` in `.claude/conventions.yaml`, or
     - (b) a listed file is also in the PR's own `git diff --name-only $B <PR head>`.
   - If `merge_refresh_paths` is unset, refresh whenever main moved at all.
   - If `merge.require_up_to_date` is true in `.claude/conventions.yaml`, the repo runs branch protection in strict mode: refresh whenever the branch is behind main, whatever (a) and (b) say. GitHub refuses the merge otherwise, and an armed auto-merge on a behind branch waits forever without saying so. Refresh one armed PR at a time, oldest first: each merge puts every other open PR behind again, so refreshing them all spends a CI run on each for one merge.
   - Loop until the head contains main's tip (`git merge-base --is-ancestor origin/main <head>`), then merge with `--match-head-commit`.

   Both conditions caught a real break on API/MCP write surface:
   - **(a), a guard landed:** SIGN-1846's constructable-mock guard landed on main 7h after #2081's CI ran. Merging #2081 turned main red for 1h46m, until hotfix #2088.
   - **(b), both PRs edited the same file:** #2019 (SIGN-1678) edited `surface-ledger.yaml` 13 minutes before #2090, which edited it too and pinned the old count. That merge turned main red again, fixed by #2097. No guard path was involved, so (a) alone would have let it through.

   Measured over that project's 17 merges, (a) or (b) fires on 6. Each costs one CI cycle, which was 8–42 min (median about 16). Refreshing on every merge instead is what branch protection's strict mode does; that is the repo owner's call, recorded as `merge.require_up_to_date`.
6. **Hold human-merge paths for a person.** `arm-pr.sh` enforces this; arm only through it, including re-arms after a refresh. If `.claude/conventions.yaml` sets `merge.human_paths`, list the PR's files before step 4, a renamed file under both its old and new name (`gh api --paginate "repos/{owner}/{repo}/pulls/<N>/files?per_page=100" --jq '.[] | .filename, .previous_filename // empty'`). If any name matches one of those globs, do not arm or merge it, however clean the review. Pause the ticket with `needs input:` naming the PR and the matching path: "PR #<N> touches <path>, which this repo merges by hand (merge.human_paths). Review and merge it, then I'll continue." Dependents wait on it like any other unmerged ticket. The list is the repo's whole merge policy, shared with its own unattended reviewer, so a project run and the repo's other merge paths hold the same PRs for the same person.

Cost: one extra agent per ticket. Benefit, measured: three defects that would otherwise have shipped, one of them permanently unrecoverable. When `delivery.agent` is unspawnable this is the *only* independent check in the pipeline — treat it as mandatory, not belt-and-suspenders. If a run already merged PRs without this gate (e.g. because the DAG raced ahead), retro-review those merged PRs adversarially at closeout and file any findings as follow-up tickets — a merged defect is a ticket, not a lost cause.

**Repo note — thesignup:** its configured `code-delivery-orchestrator` (`delivery.agent`) has **never** been spawnable from inside a `/start` subagent across multiple projects, so on this repo the orchestrator-spawned independent reviewer is *always* the only gate — never skip it. The gate has earned it: on the Event-cover-images run 2 of 6 PRs carried a BLOCKING defect that self-review missed and CI was green over (a cross-tenant blob-delete IDOR, and a draft cover leaking via og:image), both caught and fixed pre-merge. On participant-questions it was **7 of 14 PRs, 9 blocking findings, 0 found by self-review** — a question-only save writing an Activity Record the project had forbidden; an attend-only path that bypassed a Required question on two routes plus an unauthenticated public tRPC door with no gate at all; a blank-question gate judging rows a mode switch had hidden; a Live Write that left the page stale on reopen; and one sequencing hazard no file overlap could express (check 5 in `/project-plan`). Every one was at a seam between tickets, and every one was found by a brief that named what the neighbours assume. Mean review iterations stayed at 0.64: one fix round, never two. Keep the neighbour-scoped brief; it is the part that does the work. On i18n-readiness (15 PRs, mostly mechanical sweeps) the same gate ran at **0.27 fix rounds** — the benchmark for a well-briefed mechanical project — and still found the only blocking defects (a ratchet the author's new spellings tripped; a percentage whose old value was a float artifact; a CI red from a test fixture tripping a sibling guard) while self-review found none in 15. What made the briefs cheap to act on: each one told the reviewer to **reproduce the author's claims, not read the diff** — compile the replacement Tailwind tokens through Tailwind itself, diff 927 rendered outputs against `origin/main`, run 245k writer-vs-renderer comparisons across zones and DST days, check out the pins-only commit and prove the pins were green on pre-migration code. A reviewer that only reads confirms what the author already believed.

### 5. Surface progress

Each time the state changes (ticket completes, dependents released, new spawns), emit a one-line status:

```
[project-start] N/T done / M in-flight / K ready / B blocked / P paused — released <TICKET-ID> → <TICKET-ID> started
```

`T` is the project's total ticket count; `B` is tickets still waiting on unmerged dependencies. The five buckets must sum to `T` — a line that doesn't add up is hiding a ticket. Keep this terse. The user is hands-off but should be able to glance.

### 6. Handle pauses and failures

When a ticket pauses or fails:

- Do not retry it automatically.
- Do not start its dependents — they stay queued.
- Continue running everything else.
- The user can address paused tickets out-of-band (answer the question, fix the blocker, re-run `/start <ticket>` manually). When that ticket eventually merges, its dependents become ready again — but you may have already returned. Document this: paused tickets need a manual re-trigger of `/project-start <project>` to resume the queue, or a manual `/start <ticket-id>` on the unblocked dependent.

### 7. On all-done (closeout)

When `running` and `ready` are both empty and at least one ticket merged, run the closeout in order:

**7.1 Reconcile Linear with reality.** For each ticket in the project:

- Fetch current Linear status via `mcp__claude_ai_Linear__get_issue`.
- If status is already in a Done-type state (`Done`, `Completed`, `Canceled`), skip.
- Otherwise: extract the branch name (per `branch.format` or Linear's `gitBranchName`) and run `gh pr list --head <branch> --state all --json number,state,mergedAt --limit 1`.
  - If a PR exists with `state: "MERGED"`: **update Linear to Done** via `mcp__claude_ai_Linear__save_issue` and post a comment: "Auto-reconciled by `/project-start` closeout — PR #<N> was merged but Linear status was `<prior-status>`. Likely the `/start` subagent's final Linear update missed."
  - If a PR exists with `state: "OPEN"`: run the defensive `gh pr merge <N> --auto --squash` (with the GraphQL-flake retry). Wait ~10s, re-check. If now MERGED, update Linear to Done as above. If still OPEN, leave as-is — the pause/fail check below will catch it.
  - If `state: "CLOSED"` (no merge) or no PR: leave as-is.

This step is the safety net for the common drift pattern: `/start` subagent's PR auto-merges via GitHub but its final Linear-status update failed or was skipped. Without this, the orchestrator would falsely classify the ticket as paused and refuse to complete the project.

**On thesignup this is the rule, not the exception.** The GitHub→Linear integration does **not** auto-advance a ticket on squash-merge here — on the Event-cover-images run all 6 tickets sat in `In Review` after their PRs merged and every one had to be reconciled to Done. Budget for reconciling *every* ticket each run on this repo, and don't read the universal `In Review` state as "nothing merged."

**7.2 Pause/fail gate.** Re-count tickets after reconciliation:

- If any tickets are still NOT in a Done-type state: stop, do **not** mark project complete. Report `result: project-start halted — N merged, M paused/failed: <list>`.
- If all tickets are Done: continue.

**7.3 Retro.** Invoke `/project-retro <project>` to write the summary doc.

**7.4 Mark project Completed — explicit, verified, unmissable.**

This is the most-skipped step in practice (projects #2 and #4 of the Org UX initiative both ran to all-tickets-Done but stayed In Progress in Linear because 7.4 didn't fire). Do not treat it as a side-effect of 7.3. Run it as its own distinct action:

1. Call `mcp__claude_ai_Linear__save_project` with `state: "Completed"`.
2. **Verify.** Call `mcp__claude_ai_Linear__get_project` with the project id and assert `status.name == "Completed"`. If not, retry the save once; if still not, surface explicitly: `needs input: project save_project succeeded but get_project shows status <X> — Linear may have a workflow-state rule blocking the transition; flip manually and investigate.`
3. Emit the status line: `[project-start] project <slug> → Completed`.

If the orchestrator skips this step for any reason (early return, exception in retro, mistake), the project state is wrong everywhere downstream (the initiative rollup, dashboards, future `/project-plan` "depends on" lookups). Make the call, then prove it landed.

### 7a. Surface retro recommendations as a `needs input:` pause

After `/project-retro` writes the doc and the project is marked Completed, **read the retro back via `mcp__claude_ai_Linear__get_document`** and look for the "Recommendations for next time" section.

For each recommendation, draft a one-line proposed patch (which skill file, what change). Then emit a `needs input:` with this format:

```
needs input: project shipped. Retro at <doc URL>.

N recommendations to apply to the workflow-skills:

1. <recommendation summary> — proposed: <one-line patch description> in <skill file>
2. ...

Reply "all", "none", a list (e.g. "1, 3"), or any free-text edits.
```

This is the deliberate notification trigger so the human can decide whether to harden the skills based on real-run signal. The whole loop becomes self-improving: each project run produces both shipped code *and* a concrete proposal for what to change in the orchestrator.

If the retro has no recommendations (clean run, no learnings), skip this step and just report.

### 7b. Surface the manual tasks this run opened

Before reporting, query open issues labelled `manual` created since the project's `startedAt`. These are the human-only prerequisites the run uncovered — env vars, DNS, dashboard config — that were deliberately *not* allowed to block any merge.

List them in the report, Urgent ones first:

```
manual: K task(s) opened this run — <ID>: <one line> [blocks: SIGN-xxx is inert until done]
```

**A project can be 100% merged and still not work.** That is the normal, expected outcome of the manual-task channel doing its job, not a failure — but it has to be *said*, in the same message that announces the merges, or it isn't said anywhere the user will read. Do not let a clean `result:` line be the only thing they see.

Do not block completion on these and do not attempt them yourself — `/manual-tasks` is where they get worked.

### 8. Report

Final line on full success: `result: shipped <project-name> — N tickets merged in <duration>`.

On partial: `result: partial — N merged, M paused/failed (see paused list above)`.

## Running under a crew harness (`delegate` instead of `Agent`)

Some hosts (aq crews) spawn children with a `delegate` tool, not `Agent`: `role: build|review|test`, `isolation: "worktree"|"shared"`, `mode: async`, and a typed report when the child finishes. Everything above still holds. Map `Agent(isolation: "worktree")` to `delegate(role: "build", isolation: "worktree")`, and the independent reviewer to `delegate(role: "review", isolation: "shared")`. These failure modes are specific to that harness; each cost P-SIGN-99 (Cancelled signups) hours.

- **Approval cards expire with the orchestrator's turn.** Before a child starts, the person approves its usage on a card in the thread. A card left unanswered when the turn ends expires (`status: expired`), and a delegation sent as the turn ends never starts (`"The delegating turn ended before the crew could start"`). On P-SIGN-99 three cards were missed and one finisher silently never ran. On the first spawn of a run, ask the person to choose **"Always allow in this thread"**. After any spawn, check `delegation_status` returned `running`, never `queued`/`failed`, before saying the child is working.
- **A child that ends "without calling report" is the green-but-open stall in another form, and it can still open a PR afterwards.** The P-SIGN-99 SIGN-1744 builder ended "waiting on its shards". A background job then woke it and it opened PR #2174, which sat green and unwatched for **31h** until the person asked. On every report-less ending, run `REPO_DIR=<repo> ~/.claude/skills/project-start/wait-branch-pr.sh <branch>` with `run_in_background` (it exits when a PR opens or the branch head moves) *before* spawning a finisher. The finisher's first action is to check whether that PR already exists.
- **A review child that ends in seconds with no commands is a dud** (P-SIGN-99: 13s, `childStatus: waiting_for_user`). Respawn it with a first line that forces a shell command. Don't wait on it.
- **Children branch from the base branch, not from the orchestrator's HEAD,** whenever the harness can't push the orchestrator's branch (`note: "...branches from main instead of its HEAD"`). Every brief must still say `git fetch origin && git switch -c <branch> origin/main`, and a fix round must say `git switch -C <branch> origin/<branch>`.
- **The harness may mark a review not independent** (`independent: false`, same vendor as the author). Tell the person once; the remedy (a second vendor, or credits for reviews) is theirs. The neighbour-scoped brief still applies.

## Concurrency caveats

- Default 3 keeps merge-conflict surface low. Override via `concurrency:` in tickets.yaml when planning known parallel-friendly work; lower it for conflict-prone work (e.g., a refactor touching shared infra).
- File-surface auto-sequencing is best-effort — it catches *declared* overlap. If two tickets touch the same file but one didn't declare it, you'll only find out at PR/merge time. Surface this in `/project-retro` so future plans get tighter declarations.
- **Serialize on edit *regions*, not filenames — git auto-merges disjoint hunks.** The auto-sequencer serializes any two tickets sharing a file, which is the safe default. But when several ready tickets all list one hotspot file (an `EventManagement.tsx`, a barrel, a router), check whether their actual edits fall in *disjoint regions* before forcing them serial. On P3, four tickets "touched `EventManagement.tsx`" — but three edited provably non-overlapping regions (a header count / a deleted `<section>` + import / one prop line ~50 lines apart), and git rebase auto-merges non-overlapping hunks cleanly. Running them concurrently merged with zero conflicts; serializing would have cost three cycles to prevent a conflict that can't happen. The one that genuinely *restructured* the file (the toolbar hoist) did have to land first. Rule: overlap of *regions* forces serial; shared filename with disjoint regions does not. Grep each ticket's target lines/symbols to decide; if you can't prove disjointness, serialize.
- **A CI-*failed* check on a long-armed PR is usually a stale branch, not a code defect.** Distinct from the green-but-open stall above: a PR that armed auto-merge early, then sat while N siblings merged under it, can go red on a *required* check purely because its branch is now behind `main` — a dep lockfile bump (agents reinstalling `node_modules` mid-run shift `@types/*` versions), a renamed symbol, or a type a sibling changed. CI builds the branch-merged-with-`main`, so it fails even though the PR passed its own gate locally. On P3, SIGN-426 sat armed-but-blocked for ~2h on a `Typecheck` failure that was one stale mock-call type against the new `@types/bun`. **Before treating a long-armed red PR as a real failure: rebase it onto `origin/main` in a worktree and re-run just the failing check.** If it's a clean rebase + a mechanical fix (a cast, an import, a renamed reference), the orchestrator can own that fix directly (same class as arming a merge — it is not writing feature code), force-push, and re-arm. Only if the rebase conflicts or the failure is substantive do you route it back to an agent.

## Two projects in parallel

`/project-start` is safe to run twice for different projects in the same session. Each invocation operates on its own `.handoffs/<slug>/tickets.yaml`, spawns its own subagent pool, and has its own concurrency cap. The only shared risk is two tickets in different projects touching the same file — same as regular concurrent development.

## What this skill does NOT do

- Does not write code or interpret acceptance criteria — that's `/start`'s job.
- Does not edit `tickets.yaml` mid-run. Plan is fixed once execution begins; if you discover the plan was wrong, pause and re-plan. **One exception, and it is narrow: the orchestrator may add a ticket to the project mid-run when all three hold — (a) an independent review names the work, (b) its dependencies are already merged or are the ticket it splits from, and (c) the closing ticket's claim is false without it.** Record the addition as a decision (what the review found, why it is not a follow-up outside the project) and brief it like any other ticket. On One Actor that was SIGN-1625: the reviewer proved the dashboard's participant-remove still diverged from the unified one, which would have made the closing ticket's "every organizer operation is one method" false; it shipped 1h17m later with no findings. Anything failing (a)–(c) is a follow-up ticket outside the project, not a DAG edit.
- Does not force-merge or skip CI on stuck tickets. Pause and report instead.
- Does not delete the handoff bundle on completion. Keep it for retro and future reference.
