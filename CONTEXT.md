# CONTEXT.md — domain glossary

The terms this project speaks in, with the traps marked. Canonical sources: the one-page type-system
guide [`docs/types.md`](docs/types.md), the normative corpus
[`docs/type-specification/`](docs/type-specification/README.md), and the analyzer-internal contracts
[`docs/internal-spec/`](docs/internal-spec/README.md). This file defines *usage*; those documents
define *behaviour*.

## Trapped terms — check before using

- **interface** — always *structural* in Rigor/RBS (Go's `interface`, Python's `Protocol`): satisfied
  by having the methods, no `implements` clause. Never the Java/PHP nominal sense. Qualify as
  "structural interface" on first use. An engine-internal duck-typed seam (a dispatch tier's
  `try_dispatch`) is an **interface**, not a protocol.
- **protocol** — reserved for [ADR-28](docs/adr/28-path-scoped-protocol-contracts.md)'s path-scoped
  *behavioural* method contract (a plugin-manifest field). Do not use it for structural typing.
- **scope** — overloaded three ways, so never write it bare. `Rigor::Scope` is the inference
  object (flow state + discovery index); **analysis scope** is which files one invocation produces
  diagnostics for (editor mode's option A / option B); **publish set** is the LSP's notification
  target. Qualify which one you mean on every use.
- **refinement** — overloaded two ways, so never write it bare. A **type refinement** narrows a
  type (a `Refined` carrier, an `RBS::Extended` refinement, narrowing); a **Ruby refinement** is
  the language feature `Module#refine` / `using` / `Proc#refined`. Qualify which one you mean.
- **budget** — the spec's configurable `budgets:` table is **not wired** (#123 tracks it); operative
  cutoffs today are four hard-coded guards plus ADR-10's `budget_per_gem`. Do not describe budget
  behaviour as configurable.

## Core vocabulary

- **carrier** — an internal type object (`Rigor::Type::*`) carrying more precision than its RBS
  erasure: `Constant[T]`, `Tuple`, `HashShape`, `Refined`, `DataInstance`, … The full contract every
  carrier satisfies is `docs/internal-spec/internal-type-api.md`.
- **`Dynamic[T]`** — the gradual type: "statically unknown, believed within envelope `T`"; `untyped`
  is `Dynamic[top]`. A `Dynamic` carries a **dynamic origin** (why it is dynamic — ADR-75/82), which
  routes remediation.
- **narrowing** — flow-sensitive refinement of a binding's type along control-flow edges
  (`docs/type-specification/control-flow-analysis.md`).
- **in-effect refinements** — the ordered list of refining modules whose Ruby refinements apply at
  one program point; a later activation wins over an earlier one, and re-activating a listed module
  changes nothing. Four sources feed the one list: a lexical `using`, a `refine` block's own body, a
  Proc literal that is the receiver of `Proc#refined`, and a block a plugin declares as refined by the
  method it is passed to. _Avoid_: "active refinements", "using scope".
- **wildcard row** — a row of the refinement table that records what the walk could not read, with
  `"*"` standing for a class it cannot name, names it cannot spell, or a module it cannot name: a
  *names-wildcard* (`{X => {"*" => [M]}}`), a *class-unknown* row (`{"*" => {name => [M]}}`) or a
  *targets-wildcard* (`{"*" => {"*" => [M]}}`). [ADR-121](docs/adr/121-ruby-refinement-typing.md) WD7;
  the rules are `docs/internal-spec/inference-engine.md` § "Ruby Refinements (`Module#refine` / `using`) and Local Singleton Defs".
- **opaque refining module** — a module in an in-effect list whose refinements Rigor cannot all read:
  one the project does not declare (a gem's, one required from outside the analysed paths) unless it is
  core or stdlib, or one a targets-wildcard lists. Under it the call checks that judge a receiver's
  method table decline (the ADR lists them) and every instance call types as `Dynamic[top]`. _Avoid_: "unknown module", which reads as the unknown marker a
  non-constant `using` contributes.
- **folding** — evaluating an expression to a value-precise carrier at analysis time
  (`[1,2].first → Constant[1]`).
- **declaration-sourced** — type information whose only origin is a declaration, not the flow of
  the body being read: a constructor's `@x = nil` seed, or the declared members joined into a
  global's program-global seed. It stays in the type but is not diagnostic fuel by itself.
  [ADR-58](docs/adr/58-ivar-field-typing.md) defines it; the scope mark that carries it is
  `docs/internal-spec/inference-engine.md` § "Declaration-sourced provenance mark". Its opposite is
  **flow-live**. _Avoid_: "declared type" alone, which also names a signature a report may rest on.
- **idiomatic expectation** — the type a value holds by the language's idioms where the runtime
  guarantees less: `$stdout` holds an `IO`, though its setter requires only `write`. It is decided
  as the type Rigor reads an unbound stream by, which is not implemented as of this writing
  ([#1366](https://github.com/rigortype/rigor/issues/1366)); the runtime's guarantee is what a write
  is checked against. [ADR-117](docs/adr/117-standard-streams-typed-by-idiom.md) Decision point 2
  defines it, and `docs/type-specification/global-variables.md` applies it to globals. Not a claim
  about the runtime class.
- **frame-local special** — a special variable Ruby keeps in the special-variable slot of the
  method, class, module or file body that runs the code: `$~`, the match globals derived from it, and
  `$_`. A block shares its body's slot; a method defined in Ruby, and the root block of a thread,
  fiber or ractor, have their own. `$!` / `$@` (the rescue frame) and `$?` (the thread) are
  specials but not frame-local. The slot table is `docs/type-specification/global-variables.md`
  § "Special-variable slots".
- **type-shaped comment** — a type written where Rigor never checks it: a YARD `[Type]` slot or a
  type in a doc sentence. Never written in this tree
  ([ADR-107](docs/adr/107-checked-types-and-typeless-comments.md), gated by
  `spec/docs/type_shaped_comments_spec.rb`). An inline `#:` / `# @rbs` annotation is not one: it is a
  type *source* the product ingests and checks ([ADR-93](docs/adr/93-default-rbs-inline-ingestion.md)),
  here as in an adopting project, written where it says what the name and the code do not.
- **`@extrbs`** — the opt-in typed comment channel Rigor reads in a `.rb` file: the `@rbs` tag forms
  with Rigor's type language allowed in type positions ([ADR-112](docs/adr/112-extrbs-comment-channel.md)).
  Rigor-only; other tools see its contract through the generated signature. Not `@rbs-ext`, which
  rbs-inline parses as a malformed `@rbs` tag.
- **generated signature** — the `.rbs` Rigor writes into `sig/` from type comments and inference
  (RBS types plus `rigor:v1:` annotations): the contract other tools and downstream users read. It is
  an input like any `sig/` file; a stale one surfaces as a contradiction with its source. A member
  may mix generated and **hand-written** parts (ADR-107).
- **Rigor lens** — a structured map of the declarations in a file or symbol: each type slot's
  effective type with its type provenance, plus the facts Rigor already holds about the member. One
  model, rendered as compact text for agents and as a versioned structure for tools such as ZARD. Not
  a second analyzer, and not the source text.
- **documentation claim** — the type written in an API documentation tag (`@param text [String]`).
  An optional statement about an API, not a contract: `rigor lens --claims` checks whether the member's
  authored contract supports it, and the claim never enters the analysis.
- **type provenance** — where a slot's effective type comes from: `sig` (a `.rbs` file), `inline`
  (`@rbs` / `#:`), `extrbs`, `inferred`, `plugin:<name>`, or `library` (gem or stdlib RBS). A
  `Dynamic` slot carries its dynamic origin instead. Distinct from ADR-108's provenance *criterion*,
  which asks which command produced a type an agent writes.
- **reopening** — a project `class` / `module` body, `include`, or `prepend` that adds to a class whose
  primary definition lives elsewhere (core, a gem, another file). Two kinds, never merged: an
  **extension** adds a member the class did not have (ActiveSupport's `core_ext`); a **redefinition**
  replaces one it did. _Avoid_: "monkey patch", which names both. Not ADR-26's open receiver, which is
  about a partial RBS declaration.
- **surface write** — one way a program changes what `C#n` dispatches to, as the fact
  `(target, side, kind, payload, site)`: a `define_method`, a mixin, a string eval, a singleton method
  on one object. Filed at the primitive verb, not at its callers
  ([ADR-137](docs/adr/137-surface-writes.md) WD1). A plain `def` in a class body is not one: the
  method tables already hold it. _Avoid_: "definition channel" for the fact (it names the family of
  issues), and "effect" or "ledger", which are ADR-103's and ADR-134's.
- **open entry** — a project entry of a resolution chain that a surface write with payload `Every`
  lands on: some name may have been written there, and the tables cannot say which. A read answered
  behind one keeps its definer and drops a value-pinned result (ADR-137 WD4). Not ADR-26's open
  receiver (a partial RBS declaration), and not a **reopening**.
- **contested name** — a name a surface write's payload spells, on an entry where the write matters
  to the read (ADR-137 WD3): every question about it declines. The storage is ADR-119 WD1's
  `contested_*` members.
- **erasure** — the conservative mapping of a carrier to spellable RBS
  (`docs/type-specification/rbs-erasure.md`).
- **dispatch tier** — one stage of method-call resolution; the dispatcher's tier ordering is
  normative (`docs/internal-spec/inference-engine.md`).
- **diagnostic** — one finding, identified as `family.rule-name` (`call.undefined-method`);
  the taxonomy is `docs/type-specification/diagnostic-policy.md`.
- **baseline** — `.rigor-baseline.yml`, the acknowledged pre-existing diagnostics a project starts
  from (ADR-22); only *new* findings surface.
- **publish set** — the URIs one `textDocument/publishDiagnostics` round targets. Distinct from the
  analysis scope that produced the diagnostics: a whole-project analysis can have a publish set of
  one open buffer.
- **protection coverage** — the user-facing "what fraction of call sites the types protect" metric
  (`rigor coverage --protection`, ADR-63/70).
- **call-site evidence** — the argument types that reach a method parameter from the call sites
  Rigor can see, split by where the calls live: the project's own code, or its tests. A type built
  from it is a *lower bound* on the parameter's contract, never the contract itself.
- **unobserved parameter** — a parameter that is `untyped` because its call-site evidence is empty.
  It is the one `untyped` cause a new test or usage example can close; a parameter whose callers
  exist but reach it through `send`, through a `Dynamic` receiver, or with an `untyped` argument is
  not unobserved. _Avoid_: "RBS quality", which names no single quantity.
- **test root** — a directory the project declares as holding its tests (`spec/`, `test/`, or
  several). A call from a file under a test root is test-side call-site evidence, even when that file
  is also inside the analysed `paths:`. _Avoid_: "observe path", which names one command's flag.
- **plugin contract** — the `Plugin::Base` manifest surface (`plugins/` production gems,
  `examples/` walkthroughs); the extension seams are narrow per ADR-37.
- **plugin gate** — compiled per-run tables that keep plugin code off the hot path (ADR-52).
- **WD** (working decision) / **slice** — a numbered sub-decision inside an ADR / an independently
  landable increment of one.
- **corpus / survey project** — real OSS apps under `~/repo/ruby/rigor-survey/` used as FP gates;
  "byte-identical on the corpus" is the standard no-regression claim. The **perf-gate corpus** is a
  different sense: Rigor's own tree at a release tag, which `make bench-perf` measures (ADR-50 WD4).
- **teeth** — a check's ability to actually fail (measured by mutation, ADR-62); its dual is the
  **false-positive discipline**: "the program works" outranks worst-case static reading.
- **evaluation line** — the `0.x` (`0.2.0+`) releases: gather feedback, complete the feature set,
  freeze the contract at v1.0.0 (ADR-50).
- **effect label** — a dot-path side-effect classification (`io.db.read`, `nondeterministic.time`,
  `rails.activejob.enqueue`) checked by segment-aware prefix subsumption; the *second dimension*
  beside a type (ADR-103). Always the compound — bare "effect" already names the engine-internal
  **effect model** and the **flow effect** bundle (`Rigor::FlowContribution`), which are about
  narrowing / mutation / escape facts, not I/O.
- **effect summary** — a method's inferred effect labels: a *proven* lane, a *declared* (`≤`)
  lane, and an exhaustiveness bit; non-exhaustive reads "these, and possibly more" and never
  produces a finding.
- **effect envelope** — an author-declared upper bound on a method's effect labels (`%a{pure}`,
  `%a{rigor:v1:effect …}`, or a `.rigor.yml` convention stanza), checked against the proven lane
  only. Always the compound — bare "envelope" is already `Dynamic[T]`'s "believed within envelope
  `T`" and ADR-100's "FP envelope".
- **origin** — where an effect label came from: `(callee-or-construct, colouring-source)`,
  line-free; policy tolerance discharges a whole origin at once.
- **posture** — the default effect labels a catalogued class gives a method it does not row.
  Withheld wherever the receiver's class is a *guess* — an implicit-self call, `send` / `call` — and
  granted where the syntax names a constant, because a written constant path is not a guess.
- **attribution** — a *claim* about what code Rigor never read does (`effects.attribution:`, a
  plugin row). It lands in the **declared** lane and never the proven one, by the definition of
  proven, so it can never produce a finding (ADR-103 WD17); the snapshot's `≤+` drift marker is what
  enforces it.
- **project ancestry** — the superclass and `include` / `prepend` chain read from the project's own
  `class … <` and mixin lines. Deliberately *not* the RBS ancestor chain, which would make a
  plugin row's reach a function of whether anyone ran `rbs prototype`. A bundled plugin may declare
  the edges its own gem introduces (`effect_ancestry:`).
- **discharge** — a stratum trusted enough to leave a call site **exhaustive**: a catalogue row, and
  a bundled plugin's framework-derived row. A third-party plugin's row is a claim and taints.
- **effect snapshot** — `.rigor-effects.yml`, the committed record of every method's *direct*
  summary plus the transitive **reach** at declared entry points; `rigor effects check` gates its
  drift. Not a **baseline**: a baseline hides known findings so only new ones surface, the snapshot
  hides nothing and records observed state.
- **reach** — the transitive effect footprint of an entry point (a controller action, a job's
  `perform`), as opposed to a method's *direct* summary (its own code plus catalogued callees).
