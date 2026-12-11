# GitLab survey: path-sourced local gems (`gems/*/lib`) measurement (2026-12-11)

Measured on `~/repo/ruby/rigor-survey/gitlab` for [#3379](https://github.com/rigortype/rigor/issues/3379) (follow-up to [`20260708-gitlab-type-coverage-improvement-plan.md`](20260708-gitlab-type-coverage-improvement-plan.md) item 9).

## Path-sourced gems in `Gemfile.lock`

`Gemfile.lock`'s `PATH` section lists 42 `remote:` entries:

- 31 under `gems/*` (30 with `lib/`; `gems/gitlab-backup-cli` also has `sig/`, and globbing `gems/*/lib` yields 32 directories including nested/sibling libs).
- 11 under `vendor/gems/*` (covered by `exclude: ["vendor/**"]`).

## Measurements

1. **Diagnostics added by `gems/*/lib` (`rigor check --no-cache --format json gems/*/lib`)**:
   - **654** Ruby source files (`11,768` RBS classes available: `10,014` project `sig/`, `1,754` bundled), wall time `52.89s`, peak RSS `945.7 MB`.
   - **129** diagnostics: `32` `error`, `13` `warning`, `84` `info`.
   - Zero `RBS::DuplicatedDeclarationError`s from `gems/gitlab-backup-cli/sig` (`#2441` keeps `rbs collection` from double-declaring path gems).
2. **Protection delta on `Gitlab::Utils`-calling models** (`app/models/environment.rb`, `app/models/oauth_access_token.rb`, `app/models/wikis/page_history.rb` via `rigor coverage --protection --format json`):
   - **Before** (`paths: [app, lib]`): `149` protected / `192` unprotected, ratio **`0.437`** (`engine_gap: 84`, `enable_plugin: 34`, `add_rbs: 9`).
   - **After** (`paths: [app, lib, gems/*/lib]`): `149` protected / `192` unprotected, ratio **`0.437`** (identical).

## Takeaway

Adding `gems/*/lib` to `paths:` brings 654 files and 129 new diagnostics into the report, while callers of `Gitlab::Utils.*` and `strong_memoize(:k) { ... }` still await module-singleton facade resolution (item 6 of the improvement plan) and cross-module `yield` block inference before their protection ratio moves. During onboarding, `rigor-project-init` should therefore **offer** path-sourced local gems' `lib/` directories with this trade-off stated rather than adding them to `paths:` by default.
