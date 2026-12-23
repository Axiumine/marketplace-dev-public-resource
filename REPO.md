# Repository mechanics

How this repo's git plumbing behaves, and why. Nothing here changes what you write — it explains what
happens when you commit, push, or watch a gate fail. [`CLAUDE.md`](./CLAUDE.md) carries the rules themselves.

## Hooks

`git push` runs `.githooks/pre-push`, which is the type check alone (`yarn typecheck`). The gates run in CI,
`.github/workflows/gates.yml`: `yarn semgrep:ci` (Semgrep SAST over the sources, vendored rules, pinned image,
`--network none`), then trivy (dependency advisories, HIGH and CRITICAL, production tree only), then
`yarn lint:check` (eslint, then `prettier --check`, both over the whole tree), `yarn typecheck`
(`tsc -p tsconfig.test.json`, no emit), `yarn test:cov` (100% on every metric) and `yarn test:mutation`
(Stryker, `thresholds.break: 100`). The OpenSSF Scorecard floor (`.scorecard-floor`, ADR-054) is the separate
`scorecard-floor` job, not a required check. Qodana (`qodana.yaml`: coverage 100 total / 100 fresh and the
license audit) runs on a `v*` tag only. Keep the hooks executable: git skips a non-executable hook with only a
hint.

⚠️ **Qodana is not what covers dependencies here, and the list above used to say it was.** The inspection
it runs is `VulnerableLibrariesLocal`, an offline heuristic that queries no advisory feed and reports zero
on every repo on this platform; the class that does query one ships in the same image and is in no
profile. The trivy step is the check that reports — it reads `yarn.lock` natively, suppresses
devDependencies, and blocks on HIGH or CRITICAL with the CVE id and the fixed version.

`git commit` runs `.githooks/pre-commit`: the main-branch and secret guards, then eslint + `prettier --check` on
the staged files and `yarn typecheck`. Coverage, mutation, semgrep, trivy and Qodana are in no hook.

Semgrep and trivy lead the `gates` job because they are the two cheap ones — about three seconds and, with the
vulnerability database already pulled, under one — so a rule violation or an advisory is reported before anything
slow runs. `eslint.config.js`, `.prettierrc` and `.prettierignore` are in the pre-commit `RELEVANT_PATHS`, since
the lint check reads all three.

## Why Qodana runs at tag release only

Qodana runs once per release (2026-12-23): the `qodana` job of `.github/workflows/gates.yml`, on a `v*` tag, after
`gates`, reading the `coverage/lcov.info` that job uploaded. It takes `QODANA_TOKEN` from Infisical (project
`marketplace`, folder `/<repo name>`) with the job's OIDC token. No hook runs it. For a manual scan, put a
`QODANA_TOKEN` in `.env` or export it, run `yarn test:cov`, then `SKIP_TESTS=1 ./qodana.sh`: the script alone
regenerates coverage and swallows a test failure.

## Node selection

Ahead of the type check each hook selects node, reading `engines.node` from `package.json` and switching via
nvm. Yarn 4 does not enforce `engines` (yarn classic's check was a hard exit 1, and nothing took over), so
this selection is the only local enforcement: without it a push from a shell on the machine default node runs
the type check on the wrong runtime, and fails, if it fails, under the type-check banner — which is how a node
mismatch first read as a type error. Both `pre-commit` and `pre-push` carry that block.

## Bypasses

`git commit --no-verify` / `git push --no-verify` (the whole hook; CI still gates). Both are gate removals. See
[`CLAUDE.md`](./CLAUDE.md) for when they may be used, which is: when the user says so, and not otherwise.

## Why `test:mutation` is CI-only

This does not weaken anything: the threshold stays 100, the CI `gates` check still blocks, and no survivor is ever
answered by lowering a number. What changes is **who starts the run**. A full pass costs tens of minutes
and holds the whole machine at 28 workers while it lasts, so an on-demand run is time taken from the
person waiting for the work.

Go through the package script if a run is ever authorised — never `npx stryker run`, which skips whatever
the script sets up around it.

A survivor is answered by writing the test it names and letting the next CI run prove it. If a mutant
has to be reproduced first, apply it by hand in the source and run `yarn test` — that is seconds, it
names the tests that should have failed, and it costs nobody the machine. The rule itself is in
[`CLAUDE.md`](./CLAUDE.md).
