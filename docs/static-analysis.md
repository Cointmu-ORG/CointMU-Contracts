# Static analysis

CI runs slither `0.11.6` (pinned with hashes in `.github/slither-requirements.txt`) over `src/`
with `slither.config.json` and `--fail-low`. Libraries, tests and scripts are filtered out.

Every finding is either fixed or listed here. A listed finding is suppressed in the code with
`// slither-disable-next-line <detector>` plus the reason in the same comment. No detector is
turned off globally.

| Detector | Location | Why it stays |
|---|---|---|
| | | No suppressed findings yet. |
