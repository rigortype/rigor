# ADR-32 — Inline-RBS comment ingestion as an opt-in plugin

Status: **Accepted, 2026-05-29.**

## Summary

Records the decision to consume
the upstream [rbs-inline](https://github.com/soutaro/rbs-inline)
comment vocabulary (`# @rbs name: T`, `#: () -> T`, `# @rbs return:
T`, attribute `#:`, …) by shipping a `rigor-rbs-inline` plugin
that runs the upstream library at env-build time and contributes
the synthesised RBS to the analysis environment. Rigor's core
stays zero-runtime-dependency (ADR-0); the rbs-inline gem becomes
the plugin's responsibility, not the core's.

**Amended 2026-05-25** with WD10 — a `require_magic_comment:`
plugin-config knob (default `true`) that lets a host context
skip the per-file magic-comment gate. The ADR-29 browser
playground sets it to `false` so that any pasted snippet is
analysed as inline-RBS without the user typing
`# rbs_inline: enabled`.

**Amended 2026-09-08** with WD13, closing
[#824](https://github.com/rigortype/rigor/issues/824). WD13 decides
the precedence between a `sig/` declaration and an inline annotation
of the same member — the `.rbs` wins, per member, and the drop is
reported under WD12's rule.

**Amended 2026-09-14** under WD11 and WD12, closing
[#998](https://github.com/rigortype/rigor/issues/998). WD11's list of
constructs the two readers do not share gains the `%a{}` line-shape
split, and the plugin now reads both same-line spellings the built-in
parser accepts; a same-line line whose method type does not parse is
reported under WD12 rather than half-applied in silence.

**Amended 2026-09-14** under WD12, closing
[#1019](https://github.com/rigortype/rigor/issues/1019), the
remainder of #998's "no row is dropped without a diagnostic"
criterion. WD12 gains two more causes: a `# @rbs name: T` parameter
annotation whose `T` does not parse (read off
`RBS::Inline::AST::Annotations::VarType#type` being `nil`), and an
`@rbs`-prefixed comment paragraph the gem's own detector attempted to
read as an annotation and could not (`# @rbs-ext …`, folded back into
an ordinary comment with no diagnostic of its own).

**Amended 2026-07-30** with WD11 and WD12, closing
[#229](https://github.com/rigortype/rigor/issues/229). WD11 keeps
the `rbs-inline` gem as the reader rather than migrating to the
`RBS::InlineParser` built into rbs 4.x, and states the parity bar
for revisiting: the built-in parser is not a superset, and it
misattributes `class << self` silently. WD12 adds the rule that an
annotation Rigor parses but does not honour is reported rather
than swallowed — the case `module-self`'s two incompatible
spellings exposed, which WD6's synthesis-error path does not
cover.

## Context

A Ruby file like

```rb
# @rbs asc_or_desc: :asc | :desc
def ascdesc(asc_or_desc)
  asc_or_desc
end

p ascdesc :desc
p ascdesc :bad
```

types `asc_or_desc` as `Dynamic[Top]` today, and `ascdesc :bad`
raises no diagnostic. The cause is unambiguous: Rigor's pipeline
does not look at `# @rbs` comments. Verified by greppin `lib/`,
`spec/`, and `examples/`; `MethodParameterBinder` reads only the
RBS environment, RBS::Extended `%a{rigor:v1:param:}` annotations,
and ADR-28 protocol contracts.

The downstream machinery is already in place. Re-encoding the
same contract in a `.rbs` file —

```rbs
class AscDesc
  def ascdesc: (:asc | :desc) -> (:asc | :desc)
  def ascdesc2: (:asc | :desc) -> (:asc | :desc)
end
```

— produces the expected behaviour with no engine change:

- `ascdesc :bad` raises `argument type mismatch at parameter
  'asc_or_desc' of 'ascdesc' on AscDesc: expected :asc | :desc,
  got :bad`.
- `annotate` shows the return type of `ascdesc2`'s body as
  `:asc | :desc` — the `case-when` narrowing path and the
  `raise`-arm `Bot` join correctly.

So the missing link is **purely** the path from
rbs-inline-shaped comments to the same RBS env that real `.rbs`
files populate. The Constant[Symbol] singleton lattice, the
parameter-binder substitution, the argument-mismatch diagnostic,
and the case-when narrowing all exist and work.

The upstream `rbs-inline` grammar is substantial (excerpted from
[`references/rbs-inline-wiki/Syntax-guide.md`](../../references/rbs-inline-wiki/Syntax-guide.md)):

- **Method types** in three forms: `#: () -> T`, `# @rbs () -> T`,
  and doc-style `# @rbs name: T` + `# @rbs return: T`.
- **Generics** (`# @rbs generic A`), **mixin generics** (`include
  Foo #[String]`), **`# @rbs inherits`**, **`# @rbs override`**.
- **Block-introduced types** (`# @rbs class ClassMethods` in a
  `class_methods do ... end` block).
- **Attributes** (`attr_reader :name #: String`).
- **Instance variables** (`# @rbs @name: String`).
- **Constants** (`VERSION = ... #: String`).
- **Alias**, **`# @rbs skip`**, **`# @rbs!` raw RBS embedding**,
  **`# @rbs %a{…}` annotations**.
- **Magic comment** `# rbs_inline: enabled` at the top of a file
  is the standard opt-in trigger; `# rbs_inline: disabled` is the
  opt-out.

Re-implementing this grammar inside Rigor would duplicate a
non-trivial upstream effort and risks divergence on every
rbs-inline release. Calling the upstream library — which already
emits well-formed RBS — is the substantially smaller and more
durable engineering choice.

But Rigor's core has a stated zero-runtime-dependency stance
(ADR-0), and `rbs-inline` is a non-trivial gem (it depends on
`prism` and `rbs`, both already required, but introduces its own
versioned surface). Adding it as a core runtime dependency would
contradict ADR-0.

This ADR resolves the tension by adopting the **plugin-as-opt-in
boundary** that ADR-25 already uses for the analogous
"contribute RBS to the env" hook: the inline-RBS reader lives in
a `rigor-rbs-inline` plugin gem, the plugin's gemspec declares
the `rbs-inline` dependency, and a project activates the
behaviour by adding one line to `.rigor.yml`'s `plugins:`.

## Decision

Ship a new bundled plugin **`rigor-rbs-inline`** under
`plugins/rigor-rbs-inline/` that:

1. Declares a runtime dependency on the upstream `rbs-inline`
   gem in its own gemspec (not the `rigortype` gemspec).
2. Honors the upstream **`# rbs_inline: enabled`** magic comment
   as the per-file opt-in trigger — Rigor's inline-RBS reader
   has the same activation rule as upstream rbs-inline. Files
   without the magic comment are processed exactly as today.
3. At env-build time, walks the project's check-target Ruby
   files, invokes `rbs-inline`'s parser API on each magic-comment
   file, and contributes the synthesised RBS to the same
   environment that `signature_paths:`, `bundler:`, and
   `rbs_collection:` populate.

A new optional `Plugin::Manifest` field, **`source_rbs_synthesizer:`**,
exposes the engine-side hook. The plugin sets the field to a
callable that, given a project source file path, returns RBS
source (or `nil` to skip). `Plugin::Loader` records the callable;
`Environment.for_project` invokes it per source file during env
build and merges the resulting RBS streams with the rest of the
signature input.

For the user's example file, after `plugins: [rigor-rbs-inline]`
is set and the `# rbs_inline: enabled` magic comment is added at
the top:

- `ascdesc :bad` raises `argument-type-mismatch` (the same
  diagnostic the real-`.rbs` path produces).
- `ascdesc2`'s `case-when` narrowing makes its return type
  `:asc | :desc` (per the existing flow-analysis path; verified
  in the diagnosis).

## Working decisions

### WD1 — A plugin, not a core feature

Adding `rbs-inline` ingestion to core `rigortype` is rejected.

- ADR-0 commits the analyzer to **zero runtime dependencies
  beyond `prism` / `rbs` / `language_server-protocol`**. Pulling
  `rbs-inline` into the core gemspec would force every Rigor
  installation to install rbs-inline + its dependency closure,
  including projects that use no inline-RBS comments. The
  zero-dep stance is a packaging premise that ADR-27 reinforced
  for distribution; this ADR does not relax it.
- The plugin boundary is the established mechanism for opt-in,
  *additional* RBS contribution (ADR-25 ratified this for static
  bundles; this ADR extends it to synthesised-from-source RBS).
- Activation is one line in `.rigor.yml` — the same UX as
  `plugins: [rigor-activesupport-core-ext]` — so the cost to
  the user is bounded.

Rejected alternative — a Rigor-side re-implementation of the
rbs-inline grammar (Option B in the diagnosis): low up-front
dependency cost, but commits Rigor to following every upstream
rbs-inline syntax change. The upstream grammar has accreted
across rbs-inline 0.x releases and is still moving (the
0.5.0 deprecation entry in the wiki is recent). Grammar drift is
the larger long-term cost.

### WD2 — Honor the upstream `# rbs_inline: enabled` magic comment

> **Partially superseded by [ADR-93](93-default-rbs-inline-ingestion.md#relationship-to-other-adrs)
> (2026-07-18).** ADR-93 WD1 flips the plugin's default wiring — it is now
> auto-loaded wherever `rbs-inline` is resolvable, with the presence-gated
> `enabled: false` opt-out — and says so explicitly in its own "Relationship
> to other ADRs" section: "WD2's default and the opt-in activation are
> superseded on acceptance." WD2's per-file magic-comment gate itself is
> untouched by that flip and still governs which files inside an active
> plugin get synthesised.

The plugin synthesises RBS **only** for files whose first
non-blank lines include `# rbs_inline: enabled`. Files without
the magic comment are passed through untouched.

- Spec alignment with upstream rbs-inline: the same file is
  valid as input to either tool with no source change.
- A project can mix inline-RBS files and plain Ruby files
  freely. A project that has no inline-RBS files at all incurs
  no synthesiser cost beyond the per-file magic-comment scan
  (a cheap top-of-file check).
- The `# rbs_inline: disabled` opt-out is honored identically.

Rejected alternatives:

- **Always-on once the plugin is loaded** — surprises projects
  that activate the plugin for one file but contain other
  `# @rbs`-shaped comments in unrelated contexts (e.g. docs in
  comments). Magic-comment gating keeps the boundary explicit.
- **A separate Rigor-only opt-in comment** (`# rigor:inline-rbs`)
  — divergence from the upstream convention with no offsetting
  benefit. The upstream convention already exists; reuse it.

### WD3 — Use the upstream `rbs-inline` library

The plugin shells out to `rbs-inline`'s parser API in-process
(no subprocess), takes the resulting RBS AST or source text, and
feeds it into `RbsLoader`'s synthetic-source channel.

- The upstream library handles the entire grammar (WD-Context
  bullet list), including the deprecated and ergonomic shapes
  (`# @rbs returns T`, `#::`, doc-style, `# @rbs!`). Reusing it
  means Rigor inherits coverage automatically.
- The library is the canonical source of truth for the grammar
  — upstream syntax changes flow in by version-bumping the
  plugin gem's dependency, not by editing Rigor's parser.
- Subset filtering is **not** done at the boundary in v1. If
  rbs-inline accepts a file, Rigor accepts the synthesised RBS.
  Restricting the supported subset can be added later as a
  configuration knob if a real need emerges.

> **Note ([ADR-112](112-extrbs-comment-channel.md) WD2, [#1073](https://github.com/rigortype/rigor/issues/1073)):** the one exception is a `# @extrbs` line, where the gem still finds the tag boundaries and items and Rigor's `rigor:v1:` payload parser reads only the type positions.

### WD4 — A new `source_rbs_synthesizer:` manifest field

The engine-side hook is a new optional `Plugin::Manifest` field
holding a callable `(source_file_path) -> rbs_source_string | nil`.

- Distinct from ADR-25's `signature_paths:`. ADR-25 ships
  **static, bundled** RBS that lives inside the plugin gem;
  this ADR synthesises RBS **from the analysed project's own
  source** at env-build time. The two are complementary, not
  alternatives — a plugin can declare both.
- The synthesizer signature is deliberately narrow — one source
  path in, one RBS string out. This keeps the engine free to
  parallelise calls (one Ractor per source file under the
  ADR-15 plan), and lets the plugin be a thin wrapper over
  the upstream library.
- A plugin returning `nil` for a path means "no contribution
  for this file." This is the path the `rigor-rbs-inline`
  plugin takes for every file without the magic comment.
- Future plugins can reuse the same hook for other
  Ruby-source-to-RBS bridges (a speculative `rigor-yard` that
  reads YARD `@param` / `@return` tags; a `rigor-typeprof`
  bridge that runs typeprof on a file and registers its
  inferred RBS). The hook is general; this ADR's plugin is one
  consumer.

Rejected alternative — emit synthesised RBS into a temp
directory and re-use ADR-25's static `signature_paths:` plumbing.
Simpler in pure plumbing terms, but every analyzer run would
regenerate the temp directory; cache invalidation would key off
disk I/O rather than the original source file; LSP incremental
flows would need extra coordination. A direct in-memory hook is
cleaner.

### WD5 — Synthesis is per-file; cache key is the source file

The plugin runs once per source file. The synthesised RBS for
file `F` is a function of `F`'s content alone — it does not see
sibling files. Rigor's per-file cache (ADR-6) is the natural
cache layer: the existing per-file key (path + sha + Rigor
version) extends to "(path, sha, plugin id, plugin version)".

- One slow upstream call per source file. The set of project
  files with the magic comment is bounded by the project's
  size, and rbs-inline is fast (single-pass over Prism's AST,
  no inference).
- Files without the magic comment incur a top-of-file check
  only; no rbs-inline invocation, no synthesis. The common case
  for a project that adopts inline-RBS gradually is "most files
  not annotated, a few are" — the cache is cold for the
  annotated subset only.
- Concurrent synthesis is safe (the plugin is stateless across
  files; rbs-inline's parser is single-call per source).

### WD6 — Fail-soft on synthesis errors

If rbs-inline raises a parse error on a project file, the
plugin returns `nil` (no contribution) and emits a
`source-rbs-synthesis-failed` info diagnostic naming the file
and the upstream error message. Analysis continues — the file
falls back to the no-inline-RBS state (`Dynamic[Top]` for the
affected definitions), matching today's behaviour.

- Loud-on-failure for the user; never silent.
- Bounded blast radius: one broken `# @rbs` comment doesn't
  pull down the rest of the project's analysis.
- Mirrors the ADR-25 conflict-handling policy ("one warning,
  analysis continues") and the broader O7 failure-memo pattern.

### WD7 — Inline-RBS-declared parameter types are honored identically to real `.rbs`

A parameter type declared via `# @rbs name: :asc | :desc`
binds the parameter exactly as `def f: (:asc | :desc) -> ...`
would. The parameter binder makes no distinction; the
diagnostic codes are the same; the robustness-asymmetric
authorship rule (ADR-5) applies at the same boundary.

- Today's RBS path already strict-checks user-declared
  parameter types (verified: `argument type mismatch` fires
  against `:bad` when the parameter is declared `:asc | :desc`).
- The inline-RBS path inherits the same behaviour because the
  synthesised RBS routes through the same `RbsLoader` → env →
  `MethodParameterBinder` pipeline. No new policy.

### WD8 — Additive to the pre-1.0 plugin contract

The new `source_rbs_synthesizer:` manifest field is **optional**.
Existing plugins that do not declare it are unaffected. The
plugin contract (ADR-2) is still pre-1.0; this is the kind of
additive extension WD6 of ADR-25 covers, and it is safe to land
within the v0.1.x line. The public surface the v1.0.0 contract
freezes should include this field. (Amended per
[ADR-50](50-release-engineering-and-stability-strategy.md): the hard
freeze is **v1.0.0**; **v0.2.0** begins enumerating the surface — it
does not itself freeze. This supersedes the original "v0.2.0
freezes" wording.)

### WD9 — Top-level `def` semantics depend on upstream behaviour

The user's diagnostic example uses a top-level `def`. The
upstream rbs-inline wiki documents `def` inside `class` /
`module` explicitly; top-level `def` is not enumerated. The
plugin's behaviour for top-level defs is therefore "whatever
rbs-inline does on a Prism-parsed top-level def" — likely a
generated `Object#…` instance method, but to be verified in
slice 1 against the installed rbs-inline version.

- If upstream rbs-inline does not emit a sensible signature for
  a top-level def, the plugin reports the same condition (the
  file synthesises empty RBS for that def; the existing
  `Dynamic[Top]` fallback applies). This is not the plugin's
  bug to fix.
- A workaround already exists: wrap the def in a class
  (verified working — the experiment in this ADR's diagnosis
  produced `error: argument type mismatch` for the class-wrapped
  variant of the user's example).
- If the upstream behaviour is genuinely unhelpful for
  top-level defs, the plugin's authoring SKILL (deferred) can
  recommend the class-wrapped idiom.

### WD10 — Host-context override: `require_magic_comment:` plugin config

> **Partially superseded by [ADR-93 WD1](93-default-rbs-inline-ingestion.md#wd1--the-magic-comment-free-mode-gates-on-annotation-presence-then-becomes-the-default)
> (2026-07-18, [#186](https://github.com/rigortype/rigor/pull/186)).** The
> `require_magic_comment: true` default recorded below is flipped: the
> plugin's default is now the annotation-presence-gated mode, and
> `require_magic_comment: true` is the escape hatch back to this WD's
> original behaviour, one config line away. The key and its host-context
> override mechanism are otherwise unchanged.

The plugin exposes a single boolean config key,
**`require_magic_comment:`**, defaulting to `true` (which
preserves WD2 verbatim for ordinary `.rigor.yml`-driven
projects). A host context that owns the entire analysis scope
can set it to `false`, in which case every file the
synthesizer sees is treated as if it carried the magic
comment, with no top-of-file check.

The **ADR-29 playground sets this to `false`** so that any
pasted snippet with `# @rbs`-shaped comments is analysed
without the user having to type `# rbs_inline: enabled`. The
playground is a single-buffer, single-request exploration
surface; the multi-file-project friction WD2 mitigates (a
project's other files getting opted in by accident) does not
exist there.

- The escape hatch is **per plugin instance, via plugin
  config**, not a Rigor-wide policy change. A project that
  adopts the plugin in `.rigor.yml` still gets WD2 by default.
- The plugin's `config_schema` declares the key; the user
  supplies it through the existing plugin-config surface on
  `.rigor.yml`'s `plugins:` entry. No new top-level
  configuration axis.
- A future opt-in CLI flag (e.g. a hypothetical
  `--treat-all-as-inline-rbs` for single-file ad-hoc CI use)
  can resolve to setting this plugin config knob, without any
  new mechanism.

Rejected alternative — a global `Rigor::Analysis::Context`
flag set by the playground runner that the plugin reads. The
playground would still need a way to express the intent in
its `.rigor.yml` to keep deployment configuration in one
place. A plugin-config knob is both surfaces.

### WD11 — The `rbs-inline` gem stays the reader; `RBS::InlineParser` is not yet a superset

> **Partially superseded by [ADR-141](141-builtin-inline-rbs-reader-default.md) (WD1, WD3), 2026-12-06.** The reader choice moved to the built-in parser as the default; this section's measurements stand.

rbs 4.0 shipped `RBS::InlineParser` built into the `rbs` gem, and rbs 4.1
moved it forward. WD3 chose the `rbs-inline` gem when it was the only
implementation, so the choice is now a live one, and
[ADR-93](93-default-rbs-inline-ingestion.md) default-wiring the plugin
makes it the whole user base's dialect rather than an opt-in group's.

**Decision: keep the gem.** The built-in parser is not a superset, and
the gap that matters is a correctness one rather than a feature count.

Grounded in the measured grammar diff,
[`docs/notes/20260730-inline-rbs-parser-grammar-diff.md`](../notes/20260730-inline-rbs-parser-grammar-diff.md)
(both parsers over one corpus, normalised to the declared
`(class, kind, member, type)` tuples):

- **`class << self` is misattributed, silently.** The built-in parser
  declares the inner `def` as an **instance** method with zero
  diagnostics. That is not a missing feature but a wrong fact injected
  into the environment: calls to the real singleton method become
  `call.undefined-method` false positives, and the fabricated instance
  method suppresses genuine ones. [ADR-5](5-robustness-principle.md)
  ranks false positives above worst-case static reading, and ADR-93's
  default wiring means every user with `rbs-inline` resolvable would
  carry it.
- **Four constructs would be lost**: `@rbs generic T` (type params
  dropped), `@rbs!` embedded RBS, `@rbs inherits`, and method
  visibility. Each is rejected outright by the built-in parser.
- **`%a{}` on a method splits by line shape, in opposite directions**
  (added 2026-09-14, [#998](https://github.com/rigortype/rigor/issues/998)).
  The own-line `# @rbs %a{…}` above a separate method type is gem-only:
  the built-in parser reports `AnnotationSyntaxError: expected a token
  pARROW` and loses the annotation. The same-line `# @rbs %a{…} () -> T`
  and `#: %a{…} () -> T` are what the built-in parser (and Steep's inline
  mode) accept, and the gem loses them — the method type in the first,
  the whole line in the second, silently. The plugin repairs the gem
  side rather than the grammar: before the writer runs, it splits a
  same-line form in the gem's parsed annotation list into the annotation
  and the method type, each re-read by the gem's own `AnnotationParser`
  on the original line, and leaves anything whose remainder is not a
  well-formed method type exactly as the gem parsed it, for WD12 to
  report. So both same-line spellings bind in Rigor, and a move to the
  built-in parser would lose only the own-line one. Measured in
  [`docs/notes/20260912-inline-refinement-carrier-probe.md`](../notes/20260912-inline-refinement-carrier-probe.md).
- **The features that prompted the question are not gaps.** `def self.`
  singleton definitions and `# @rbs @ivar: T` under a `class`/`module`
  are handled identically by both. `module-self` is supported by both,
  in **incompatible spellings** — see WD12.
- **The rbs floor is not the obstacle**, unlike
  [ADR-94](94-rbs-inline-reader-and-the-rbs-3x-floor.md)'s adjacent
  question: `rbs-inline` itself requires `rbs (~> 4.0)`, so every user
  ADR-93's auto-wire can activate for is already on 4.x. **Partially
  supersedes ADR-94**: its "migration costs the rbs 3.x floor" deferral
  premise does not hold — the floor was never what kept the gem in
  place.
- **A move would be a rewrite, not a swap.** The built-in parser has no
  `opt_in:` magic-comment mode (so WD2 / WD10 have no counterpart), no
  annotation-presence probe (so ADR-93's gating would be rebuilt — and
  that gating is load-bearing: the ungated mode measured 26 → 42
  diagnostics on mail), and no text writer, because it yields
  declarations for `Environment#add_source` rather than RBS source. The
  last is arguably better than this ADR's render-then-reparse path, but
  it is a different integration entirely.

**Parity bar for revisiting**: generics, `@rbs!`, and correct
`class << self` handling in `RBS::InlineParser`. The third is a
precondition rather than a feature — until it holds, adopting the
built-in parser trades false negatives for false positives.

Upstream's direction of travel is not in doubt (ADR-94 records soutaro
calling the gem a prototype whose implementation would be merged into
`rbs`); this working decision is about arrival, not direction.

### WD12 — Report an inline annotation Rigor parses but does not honour

`module-self` exposed a failure mode WD6 does not cover. WD6 is
fail-soft on a synthesis **error**; this is a *successful* synthesis
that silently omits a declaration the author asked for:

| spelling | outcome |
| --- | --- |
| `# @rbs module-self Comparable` — the gem's grammar | honoured |
| `# @rbs module-self: Comparable` — **upstream's `docs/inline.md`** | parsed into a `ModuleSelf` annotation, then emitted with no self-type, and nothing reported |

A user following upstream's inline documentation writes the second form.
The annotation comment is even echoed into the synthesised RBS, so the
drop is invisible on inspection as well as at runtime.

**Decision: an annotation that parses but contributes nothing is
reported, not swallowed.** A parsed `ModuleSelf` annotation whose
`self_types` is empty is a precise signature for it, and the plugin
already runs `AnnotationParser` for its ADR-93 presence probe, so the
check adds no pass. Severity is `:info` — the code is correct Ruby and
the annotation is legal in the sibling dialect, so this is
under-application of a type source, not an error in the user's program.

The general rule this instantiates: **where the two dialects disagree on
spelling, silence is the failure to avoid.** A rejected annotation the
user can see is recoverable; one accepted by the parser and discarded by
the writer is not.

The same-line `%a{}` forms (WD11, #998) are the same failure reached
from the writer's side: `# @rbs %a{pure} () -> String` kept the
annotation and discarded the method type, and `#: %a{…} () -> String`
became a `SyntaxErrorAssertion` that the #997 notice then reported as
unparseable although it is valid for the other two readers. The fix is
to honour the valid spelling, not to silence the notice: the repair
runs on the list the notices are computed from too, so a valid line
binds and says nothing, and a line whose method type genuinely fails is
still reported — in the `#:` spelling by the #997 notice, and in the
`@rbs` spelling by a notice naming the discarded text.

Reporting it downstream is a mitigation, not the fix. A parser that
accepts an annotation its own writer discards is an upstream
`rbs-inline` defect, and fixing it there would close the gap for every
rbs-inline user rather than only Rigor's.

Two more causes closed [#1019](https://github.com/rigortype/rigor/issues/1019), the two rows #998 left
silent because they are outside the same-line split:

- a `# @rbs name: T` parameter (or local-variable) annotation whose `T` does not parse. The gem's grammar
  makes the colon-and-type optional, so a malformed `T` leaves `VarType#name` set and `VarType#type` `nil`
  rather than raising — `# @rbs n: Integer[1..10]` (`Integer[1..10]` is a valid Rigor refinement, just not
  in an RBS type position — [manual 16](../manual/16-rbs-extended-annotations.md)) types the parameter
  `untyped`, indistinguishable downstream from a parameter nobody annotated. The notice is read straight
  off `VarType#type.nil?`, not off any pattern over the comment text, and names the `%a{rigor:v1:param:}`
  spelling that would carry the refinement instead.
- an `@rbs`-prefixed comment paragraph that is not one of the gem's known annotation shapes. The gem's own
  `annotation_comment?` detector matches a `\b` word boundary right after `@rbs`, so `# @rbs-ext return:
  non-empty-string` is inside its net — the gem tries to read it as `@rbs` — but its `parse_annotation`
  `case` has no branch for what follows `-ext` and returns `nil`, which folds the whole paragraph back into
  an ordinary `CommentLines`, the same class a comment that never claimed to be `@rbs` parses to. The notice
  fires only when the gem's own marker matched, so a comment that merely mentions `@rbs` in prose, or the
  maintainer's `@extrbs` counter-proposal (which does not begin with `@rbs`), stays silent.

### WD13 — A `sig/` declaration wins over an inline one, per member

> **Partially superseded by [ADR-112](112-extrbs-comment-channel.md) WD5, implemented 2026-09-26
> ([#1075](https://github.com/rigortype/rigor/issues/1075)).** The two declarations of one member are
> compared instead of ranked: consistent ones merge to the more precise side, a contradiction keeps the
> `.rbs` and is reported as `rbs.contradicting-signature` (an error), and only a pair Rigor cannot rank
> still drops the inline side with the `:info` row described below. The Steep analysis, the per-member
> scope and the two excluded overlaps below still hold.

*2026-09-08, closing [#824](https://github.com/rigortype/rigor/issues/824).*

A method declared **both** in `sig/` and by an inline annotation in its
own `.rb` had no decided outcome. Both declarations entered one RBS
environment, `RBS::DuplicatedMethodDefinitionError` fired at definition
build, and the whole class degraded to `Dynamic[top]` behind one
`rbs.coverage.definition-build-failed` row — real methods and typos
alike stopped resolving. Measured on Rigor's own tree while
[#779](https://github.com/rigortype/rigor/pull/779) was evaluated: 17 of
234 annotated files overlapped `sig/`, and the collision took 44 classes
down. That is the ordinary state of a project migrating in either
direction, not an authoring error.

**Decision: the `.rbs` declaration wins, per MEMBER.** The colliding
inline member is removed from the synthesized declaration before the
environment is built; every other annotation in the file still binds;
the class builds. Each dropped member is reported once as
`source-rbs-annotation-not-honoured` `:info`, naming the member, the
`.rbs` that won, and the annotated `.rb` — WD12's rule applied to a new
case, and the reason the silent strip #779 proposed was not adoptable.

#### The spec's Steep pointer resolves to nothing

`overview.md` says Rigor SHOULD follow Steep 2.0's precedence for inline
annotations. Read against the sources, **Steep has no precedence here**:

- rbs merges an `RBS::Source::Ruby` (inline) declaration and an
  `RBS::Source::RBS` one into the *same* `ClassEntry`, whose
  `context_decls` is a flat untagged list — `insert_ruby_decl` reuses
  the entry a `.rbs` file created (`rbs/lib/rbs/environment.rb:379-390`,
  `environment/class_entry.rb:15-29`).
- `MethodBuilder#build_instance` walks both branches into one `Methods`
  object and `validate!` raises as soon as one name has two `originals`
  (`rbs/lib/rbs/definition_builder/method_builder.rb:99-160`, `:35-42`).
  `build_singleton` is symmetric (`:164-192`).
- Steep feeds `sig/*.rbs` and inline `.rb` into one `SignatureService`
  and one `RBS::Environment` with no ordering
  (`steep/lib/steep/services/type_check_service.rb:301-309`,
  `services/signature_service.rb:302-325`), and surfaces the raise as
  `Diagnostic::Signature::DuplicatedMethodDefinition`
  (`steep/lib/steep/diagnostic/signature.rb:566-571`). Checked against
  steep 2.1.0.dev and rbs 4.1.0; a search for any preference logic
  across both trees returns nothing, and no upstream test pins the
  inline-vs-`.rbs` case for one class.

So there is nothing to follow, and the SHOULD leaves the choice to
Rigor. What Steep *does* — report it and let the class fail to build —
is half adoptable. The reporting half we keep. The degradation half we
do not: Rigor's equivalent is one run-level `:warning` for a class that
silently answers `Dynamic[top]` to everything, which is the
false-negative cost [ADR-5](5-robustness-principle.md) ranks below a
worst-case static reading, and #824 measured it at 44 classes from 17
files.

#### Why `sig/` is the winner

- It is the **reviewed artefact**: the file a reviewer diffs, and the
  one `rigor sig-gen --diff` reasons about
  ([ADR-14](14-rbs-sig-generation.md)). An inline annotation is edited
  in the same commit as the code it sits above; the `.rbs` is the
  deliberate statement of the contract.
- The spec already calls standalone `.rbs` files "the preferred place
  for complete type definitions" (`overview.md`), and the file-level
  collision quarantine already resolves the same way (WD6's
  transactional drop, and issue #777's project-vs-bundled rule).
- rbs itself gives the inline side the deferring form: a `def x: ... |
  ...` inline member is filed under `overloads` rather than `originals`
  and composes with an existing declaration instead of colliding
  (`method_builder.rb:256-264`). That shape is deliberately left alone —
  it is the sanctioned way to have both, so it must not stand down.

#### Scope

Per member and per `(class, method, kind)`, matching what the definition
builder actually collides on: an attribute contributes its reader and
writer names, an alias its new name, `def self?.x` both sides. Two
neighbouring overlaps are deliberately **not** covered — a project
`.rbs` against *bundled* RBS is the file-level quarantine (#777), and
two `.rbs` files declaring one member still fail the class's definition
build, because neither of them is the more reviewed one.

The report is derived from the loader's inputs (the synthesized sources
and the project's signature files) rather than recorded during the
environment build, so a cache HIT — which never runs the build —
reports the same set. It is positioned at the annotated `.rb`, line 1,
like every other entry on that stream: the member's own position lives
in the synthesized RBS buffer, which describes a document nobody has,
and the ADR-54 environment cache drops positions anyway.

Measured on the reproduction: before, `RBS::DuplicatedMethodDefinitionError
::Demo#shared has duplicated definitions` and no method on `Demo`
resolves; after, `Demo#shared` is `(::String) -> ::Integer` (the `.rbs`
type), the inline-only `Demo#only_inline` still binds, `sig/`'s
`only_sig` is intact, `definition_build_failures` is empty, and one
`:info` names both files.

## Consequences

### Positive

- **The user's exact diagnostic example becomes a one-line
  activation.** Adding `plugins: [rigor-rbs-inline]` plus the
  `# rbs_inline: enabled` magic comment makes `ascdesc :bad`
  raise the same `argument-type-mismatch` the real-`.rbs` path
  produces, and `ascdesc2`'s return type narrows to `:asc | :desc`.
- **Rigor inherits the full rbs-inline grammar for free.**
  Method types, attributes, ivars, constants, `# @rbs!` raw
  RBS embedding, `# @rbs override`, `# @rbs class/module`
  block-as-method bindings — all available through the same
  hook.
- **The hook generalises to other "Ruby-source → RBS"
  plugins.** YARD-tag readers, typeprof bridges, custom
  in-house annotation conventions — each ships as a separate
  plugin without modifying core.
- **No new top-level config axis.** Activation reuses the
  existing `plugins:` list, matching ADR-25's UX.

### Negative

- **One new optional manifest field** on a pre-1.0 contract.
  Additive and low-risk (WD8).
- **The plugin gem adds `rbs-inline` to the user's bundle.**
  A project that adopts inline-RBS pays the dependency cost on
  installation, not at runtime. The core analyzer remains
  zero-dep (WD1).
- **Per-file invocation overhead** on files with the magic
  comment. Mitigated by the per-file cache (WD5) and by the
  scope-gating effect of the magic-comment requirement (WD2)
  — non-annotated files never invoke the synthesiser.
- **Top-level-def behaviour is inherited, not designed (WD9).**
  Acceptable for v1; revisitable if real-world friction
  emerges.

### Carry-over

- **A `rigor-rbs-inline` authoring SKILL is not in this ADR.**
  The plugin's own README + handbook coverage of inline-RBS is
  the v1 user-facing surface; a SKILL can land later if the
  adoption pattern warrants one.
- **LSP incremental flows** are not specifically designed
  around the synthesiser hook in this ADR. The per-file cache
  (WD5) makes the obvious incremental story work, but
  end-to-end LSP integration is queued separately under the
  ADR-19 LSP roadmap.
- **Workspace-wide `# rbs_inline: enabled` activation**
  (matching rbs-inline's CLI `--opt-in` / `--opt-out` modes)
  for ordinary projects is **delivered**: the
  `require_magic_comment:` knob added by WD10 lets a project
  set it once in `.rigor.yml`, and the CLI ships a
  `--treat-all-as-inline-rbs` flag (post-WD10 follow-up) that
  injects the same plugin entry on the command line for
  single-file / ad-hoc CI use. A pre-existing
  `rigor-rbs-inline` entry in `.rigor.yml` (by gem name or
  `id: rbs-inline`) is replaced so the flag's
  `require_magic_comment: false` wins unconditionally.

## Implementation slicing (proposed)

### Slice 1 — manifest field + engine hook + plugin skeleton

- `Plugin::Manifest` gains optional `source_rbs_synthesizer:`
  (a callable; frozen at manifest construction).
- `Plugin::Loader` records the callable per plugin id.
- `Environment.for_project` walks check-target source files,
  invokes each registered synthesizer per file, and feeds
  non-nil RBS strings into `RbsLoader` alongside the
  configuration's `signature_paths:`.
- Scaffold `plugins/rigor-rbs-inline/`: gemspec depending on
  `rbs-inline`, plugin class with manifest declaring
  `config_schema` for `require_magic_comment:` (default
  `true`, WD10), a synthesizer callable that consults the
  config knob to decide whether to check the magic comment
  and dispatches to `RBS::Inline::Parser`-or-equivalent.
- Specs: manifest field plumbing, `require_magic_comment:
  true/false` matrix, end-to-end smoke test using the user's
  diagnostic example (the `class AscDesc` variant reproduced
  inline, plus a top-level-def variant to record observed
  upstream behaviour per WD9).

### Slice 2 — failure handling + caching

- Synthesizer error path: emit `source-rbs-synthesis-failed`
  info diagnostic, plugin returns `nil` (WD6).
- Per-file cache key extension to include plugin id + version
  + `require_magic_comment:` value (WD5); cache invalidation
  tests.
- Spec coverage for: magic-comment opt-in/opt-out (WD2),
  empty-synthesis files, parse-error files, mixed inline / no-inline
  projects.

### Slice 3 — `rigor-rbs-inline` plugin polish + docs

- Plugin README documenting the activation flow, the
  `# rbs_inline: enabled` requirement, the known top-level-def
  caveat (WD9), and the diagnostic-example reproduction.
- Update the handbook with one paragraph and a code sample in
  the relevant chapter (likely "Type Sources" or "Authoring
  RBS").
- Cross-reference from ADR-25 (the static-bundle precedent).

## References

- [ADR-0](0-concept.md) — zero-runtime-dependency stance the
  plugin boundary preserves (WD1).
- [ADR-2](2-extension-api.md) — the plugin contract this
  extends with a new optional manifest field (WD8).
- [ADR-5](5-robustness-principle.md) — robustness-asymmetric
  authorship; inline-RBS user-declared parameters are honored
  exactly as the equivalent real-`.rbs` declaration (WD7).
- [ADR-6](6-cache-persistence-backend.md) — per-file cache the
  synthesizer hook extends (WD5).
- [ADR-15](15-ractor-concurrency.md) — per-Ractor isolation
  the synthesizer-callable signature is compatible with.
- [ADR-25](25-plugin-contributed-rbs.md) — static-bundle RBS
  contribution; the precedent for the plugin boundary used
  here.
- [ADR-27](27-tool-distribution-model.md) — Rigor-as-tool
  distribution model; reinforces the zero-runtime-dep stance.
- [ADR-29](29-browser-playground.md) — browser playground;
  the first host context that exercises WD10
  (`require_magic_comment: false`).
- [`references/rbs-inline-wiki/Syntax-guide.md`](../../references/rbs-inline-wiki/Syntax-guide.md)
  — upstream rbs-inline grammar reference.
- [ADR-93](93-default-rbs-inline-ingestion.md) — default-wires this
  plugin, which is what makes WD11's choice the whole user base's
  dialect rather than an opt-in group's.
- [ADR-94](94-rbs-inline-reader-and-the-rbs-3x-floor.md) — the adjacent
  migration question, declined on rbs-floor grounds. WD11 declines the
  same migration on different grounds: here the floor does not bind.
- [`docs/notes/20260730-inline-rbs-parser-grammar-diff.md`](../notes/20260730-inline-rbs-parser-grammar-diff.md)
  — the measured grammar diff WD11 and WD12 rest on.

## Amendment 2026-12-06 — the built-in parser becomes the default reader

[ADR-141](141-builtin-inline-rbs-reader-default.md) supersedes WD11's choice of reader: `RBS::InlineParser` is the default and the `rbs-inline` gem is an explicit fallback (`reader: rbs-inline`). WD11's finding stands and is the reason for ADR-141 WD3: the built-in parser still misattributes `class << self` on rbs 4.2.0, so the converter repairs it rather than trusting it. One claim in WD11 did not reproduce: the misattribution gives a false negative and a lost declared type, not `call.undefined-method` false positives (see the 2026-12-06 prototype note).
