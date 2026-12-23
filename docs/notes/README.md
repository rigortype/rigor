# Research & Survey Notes

Empirical **working notes** — library surveys, coverage audits, regression sweeps,
real-project triage, and considerations of outside research. They record *what was
observed* (and when), the analysis it prompted, and any follow-up that landed.

These notes are **non-normative and time-stamped to authorship** — they reflect what
was true when written, against the Rigor version named inside. Most carry a
`Status:` line; survey / essay-review notes are explicitly *"research note, no design
commitments."* A note may feed an [ADR](../adr/README.md), a
[design note](../design/README.md), or engine work — but the spec and ADRs bind, not
the note. Verify any named file / method / flag still exists before acting on it.

Filenames are `YYYYMMDD-<slug>.md`, dated to authorship.

Two adjacent evidence stores are easy to miss when sweeping for prior art:
[`deep-research/`](deep-research/README.md) holds **imported external**
research reports (LLM deep-research output — never citable as first-party;
register rules in its README), and the CHANGELOGs
([`CHANGELOG.md`](../../CHANGELOG.md), archived
[`docs/CHANGELOG-0.1.x.md`](../CHANGELOG-0.1.x.md)) hold per-feature landing
narratives whose comparative evidence (e.g. the `rbs_rails` coverage
comparison) appears nowhere else in this index.

## Library & ecosystem surveys

| Date | Note |
| --- | --- |
| 2026-05-15 | [Macro / DSL Expansion — Per-Library Survey](20260515-macro-expansion-library-survey.md) |
| 2026-05-15 | [Real-world Rails project survey](20260515-real-world-rails-survey.md) |
| 2026-05-19 | [22-library OSS survey — recurring false-positive clusters + BigDecimal-coerce fix](20260519-oss-library-survey.md) |
| 2026-05-25 | [FFI library usage survey — feeding `rigor-ffi` design](20260525-ffi-library-survey.md) |
| 2026-05-30 | [Mangrove (Result / Option / Enum) — library survey + `rigor-mangrove` shape](20260530-mangrove-library-survey.md) |
| 2026-05-30 | [Real Sorbet/Tapioca app survey — strap + dependabot-core](20260530-sorbet-real-app-survey.md) |
| 2026-05-31 | [TypeProf internals survey — inference logic + internal type representation](20260531-typeprof-internals-survey.md) |
| 2026-06-03 | [PHPStan 内部型演算（TypeCombinator / TypeUtils / 二項演算評価）と Rigor の比較](20260603-phpstan-type-algebra-comparison.md) |
| 2026-07-15 | [PHPStan `src/Rules` 全ルール分類と Rigor 再実装価値の再評価](20260715-phpstan-rules-survey-rigor-reevaluation.md) |
| 2026-07-16 | [mizchi/dspec — 形式仕様基盤としての評価 + トレーサビリティ規律の移植検討](20260716-dspec-formal-spec-substrate-evaluation.md) |
| 2026-12-02 | [ty 1.0 against Rigor — where the designs differ and what is worth taking](20261202-ty-1.0-design-comparison.md) |

## Type-coverage audits

| Date | Note |
| --- | --- |
| 2026-05-22 | [Hash method coverage — ShapeDispatch & block-fold audit](20260522-hash-method-coverage.md) |
| 2026-05-22 | [Rational / Complex / Range / Set — ConstantFolding カバレッジ監査](20260522-rational-complex-range-set-method-coverage.md) |
| 2026-05-22 | [標準ライブラリ決定論的モジュール関数カバレッジ](20260522-stdlib-deterministic-module-coverage.md) |
| 2026-05-22 | [標準ライブラリ非決定論的・除外対象モジュール カバレッジ](20260522-stdlib-nondeterministic-module-coverage.md) |
| 2026-05-22 | [型別メソッドカバレッジ — ConstantFolding / ShapeDispatch / ExpressionTyper 監査](20260522-type-method-coverage.md) |
| 2026-05-23 | [Date / Time / DateTime method coverage audit](20260523-date-time-method-coverage.md) |
| 2026-05-23 | [Struct / Encoding coverage audit](20260523-struct-encoding-coverage.md) |
| 2026-06-01 | [textbringer type-coverage survey — invalid bundled `sig/`, namespace-synthesis fix](20260601-textbringer-coverage-survey.md) |
| 2026-08-31 | [Self-check type-coverage audit — where Rigor's own `lib` stays untyped](20260831-self-check-type-coverage-audit.md) |
| 2026-09-01 | [Corpus-wide opacity attribution — where types do not attach, on 25 targets](20260901-corpus-opacity-attribution.md) |
| 2026-09-01 | [Post-campaign opacity re-attribution — the sweep probe re-run on merged master](20260901-post-campaign-opacity-recheck.md) |
| 2026-09-08 | [Provenance of every declaration in `sig/` — the seeding audit for ADR-107 G3](20260908-sig-provenance-audit.md) |
| 2026-09-09 | [Where the 224 `no_source` declarations in `sig/` come from](20260909-sig-no-source-audit.md) |
| 2026-09-19 | [Survey-corpus typing-hole census — per-node `Dynamic[top]` locations on 32 targets](20260919-survey-typing-holes.md) |
| 2026-09-22 | [`untyped`, `void`, `top` as return contracts — what the `sig/` audit taught](20260922-untyped-void-top-return-contracts.md) |
| 2026-10-17 | [Typing an `attr_reader` call — what it would take, and what it is worth](20261017-attr-reader-return-typing.md) |

## Regression sweeps & real-project triage

| Date | Note |
| --- | --- |
| 2026-05-03 | [Steep 2.0 cross-check triage](20260503-steep-cross-check-triage.md) |
| 2026-05-21 | [Mastodon survey — Cluster 4 (flow-folding warnings) triage](20260521-mastodon-cluster4-flow-folding-triage.md) *(historical)* |
| 2026-05-21 | [Mastodon v4.5.x regression sweep — baseline-drift over a release line](20260521-mastodon-v4.5-regression-sweep.md) |
| 2026-05-21 | [Redmine 6.x regression sweep — baseline-drift over a release line](20260521-redmine-6.x-regression-sweep.md) |
| 2026-05-21 | [Redmine per-commit detection probe — does Rigor catch real bugs?](20260521-redmine-per-commit-detection-probe.md) |
| 2026-05-23 | [Mastodon regression sweeps — re-run on Rigor v0.1.9](20260523-mastodon-v4.5-regression-sweep-v0.1.9.md) |
| 2026-05-29 | [ADR-35 override-rules — Mastodon false-positive verification](20260529-adr35-mastodon-fp-verification.md) |
| 2026-05-29 | [rigor-survey project-init baseline sweep](20260529-rigor-survey-project-init-baseline.md) |
| 2026-06-05 | [ADR-47 `flow.unreachable-clause` — corpus FP sweep (WD4)](20260605-adr47-unreachable-clause-corpus-sweep.md) |
| 2026-06-20 | [SKILL-driven onboarding (`rigor-next-steps`) — conference-app dogfood + rigor-survey field trial](20260620-skill-driven-onboarding-dogfood.md) |
| 2026-06-20 | [OpenCode (ACP) cross-model validation — driving `rigor-next-steps` across 13 models](20260620-opencode-acp-cross-model-validation.md) |
| 2026-07-04 | [Rails カバレッジ強化オンボーディング — sig-gen carrier トラップと engine-bound な天井（redmine / mastodon）](20260704-rails-coverage-onboarding-carrier-trap.md) |
| 2026-07-06 | [Mastodon 型カバレッジ穴の provenance 分析 + sig-gen の RBS 妥当性クラッシュ](20260706-mastodon-coverage-provenance-and-siggen-rbs-validity.md) |
| 2026-08-05 | [`&&` / `\|\|` value-polarity gate — FP-risk evaluation (issue #152)](20260805-issue-152-and-or-polarity-gate-fp-evaluation.md) |
| 2026-08-05 | [`if` / `unless` truthiness elision — corpus census of what the verdict rests on (issue #286)](20260805-issue-286-if-unless-truthiness-elision-census.md) |
| 2026-08-06 | [`if` / `unless` elision — provenance census of the optimistic carrier, and a two-directional A/B (issue #286)](20260806-issue-286-optimistic-carrier-provenance-census.md) |
| 2026-08-13 | [Unused-constant false-positive baseline — three-project corpus measurement (issue #345)](20260813-unused-constant-fp-baseline.md) |
| 2026-08-17 | [Effect catalogue — corpus measurement, before and after (issue #380)](20260817-effect-catalogue-corpus.md) |
| 2026-08-17 | [Effect collection — where the WD13 budget went, and what got it back (issue #382)](20260817-effect-collection-perf.md) |
| 2026-08-17 | [Rails effect layer — corpus measurement, before and after (issue #387)](20260817-effect-rails-layer-corpus.md) |
| 2026-08-22 | [Effect system — first-adopter user story on Redmine](20260822-effect-user-story-redmine.md) |
| 2026-08-23 | [`super` effect edge — corpus measurement (issue #446)](20260823-effect-super-edge-corpus.md) |
| 2026-08-23 | [Effect labels — ten user stories, adjudicated against the corpus (redmine + mastodon)](20260823-effect-user-stories-corpus.md) |
| 2026-09-05 | [Top-level `def` cref — sizing the peel before retracting it (issue #716)](20260905-toplevel-def-cref-movable-sites.md) |
| 2026-09-09 | [Census-walk gaps — sizing three shapes before fixing any of them (issue #693)](20260909-census-walk-gap-movable-sites.md) |
| 2026-09-12 | [rigor-survey OSS corpus — v0.3.9 pre-cut crash check](20260912-v039-oss-corpus-crash-check.md) |
| 2026-09-17 | [ERB templates as effect units — the false-positive measurement](20260917-erb-template-units.md) |
| 2026-09-17 | [The controller → template effect edge — corpus measurement](20260917-controller-template-edge.md) |
| 2026-09-17 | [Plugin-supplied members as an own-method veto source — sizing the corpus first (issue #963)](20260917-plugin-member-veto.md) |
| 2026-09-17 | [Render-site locals and layouts — corpus measurement](20260917-render-locals-and-layouts.md) |
| 2026-09-26 | [`sig/` against inline — the consistency rule's false-positive gate (issue #1075)](20260926-sig-inline-consistency-fp-gate.md) |
| 2026-10-12 | [alba onboarding + rbs-inline migration — hand-written `sig/` vs sig-gen `--overwrite`, inline integration, and a 10-file batch migration with the rbs-inline generation-boundary catalogue](20261012-alba-onboarding-rbs-inline-pilot.md) |
| 2026-11-04 | [RBS interface types prototype (ADR-130, #929) — scoped to `Rigor::Plugin` interfaces, with untyped parity, a union merge and an overload-shape rule, member dispatch adds no diagnostic on `lib`, 48 plugin trees and 14 survey targets, the dispatch-off parity differential is empty, and sig-gen and lens are unchanged; drafts 1–2 and the deferred assignability half recorded](20261104-interface-types-prototype-measurement.md) |

## Analyzer self-testing (teeth / false-negatives)

| Date | Note |
| --- | --- |
| 2026-06-13 | [Mutation-testing the analyzer — a teeth / false-negative harness + `lib/rigor` sweep backlog](20260613-mutation-teeth-harness.md) |
| 2026-06-17 | [Type-guided mutation testing — internal teeth vs. an external test-suite tool (strategy)](20260617-type-guided-mutation-testing-strategy.md) |
| 2026-06-17 | [Fused protection (`--with-tests`) — broad survey sweep across 12 OSS targets](20260617-fused-protection-survey-sweep.md) |
| 2026-06-18 | [Mutation-testing Rigor's own codebase — plan (RSpec ∪ self-check, independent type oracle)](20260618-self-mutation-testing-plan.md) |
| 2026-08-09 | [`check_rules.rb` fused-protection re-measure — the first census with a live type axis](20260809-check-rules-mutation-remeasure.md) |

## Outside research & essay reviews

| Date | Note |
| --- | --- |
| 2026-05-18 | [Matsumoto & Minamide 2008 (多相レコード型 Ruby 型推論) — Rigor 観点考察](20260518-matsumoto-2008-poly-records-rigor-review.md) |
| 2026-05-18 | [Matsumoto & Minamide 2010 (Ruby CFA) — Rigor 観点考察](20260518-matsumoto-2010-cfa-rigor-review.md) |
| 2026-06-01 | [「漸進的型付け言語の時代に必要なもの」(mizchi) — Rigor / TypeScript 観点考察](20260601-gradual-typing-era-mizchi-rigor-ts-review.md) |
| 2026-06-01 | [「Revenge of the Types」(Armin Ronacher) — ランタイム × 型チェッカー横断考察](20260601-revenge-of-the-types-runtime-checker-survey.md) |
| 2026-06-01 | [「型システムポエム」(myuon) — Rigor 観点考察](20260601-type-system-poem-rigor-review.md) |
| 2026-06-04 | [Elixir v1.20 の漸進的集合論型システム — Rigor 観点考察](20260604-elixir-v1.20-type-system-rigor-review.md) |
| 2026-07-12 | [Ren et al. 2013「The Ruby Type Checker (rtc)」— Rigor 観点考察](20260712-ren-2013-ruby-type-checker-rigor-review.md) |
| 2026-12-16 | [ZRuby (tenderlove/zruby) の仕様と参照論文 — Rigor 型付けへの示唆](20261216-zruby-spec-and-papers-survey.md) |
| 2026-12-17 | [TypeGuessr's method-set inference, and a shadow probe for must-raise calls to user methods](20261217-type-guessr-and-must-reach-param-calls.md) |
| 2026-12-17 | [Ivar construction-path census (#4011) — null result for per-path typing, WD3 credit for the read-before-write gate](20261217-ivar-construction-path-census.md) |
| 2026-12-23 | [Driving definition and references outside the editor: cost and yield on two projects](20261223-agent-navigation-cost-and-yield.md) |

## Infrastructure & upstream

| Date | Note |
| --- | --- |
| 2026-05-20 | [Ractor worker pool crash — CRuby concurrent-Ractor use-after-free](20260520-ractor-pool-cruby-uaf.md) |
| 2026-05-28 | [Upstream `ruby/rbs` PR — `Resolv::DNS` typeclass-narrowed return](20260528-rbs-upstream-pr-resolv-typeclass.md) *(historical)* |
| 2026-06-03 | [Typing plugin files against the `Plugin::Base` contract — spike findings](20260603-plugin-contract-self-typing-spike.md) |
| 2026-06-03 | [Session report — typing the plugin contract (the 6-commit landing)](20260603-plugin-contract-typing-session-report.md) |
| 2026-07-30 | [`RBS::Rewriter` for the sig-gen writer's update path — evaluation](20260730-rbs-rewriter-sig-gen-writer-evaluation.md) |
| 2026-07-30 | [Inline RBS: `rbs-inline` gem vs `RBS::InlineParser` — grammar diff](20260730-inline-rbs-parser-grammar-diff.md) |
| 2026-09-12 | [Inline refinement carriers — what the three inline-RBS readers see (ADR-111 probe)](20260912-inline-refinement-carrier-probe.md) |
| 2026-12-03 | [The `rigor` launcher — design direction for #3632 (draft: three points chosen, no ADR yet)](20261203-rigor-launcher-design.md) |

## Performance & profiling

| Date | Note |
| --- | --- |
| 2026-06-04 | [Profiling `rigor check` on Mastodon — allocation-bound analysis](20260604-mastodon-allocation-profile.md) |
| 2026-06-04 | [Profiling `rigor check` on GitLab — plugin-contribution churn](20260604-gitlab-plugin-contribution-allocation.md) |
| 2026-06-10 | [プラグインアーキテクチャ構造監査 — per-call 消費経路の最適化余地](20260610-plugin-architecture-perf-audit.md) |
| 2026-06-10 | [lib/rigor 内部アーキテクチャ再検討 — 正式リリース前の構造監査](20260610-lib-rigor-architecture-rereview.md) |
| 2026-06-10 | [キャッシュ機構監査 — ディスク使用量と warm-run ロードコスト](20260610-cache-disk-runtime-audit.md) |
| 2026-06-13 | [プラグインインターフェイス最終レビュー — v1.0 凍結前の BC-break 機会監査](20260613-plugin-interface-bc-review.md) |
| 2026-06-27 | [Corpus cold/warm re-profile — v0.2.6 new-bottleneck check](20260627-corpus-cold-warm-reprofile.md) |
| 2026-07-18 | [CI テスト時間の伸び — 要因分解（instance gacha vs テスト増加 vs binpacker）、カテゴリ分割・有料runner の否定、md-only PR スキップの落としどころ](20260718-ci-test-time-growth-attribution.md) |
| 2026-07-25 | [`rigor check lib` allocation attribution — 55% is a one-time RBS env build, the #101 rules are 0.24%](20260725-check-allocation-attribution.md) *(historical)* |
| 2026-07-30 | [Referenced-type stub pass 1 — static detection agrees with the builder (−32.8% of a cold run), and two live stub-synthesis defects](20260730-stub-pass1-static-detection-evaluation.md) |
| 2026-09-09 | [CI wall time 371s → 220s — the shard spread was never the partition; work pinned to one matrix arm, one file over the per-worker budget, and three traps a spec split springs](20260909-ci-wall-time-shard-rebalance.md) |
| 2026-09-12 | [v0.3.9 release-gate `lib peak_rss_kb` attribution — +10.5% is transient peak, not retention, and diffuse across ~95 merges](20260912-v039-rss-attribution.md) |
| 2026-09-27 | [v0.3.9 → v0.4.0 engine allocations per merge on a frozen corpus — +19.1% is mostly feature volume; a third is four accidental hot-path costs](20260927-v040-engine-allocation-attribution.md) |
| 2026-10-15 | [`rigor lens` computation spike — a forced target reads check's seeded index with matching diagnostics; a warm lens on redmine costs 11 s, 80% of it view templates](20261015-lens-computation-spike.md) |
| 2026-11-04 | [Work-multiplier census — `type_of` results are never remembered and callee bodies run once per call context; a prototype memo cuts Rails-corpus allocations 24–34% with identical diagnostics](20261104-work-multiplier-census.md) |
| 2026-11-04 | [The `type_of` memo's ceiling under a state-id key — main pass and callee bodies remove 11% of Mastodon's allocations beyond the rule walk (3% on `lib`), with identical diagnostics and 0 shadow type mismatches; what two independent design reviews agreed on](20261104-type-of-memo-ceiling.md) |

## Process & meta

| Date | Note |
| --- | --- |
| 2026-06-05 | [ADR corpus rubric audit — scoring ADR-0…49 against ADR-49](20260605-adr-corpus-rubric-audit.md) |
| 2026-06-10 | [ユーザー向けドキュメント レビュー・バッテリー設計 — chibirigor-review の移植検討](20260610-user-docs-review-battery-design.md) |
| 2026-06-22 | [Rigor 0.2.x problem survey — type theory and Ruby runtime type model](20260622-rigor-0.2.x-problem-survey.md) |
| 2026-06-22 | [Rigor 0.2.x compatibility-safe strengthening survey](20260622-rigor-0.2.x-compatibility-safe-strengthening-survey.md) |
| 2026-07-04 | [`examples/` プラグイン近代化調査 — 最初期プラグインと現行契約面のギャップ](20260704-examples-plugin-modernization-survey.md) |
| 2026-07-04 | [`plugins/` 近代化スイープ — SKILL 適用による本番プラグインのドリフト監査](20260704-plugins-modernization-sweep.md) |
| 2026-07-19 | [Website showcase — "this gets a type?!" inference examples (core + plugins)](20260719-website-showcase-inference-examples.md) |
| 2026-09-08 | [PR #788 was merged under a stop instruction — Draft-discipline postmortem](20260908-pr-788-draft-discipline-postmortem.md) |
| 2026-09-09 | [ADR corpus audit — buried work, implementation drift, and obsolescence](20260909-adr-corpus-audit.md) |
| 2026-09-21 | [v0.4.0 pre-clear batch — four lane implementation notes (#1011, #1130, #1071, #1089)](20260921-queue-release-lane-experience.md) |

## Code structure

| Date | Note |
| --- | --- |
| 2026-06-04 | [Structural code repetition audit (non-catalog, non-plugin)](20260604-structural-repetition-audit.md) |
| 2026-09-23 | [Hot-file churn audit — where the engine's change pressure lands (grounds ADR-116)](20260923-hot-file-churn-audit.md) |

## Design programme

| Date | Note |
| --- | --- |
| 2026-12-02 | [v0.5.0 design programme — the v1.0 engine horizon, the v0.5.0 wave cut, and the decisions ratified 2026-12-02](20261202-v050-design-horizon.md) |
| 2026-12-02 | [v0.5.0 design — incremental checking as a read ledger (#3493, ADR-134)](20261202-v050-design-incremental.md) |
| 2026-12-02 | [v0.5.0 design — the mutable-value floor (proposed ADR-135)](20261202-v050-design-mut.md) |
| 2026-12-02 | [v0.5.0 design — references and rename, with method rename deferred (#2730, ADR-136)](20261202-v050-design-rename.md) |
| 2026-12-02 | [v0.5.0 design — go-to-definition as a projection over fold and def handles (#143, ADR-119 amendment)](20261202-v050-design-definition.md) |
| 2026-12-02 | [v0.5.0 design — RbsDispatch seam and one slot arithmetic (#3487, ADR-116 WD14/WD15)](20261202-v050-design-rbs-dispatch.md) |
| 2026-12-02 | [Context-free callee returns — T1/X1/T2 measurements; they stay out of the default through v1.0](20261202-v050-design-callee-summary.md) |
| 2026-12-04 | [ADR-135 after slice M1 — the dual consult on the mutable-value floor](20261204-adr135-mut-floor-consult.md) |

## Adding a note

1. Name the file `YYYYMMDD-<slug>.md` using the authorship date.
2. Open with a `Status:` line (e.g. *"research note, no design commitments."*) and
   name the Rigor version the observations were taken against.
3. Add a row to the matching section above (or start a new section).

## Historical notes

A note whose content is spent — a plan that was executed or dropped, an audit whose fixes landed, a draft an ADR or spec now records, a measurement a later one replaced — is marked historical instead of moved, so every link to it keeps resolving. The same rule covers [`docs/design/`](../design/README.md).

1. Put a banner on the line after the title: `> **Historical** (marked YYYY-MM-DD): <why it is spent>. Superseded by <link>.` Leave the original `Status:` line and the body as they were; it still says what kind of note this was. The banner is dated metadata added on top, so the note stays the frozen record [ADR-98](../adr/98-development-flow-document-roles.md) calls it.
2. Add the path to the `# BEGIN historical` block of the root [`.ignore`](../../.ignore), sorted. A default `rg` then skips the file, as do the tools that read `.ignore` too (`ag`, VS Code search). git, links and `spec/docs/` are unaffected. Keep every such path inside that block: the spec below checks nothing else in `.ignore`, and refuses any other line naming `docs/notes/` or `docs/design/`.
3. Append *(historical)* to its row in the index above, if it has one.

[`spec/docs/historical_notes_spec.rb`](../../spec/docs/historical_notes_spec.rb) fails when a banner and the `.ignore` block disagree. To search the historical notes too, skip the `.ignore` rules and scope the path: `rg --no-ignore-dot <term> docs/` (`.gitignore` still applies). Mark a note historical only when an agent searching its topic today would be misled or would waste time on it; a decline whose rationale is still the latest word, the most recent measurement of something, or an open follow-up recorded nowhere else, stays. A later note that re-measures part of a note supersedes only that part.
