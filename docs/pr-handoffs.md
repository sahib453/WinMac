# Testing related pull requests

Use the original PR thread to tell the next tester what you tried and where to resume.
For several related PRs, pick one thread for the combined result and link it from the
others. A single PR can still be reviewed and merged independently.

## Pick up a test

1. Read the latest comments on the PR in the [open queue](https://github.com/sahib453/WinMac/pulls).
   Check the branch tip against the last report. If someone is testing it, offer a
   different Mac, configuration or failure case.
2. Say which question you will check, on which machine, and when you expect to report
   back. If you have to stop, leave your partial result and the exact next step.
3. Record the base commit and every PR head **in the order tested**. Use a disposable
   checkout and keep test saves separate. Review changes before running them.
4. Start with a baseline. Add related changes one at a time and repeat the same check.
   If a group fails, rerun the failing case with the smallest set that reproduces it.
   Include any local conflict resolutions or extra patches in the report.

## Choose a batch

| Situation | Next step |
| --- | --- |
| Small tools or test changes | Group by the check they need. Record which tests used stubs and which exercised a real installation. |
| Two fixes for one symptom | Reproduce it on current main, then test each fix separately. Compare the remaining behaviour and keep unique regression tests. |
| A PR includes another branch | Review the shared commits once. Compare each dependent tip with its parent and check the siblings together. |
| A directory move overlaps active fixes | Test the small fixes first. Recheck paths and rerun their tests after the move. |
| Rendering or performance changes | Change one variable at a time. Check picture correctness first and follow [Measuring a change](../DEVELOPING.md#measuring-a-change). |

An empty conflict list only tells you Git combined the changes. Record the
[build and test](../DEVELOPING.md#build-and-test) results separately. For performance
work, include the [benchmark details](REPRODUCE.md#reporting-a-result), scene, duration,
cache state and spread across runs. Keep frame generation and resolution consistent.

## Leave a handoff

Copy the relevant lines into a PR comment. Link the previous report so a new tester can
see what changed. Keep [game data](asset-policy.md), saves, captures and private paths
out of the report.

```text
State — testing / blocked / ready for another tester / complete
Question and next update —
Previous report —
Base commit and ordered PR heads —
Machine, macOS, Wine architecture and switches —
Steps and expected result —
Observed result, including failures —
Checks skipped or simulated —
Next action and hardware needed —
```

For example, “The frame spacing test passed with a stub GPU probe. I stopped before
testing a physical device. On an M2, check the default and set `WINMAC_METALFX_FG_SPACING=1` with
the same two commits, then report both values here.”

If main or another PR now covers the issue, link the change and the reproducer, list
any remaining differences and ask the author or maintainer to confirm before closing.
