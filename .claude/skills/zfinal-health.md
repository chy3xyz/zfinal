---
name: zfinal-health
description: Use when running code quality checks, CI validation, or health dashboards on the ZFinal Zig web framework. Triggers on /health, "code quality", "run tests", zig build test failures, or zig fmt --check output.
---

# ZFinal Health Check

Run the project's own tools and score the result. Never substitute manual analysis for tool output.

## Health Stack

Configured in `CLAUDE.md`. Prefer the **productized gate** over ad-hoc command lists:

| Mode | Command |
|------|---------|
| Day-to-day | `zig build gate-quick` / `zf gate --quick` |
| Merge / CI | `zig build gate` / `zf gate` / `bash scripts/quality_gate.sh full` |
| Pre-tag | `zf release-check` / `zig build release-gate` |

| Category | Command (gate covers these) |
|----------|---------|
| Type check | `zig build` |
| Lint | `zig fmt --check src/ test/ benchmark/ tools/ examples/ build.zig` |
| Tests | `zig build test` + `zig build test-zf` |
| Prod contract | `zf check --prod` (full/release) |
| Dead code | `zf check --deadcode` (optional `--deadcode-warn`) |

Docs: `doc/release_and_quality_gates.md` (ADR-014). Marketplace discover: `zf market list` (ADR-015).

## Known Zig 0.17 test-runner note

Pinned toolchain is **0.17.1** (repo-root `.zig-version`). Historically the
server-mode runner could `EndOfStream`; `build.zig` still runs the compiled
test binary via `addRunFile` (do not flip to `addRunArtifact` without a green
spike on the pin):

```zig
const run_lib_unit_tests = b.addRunFile(lib_unit_tests.getEmittedBin());
run_lib_unit_tests.expectExitCode(0);
```

Baseline without live env: **all green, 18 skipped**. If you see `failed command:`
after a green summary, check the exit code — exit 0 means tests passed (cosmetic).

## Quick Fixes

```bash
# Format all project code
zig fmt .

# Delete generated migration artifacts if lint flags them
rm -f zfinal_migration.zig test_final/zfinal_migration.zig

# Run full verification (prefer productized gate)
zig build gate
# or: zig build && zig fmt --check src/ test/ benchmark/ tools/ examples/ build.zig && zig build test
```

## Scoring

- Type check / lint / tests: clean exit 0 = 10/10
- Skipped categories redistribute weight proportionally
- With all three green, composite score is 10.0

## When Tests Fail

1. Read the actual test summary line (`N passed; M skipped; K failed.`)
2. If the runner itself crashes before printing results, confirm the local Zig matches repo-root `.zig-version` (**0.17.1**).
3. SQLite `step failed: 19` is expected noise from the constraint-violation test; it is caught and the test passes.
