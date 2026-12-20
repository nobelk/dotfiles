---
name: critique
description: Adversarial review-and-fix loop for the current git branch. Codex (or an adversarial subagent when codex is unavailable) reviews the changes, Claude validates each finding and fixes the real ones test-first, then a second review checks the fixes. Use when the user asks to critique their branch or changes, or to have codex or another independent reviewer go over the work and get the findings addressed. Edits code; for a review that only reports, use code-review.
argument-hint: "[base ref] [what to focus on]"
---

# Critique

An independent reviewer attacks the branch, you judge what it says and fix what is real, and a second review checks the result. The reviewer supplies doubt; you supply judgment. Accepting every finding is as much a failure as dismissing them, because each wrong "fix" is a new defect with a reviewer's blessing.

Leave the fixes uncommitted in the working tree unless the user asked for commits. Never push.

`<skill>` below is this skill's directory. Shell variables don't survive between Bash calls, so substitute every `<placeholder>` literally.

## 1. Fix the scope

1. Stop and tell the user if this is not a git repository, it has no commits, or a merge, rebase, or cherry-pick is in progress.
2. **Base.** Use the ref the user gave. Otherwise use the base of the branch's open PR (`gh pr view --json baseRefName,state`; it fails without a remote or a PR, which is fine), which matters for stacked branches, then `origin/HEAD`, then `origin/main` or `origin/master`, then local `main` or `master`. Prefer the remote-tracking ref over a local branch of the same name, which may be stale. Then `<base>` = `git merge-base <ref> HEAD`. If no ref resolves or there is no merge base, ask.
3. **Intent.** Learn what the change is for, from the conversation, the commits, the PR, and any spec or ticket they name.
4. **Checks.** Find the project's tests, linter, and type checker, and run them in their reporting mode (no autofix), so that a failure that was already there is not mistaken for one you cause later. This comes before the snapshot because checks can leave files behind.
5. **Excludes.** Staged and untracked files are part of the review. In `git -c core.quotePath=false status --short --untracked-files=all`, find what should not be: files that look sensitive by name (credentials, data dumps; don't open them to find out), artifacts of the checks, large binaries, and anything unrelated to the work. Their paths, relative to the repository root, are the `<excludes>`.
6. **Snapshot** the current state, committed and uncommitted together. This changes neither the index nor the working tree:
   ```bash
   mktemp -d /tmp/critique.XXXXXX                          # -> <tmp>
   bash <skill>/scripts/snapshot.sh [<excludes>...]        # -> <before>, a git tree id
   git diff --stat <base> <before>
   ```
   If it fails on a path, fix or exclude that path. If it warns about a submodule, tell the user that those edits are not reviewed. An empty diff means there is nothing to review: say so and stop.

Tell the user the base, the size of the diff, the reviewer (codex if `command -v codex` finds it), and the excluded files.

An exclude removes only a path's uncommitted changes from the diff. The reviewer works in the real directory and could still open the file, and sensitive content already committed on the branch stays in the diff. If you see the latter, or a file must not reach codex at all, ask the user before any review runs.

## 2. First review

Write `<tmp>/context-1.md`:

```markdown
Diff to review: `git diff <base> <before>` (a tree id that includes uncommitted work)
Intent: <what the change is for, and the spec's path if there is one>
Constraints: <decisions the user already made, and any focus they asked for; or "none">
Checks: <the commands that work here, and their results>
Do not open: <excludes, or "none">
```

State the intent neutrally. Your own opinion of the code, or the spots you are unsure about, would steer the reviewer toward what you already see.

[Run the review](#running-a-review) with `review-prompt.md` and `context-1.md`, into `<tmp>/review-1.json`. If it has no findings, go to the report.

## 3. Validate every finding

```bash
python3 -I <skill>/scripts/review.py ledger <tmp>/review-1.json > <tmp>/ledger.md
```

The **ledger** is the record of this run: one entry per finding, `F1..Fn`, with the reviewer's words quoted. Fill in each entry's TODOs.

For each finding, open the cited code and its callers and settle whether the failure can happen, by running it when that is practical (a one-off test or script in `<tmp>`) and by tracing the code when it isn't. Rate the severity yourself, then give one disposition:

- **fix**: the problem is real. State the remedy you plan. It is yours to choose; the reviewer's recommendation is only a suggestion.
- **reject**: it can't happen, it is intended, or the remedy costs more than the problem. Name the evidence: the guard at `file:line`, the test, the spec line.
- **defer**: real, but it predates the branch or lies outside its purpose.

### High-priority disagreements

You have one when either of you rates a finding critical or high, and

- you reject or defer it, or
- your remedy leaves part of the risk the reviewer described, or changes behavior or design the user chose.

A different severity alone is not one: if you fix the finding in full, the rating changes nothing.

Put these to the user with `AskUserQuestion` before you edit the behavior in dispute. The user may see only the dialog, so each question states the finding and its location, the reviewer's case, your case with its evidence, and what happens under each option. Put your recommendation first. Ask about at most four per call, the most severe first, and make further calls for the rest. Record the answer as **user decision: fix** or **user decision: leave**, with what the user chose. It is final for this run.

If you can't ask (the tool is unavailable) or the user dismisses the question, use the disposition **open**: leave the disputed behavior as it is, fix around it where you must, and report it.

Settle smaller disagreements yourself. The second reviewer gets to contest them.

A finding that is partly agreed and partly in dispute becomes two entries: narrow the first to the agreed part, and add one for the rest under the next free number.

**Done when** every entry has both severities, a disposition, and evidence, and every high-priority disagreement is a user decision or open.

## 4. Address

Fix every entry marked **fix** or **user decision: fix**. Before the first edit, call the Skill tool with `tdd`, and make every code change by its loop from here to the end of the run, including the fixes that later reviews lead to. A test that goes red on the reviewer's trigger and green on your fix shows both that the defect was real and that it is gone.

In this loop, tdd works as follows:

- **Seams.** A seam that the project's tests already use, or that the spec names, counts as agreed. Before writing a test at any other seam, confirm it with the user, putting all the new seams you can foresee into one `AskUserQuestion` call. If you can't ask or the user declines, test at the nearest agreed seam that reaches the trigger.
- **One cycle per finding.** Red is a test that replays the trigger and fails the way the finding says; a script from step 3 is a good start for it. If it passes before you have fixed anything, the finding is in doubt: return to step 3 with that evidence. Green is the smallest change that fixes the cause. Then look for the same defect elsewhere in the diff, and give each place its own cycle.
- **A test that asserts the defect.** Correct its expectation first, as the red step, and say so in the entry's response, because the second reviewer looks for weakened tests. This applies when the spec or the stated intent contradicts the test. If neither does, the test may record what the user chose, so changing it is a disagreement to settle under step 3.
- **Fixes without a test.** These are for changes with no behavior to observe (docs, comments), triggers that can't be reproduced reliably (some races), and triggers that no agreed seam reaches. In a project with no test suite, go red and green with a script in `<tmp>` instead of adding a framework. Give the reason in the response.

Keep each change to what its finding needs: unrelated cleanup makes the second review harder and isn't what was asked. If the remedy you end up with falls short of the one you planned, test it again for a high-priority disagreement.

Run the checks again and repair anything newly broken. Update each entry's response with what changed and where, the test that went red and then green (or why there is none), and any choice you made that a caller would notice. Then run `snapshot.sh` with the same excludes, plus any new artifacts of the checks, for `<after>`.

## 5. Second review

Skip this only if you edited nothing and every finding is **user decision: leave**.

Write `<tmp>/context-2.md`: these lines, then the whole ledger.

```markdown
Fixes to check: `git diff <before> <after>`
Whole change: `git diff <base> <after>`
Intent, Constraints, Checks, Do not open: <as in context-1, updated>
```

Run the review with `verify-prompt.md` and `context-2.md`, into `<tmp>/review-2.json`. It is a fresh reviewer on purpose: one that remembers making the findings tends to defend them.

Then work through the result, updating the ledger:

- **unresolved** or **partial**: validate the claim, then finish the fix or treat it as a disagreement.
- **contested**: weigh the new argument on its merits, and change your mind if it is right. An **open** item is the exception: it waits for the user, so add the argument to its entry and leave the behavior alone.
- **new findings**: append them with `review.py ledger <tmp>/review-2.json --start <next free number> >> <tmp>/ledger.md`, then validate and address them as in steps 3 and 4.

The rule for high-priority disagreements applies here too. Don't ask again about a user decision unless the reviewer shows that a fact it rested on is wrong.

**One more verification** is due if this round made you change behavior for a critical or high finding. Edits to comments or docs don't count. Take a new `<after>`, and use the previous one as `<before>`. Write `context-3.md` the same way, but with only the ledger entries you touched in this round; list the rest in one line as settled. Output goes to `review-3.json`.

That is the last review, because a reviewer can always find something more. Handle its result as above, including any questions to the user. You may still make a fix that the user orders, or a small one that is clearly right; run the checks on it and report it as not re-reviewed. Anything else goes to the user as open.

Run the checks a final time if you edited anything since the last run.

## 6. Report

```markdown
## Critique of <branch> against <base ref>
Reviewer: codex | adversarial subagent (<why codex was not used>). Reviews run: <n>
Outcome: <one sentence: is it ready, and what is still open>

| # | Severity (reviewer / Claude) | Finding | Disposition | Last review's verdict |
|---|------------------------------|---------|-------------|-----------------------|

Rejected: <each with its reason>
Open: <unresolved, deferred, or not re-reviewed after the last edit; or "none">
Behavior and interface changes: <what the fixes changed that a caller would notice; or "none">
Tests: <those added or changed, by finding; and each fix made without one, with the reason>
Checks: <commands and results, with failures that were there before marked as such>
Not reviewed: <excludes and dirty submodules; or "none">
Fixes: uncommitted, in <files>. To see only these: `git diff <first before> <last after>`
```

Use real ids in the last line: the fixes may be mixed with work the user had not committed, and this is the only way to tell them apart. Take a last snapshot for it if you edited after the last review. Then delete `<tmp>`, as you also do when you stop early.

## Running a review

Every round works the same way; only the prompt, context, and output file differ.

**Codex, the default.** Run from the repository root, with the Bash tool's `run_in_background: true` and `timeout: 960000`. It usually takes a few minutes and you are notified when it exits, so don't poll:

```bash
python3 -I <skill>/scripts/review.py codex <skill>/references/<prompt>.md <tmp>/<context>.md <tmp>/<review>.json
```

Exit 0 means the output file holds a valid review. Anything else means that codex is unavailable for this run, with the reason on stderr. Don't retry. Tell the user why in one line and use the subagent for this and any later round.

**Adversarial subagent, the fallback.** Spawn one `general-purpose` agent. Use a fresh agent and not a fork, since a fork inherits your view of the code. Its whole prompt:

> Read `<skill>/references/<prompt>.md` and follow it. The context it refers to is in `<tmp>/<context>.md`. The repository is `<repo root>`. You are read-only: edit nothing in the repository and change no git state. Write your result as JSON matching `<skill>/references/review.schema.json` to `<tmp>/<review>.json`, and reply with only the verdict and the number of findings.

When it finishes:

1. Validate the file with `python3 -I <skill>/scripts/review.py check <tmp>/<context>.md <tmp>/<review>.json`. If that fails, send the agent the error once.
2. Run `snapshot.sh` with the same excludes as the tree you gave it to review (`<before>` in round 1, `<after>` later). A different id means that files changed during the review: show the user the diff before going on.

If there is no valid review after that, or no way to spawn an agent, stop and tell the user. Reviewing your own work in its place would defeat the purpose.
