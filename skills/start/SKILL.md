---
name: start
description: Execute a single Linear ticket end-to-end hands-off — enters an isolated worktree, sets Linear In Progress, creates a branch following the configured format, writes failing tests against the ticket's acceptance criteria, implements, then calls /ship. Pauses as `needs input:` on any acceptance-criterion ambiguity rather than guessing. Reads `.claude/conventions.yaml` for branch + test conventions. Requires the `/tdd` skill (mattpocock/skills).
---

# /start

Take a Linear ticket from "Todo" to "merged" hands-off, in an isolated worktree.

## Conventions

Reads `.claude/conventions.yaml`:

```yaml
linear:
  ticket_prefix: THE
  status:
    in_progress: "In Progress"
branch:
  format: "{user}/{prefix_lower}-{id}-{slug}"
  # Variables: {user} (GitHub login of whoever runs the skill), {prefix} (uppercase),
  # {prefix_lower}, {id} (numeric), {slug} (kebab-case)
  # Default: "{prefix_lower}-{id}-{slug}"
test:
  command: "bun run test:run"
  bail: "bun run test:run --bail"
# Default: auto-detect via package manager and package.json scripts.
```

## When to use

- Picking up a single ticket from your active project (or any standalone ticket).
- Called by `/project-start` for each parallel ticket it spawns.

For "I have an idea, scaffold a project around it," use `/project-plan` first.

## Input

The ticket id (e.g. `THE-219`). Can be passed as argument or asked for if missing.

## Steps

### 1. Read the ticket

- `mcp__claude_ai_Linear__get_issue` to pull title, description, acceptance criteria, expected file surface, depends_on.
- If the ticket is part of a planned project (look for `.handoffs/<project-slug>/tickets.yaml` containing this id), read the yaml entry too — it's the authoritative contract.
- Cross-check: do Linear and yaml agree on file surface and acceptance? If they diverge, **pause** `needs input: ticket and handoff yaml disagree on <field>`.
- **Backend-dependency check.** Scan acceptance criteria for endpoint-shaped strings: tRPC procedure names (`viewer.foo.bar`, `organizations.delete`), REST routes (`/api/...`), or service-method calls. For each, grep main for the definition. If any are missing, **pause** `needs input: acceptance implies <endpoint> but it does not exist on main` — listing every missing one. Do NOT stub a "coming soon" toast, do NOT invisibly extend an unrelated router to add the surface yourself. The point of the pause is to let the user rescope the ticket or land the backend in a different ticket first. Project #5's THE-277/THE-279 silently shipped UI pointing at non-existent endpoints because no one checked.
- **Re-run every enumeration.** An AC that lists "all N of X" / "the five tables" is a floor. Re-run the discovery command the ticket carries (derive one if it carries none, before trusting the count) and report what the list missed. Evidence: Message catalog Phase 3's "five tables" was eight, and "66 importers" was 15 non-test.
- **Read-path check.** The mirror of the one above. For any criterion of the shape *"the organizer/participant reads/sees X on surface Y"*, trace the **production** path from the surface back to the row — the button or page, the procedure it actually calls, the projection that procedure returns — and confirm X is on it. Do not stop at the helper the ticket names. On participant-questions, SIGN-1303's ticket named `participantsCsv.ts` and the roster read that feeds it; the Export buttons call a *different* procedure (`signups.export`) that had never projected an answer, so the `Answer` column had been empty in production for a month and the new columns would have been too. SIGN-1302 found the same shape one layer up: the manage page renders from a tree payload that carried no answers at all. Both were caught only because the agent happened to trace it. If the production path lacks X, that is scope: widen the ticket and say so in the PR, or `needs input:` if the widening is large. Had the tickets named the procedure instead of the helper, the planner would have caught both.

### 2. Enter an isolated worktree

- Try `EnterWorktree` with name `<prefix-lower>-<id>-<short-slug>` (e.g. `the-219-outcome-correlation`). Gives a clean checkout off the default branch and isolates from any parallel siblings.
- **Fallback when `EnterWorktree` refuses** (typical reason: parent of this subagent is already in a worktree, so the harness thinks you're isolated even though you're sharing the parent's checkout):
  - Manually create your own worktree: `git worktree add <repo-root>/.claude/worktrees/<name> -b <branch-name>` where `<repo-root>` resolves via `git rev-parse --show-toplevel` from the parent's repo, NOT the current cwd which may be a worktree.
  - Operate on the new worktree with absolute paths and `git -C <worktree-path>` for every git command. Do NOT `cd` — your cwd belongs to the parent and other siblings depend on its branch state.
  - All file operations (Read / Write / Edit) use absolute paths under the new worktree.
  - The skip of `EnterWorktree`'s normal cleanup also means you must manually `git worktree remove <path>` (or call `ExitWorktree`-equivalent shell cleanup) when `/ship` confirms merge.
- All subsequent work happens in this worktree (or its absolute path) until `/ship` returns merged.

### 3. Set Linear to In Progress

- `mcp__claude_ai_Linear__save_issue` → configured `in_progress` status (default `"In Progress"`). Assign to yourself if not already.

### 4. Create the branch

Apply the configured `branch.format` template (default: `{prefix_lower}-{id}-{slug}`). Generate `{slug}` from the ticket title (kebab-case, drop articles, max ~50 chars). `{user}` is the GitHub login of whoever is running the skill — `gh api user --jq .login` — never a name copied from an example; a format that hardcodes one person's login gives every other developer misnamed branches.

```bash
git checkout -b <branch-name>
```

### 5. Write failing tests against the acceptance criteria

This is the tests-first step. Drive it with `/tdd` — it's the reference for what a good test is (behavior through public interfaces, reads like a spec, survives refactors), where the **seam** goes (prefer the highest existing seam; the spec already sketched them), and the red→green discipline below. If `CONTEXT.md` exists, read it first so test names and interface vocabulary match the project's pinned glossary.

For each acceptance criterion:
- Identify the test file from the expected file surface (or infer from project test conventions — find the closest sibling test file to the source it's exercising).
- Write a test that asserts the criterion. The test must currently fail (the code that makes it pass doesn't exist yet — that's the point).
- Run `test.bail` (or `test.command` if no `bail` variant) to confirm it fails as expected. If it passes accidentally, the criterion is already met or the test isn't actually testing it — investigate before continuing.

**If the ticket quotes a concrete example, verify it reproduces before you build a test on it.** A plan can ship an example that looks right and doesn't actually trigger the bug (mobile-responsive-fixes did it twice in fifteen tickets — an email whose hyphen let Chrome wrap it, a location string too short to overflow the document). If the ticket's value doesn't reproduce, **find one that does, use it, and say so in your report** — do not quietly assert against a value that was already green.

**Then ask the harder question: what would make my fix inert?**

Red-then-green proves your test detects the **removal** of your code. It does *not* prove your code **does anything**. Those are different claims, and the gap between them is where silent no-ops live.

SIGN-373 added `pb-[env(safe-area-inset-bottom)]` to a fixed bottom bar. Its author falsified all four source changes and every one went red — textbook discipline. The fix was still a **complete runtime no-op**: `env(safe-area-inset-*)` resolves to `0px` unless the document opts into `viewport-fit=cover`, which the app never did. On a real notched phone nothing changed. A class-name assertion is green whether or not the value resolves to anything, and headless CI has no safe area, so neither level of test could see it. (A pre-existing `ui/sheet.tsx` had been inert the same way, for months.)

So, before you call it done:

- Name the capability your fix silently depends on — a viewport meta, a feature flag, a polyfill, a browser API, a CSS feature behind an opt-in, a header, an env var.
- Ask: if that dependency were missing, would *any* of my tests fail? If the honest answer is no, **you have not tested the fix — you have tested that you typed it.**
- Add the assertion that *can* fail: assert the served artifact (the meta tag, the computed value, the resolved pixel), not the source you just wrote.

**Then check that no fixture hands your test its own answer.**

A function with a fallback is green whether it reads its input or ignores it entirely — *if every fixture happens to use the fallback's value*. The test looks like it proves a read; it proves nothing.

**Rule: when a function has a default or fallback, no fixture may use that value.** Pick a fixture that differs from the default, or the assertion is satisfied by construction.

Cover-image-cropper hit this shape three times in one project:

- `coverDefaults` fell back to `'16:9'` and **every** fixture used `'16:9'`. Hardcoding the fallback and stripping the validation entirely left **all 924 component tests green**. Two fixtures at `4:3` and `1:1` killed it — and both were needed, because "reads *a* value" and "reads *the* value" differ by exactly one hardcoded string.
- An edge-ring colour sampler was tested against a fixture uniform enough that a corners-only implementation (16 pixels instead of 176) passed every case.
- A float assertion loosened to `toBeCloseTo(0, 10)` swallowed a `5.68e-14` that was the bug — and the fixture width happened to be one of the exact-integer values where the noise doesn't appear.

The generalisation: **any input whose value coincides with the code's own default, constant, or degenerate case is an untrustworthy fixture.** Also covers a zero-size grid, a square image where the ratio is 1, and a zoom of 1 where the pan range is exactly zero — all of which produced a passing-but-vacuous assertion in that project.

The cheap check is a mutation: change the constant, break the branch, delete the read. If nothing goes red, the fixture chose your answer for you.

**Then pin the runner's environment.** A test whose protection depends on TZ, locale, the clock or an env var must set it in-process (a helper like `inZone`, a fake clock), not inherit it from the machine. Prove it: mutate the guarded code, run under CI's environment (e.g. `TZ=UTC <test.command> <file>`), and watch it go red. Evidence: SIGN-1659's timezone test protected only on a developer laptop; in CI's UTC neither mutant was caught until `inZone` pinned the zones.

Commit: `tests: failing tests for <TICKET-ID>`.

**Then push the branch, now, before implementing.** `git push -u origin <branch>` (with `--no-verify` only where the repo's conventions say the local pre-push gate is skipped, as thesignup's do). A red-tests branch on the remote costs nothing and is the only thing that survives your process dying: on participant-questions two consecutive SIGN-1303 agents were killed by an API rate limit before their first push, and the third started from zero. Had either pushed here, the respawn would have fetched the branch and continued from green-tests-pending. Had the deaths come after a push, this line would change nothing — which is the point.

### 6. Implement

Write the minimum code to make the tests pass. Match existing style, don't improve adjacent code, surface tradeoffs in one line when making a non-obvious choice.

While implementing, if you hit an acceptance criterion that's **ambiguous** (the criterion as written allows two reasonable interpretations that would produce different code):

- **Pause** with `needs input:` on its own line.
- State what's ambiguous, the two interpretations, and which one you'd pick if forced.
- Do not guess past this point. The whole point of pausing is to avoid silently building the wrong thing in a parallel sub-agent context where the user can't course-correct mid-flight.

If you were spawned on a lighter model (`/project-start` runs mechanical tickets on Sonnet) and the ticket turns out to need design — a trust boundary, a new seam other tickets will build on, a "no behaviour change" claim you can't re-derive with confidence — stop and return `needs input: escalate model — <what makes it harder than it looked>`. Your red-tests branch is already pushed, so the orchestrator resumes on a stronger model from there. Don't push through a design call you're unsure of just because the tests would go green.

If during implementation you discover a missing file from the declared surface (something you need to touch that wasn't listed), note it in a comment on the ticket via `mcp__claude_ai_Linear__save_comment` and continue. After merge, `/project-retro` will surface drift.

**Comment hygiene.** Source comments are for non-obvious WHY (hidden constraint, subtle invariant, workaround for a specific bug) — not for narrating tradeoffs, decisions, or PR context. That belongs in the PR description. Do NOT add file-header block comments explaining "I chose X over Y because Z" or "this ticket implements...". If a future reader of just this file wouldn't be confused by the absence of the comment, don't write it. Project #5 had three sections (THE-280, THE-283, THE-284) land tradeoff narration in source files; the cleanup belongs in the PR body.

Commit code in logical chunks. Run `test.command` between commits — green before each commit.

**Stage with explicit paths, never `git add -A` / `git add .`.** In auto mode the permission classifier denies a blanket add (it can sweep in files a mutation run or a generator left behind). The denial pauses the agent until a human or the orchestrator notices. On API/MCP write surface, that pause held SIGN-1438 for about 46 hours. Instead, run `git status --short`, then `git add <each path you meant to change>`.

### 6b. Composition guard

If any acceptance criterion says a child component is **rendered inside / shown in / mounted in** a parent component (e.g. "`SidebarOrgSwitcher` renders inside `SettingsSidebar` between the Developer band and the footer"), grep the parent file for:

1. An import of the child component.
2. A JSX usage of the child somewhere in the return tree.

If either is missing, you haven't finished the ticket — add the import + render call, ensure a structural test asserts the child renders under the right conditions, then re-run the gate.

This catches the "components shipped but never composed" class. Project #3 of the Org UX initiative shipped THE-258 (`SidebarOrgSwitcher`) and THE-259 (`SidebarOrgSections`) as separate components — but `SettingsSidebar.tsx` never imported or rendered them. Unit tests passed (each component had its own), types passed (no caller, no error), individual PR reviews looked fine. The bug only surfaced when a user opened the page and saw a half-built sidebar. Fixed in THE-288 after the fact.

Like the deletion guard, this is a separate explicit step rather than a side-effect of implementation, because the failure mode is silent — tests stay green when a parent doesn't compose its declared children.

### 6c. Locator guard — before inserting into a shared rendered region

The mirror of the composition guard. That one catches a child that was never mounted; this one catches a child that was mounted **into a region other tests already reach into**.

If your change adds an element inside a region that existing tests query — a component another spec locates within, a container carrying a `data-testid`, a dialog wrapping something already asserted on — then **before writing the code**, enumerate what reaches in there:

```
grep -rn "<region-testid>" e2e/ src/ --include=*.spec.ts --include=*.test.tsx
```

For each hit, decide which it is:

1. **Survives** — scoped tightly enough that your insertion is invisible to it.
2. **Needs rewriting** — the element it names moves or is replaced by a different one.
3. **Needs a step, not a rewrite** — the locator is still correct but the element is no longer *reachable* at that point (e.g. wrapped in a dialog that must be opened first; a portal that now renders outside the container being queried).

Category 3 is the one that reads like category 1 and isn't.

Then add the assertion that makes the next insertion fail *locally*: pin the count of whatever the region is supposed to hold ("exactly one non-decorative image"), rather than leaving the next author to discover it in a browser run.

**Why this is worth doing before the code rather than after the red CI:** in cover-image-cropper the same e2e spec broke **twice**, from two different tickets, each time because an insertion turned a `locator("img")` into a strict-mode violation matching three elements. Each discovery cost a full ~11-minute browser cycle, and neither was visible to the unit lane, typecheck, or a diff review. The third ticket to touch that region was handed the enumeration up front — ten locators, split across the three categories above — and its e2e passed on the **first** cycle. Same class of change, one cheap grep, measurably different outcome.

Note the two shapes that make a locator silently wrong rather than loudly broken: a query that matches *more* than it did (strict mode fails loudly — good) and a query that can no longer *reach* its target (times out, or matches zero and passes a `toHaveCount(0)` that was meant to prove absence — bad).

### 6d. Widened-shape guard — before pushing anything that adds a key or a procedure

If your change adds a field to a shape other code holds a copy of (a row type, a projection, a DTO, a tRPC router), or adds a procedure a component now calls, then **before the push that opens the PR**, enumerate the tests that will break for reasons unrelated to your feature:

```
grep -rln "<newProcedureName>\|<neighbouringKeyOnTheShape>" src e2e --include=*.test.* --include=*.spec.*
grep -rn "toEqual(\[\?{" <every test file that asserts on the widened shape>
```

Two kinds of hit, both cheap to fix now and expensive to discover in CI:

1. **A hand-built mock that lacks the new procedure.** `trpc.slotSeries.setOccurrenceQuestion` was added by SIGN-1297; `SlotsEditor.occurrenceTable.test.tsx` spelled its mock `setDatePlace: noopMutation`, not the `{ useMutation }` shape the author grepped for, and all 10 of its dialog cases threw `undefined.useMutation` in CI. Grep for the *neighbouring* procedure's name, not for one spelling of the mock.
2. **A `toEqual` on the widened shape.** `AttendedDay` gained `question: null` (SIGN-1302); three db tests asserting `toEqual([{ eventDayId, date }])` went red in a CI-only shard. Add the key explicitly (keep the shape pinned; don't loosen to `toMatchObject`).

Then **run those suites locally, whatever lane they are in.** Do not take a "runs only in CI" note on faith — on thesignup every `*.db.test.ts` runs on the local PGlite harness, and the agents that skipped them on that premise were the ones that went red. If a lane genuinely cannot run here (Playwright without auth secrets), say so in the PR body and expect one CI round-trip for it.

Three of participant-questions' four first-push CI reds were this guard's cases. None was a defect in the feature.

### 7. Deletion guard

If any acceptance criterion mentions deleting / retiring / removing specific files (e.g. "Retire legacy components: `src/foo/Bar.tsx`, `src/foo/Baz.tsx` are deleted"), parse out the paths and assert each is gone:

```bash
for f in <paths>; do [ -e "$f" ] && { echo "STILL EXISTS: $f"; exit 1; }; done
```

If any still exist, you have not finished the ticket — go back and delete them, then re-run the gate. Do NOT proceed to `/ship` with declared deletions un-done.

This is a separate, explicit step rather than a side-effect of implementation because deletion criteria are easy to silently skip — the test suite stays green either way. Project #5's THE-287 wired up the admin shell but left all 9 files declared for retire on main; the miss only surfaced post-merge in `/project-retro`.

### 8. Verify in the running app

Required for every change someone could observe at runtime: pages, API and MCP responses, emails, texts, jobs, copy. Passing tests are not verification. On thesignup, two PRs that review had already approved were then checked in the running app, and both failed.

1. Commit and push the branch, so a preview deployment of that exact commit exists if the repo has them.
2. Follow the repo's `verify` skill (`.claude/skills/verify` or `.agents/skills/verify`); it says where to run and how. If the repo has none, run the app and drive the change yourself: a browser for UI, a real request for an API, the rendered message for an email.
3. Exercise each acceptance criterion where a user or caller meets it, plus one thing the ticket doesn't mention that could break.
4. Keep the results for `/ship`, which puts them in the PR body: where it ran, the commit, and per criterion what you did and what you saw.

It ends one of three ways:

- **Verified.** Every criterion held, on the commit you are about to ship. If you change behaviour afterwards, verify again.
- **It doesn't work.** Fix it and verify again.
- **You couldn't run it.** Pause with `needs input:`, naming the criterion you couldn't watch and what is missing (a secret, a seed route, a service). "Covered by tests" is not a reason.

Skip it only when nothing at runtime can show the change (docs, comments, types, tests, CI). Give `/ship` that reason.

### 8b. File any manual tasks you uncovered

If implementing this ticket surfaced work **a human must do outside the repo** — set a Vercel env var, add a DNS record, configure something in a Stripe/Google/OAuth dashboard, rotate a key, flip a flag, sign up for a third-party service, make a call only the user can make — file it per `/manual-tasks` **before** calling `/ship`. Then keep going.

This is not a pause and **not a third way to end**. Step 10's two endings are unchanged. A manual task is deferrable by definition; if it genuinely blocks *you* from finishing the ticket, that is still `needs input:`.

Which channel:

- Can the ticket merge and this be done later? → **file a manual task**, ship normally.
- Do you need an answer before you can write correct code? → **`needs input:`**.

Set the task's priority to Urgent when the code you are about to merge is **inert until the manual step happens** — a feature reading an env var that doesn't exist yet ships green, passes review, and does nothing in prod. That is the exact failure this mechanism exists to catch: say so in the task's "Until then" line, and name the task id in your step-10 report so it isn't only visible in Linear.

### 9. Call /ship

Invoke the `/ship` skill. It handles the gate, push, PR, hand-off to delivery, merge, and worktree cleanup.

If `/ship` pauses with `needs input:`, propagate that up — don't try to fix the underlying issue without confirmation.

### 10. Report

**You have exactly two ways to end. There is no third.**

1. `result: completed <TICKET-ID> — PR #<N> merged` — only after you have **verified the merge yourself** with `gh pr view <N> --json state,mergedAt` and seen `state: "MERGED"`. Not because `/ship` said so. Not because a delivery agent said so. Because you looked.
2. `needs input: <what is blocking>` — anything else.

**"Awaiting merge" is not an ending.** On the multi-calendar project, **5 of 7** `/start` agents returned with some variant of *"Monitor armed, waiting on CI"* / *"handed off to the delivery agent, awaiting its report"* — no `result:`, no `needs input:`, just a status update. Every one forced the orchestrator to re-derive the PR number, poll `gh` itself, and re-drive the ticket. The work was fine; the *ending* was the defect, and it cost a round-trip per ticket.

**Exception: under `/project-start`, when your brief says "stop before arming", do NOT start a CI monitor.** Report as soon as the PR is open and CI has started, with `result: PR #<N> ready for independent review — CI <state>`. The orchestrator owns the only CI waiter (`project-start/wait-pr.sh`).

On "Just add it", every author ran its own `gh pr checks` loop on the same PR the orchestrator was already watching. The duplicated polling hit a GitHub 403 secondary rate limit mid-run, and three retros now say "one waiter per resource". The rule below applies when no orchestrator is watching.

If CI is still running, **keep waiting** — poll `gh pr view <N> --json state` until it leaves `OPEN`, then report. Blocking is correct behavior; a status-update return is not. If you genuinely cannot wait (auto-merge disabled by a human, CI red, delivery agent dead), that is a `needs input:` with the specific reason — not a shrug.

If invoked by `/project-start`, also signal the parent with the ticket id and final state.

## Failure modes — what counts as `needs input:`

- Ticket has no acceptance criteria, or all of them are vague.
- File surface conflicts with another in-flight ticket that wasn't declared as a depends_on (parent didn't sequence correctly).
- Tests can't be written because the acceptance criterion isn't testable as stated.
- `/ship` reports a blocker (gate failure, CI red, review blocked).
- You couldn't run the app to verify the change (step 8).

In all of these, pause. Don't pattern-match around it.

## What this skill does NOT do

- Does not skip the failing-tests step. Tests come first.
- Does not modify other tickets, even if you notice an issue.
- Does not delete the worktree — `/ship` handles that on confirmed merge.
- Does not retry merge conflicts via force-push.
