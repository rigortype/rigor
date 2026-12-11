# GitLab survey: path-sourced local gems (`gems/*/lib`) measurement (2026-12-11)

Measured on a private copy of `~/repo/ruby/rigor-survey/gitlab` for [#3379](https://github.com/rigortype/rigor/issues/3379) (follow-up to [`20260708-gitlab-type-coverage-improvement-plan.md`](20260708-gitlab-type-coverage-improvement-plan.md) item 9).

## Path-sourced gems in `Gemfile.lock`

`Gemfile.lock`'s `PATH` section lists 42 `remote:` entries:

- 31 under `gems/*` (30 with `lib/`; `gems/gitlab-deploy-driver-argo-rollouts` has no `lib/`, and `gems/gitlab-backup-cli` also has `sig/`). Two additional standalone sub-gems under `gems/` have their own `Gemfile`/`.gemspec` outside root `Gemfile.lock` (`gems/gitlab-ai-principles-distiller/lib` and `gems/gitlab-database-lock_retries/lib`), so `gems/*/lib` expands to 32 directories.
- 11 under `vendor/gems/*` (covered by `exclude: ["vendor/**"]`).

Note: `paths:` in `.rigor.dist.yml` requires concrete directory paths and does not expand globs (`gems/*/lib` fails with `no such file or directory`).

## Measurements

1. **Diagnostics in `gems/*/lib` (`rigor check --no-cache --no-baseline --format json gems/*/lib`)**:
   - **654** Ruby source files (`11,768` RBS classes available: `10,014` project `sig/`, `1,754` bundled).
   - **36** diagnostics inside `gems/*` (`22 error`, `13 warning`, `1 info`), of which 5 are in `gems/gitlab-ai-principles-distiller/lib` (outside root `Gemfile.lock`) and **31** are in the 30 root-`Gemfile.lock` `PATH` gems. (The full `--no-baseline` run also emits 76 pre-existing `app/views/**/*.erb` diagnostics and 5 `.rigor.dist.yml` `:info` rows unrelated to `gems/`.)
2. **Protection delta (`rigor coverage --protection --format json`)**:
   Because `rigor coverage` scans positional arguments rather than `configuration.paths` when paths are given, `gems/*/lib` must be passed alongside the target files:
   - **3-file slice (`app/models/environment.rb`, `app/models/oauth_access_token.rb`, `app/models/wikis/page_history.rb`)**:
     - Before (3 files alone): `149` protected / `192` unprotected (`0.437`; `environment.rb` `123/122`, `oauth_access_token.rb` `3/7`, `wikis/page_history.rb` `23/63`).
     - After (3 files + `gems/*/lib` in scope): on the same 3 files, `146` protected / `195` unprotected (`environment.rb` `124/121 = 0.5061`, resolving `Gitlab::Utils::SanitizeNodeLink::UNSAFE_PROTOCOLS.include?` and reducing `unattributed` from `39` to `17`; `oauth_access_token.rb` `3/7 = 0.300`, `unattributed` `1 -> 0`; `wikis/page_history.rb` `19/67 = 0.2209`, `unattributed` `25 -> 17`).
   - **`app/controllers/chaos_controller.rb`** (`Gitlab::Utils.to_boolean`): `16` protected / `8` unprotected (`0.6667`) both before and after adding `gems/gitlab-utils/lib`.

## Takeaway

Adding the 30 root-`Gemfile.lock` `gems/<name>/lib` directories to `paths:` brings 654 files (with `gems/*/lib`) and 31–36 new diagnostics into the report, and improves attribution on mixed-in constants (`environment.rb` `unattributed` `39 -> 17`), while callers of `Gitlab::Utils.*` and `strong_memoize(:k) { ... }` still await module-singleton facade resolution (item 6 of the improvement plan) and cross-module `yield` block inference. During onboarding, `rigor-project-init` should therefore **offer** path-sourced local gems' `lib/` directories as concrete `paths:` entries with this trade-off stated rather than adding them by default.
