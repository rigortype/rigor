# `rigor lens --claims`: Documentation Claim Checking, Revision 1

Status: **Implemented; released in v0.4.8.** Binding specification for `rigor lens --claims` ([ADR-113](../adr/113-rigor-lens.md)). Context, targets, and exit status follow [`lens.md`](lens.md).

Keywords MUST, MUST NOT, SHOULD, and MAY follow [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119).

## Contract and Invocation

```text
rigor lens --format json --claims REQUEST [--config FILE] [--workers N] FILE...
```

Documentation claims (`@param`, `@return`) are optional statements tested against authored contracts (`sig/` or inline). Claims MUST NOT enter Rigor's analysis, alter types/diagnostics, or mutate caches; every lens field outside `claims` MUST equal the non-`--claims` output. Requires `--format json` (exit `64` on `--format text`). Verdict outcomes never alter exit status.

## Request, Resolution, and Integrity Errors

- **Request JSON:** `schema: "lens-claims-request/v0"`, `revision: 1`, `grammar: "rbs"`, `files: [{path, digest}]`, `claims: [{id, file, declaration: {kind, owner, scope, name, span}, tag: {name, subject, span}, claim}]`.
- **Integrity errors (exit `64`, no JSON):** unreadable/invalid request JSON; unsupported `schema`/`revision`/`grammar`; duplicate `id` or `files` path; claim `file` missing from `files` or `files` entry absent from CLI targets; digest mismatch on readable file; `declaration`/`tag` span out of bounds.
- **Declaration binding:** Matches exact `span` of a `method` site whose `(owner, scope, name)` member lists that site (never a neighbour); non-`method`/shared/omission spans → `unknown` (`unsupported_declaration`), member mismatch → `declaration_mismatch`, no match → `no_such_declaration`.

## Response and Verdicts

Response JSON: `schema: "lens-claims/v0"`, `revision: 1`, `request_digest` (xxh3-64 of request file; consumers MUST verify), `grammar: "rbs"`, `capabilities: ["return", "required_param", "required_keyword"]`, `results: [{id, verdict, reason, relation, direction, site, member, slot, contract, evidence}]` (`evidence` is display-only; consumers MUST NOT re-derive verdicts from it).

- **`relation`:** `"documentation_coverage"` (`direction`: `"claim_within_contract"` for `@param`, `"contract_within_claim"` for `@return`).
- **Top-level verdicts:** `compatible` (`proven_inclusion`), `conflict` (`proven_disjoint_arm`), `unknown` (ordered reasons below), `invalid_claim` (`syntax_error`), `unavailable` (target's `lens` `status`).
- **`unknown` reason priority order (for `ok` targets, after `invalid_claim`; consumers MUST treat unrecognized codes as `unknown`):**
  1. `no_such_declaration` → `unsupported_declaration` → `declaration_mismatch` → `unsupported_subject`
  2. `no_authored_contract` → `unsupported_contract_source` (`library`/`plugin:<id>`) → `refined_contract` → `unsupported_overloads`
  3. `no_such_parameter` → `unsupported_parameter_kind` (only required positional & `keyreq`) → `unmatched_parameter`
  4. `unsupported_grammar_feature` (rejected by RBS parser, accepted by Rigor refinement grammar) → `unresolved_name` → `ambiguous_name`
  5. `dynamic_type` (`untyped` in claim or contract) → `unsupported_type` → `unproven`

## Grammar, Name Resolution, and Relation (`S ⊆ P`)

- **Name resolution:** Absolute names (`::String`) read as written. Relative names cross-check RBS and the `paths:`-seeded project index (disagreement or unresolvable/builder ancestors → `ambiguous_name`; `class << self` declines relative names). **Conflict guard:** relative names MAY prove `compatible`, but can prove `conflict` **only** in top-level `def`s (owner `Object`, empty nesting); elsewhere `conflict` requires an absolute name.
- **Relation (`S ⊆ P`, where param sets `S = C, P = F` and return sets `S = F, P = C`):** Decomposes unions of literals (`String`, `Symbol`, `Integer`, `true`, `false`, `nil`) and class instances (`top`, `bot`, `void`, `self`, tuples, interfaces, etc. → `unsupported_type`).
  - **`compatible`:** Every arm of `S` equals an arm of `P` (with type args), or is a literal/instance whose RBS ancestry (excluding unreliable classes like `Tempfile`) includes a non-generic class/module arm of `P`.
  - **`conflict`:** Not `compatible`, and some arm of `S` is disjoint from every arm of `P` (`distinct_literals`, `literal_outside_class`, `unrelated_classes` over trusted Ruby core/stdlib classes passing the conflict guard; modules/project/gem classes never prove disjointness).
- **Subjects:** Single-overload `basis == "contract"` only. Positional params match by 0-based index when both positional shapes agree in length and per-slot `kind`; keyword params match `keyreq` by name.
