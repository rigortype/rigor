# `rigor lens --claims`: documentation claim checking, revision 1

Status: **Implemented; released in v0.4.8** ([#2854](https://github.com/rigortype/rigor/pull/2854)). Binding specification for `rigor lens --claims` ([ADR-113](../adr/113-rigor-lens.md) § "Amendment 2026-11-04"; agreed with ZARD in [#2737](https://github.com/rigortype/rigor/issues/2737)). Surrounding document, context, targets, and exit status follow [`lens.md`](lens.md).

The keywords MUST, MUST NOT, SHOULD and MAY are used as in [RFC 2119](https://www.rfc-editor.org/rfc/rfc2119).

## What a claim is

A **documentation claim** is a type in an API doc tag (`@param text [String]`, `@return [Integer]`). It is an optional statement, not a contract (which is the member's authored `sig/` or inline `@rbs` / `#:` signature). Claim checking tests whether the contract supports the documented promise.

Claims MUST NOT enter Rigor's analysis, become signatures, alter types or diagnostics, or reach any cache/snapshot. Every field of a lens document other than `claims` MUST equal the document produced without `--claims`.

## Invocation

```text
rigor lens --format json --claims REQUEST [--config FILE] [--workers N] FILE...
```

- `REQUEST`: path to request JSON (§ Request), resolved against cwd; checked in the same engine run.
- `--claims` requires `--format json` (exit `64` with `--format text`).
- Adds `claims` to `capabilities` and populates top-level `claims` (§ Response; `null` without `--claims`).
- Exit status follows `lens.md`, plus exit `64` (no document) on request integrity errors (§ Integrity errors). `unknown`, `unavailable`, and `conflict` verdicts never change exit status.

## Request

UTF-8 JSON:

```json
{
  "schema": "lens-claims-request/v0",
  "revision": 1,
  "grammar": "rbs",
  "files": [{ "path": "lib/widget.rb", "digest": "xxh3-64:0123456789abcdef" }],
  "claims": [
    {
      "id": "widget-result:tag-0",
      "file": "lib/widget.rb",
      "declaration": {
        "kind": "method", "owner": "Widget", "scope": "instance", "name": "result",
        "span": { "start_offset": 80, "end_offset": 110 }
      },
      "tag": { "name": "return", "subject": null, "span": { "start_offset": 40, "end_offset": 79 } },
      "claim": "String"
    }
  ]
}
```

- `grammar`: `rbs` only in revision 1 (§ Grammar).
- `files`: unique root-relative `path`s with exact byte `digest` (`lens.md`). Each MUST match an invocation `FILE` target (resolved against cwd, even if missing); duplicate CLI targets refer to the first argument.
- `claims`: `id` is an opaque, request-unique caller ID echoed in the result.
- `declaration`: `span` (`{start_offset, end_offset}`, 0-based end-exclusive byte span per `lens.md` § Sites) and `kind`, `owner`, `scope`, `name` from the consumer's parse.
- `tag`: `name` (`param` or `return` in revision 1; others yield `unknown`), `subject` (param name or `null`), and byte `span` within the file (Rigor does not verify tag-to-declaration attachment).
- `claim`: tag type text without brackets.

### Resolving the declaration

If the target's lens `status != "ok"`, the claim is `unavailable` (§ Verdicts). Otherwise `declaration` resolves against the target's lens sites (never a neighbour):

1. Matches exact `span` of one `method` site whose member `(owner, scope, name)` lists that site → bound to that site and member (module functions bind under either scope).
2. Matches a site's `span` but step 1 fails → `unknown`: `unsupported_declaration` (non-`method` site or shared span like `attr_reader :a, :b`) or `declaration_mismatch` (member does not list it).
3. Matches an omission's `span` (`lens.md` § Omissions) → `unknown` (`unsupported_declaration`).
4. Otherwise → `unknown` (`no_such_declaration`).

Results echo the bound site's ephemeral `key`, which MUST NOT be stored across runs.

### Integrity errors

Exit `64` with no document (validated before analysis starts):
- unreadable request file, invalid UTF-8 JSON, or missing required fields;
- unsupported `schema`, `revision`, or `grammar`;
- duplicate `id`, duplicate `files` path, or claim `file` absent from `files`;
- `files` path not among invocation targets;
- `files` digest mismatch against readable file on disk (missing targets read `unavailable`);
- `declaration` or `tag` span outside such a file.

Unrecognized fields are ignored. Per-claim semantic issues produce results, not integrity errors.

## Response

```json
{
  "schema": "lens-claims/v0",
  "revision": 1,
  "request_digest": "xxh3-64:fedcba9876543210",
  "grammar": "rbs",
  "capabilities": ["return", "required_param", "required_keyword"],
  "results": [
    {
      "id": "widget-result:tag-0",
      "verdict": "conflict",
      "reason": "proven_disjoint_arm",
      "relation": "documentation_coverage",
      "direction": "contract_within_claim",
      "site": "lib/widget.rb:80-110:0",
      "member": { "owner": "Widget", "scope": "instance", "name": "result" },
      "slot": { "kind": "return" },
      "contract": { "type": "::Integer", "provenance": "sig", "path": "sig/widget.rbs" },
      "evidence": [{ "rule": "unrelated_classes", "arm": "::Integer", "against": "::String" }]
    }
  ]
}
```

- `schema` / `revision`: versioned independently of `lens/v0`.
- `request_digest`: xxh3-64 of request file bytes; consumers MUST verify it before accepting verdicts.
- `capabilities`: `return`, `required_param`, `required_keyword`. Missing subjects answer `unknown`.
- `results`: one per claim in request order.

### Result fields

| Field | Content |
| --- | --- |
| `id` | Request `id`. |
| `verdict` | § Verdicts. |
| `reason` | Non-`null` reason code (§ Verdicts). |
| `relation` | `"documentation_coverage"` when a slot was resolved; `null` otherwise. |
| `direction` | `"claim_within_contract"` (param), `"contract_within_claim"` (return), or `null`. |
| `site` | Bound site's lens `key`, or `null`. |
| `member` | `{owner, scope, name}` of the contract member, or `null`. |
| `slot` | `{kind: "return"}`, `{kind: "param", name, param_kind, index}` (0-based in contract overload `params`), or `null`. |
| `contract` | `{type, provenance, path}` (spelled as a `typed` lens slot), or `null`. |
| `evidence` | `[{rule, arm, against}]` for `compatible` (one per arm of `S`) or `conflict` (deciding arm of `S` against all of `P`); `[]` otherwise. Display text only (ADR-50 § Decision 3); consumers MUST NOT re-derive verdicts from it. |

## Verdicts

| `verdict` | Meaning | `reason` |
| --- | --- | --- |
| `compatible` | Required inclusion proved. | `proven_inclusion` |
| `conflict` | Required inclusion proved false. | `proven_disjoint_arm` |
| `unknown` | Analysed, neither proved. | See below. |
| `invalid_claim` | Unparseable under `grammar`. | `syntax_error` |
| `unavailable` | Target lens `status != "ok"`. | Target's `status` (`not_found`, `not_ruby`, `outside_project`, `parse_error`, `failed`). |

For `ok` targets, `invalid_claim` wins first, then `unknown` reasons in exact order below, then relation evaluation (`compatible`, `conflict`, `unproven`). Consumers MUST treat unrecognized reason codes as `unknown`.

| `reason` | When |
| --- | --- |
| `no_such_declaration` | No site or omission has `declaration.span`. |
| `unsupported_declaration` | Omission, non-`method` site, or shared span. |
| `declaration_mismatch` | Site span matches, but `member` does not list it. |
| `unsupported_subject` | Tag not `@param`/`@return`, or `@param` lacks `subject`. |
| `no_authored_contract` | No `sig`/`inline` contract (`basis != "contract"`, inferred slot, or `unavailable`). |
| `unsupported_contract_source` | Contract provenance is `library` or `plugin:<id>`. |
| `refined_contract` | Contract carries authored `%a{rigor:v1:…}` refinement. |
| `unsupported_overloads` | Multiple overloads or forwarding params (`params: null`). |
| `no_such_parameter` | Site has no parameter named `subject`. |
| `unsupported_parameter_kind` | Parameter is not required positional or required keyword. |
| `unmatched_parameter` | Positional param lengths/kinds differ, or contract lacks required keyword (§ Subjects). |
| `unsupported_grammar_feature` | Rejected by RBS parser but valid Rigor extended type (`non-empty-string`). |
| `unresolved_name` | Type name in claim does not resolve. |
| `ambiguous_name` | Relative name may refer to an unseen class (§ Grammar). |
| `dynamic_type` | `untyped` appears anywhere in claim or contract slot. |
| `unsupported_type` | Form outside § Relation (`top`, `bot`, `void`, `self`, tuples, interfaces, etc.). |
| `unproven` | All inputs supported; neither inclusion nor disjointness proved. |

## Grammar

`rbs` parses `claim` as one RBS type expression (`context.rbs_version`).
- Text rejected by RBS but accepted by Rigor's `%a{rigor:v1:…}` refinement grammar → `unknown` (`unsupported_grammar_feature`); rejected by both → `invalid_claim`. Ill-formed parsed types (unknown name, wrong type arg count) are not `invalid_claim`.
- Type aliases expand; generic aliases are `unsupported_type`. Type variables are out of scope (fail to resolve).

**Name resolution:**
- Absolute names (`::String`) are read as written.
- Relative names are resolved in both RBS (as an inline `@rbs` annotation on the declaration) and Ruby (over the `paths:`-seeded project index following Ruby's lexical nesting → innermost ancestor chain → `Object` if module). If the index has no match, Ruby adopts the RBS answer; if the index finds a project constant that RBS does not name, or if an ancestor has an unresolvable/un-RBS-declared superclass (including `Struct`/`Data` builder parents), the claim is `ambiguous_name`.
- Relative type aliases have no Ruby reading: resolved in claim's lexical context and owner's namespace; disagreement → `ambiguous_name`. Expanded arms count as relative names for `conflict`.
- **Special contexts:** `Struct.new`/`Data.define` block methods use the enclosing scope's lexical nesting (aliases still cross-check the builder class); aliases use the original `def`'s lexical context (if unlocatable, relative names → `ambiguous_name`); methods inside `class << self` decline relative class/alias names (`ambiguous_name`), unlike `def self.method`. Absolute names remain checkable in all of these.
- **Conflict guard:** Because the index cannot see excluded files, RBS-less gems, `const_set`, or `class_eval`, relative names can prove `compatible` (though consumers MUST NOT present it as runtime proof) but can prove `conflict` **only** in top-level `def`s (owner `Object`, empty nesting). Elsewhere (including reopened core classes), `conflict` requires an absolute name (`::Integer`).

## Relation

Let `C` be claim type, `F` contract slot type. `documentation_coverage` checks `S ⊆ P`:
- Parameter (`claim_within_contract`): `S = C`, `P = F`.
- Return (`contract_within_claim`): `S = F`, `P = C`.

### Arms

Types decompose into unions of **arms** (`T?` → `T | nil`; `bool` → `true | false`):
- **Literal:** string, symbol, integer, `true`, `false`, `nil` (`TrueClass`, `FalseClass`, `NilClass` without type args map to their single literal).
- **Class instance:** class/module name with or without type args.

Any other form (`top`, `bot`, `void`, `self`, `instance`, `class`, `singleton(…)`, interface, tuple, record, proc, intersection, type variable) → `unknown` (`unsupported_type`, checked after `dynamic_type`).

### Inclusion: `compatible`

An arm `s` of `S` is included in `P` if some arm `p` of `P`:
- equals `s` after resolution/alias expansion, including type args (unions compare as arm sets) (`equal`);
- is a non-generic class whose RBS ancestry includes literal `s`'s class (`literal_class_ancestor`); or
- is a non-generic class/module that is an RBS ancestor of class instance `s` (`class_ancestor`).

RBS ancestry includes project declarations, excluding classes with known Ruby/RBS mismatch (`MemberConsistency::RbsProof::UNRELIABLE_ANCESTRY`, e.g. `Tempfile`). `compatible` holds when every arm of `S` is included.

### Non-inclusion: `conflict`

An arm `s` of `S` is disjoint from `P` when it shares no value with any arm `p` of `P` (`Environment::MemberConsistency::Comparator#disjoint?`):
- distinct literals (`distinct_literals`);
- literal whose class lacks RBS ancestor `p` (`literal_outside_class`);
- two class instances with neither an RBS ancestor of the other (`unrelated_classes`).

Only trusted Ruby core/stdlib **classes** (never modules, project classes, or gem classes; `RbsProof#class_ancestors`) passing § Grammar's conflict guard prove disjointness; type arguments are ignored. `conflict` holds when some arm of `S` is disjoint from `P` and `compatible` does not hold. Overlap alone is `unproven`.

## Subjects

Contract must have `basis == "contract"` and exactly one overload (merged `sig/` + inline).
- **Return:** contract overload's `return` slot.
- **Required positional parameter:** site's `params` gives `subject`'s index among positionals (`required`, `optional`, `rest`, `post`); must be `required`. Reads contract's positional param at that index only if both positional lists have equal length and identical `kind` at every index (else `unmatched_parameter`). Contract param names are ignored.
- **Required keyword parameter:** site declares `keyreq` named `subject`; reads contract's `keyreq` of that name (if optional or absent in contract → `unmatched_parameter`).

## Conformance fixtures

Before advertising `claims`, the producer's suite MUST run the CLI over isolated fixtures and pin requests, sources, signatures, expected documents, stderr, and exit statuses covering: `compatible`/`conflict` in both directions (including #2737); equal types across spellings/aliases; narrower param / broader return vs overlap; project ancestry inclusion vs unranked project classes; shadowed/relative names in project namespaces, outside `paths:`, reopened core classes, and top-level `def`s; relative gem names (`Faraday::Response`); declaration mismatches/attributes/missing spans; all `unknown` reasons and `unavailable`; `invalid_claim` vs `unsupported_grammar_feature`; all exit-64 integrity errors; and document equivalence with/without `--claims`.
