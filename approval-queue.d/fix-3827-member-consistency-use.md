# Member consistency reads both sides' `use` imports, and treats a wildcard as making every relative name uncertain

- **PR:** [#3861](https://github.com/rigortype/rigor/pull/3861)
- **Issue:** [#3827](https://github.com/rigortype/rigor/issues/3827)
- **Class:** scope
- **Precedent:** [#3826](https://github.com/rigortype/rigor/pull/3826)
- **Decided:** 2026-12-09

## Background

#3827 reported that member consistency compares an inline member without its file's `# @rbs use` imports, so `Entry` under `use Ledger::Entry` and a `sig/` `Entry` were judged the same class. It gave two directions: resolve the inline names through the file's `use`, or make any member of such a file undecided. The lane brief asked for resolution where it is exact and undecided otherwise. Two choices were left open: whether a `sig/` file's own `use` is read too, and what a wildcard does.

## Options and trade-offs

- **Read only the inline side (not taken).** It is what the issue names. A `sig/` file with `use Ledger::Entry` and `Entry`, beside an inline `Entry` under the same import, would compare `Entry` against `::Ledger::Entry` and turn an equal pair into an `:info` row.
- **Read both sides (taken).** One parse per file carries its directives. The `sig/` side gets the same fix, for `Entry` under a `sig/` import against an inline `Entry` without one.
- **Wildcard: resolve through the built environment's names (not taken).** The comparison runs before the environment exists and must answer the same for any path set; sig-gen does this only in a run over every configured path.
- **Wildcard: undecided only for names no single clause imports (not taken).** A later wildcard can re-bind a name an earlier single clause imported, as RBS's `UseMap` overwrites, so the single clause is not exact either.
- **Wildcard: undecided for any relative name in the file (taken).** No wrong answer; the cost is an `:info` row and `sig/` binding where the inline side might have been more precise.

## Decision

Both sides are read, and a wildcard makes every member that spells a relative name undecided. A member with only absolute names in such a file is still compared, and when both files carry the same clauses in the same order (the shape `rbs-inline --output` writes) the two members are compared as written, since their names resolve alike; that exception came from the round-1 review of the PR. This follows #3826's rule for sig-gen in a partial run (an unresolvable name is not copied) and the false-positive ordering in AGENTS.md.

## To undo

Reading only the inline side means dropping the `sig_imports` lookup in `MemberConsistency.resolve_member` and the `parsed[1]` slot in `RbsLoader.index_signature_members`; the examples "reads a `sig/` file's own imports" then fail. A narrower wildcard rule changes `Imports#name` and the wildcard examples in `spec/rigor/environment/member_consistency/imports_spec.rb`.
