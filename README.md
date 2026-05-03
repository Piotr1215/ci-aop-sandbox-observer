# ci-aop-sandbox-observer

Disposable sandbox that exercises the **observer-workflow** layer of the
[ci-aop-briefer](https://github.com/Piotr1215/claude/issues?q=label%3Aplan)
project. Spec lives in `~/.claude/specs/ci-aop-briefer/`; this repo is the
on-GitHub half of the proof, driven by `proofs/observer-workflow/run.sh`.

## What's here

- `.github/workflows/upstream.yml` — synthetic upstream that fails on demand.
  All shape (job count, fail count, log volume, artifact size) comes from
  `workflow_dispatch` inputs.
- `.github/workflows/observer-a1.yml` — collector approach **A1** (gh CLI),
  triggered by `workflow_run: completed` on the upstream.
- `.github/workflows/observer-a2.yml` — collector approach **A2** (REST via
  `gh api` + `curl`), same trigger.
- `.github/workflows/observer-manual.yml` — manual `workflow_dispatch` replay
  of either collector for the expired-artifact scenario where timing matters.
- `scripts/observe_a1.sh`, `scripts/observe_a2.sh` — the two collector
  implementations. Identical input/output contract; both emit
  `evidence-out/<run-id>-<attempt>/` containing raw artefacts plus
  `failure-report-partial.json` covering the schema fields this layer owns
  (`run`, `failed_jobs[]`, raw `evidence[]`).

## Token / permissions

Uses the workflow's default `GITHUB_TOKEN` with `permissions: { actions: read, contents: read }`.
No PAT required for the public-repo sandbox. Cross-fork PR scenarios that
require write scopes are out of scope for this layer; document any future
need in the proof's `FEEDBACK.md`.

## Conventions (from the project PLAN.md)

- Sandbox is meant to be **disposable**. Re-running the harness is idempotent.
- The PLAN convention of one branch per scenario (`p1-a/<scenario>`) does
  not apply to wiring: `workflow_run` only fires when the listening workflow
  is on the **default branch**. All YAML lives on `main`; scenarios are
  driven by inputs. Scenario branches are created as bookmarks for traceability
  but do not carry working trigger wiring.

## Driving from the proof harness

```sh
cd ~/.claude/specs/ci-aop-briefer/proofs/observer-workflow
./run.sh                              # full matrix, 1 rep
./run.sh --reps 3                     # full matrix, 3 reps (reliability run)
./run.sh --scenarios happy-single-fail,multi-job-fail
./run.sh --scenarios passing-filter --reps 1
```

`run.sh` writes `results/summary.json` and per-scenario logs under
`results/logs/`.
