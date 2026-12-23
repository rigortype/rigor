# Driving definition and references outside the editor: cost and yield on two projects

Status: measured 2026-12-23 against `afde04ad5`. Feeds [ADR-142](../adr/142-agent-navigation-commands.md).

## Question

`rigor lsp` answers `textDocument/definition` and `textDocument/references`
([`language-server.md`](../internal-spec/language-server.md)). Before giving those answers a command line, two things
were measured:

1. what one cold process pays to answer one request;
2. how much of a references answer is a `bound` row, the only kind the editor shows.

## Method

Two throwaway scripts built a `LanguageServer::ProjectContext` from the target's `.rigor.yml`, opened one file from
disk in a `BufferTable`, and called `DefinitionProvider#provide` and `ReferencesProvider#provide` inside
`RequestScope.run`, as `spec/rigor/language_server/references_provider_spec.rb` does. No protocol loop ran.

- **Targets.** Private copies of two survey checkouts with their overlay configuration applied: `faraday` (35 files
  under `lib`, no plugins) and `redmine` (1139 `.rb` files, six Rails plugins). Each copy was a fresh `git init` with
  `.gem_rbs_collection` and `.rigor` excluded, because the references corpus is `git ls-files` and a copy without a
  work tree reads the RBS collection as project text.
- **Cost.** One process per run, two runs per arm. The first definition request and the first references request are
  the cold figures; the same two requests repeated in the process are the warm ones. References ran with the 2 s
  typing deadline (`ReferencesProvider::TYPING_DEADLINE`) and with it lifted.
- **Yield.** 40 instance-method `def`s per target, drawn with `srand(20261223)` from every `def` under the configured
  paths. Each was asked for its references with the deadline lifted. `bound` rows were counted from the answer and
  unresolved rows by reason from the `window/logMessage` lines the provider sends.
- **Control.** The provider spec binds rows on its fixtures, so a zero here is not a harness that cannot say yes; on
  `faraday` the same harness returned 16 bound rows.

Limits: one position per target for cost and one draw of 40 `def`s per target for yield (§ "Replication" gives the
spread); rows cluster by method name, so 490 rows are not 490 independent samples; wall time on a shared host (the two runs
of each arm agreed within 0.4 s, and the allocation counts within 0.03%); `foreign`, `inert` and `other_name` rows
and files the scan could not classify are in no count below, since the provider logs none of them as rows; on `redmine` the RBS definition build failed for `IPAddr` (a duplicated `as_json`
between rbs's stdlib and the collection's generated ActiveSupport signatures), as it does under `check`.

## Cost

Seconds of wall time, with objects allocated in parentheses. `require` is loading `rigor/language_server`.

| Phase | `faraday` | `redmine` |
| --- | --- | --- |
| `require` | 0.5 | 0.5–0.7 |
| First definition request (builds the world) | 0.7 (1.78 M) | 4.8–5.0 (9.66 M) |
| First references request, deadline lifted | 0.9 (1.27 M) | 6.3 (10.28 M) |
| First references request, 2 s deadline | not run | 2.7 (5.52 M), 9 files left untyped (run before the RBS collection was excluded) |
| Repeated definition request | 0.01 (15 k) | 0.05 (133 k) |
| Repeated references request, deadline lifted | 0.6 (457 k) | 5.8–5.9 (8.42 M) |
| Whole process, both requests twice, deadline lifted | 2.7 | 17.6–17.9 |

A process that asks one references question on `redmine` therefore pays about 12 s (`require`, the world, one
references pass) and one that asks one definition question about 5.5 s. The world is the fixed part: a repeated
definition request costs about 1% of the first. References does not get cheaper on repetition, because the typing of the
files that spell the name is not kept between requests.

## Yield

| | `faraday` | `redmine` |
| --- | --- | --- |
| `def`s asked | 40 | 40 |
| Refused (`null`) | 3 | 0 |
| `def`s with at least one `bound` row | 8 | 0 |
| `bound` rows | 16 | 0 |
| Unresolved call and `super` rows (`site.*`, `surface.*`) | 474 | 4361 |
| Unresolved definition rows (`definer.*`) | 53 | 18 |
| Mentions (`mention.*`) | 405 | 2484 |

The largest unresolved reasons were `site.unknown-self` (213) and `site.untyped-receiver` (182) on `faraday`, and
`site.untyped-receiver` (1753), `surface.open` (1593) and `surface.incomplete-hierarchy` (657) on `redmine`. Among
mentions, `mention.symbol` led on both (240 and 1198), and `redmine` had 638 `mention.template`.

The two definition probes both refused: `site_unrecoverable` for a call to `build_exclusive_url` inside
`Faraday::Connection`, and `opaque_receiver` for `@parent_issue.closed?` in `Issue`.

## Replication

The review of [#4184](https://github.com/rigortype/rigor/pull/4184) re-ran the yield measurement with its own
scripts. Its figures, not reproduced here:

- **`faraday` varies by draw.** Five draws of 40 `def`s gave `bound` shares of 15.6%, 2.4%, 5.7%, 3.1% and 9.5% by
  the same denominator; over all 309 `def`s, 249 of 4437 (5.6%).
- **`redmine` does not.** A second draw of 40 gave 0 `bound` of 2337.
- **`foreign` call rows** are decided and absent from the denominator above: 322 over all of `faraday`, and 324 in
  the `redmine` draw (about 12% of its call rows).
- **Empty and near-empty ledgers.** In the `redmine` draw, 5 of 40 methods had no `bound` or unresolved row
  besides their own `def` (two of them had a `foreign` or `other_name` row); four are
  live through a computed name (`respond_to?(method = "sql_for_#{…}_field")` in `app/models/query.rb`,
  `send :"render_#{…}_block"` in `app/helpers/my_helper.rb`). Another 8 had a single mention and no call row, among
  them the `before_action` targets `find_membership` and `find_avatar`.

## Reading

- **The editor's answer is close to empty on these targets.** `bound` rows are 3.3% of the bound-or-unresolved
  call rows on `faraday` in this draw (16 of 490; 2% to 16% across draws) and none of 4361 on `redmine`. That is the ledger working as
  [ADR-136](../adr/136-references-and-rename.md) designed it: a row is `bound` only when the family is closed. What
  the ledger holds beyond that is every spelling of the name, sorted by syntax into calls, definitions, symbols,
  strings, comments, templates and signatures, each with the reason it was not decided.
- **A definition question asked by position depends on the receiver's type.** One asked by name
  (`Issue#closed?`) names the class, though it still needs the lookup along that class's ancestors.
- **A ledger with no rows is not evidence of an unused method** (§ "Replication").
- **The cold cost is the world, and it is paid per process.** Nothing a single command writes makes the next one
  cheaper, since positions are never persisted ([`language-server.md`](../internal-spec/language-server.md)
  § "Positions") and the ledger has no name index (ADR-136 WD1).
