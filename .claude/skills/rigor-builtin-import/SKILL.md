---
name: rigor-builtin-import
description: >-
  Import a Ruby core/stdlib class or refinement carrier from the CRuby reference into Rigor's
  catalogues. Use when extending built-in folding coverage or onboarding `RBS::Extended`; not for app
  code or plugin authoring.
metadata:
  internal: true
---

# Rigor Built-in Type Import

Use this skill to fold a new core / stdlib class (or a new family of refinement names) into Rigor's catalog-driven inference pipeline. The flow is the same whether you are importing `Hash`, `Range`, `Set`, `Pathname`, `Time`, `Date`, `Enumerable`-aware projections, or a brand-new `Refined`-tier predicate.

## Background

Rigor's constant-fold dispatcher consults two complementary surfaces:

- **Hand-rolled allow lists** in `lib/rigor/inference/method_dispatcher/constant_folding.rb` — `INTEGER_UNARY` / `STRING_BINARY` / `NIL_UNARY` etc. These are the trusted floor.
- **Generated catalogues** under `data/builtins/ruby_core/<topic>.yml` — produced offline from the CRuby reference checkout by `tool/extract_builtin_catalog.rb` and consumed by `lib/rigor/inference/builtins/method_catalog.rb` plus the per-topic singletons (`STRING_CATALOG`, `ARRAY_CATALOG`, …).

The catalog tier is the additive superset; the hand-rolled tier remains the safety net. Adding a new class means deciding for each method whether the catalog's static classification is correct and, when it is not, how to express the override (blocklist, hand-rolled add, RBS-tier rule).

The principled background lives in:

- [`docs/adr/3-type-representation.md`](../../../docs/adr/3-type-representation.md) — type-object layout and the OQ3 working decision (Difference + Refined).
- [`docs/adr/5-robustness-principle.md`](../../../docs/adr/5-robustness-principle.md) — strict-on-returns, lenient-on-parameters.
- [`docs/type-specification/imported-built-in-types.md`](../../../docs/type-specification/imported-built-in-types.md) — the canonical kebab-case refinement names.

Read those before extending the catalogue if you have not already; the decision points below assume the principle's framing.

## Workflow

Stage 0 scaffolds most of the flow. Stages 1–4 are mechanical, stages 5 and 6 are decision-heavy, and stages 7–9 test, verify and document.

### Stage 0 — Run the scaffold script (recommended)

`tool/scaffold_builtin_catalog.rb` automates the mechanical 70 % of stages 1–4 and 7. Run it once and the manual work that remains is just the per-class judgement calls — blocklist curation, fixture body, and the changelog fragment.

`references/ruby` holds only the files the `TOPICS` table names, so check the new topic's sources out first. The script reports a path CRuby does not have, such as an absent prelude:

```sh
bin/sync-references <topic>.c <topic>.rb
```

Then scaffold. Drop `--rb-prelude` when the class has no prelude, because a missing path written into `TOPICS` breaks both the extraction and every later `bin/sync-references`:

```sh
nix develop --command \
  bundle exec ruby tool/scaffold_builtin_catalog.rb <topic> <ClassName> \
    --c-path references/ruby/<topic>.c \
    --rb-prelude references/ruby/<topic>.rb \
    --rb-global rb_c<ClassName> \
    --extract
```

What the script writes for you:

- a `TOPICS` entry in `tool/extract_builtin_catalog.rb` (matching the existing two-space indentation);
- a `BASE_CLASS_VARS` row when `--rb-global` is given;
- `lib/rigor/inference/builtins/<topic>_catalog.rb` (loader stub with a `TODO(blocklist curation)` marker);
- a `CATALOG_BY_CLASS` row plus the `require_relative` line in `constant_folding.rb`; with `--module`, a `MODULE_CATALOGS` row instead;
- `spec/integration/fixtures/<topic>_catalog.rb` (fixture stub with a `TODO(scaffold)` marker), not with `--module`;
- a `describe` block in `spec/integration/type_construction_spec.rb`, not with `--module`;
- with `--extract`, runs `bundle exec ruby tool/extract_builtin_catalog.rb <topic>` so the YAML is in place by the time you start curating.

What you still do by hand (the script prints this checklist on exit):

1. Read `data/builtins/ruby_core/<topic>.yml` and curate the blocklist in the loader file (Stage 5).
2. Replace the placeholder in the fixture with the receiver-specific `assert_type` projections; for a module, add the fixture yourself, through a class that includes it (Stage 7).
3. Run `make verify-changed`, commit, and push a Draft PR for CI (Stage 8).
4. Add a changelog fragment under `changelog.d/<section>/`, which links that PR (Stage 9).

Pass `--dry-run` to preview the planned edits without writing. Pass `--init-fn` when the function that registers the methods is not `Init_<ClassName>` (`Init_date_core`, `InitVM_Struct`; see Stage 1), and `--rbs` when the signatures are not in `core/<topic>.rbs`.

The script aborts without writing when it cannot find where a row belongs. It handles one class or module per topic. The remaining stages describe the underlying procedure, for reviewing what it wrote and for a multi-class topic such as Numeric, where `Init_Numeric` defines Integer, Float and Numeric: add the other classes' `rbs_paths` and `CATALOG_BY_CLASS` rows by hand.

### Stage 1 — Locate the upstream sources

Confirm the C source is in `references/ruby` and the signatures are in the locked `rbs` gem:

```sh
ls references/ruby/<topic>.c references/ruby/<topic>.rb 2>&1
ls "$(nix develop --command bundle show rbs)"/core/<class>.rbs
grep -nE "^Init(VM)?_" references/ruby/<topic>.c
```

The `<topic>.rb` prelude is OPTIONAL — many classes do not have one (string.c, file.c, …). `init_function` must name the function whose body calls `rb_define_method`. That is not always `Init_<Topic>`: Date uses `Init_date_core`, and where `Init_Struct` only forwards with `InitVM(Struct)`, the registrations are in `InitVM_Struct` (Random and Pathname do the same). If no function registers the methods, fall back to a hand-rolled catalogue.

If a file is absent, check it out as in Stage 0. If the pinned commit is not the version the user expects, move the pin (`rigor-add-reference`) before continuing. The signatures follow `Gemfile.lock`; a class the gem keeps under `stdlib/` (`date`, `pathname`) uses its `stdlib/<name>/0/` path.

### Stage 2 — Add the topic to the extractor

Edit `tool/extract_builtin_catalog.rb` and append a new entry to the `TOPICS` table:

```ruby
"hash" => {
  init_function: "Init_Hash",
  ruby_c_path: "references/ruby/hash.c",
  ruby_prelude_path: "references/ruby/hash.rb",  # nil if absent
  rbs_paths: { "Hash" => "core/hash.rbs" },
  c_index_paths: %w[references/ruby/hash.c],
  output_path: "data/builtins/ruby_core/hash.yml"
}
```

Common decisions at this stage:

- *RBS for multi-class topics*: when one Init function defines several classes (e.g. `Init_String` defines both `String` and `Symbol`), list every RBS file you want resolved. The extractor's `RbsCatalog` takes a `class_name => path` map.
- *C body indexing across files*: `c_index_paths` is the search list for cfunc bodies. Adding `references/ruby/bignum.c` to the Numeric topic recovered `rb_int_powm` for example. If the topic's methods delegate into siblings (`rb_str_*` helpers in `string.c` only, but `rb_ary_*` helpers split across `array.c` + `internal/array.h`), include every `.c` file the cfunc bodies might live in.
- *Class-var aliases*: `BASE_CLASS_VARS` already maps `rb_cArray`, `rb_cHash`, `rb_eIndexError`, etc. If your topic's Init block references a global the table does not know, add it once and every future topic benefits.

Run the extractor:

```sh
nix develop --command \
  bundle exec ruby tool/extract_builtin_catalog.rb <topic>
```

The output prints a per-purity histogram; treat it as the first sanity check (e.g. `mutates_self: 0` on a class that obviously mutates means the classifier missed something).

### Stage 3 — Commit the new catalogue

Commit the `data/builtins/ruby_core/<topic>.yml` that Stage 2 wrote alongside the extractor change, so downstream readers see the same view. `make extract-builtin-catalogs` regenerates every topic and should leave the others unchanged. Never edit a generated row by hand, since the next run undoes it: change the extractor.

The YAML is documentation-grade: humans MAY read it. Skim the `instance_methods` map for surprises before moving on.

### Stage 4 — Wire the runtime loader (when introducing a new catalog file)

For an entirely new class family, add a singleton loader under `lib/rigor/inference/builtins/`:

```ruby
# lib/rigor/inference/builtins/hash_catalog.rb
HASH_CATALOG = MethodCatalog.for_topic("hash", mutating_selectors: { "Hash" => Set[…] })
```

Then route the new singleton with a row in `MethodDispatcher::ConstantFolding`; a catalog without one is loaded and never consulted. A class goes in `CATALOG_BY_CLASS`, where the first row the receiver `is_a?` wins, so a subclass row goes above its superclass. A module goes in `MODULE_CATALOGS`, which is matched against the receiver's ancestors and answers only when the class's own catalog has no entry for the method. The row names the constant at load time, so a class Ruby does not load at boot needs its library required in the loader file (`date_catalog.rb` does this). For a class that already has a loader (e.g. you're extending `STRING_CATALOG` because you added `string.rb` extraction), no Ruby code change is required — re-running the extractor is enough.

### Stage 5 — Decide which catalog `:leaf` entries are actually safe

This is the first decision-heavy step. The static classifier in the extractor has known limits:

- **Indirect mutators slip through.** `rb_str_clear` mutates through `str_discard`, a helper the classifier does not follow, so `String#clear` lands as `:leaf`. The per-topic `mutating_selectors` blocklist exists exactly to catch these.
- **Block-dependent methods may classify as `:leaf`** when the C body does not call `rb_yield` directly but routes through a helper. Cross-check `block_dependent` count against the obvious iteration methods (`each`, `map`, `select`, `reduce`, …) — if your gut says "this should be block-dependent" and the YAML says `:leaf`, blocklist it.
- **Bang-suffixed methods are universally blocked** by `MethodCatalog#blocked?` regardless of the YAML's purity. You do not need to enumerate them in `mutating_selectors`.

Walk the new YAML and curate:

```sh
grep -B12 "purity: leaf" data/builtins/ruby_core/<topic>.yml | less
```

That listing omits aliases, which sit in each class's `aliases:` map without a `purity`. An alias takes its target's classification and is blocked whenever its target is, so blocklist the target.

Add any false-positive `:leaf`s to the topic's blocklist. Conservatism wins: a blocked-but-safe method is a missed fold opportunity (small loss); an allowed-but-mutating method is a soundness bug (large loss).

When in doubt, write a probe that calls the suspect method on a literal inside `dump_type(…)` (after `require "rigor/testing"; include Rigor::Testing`), run `nix develop --command bundle exec exe/rigor check tmp/probe.rb`, and check whether the printed type is plausible. Without `dump_type` a wrong fold prints nothing.

### Stage 6 — Decide which RBS-side returns deserve a refinement override

The robustness principle (ADR-5) directs you to tighten returns where you can prove a precise carrier. Common candidates:

- **`#size` / `#length` / `#count` / `#bytesize`** on a container always return non-negative-int. `MethodDispatcher::ShapeDispatch` already handles this for Array / String / Hash / Set / Range. Extend `SIZE_RETURNING_NOMINALS` if you import a new container.
- **`#empty?`** on a non-empty refinement (`Difference[Array, Tuple[]]`) collapses to `Constant[false]`. Not `#any?` / `#none?`, which test the elements: `[nil].any?` is `false`. The empty-removal projection in `ShapeDispatch#dispatch_difference` already covers Array / Hash / Set / String.
- **Methods that the RBS sig declares as `String` but that always return a non-empty string.** Tighten via `%a{rigor:v1:return: non-empty-string}` directly in the project's `.rbs` (the user opts in).

Do NOT tighten:

- Methods whose signature is "for all callers, all values" (e.g. `Array#first` returning `T?` — sometimes nil for empty arrays).
- Methods whose return depends on platform (`File.basename` etc — gated behind `fold_platform_specific_paths`).
- Methods that delegate into user-redefinable code (everything classified `:dispatch`).

### Stage 7 — Self-asserting fixture + spec

Every new topic gets a fixture under `spec/integration/fixtures/<topic>_catalog.rb` (or sister directory for refinement-bearing fixtures) and a one-line entry in `spec/integration/type_construction_spec.rb`:

```ruby
describe "fixtures/<topic>_catalog.rb — <topic> catalog-driven folding" do
  let(:harness) { harness_for("<topic>_catalog") }

  it "self-asserts the new <topic> fold coverage" do
    mismatches = harness.errors.select { |d| d.message.start_with?("assert_type ") }
    expect(mismatches).to be_empty
  end
end
```

The fixture's `assert_type` calls double as documentation; readers see the behaviour without cross-referencing the spec body. Demonstrate at least one folded leaf method, one composite operation (catalog + narrowing), and one mutator that intentionally does NOT fold (so the blocklist is exercised end-to-end).

### Stage 8 — Verify, lint, self-check

Final gate before commit:

```sh
nix develop --command make verify-changed
nix develop --command bundle exec exe/rigor check --no-cache --fail-on=warning exe bin
```

`exe` and `bin` are outside both `make check` and CI's self-check, so the second line is theirs.
A catalog change can move folding anywhere in `lib`, which a changed-files gate does not see; the CI
self-check over the whole of `lib` is the gate for that, so push the Draft PR and read it.

Self-check on the project's own `lib` MUST stay clean. If your changes introduce false positives in Rigor's own code, fix them before committing — usually by extending the catalog blocklist or by adding a `# rigor:disable <rule>` comment with a load-bearing reason.

### Stage 9 — Document and changelog

- Add a one-sentence fragment at `changelog.d/added/<branch-slug>.md` (`docs/agents/contribution-flow.md` § "Release Cadence") describing the new topic in user-visible terms (which methods now fold, which refinements are now available through `RBS::Extended`).
- If the topic introduces a new refinement carrier or a new `RBS::Extended` directive, update `docs/type-specification/imported-built-in-types.md` and the matching ADR / spec doc.

## Decision Points (where the procedure is NOT mechanical)

These are the non-mechanical judgement calls. The skill records the *question* and the rule of thumb; the operator picks.

### When to import a class vs. expand the hand-rolled allow list

- *Catalog (preferred)*: the class has a stable Init function in CRuby, the method count is large (>15), and the catalogue can be regenerated without per-method curation.
- *Hand-rolled*: the class is a thin wrapper over another class, or the method count is small (<10), or the project does not vendor the upstream source.

### When to add a `mutating_selectors` blocklist entry

- The catalog says `:leaf` AND the method's name implies mutation (`replace`, `clear`, `<<`, `[]=`, `concat`, `insert`, `prepend`, `freeze`, …).
- The catalog says `:leaf` AND a runtime probe of `Constant<base>.method(args)` raises `FrozenError` against a frozen literal carrier (a strong signal of mutation).
- The catalog says `:leaf` AND the method's docstring or RBS sig describes mutation in language even if the C-body classifier missed the indirect mutator.

When in doubt, blocklist. The cost of a missed fold is one method's loss; the cost of a wrong fold is downstream type rot.

### When to tighten a return type via RBS::Extended

- The method's value is always non-empty / always positive / always within a known range across the API contract — not "happens to be in the test suite".
- The tightening would observably help a call-site narrowing tier (e.g. the next `if x > 0` actually narrows because the input is `non-negative-int` rather than `Integer`).
- The user has opted in by writing the annotation in their `.rbs` file. Rigor never silently writes the override; the annotation is the user's authorship.

### When to introduce a new refinement carrier

- The new shape is already in `imported-built-in-types.md` — implement it.
- The new shape is a **point-removal** (e.g. `non-empty-string`, `non-zero-int`) — use `Type::Difference` and add a `Combinator.<name>` factory plus a `Builtins::ImportedRefinements` registry entry.
- The new shape is a **predicate-subset** (e.g. `lowercase-string`, `numeric-string`, `decimal-int-string`) — use `Type::Refined`. Concrete steps:
  1. Pick a `predicate_id` Symbol (kebab-case → snake_case, e.g. `numeric-string` → `:numeric`).
  2. Add an entry to `Type::Refined::PREDICATES` whose recogniser MUST be total over arbitrary input (return `false` rather than raise on non-base values). The recogniser is invoked at constant-fold and acceptance time over `Constant<base>` values.
  3. Add an entry to `Type::Refined::CANONICAL_NAMES` keyed on `[base_class_name, predicate_id]` so `describe` prints the kebab-case spelling.
  4. Add a `Combinator.<snake_case_name>` factory that returns `Refined.new(nominal_of(base), predicate_id)`, plus the matching `sig/rigor/type.rbs` entry under the `Combinator` module so the self-check accepts call sites.
  5. Add a `Builtins::ImportedRefinements::REGISTRY` entry mapping the kebab-case name to the new factory.
  6. Add catalog-tier projections in `MethodDispatcher::ShapeDispatch#dispatch_refined` for any methods whose answer is determined by the refinement (e.g. case-fold idempotence). Methods without a specific projection delegate to the base nominal so size-tier projections still apply.
  7. Add a self-asserting fixture under `spec/integration/fixtures/<name>/` (`demo.rb` + `sig/`) and wire it into `spec/integration/type_construction_spec.rb`.
- The new shape is an **Enumerable-aware projection** (e.g. `Enumerable[T]` block parameter typing across Array / Set / Range) — that is an architecture change, not a per-class import.

### When to update ADR-3 / ADR-5 / spec docs

- Adding a new carrier class → ADR-3 Class Catalogue Draft entry.
- Adding a new refinement family → `imported-built-in-types.md` table row + ADR-5 case mention if the family stresses the strict-return / lenient-parameter asymmetry.
- Adding a new `RBS::Extended` directive → `docs/type-specification/rbs-extended.md` grammar update + ADR-2 *Extension surface* note.

## Quick Checklist

Before declaring an import done:

- [ ] `tool/extract_builtin_catalog.rb` `TOPICS` entry present.
- [ ] Only the new topic's YAML changed, also after `make extract-builtin-catalogs`.
- [ ] The new YAML committed under `data/builtins/ruby_core/`.
- [ ] Per-topic blocklist (`MethodCatalog.for_topic(…, mutating_selectors: …)`) curated for false-positive `:leaf`s.
- [ ] `CATALOG_BY_CLASS` (a module: `MODULE_CATALOGS`) has the new row.
- [ ] At least one self-asserting fixture under `spec/integration/fixtures/`.
- [ ] `make verify-changed` and `rigor check exe bin` clean locally; CI (including the self-check) green on the Draft PR.
- [ ] A `changelog.d/` fragment records the user-visible additions.
- [ ] If a new refinement / directive lands, the matching ADR / spec doc is updated.

## RBS-overlay gotcha (cost a CI-only env collapse)

When adding a `data/core_overlay/*.rbs` reopen of a core/stdlib constant, **match the upstream
class/module KIND**: `ERB` and `CSV` are **classes** in rbs, not modules — a `module ERB` reopen
raises `RBS::DuplicatedDeclarationError` that collapses the *whole* env to
`RBS classes available: 0`, and this repo does not load erb/csv, so self-check cannot catch it (a
project that does, like GitLab, can). Wrap a nested class in its explicit parent
(`class CSV; class MalformedCSVError`) — a flat `class CSV::MalformedCSVError` makes RBS synthesize
the namespace and fails the `synthesized_namespaces` spec as an order-dependent, binpacker-masked
flake. Validate against a stdlib-loading corpus project, and run the affected spec in isolation.
