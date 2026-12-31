# Effect summaries — collection and propagation

Status: **Draft.** Specifies how Rigor *produces* effect summaries: collection, per-file merging, whole-project propagation, envelopes, snapshots, caching, and failure isolation. The label language, subsumption, registry, lanes, and taint-cause enum are normative in [`effect-labels.md`](../type-specification/effect-labels.md) ([ADR-103](../adr/103-effect-labels.md)).

"Effect label", "effect summary", and "effect envelope" are trapped compounds ([`CONTEXT.md`](../../CONTEXT.md)); bare "effect" names `Rigor::FlowContribution`'s flow-effect bundle.

## The discriminating property

While a file is analyzed, collection is **observational**: it records decisions the typer makes anyway and MUST NOT trigger on-demand method walks, resolve calls the dispatcher declined, mutate a `Scope`, or write anything a later `type_of` could read. The gate is a **byte-identical diagnostic stream** with collection off vs on.

Once the file's diagnostics exist, `DeferredOperands` types the operands the typer had no reason to, for their call records alone ([ADR-103](../adr/103-effect-labels.md) WD23, #4448). It runs inside the file's dependency-recording window, so what it reads is an edge of that file. It runs with the environment's run-wide reporters detached and stores no return in the run's return memo, so it neither adds a row nor keeps a later file from raising one. A def it observed under a key the memo lacks is marked there as one whose entries are not every key, so an incremental session rechecks its readers when it changes. An operand whose typing raises keeps its calls without a record.

## Activation

Collection runs unless the loaded configuration writes `effects: false` — **presence, not truthiness**, with an absent key reading as `effects: {}` since v0.5.0 ([ADR-103](../adr/103-effect-labels.md) WD15, WD18; `Configuration#effects_written?` distinguishes default from explicit). `effects: {}` and bare `effects:` both enable it. `rigor lsp` uses `Configuration#for_editor` (off unless `lsp: true`). `rigor effects` enables it even under `effects: false` (`Configuration#with_effects_enabled`).

Nothing else activates collection: `%a{rigor:v1:effect …}` or `%a{pure}` annotations in RBS MUST NOT enable it under `effects: false`. `Runner`, `WorkerSession`, and `PoolCoordinator` all derive activation from their configuration.

### Cost when off

Follows `Analysis::DependencyRecorder`: a module-level activation count (`Effects::Collector.active?` is a plain integer read) and a per-thread accumulator:

| Site | What it records | Guard |
| --- | --- | --- |
| `ExpressionTyper#call_type_for` (after receiver type) | receiver class projection, `Dynamic` flag, `DynamicOrigin` cause | `Collector.active?` |
| `ExpressionTyper#unresolved_call_result` | that every dispatch tier declined | `Collector.active?` |
| `ExpressionTyper.defer_operands`, from the typers of the nodes below | the node and its scopes | `Collector.active?`, then `Collector.filing` |
| `Runner#analyze_file_body` / `WorkerSession#analyze_body` | file AST root (after successful parse) | inside recorder (per-file) |

The deferred nodes are `return` with a value, the arguments of `yield` and `super`, every interpolation of a string, symbol, regexp or command, and the operand of a splat. An operand is typed only when it holds a call with no record. Only the main evaluation of the file files a node. The walk that follows it reaches code in a branch the evaluation folded away, in a scope that lacks what the branch wrote or narrowed, and files nothing. Neither does a body typed on behalf of one call, whose scope names no file and holds that caller's argument types.

The evaluation may meet one node in several scopes, and not all of them are scopes it runs in: a loop's first pass, or a probe that skips a write. The operand is typed in each, up to eight distinct ones, and a call gets a record only when they all name the same receiver class, or all read it as `Dynamic`. Otherwise, as for a receiver that may be one of several classes, and past eight scopes, it has none.

The first record of a call site is kept, except that a record made by a pre-pass of `ScopeIndexer.index` is provisional: it stands only for a site that nothing typed afterwards records. The pre-passes type the values written to instance variables, class variables, globals and constants with no local bound, so their receiver may be unknown where the main evaluation knows it (#4431). Dropping their records would lose a site the evaluation never enters, such as a global's value in a branch it folds away. A site with no record at all is still scanned, because the body contains it: a catalogue row its syntax settles still colours it, and what no record can say taints `unevaluated-call` (#4441).

## Identity

| Unit | Key |
| --- | --- |
| instance method | `Class#method` |
| singleton method (`def self.x`, `def` in `class << self`, etc.) | `Class.method` |
| `def` outside any class body | `<toplevel>#method` (`ScopeIndexer::TOP_LEVEL_DEF_KEY`) |
| `define_method(:literal) { … }` | `Class#literal` (or `Class.literal` when `self` is singleton); block is body |
| `attr_reader` / `attr_accessor` reader | `Class#name` (`Class.name` on singleton), synthesised `∅` |
| `attr_writer` / `attr_accessor` writer | `Class#name=` (`Class.name=` on singleton), synthesised `writes-this` (`writes-this` + `writes-global` on singleton) |
| template unit (#392) | `view:<logical_name>` — whole compiled file as one unit |

Reopenings **union**: every `def` of one key across files joins into one summary.

### Which side a definition lands on

`Effects::DefinitionContext` tracks the **default definee** and **`self`** separately (matching `ScopeIndexer` rules in [`macro-substrate.md`](macro-substrate.md), extended to nested `def` and literal `define_method`):

- **Receiver-less `def`** lands on the default definee (enclosing class, or its singleton inside `class << self`). Method bodies and ordinary blocks do not move it (`def inner` inside `def self.outer` defines `Class#inner`).
- **`define_method` and `attr_*`** are calls on `self`: inside `def self.setup` (`self` = class) they define `Class#x`; inside `class << self` (`self` = singleton) they define `Class.x`. `define_method` blocks keep the default definee they closed over; `attr_*` is synthesised only in class bodies.
- **Nested units** read their side from their definition context, never the enclosing unit's singleton bit.
- **Syntax moving `self` / definee:** `class << self` on the class, and `class_eval` / `instance_eval` (plus `class_exec`, `module_eval`, `module_exec`, `instance_exec`) with receiver `self` or `singleton_class`. `class_eval` sets both `self` and definee; `instance_eval` sets `self` to the receiver and definee to the receiver's singleton (`def` -> `Class.x`, `define_method` -> `Class#x`; inside `singleton_class.instance_eval`, `define_method`/`attr_*` -> `Class.x`).

**Unplaced definitions (not a unit):**

- Blocks of `Class.new`, `Module.new`, `Struct.new`, or `Data.define`.
- Evals on any other receiver (`Other.class_eval`, `base.class_eval`, `obj.instance_eval`) and `class << expr` for `expr` ≠ `self` on a class (including over-dropped `W.class_eval` / `class << W` inside `class W` and `self.class.class_eval` in an instance method).
- `def obj.x` whose receiver is neither `self` nor a constant (`def Const.x` keys on the enclosing class).
- `def self.x`, `class << self`, or `instance_eval` in an instance method or at top level (`main`).
- `def` on the singleton's own singleton (`def self.x` inside `class << self`, `def` inside `singleton_class.instance_eval`).
- `define_method` / `attr_*` where `self` is not a class (including top-level `Object`).

Everything nested inside an unplaced definition is unplaced except `class` / `module` bodies, which open afresh under lexical scope. Dropping a unit never adds a label; callers lose the edge.

**`view:` keys:** deliberately not `MethodKey` shapes (no owner class or selector). `MethodKey.envelope_owner` returns the `view:` key itself (avoiding `MethodKey.split` splitting on the format dot), so `effects.envelopes:` `match:` entries select views via `Runner#effect_sources` (`EffectEnvelopePass` positions findings at the template) while `namespace:` never selects them.

## What a unit's scan records

Two rules shape a method-body walk:

- **Containment:** block literals always join the enclosing unit's summary; the walk stops only at a nested `def` or literal-named `define_method`.
- **Observation:** receiver knowledge comes solely from what the typer recorded at each call node.

Besides origin bundles, ancestry, and taints, the scan records the **unclaimed** bit (#391): a call site is *claimed* when the catalogue, a plugin row, or an imported envelope bounds it. Unclaimed status travels on `FileCollection::Edge#unclaimed` (recorded on the unit directly only when there is no receiver class to key an edge on). It is not a taint, does not enter `causes` or move `exhaustive`, and is read only by `rigor sig-gen`.

### Origins

Bundles are keyed by **origin**: `(what, source)` where source is `:catalogue` or `:construct` (proven lane), or `:attribution` or `:envelope` (declared lane). Origins are **line-free** so summaries are stable under line moves.

| Construct | Origin | Labels |
| --- | --- | --- |
| `` `cmd` ``, `%x(cmd)` | `xstring` | `io.process` |
| `$g` read (except `$~`, `$_`, `$!`, `$@`) | `gvar-read` | `reads-global` |
| `$g = …`, op-writes, multi-assign / `for` / `rescue =>` target (except `$~`, `$_` outside `define_method`) | `gvar-write` | `writes-global` |
| `@@cv` read / write | `cvar-read` / `cvar-write` | `reads-global` / `writes-global` |
| `@iv` write in instance body | `ivar-write` | `writes-this` |
| `@iv` write when every write to `@iv` in the method matches `Effects::MemoShape` (`@iv ||= …`, `@iv = … unless @iv` / `unless defined?(@iv)`, `return @iv if @iv` then `@iv = …` in same statement list; statement position; non-literal `true`/`false`/`nil`; `instance_variable_set(:@iv, …)` counts as write; ADR-103 WD20) | `ivar-write` | `writes-this.memo` |
| `@iv` write in class-side body | `ivar-write` | `writes-global` |
| `alias` / `undef` | `alias` / `undef` | `writes-global` |
| `define_method` | `define-method` | `writes-global` |
| mutating call (by receiver ownership) | `receiver-mutation` | `writes-this` / `writes-args` / `writes-global`, or none (frame-owned) |
| `attr_writer` synthesised body | `attr-writer` | `writes-this` (`writes-global` on singleton) |

Catalogued origins key by callee (`catalogue:Kernel#puts`, `catalogue:Time.now`).

### The special variables

Per [`global-variables.md`](../type-specification/global-variables.md#special-variable-slots) and [`control-flow-analysis.md`](../type-specification/control-flow-analysis.md) (#1363):

- **`$~` and `$_`:** frame-local (shared with blocks except `Thread.new`, `Fiber.new`, `Ractor.new` root blocks; `def` gets its own slot). Reads and writes earn no label, except writes inside a `define_method` unit (`UnitScan` `shared_slot:`), which share the enclosing body's slot and stay `gvar-write` / `writes-global` (reads remain unlabelled). Back/numbered references (`$&`, `` $` ``, `$'`, `$+`, `$1`…) are unlabelled and unassignable.
- **`$!` and `$@`:** `$!` reads the dynamically enclosing rescue exception (implicit argument, unlabelled; writes raise `NameError`). `$@` reads its backtrace (unlabelled); `$@ = bt` mutates the exception object observed by the rescuing frame (`writes-global`).
- **`$?`:** thread-local child-process status; reads stay `reads-global`.

### Ownership

A mutating call is claimed only when the selector settles it: `[]=` and attribute writers on any receiver, plus `MutationWidening::ARRAY_MUTATORS` / `Effects::MutationClassifier::HASH_MUTATORS` / `StringMutation::MUTATORS` / `SetMutation::MUTATORS` when the typer named the receiver's class (`<<` on an unnamed class is not claimed). `Effects::MutationClassifier::HASH_MUTATORS` unions `MutationWidening::HASH_MUTATORS`, `HashLookupMutation::MUTATORS` (`compare_by_identity`, `default=`, `default_proc=`), and `rehash` — matching the public `Hash` methods that raise `FrozenError` on a frozen receiver.

| Receiver | Label |
| --- | --- |
| `self`, `@ivar`, or implicit receiver | `writes-this` (`writes-global` in singleton context) |
| `@@cvar` | `writes-global` |
| parameter, other than a `*rest` / `**opts` container not yet exposed | `writes-args` |
| frame-owned local (every assignment allocates, never escapes body), or `*rest` / `**opts` container not yet exposed | **no label** |
| allocation expression itself (`{}.compare_by_identity`, `[].push(x)`, `raw.dup.force_encoding(e)`) | **no label** |
| anything else | **nothing** + `unknown-ownership` taint |

- **Frame-owned locals:** allocation witnesses are `[]`, `{}`, `""`, `+""`, `.dup`, `.clone` ([ADR-76](../adr/76-effect-modeling-freeze-dup-shape-preservation.md)), lambdas, and `new` on a class-object syntax (`LocalOwnership.constructor?`: constant path `Foo.new`, `.class.new`, or `self` in a class-side body). Escape analysis is flow-insensitive and whole-body (conservative, [ADR-5](../adr/5-robustness-principle.md)).
- **Splat containers:** (`Effects::SplatContainers`, #4440) Ruby builds the Array of `*rest` and the Hash of `**opts` of a `def` anew on every call, so a write into one carries no label until the container is exposed. It is exposed by a read that is neither the receiver of a call or of an index or attribute write nor the operand of a splat (which copies it), by an assignment that does not allocate, or by a block parameter of the same name (another splat excepted). Once it is exposed anywhere, the default of another parameter included, only a write that ends before the exposure in the source and that no closure holds counts as earlier. An exposure in a loop, a modifier `if` / `unless`, a heredoc, or a `begin` that retries counts from the start of that construct. What a call on the container returns or yields is not followed. A write that is not earlier stays `writes-args`, as for any parameter; it does not become `unknown-ownership`, because that taint withdraws the memo tolerance and would add findings to a method that had none. The elements stay the caller's objects.
- **`new` restriction:** `user.posts.new` (and `klass.new`, `self` in an instance method) is `unknown-ownership`, not frame-owned, so association-proxy writes are not silently treated as trivial/pure.
- **Invariant:** unprovable ownership MUST taint rather than fabricate a proven write label or frame-owned reading.

### `super`

Every `super` form (`super`, `super()`, `super(args)`, including inside blocks/rescues) emits an edge keyed on the enclosing unit's class and selector with `super_call:`. Resolution happens in [Propagation](#propagation). `UnitScan#delegates_upward?` reads the same node separately for framework-unit replacement.

### The receiver's class projection

The tracer projects one receiver class per call site: `Nominal`/`Singleton` (itself), `Tuple` (`Array`), `HashShape` (`Hash`), `Constant` (value's class), `Dynamic` (static facet's projection). A **union** projects iff all non-`nil` arms project to the same class; disagreeing arms project to nothing; any union containing a `Dynamic` arm taints `dynamic-receiver`.

### Taints

Taints never produce findings; a non-exhaustive summary reads "these effects, and possibly more".

| Cause | Recorded when |
| --- | --- |
| `dynamic-receiver` | receiver was `Dynamic` (or union with `Dynamic`) and no envelope/discharging plugin bounds its static facet class (detail: `DynamicOrigin` cause) |
| `dynamic-send` | `send` / `public_send` / `__send__` with non-literal selector |
| `opaque-callable` | `.call` on non-lambda/non-block-param whose class is unknown or `Proc`/`Method`, or `&expr` neither symbol nor block param |
| `unresolved-self-call` | implicit-self call declined by all dispatch tiers with no envelope on unit's class (detail: selector) |
| `unresolved-super` | `super` whose target project ancestry does not define (recorded by propagator, detail: selector) |
| `unevaluated-call` | call with no typer record that could reach a project method: one with an explicit receiver that nothing claims, a literal `send`, or one the catalogue claims while keeping a project edge (detail: selector). Not an implicit-self call nothing claims (`unresolved-self-call`), a call an envelope or plugin row bounds, or a call in the operand of `defined?` that Ruby does not run: it runs the receiver of a call, a constant path's parent, and the same parts of each argument and element |
| `unknown-ownership` | mutating call with unclassifiable receiver ownership |
| `collector-error` | unit scan raised |
| `plugin-attribution` | non-discharging plugin or `effects.attribution:` row at site |
| `template-not-analysed` | plugin row with `taint:` when `callee:` declined or edge resolved to nothing |
| `method-missing` / `budget` | in enum, no active producer |

### Known bounds

- Optimistic user-class ancestor fallback for implicit-self calls does not taint (`call.self-undefined-method`, off by default per [ADR-24](../adr/24-self-method-call-resolution.md)).
- Uncatalogued calls on unlisted classes contribute nothing and do not taint, when the typer evaluated them.
- Still without a record, besides code the typer folds away: the block of a `super`, the default of a block or lambda parameter, the receiver or index of an assignment target, the parent of a constant path, the object of `class <<`, a flip-flop's bounds, a block-pass operand, and a regexp literal used as a condition.
- A call with no typer record that a plugin row bounds loses the edge to a project method that overrides the framework's, and does not taint (#4448).
- Class bodies are not effect units (load-time effects are unmodelled).

## The catalogue

`Rigor::Effects::Catalog` loads `data/effects/core.yml` (memoised per process, inherited across fork). Missing/unreadable degrades to empty; malformed raises. Rows are **upper bounds** (`IO#write` is `io`, not `io.files.write`), require a `why:` string, and MAY be explicit `∅` (e.g. `Thread.new` so only its block joins by containment).

### Postures

Unlisted methods on a catalogued class fall back to its `defaults:` posture:

| Class | Reading of uncatalogued method |
| --- | --- |
| listed, `posture: value` | `∅` |
| listed, world-facing (`world`→`io`, `fs`, `net`, `http`, `ipc`, `process`, `signal`, `global`→`[reads-global, writes-global]`, `env`→`[reads-global.env, writes-global.env]`, `nondet`→`[nondeterministic]`, standard streams) | that posture's labels |
| **not listed** | nothing, no taint |

Refinements:
- A **universal selector list** (`class`, `respond_to?`, `frozen?`, `inspect`, `to_s`, `hash`, `tap`, …) is checked after class rows and before posture.
- A class MAY specify `singleton_posture:` (e.g. `Kernel` instance is `world`, singleton is `value`).
- **A posture MUST NOT answer** for: (1) implicit-self / `self.` calls; (2) `Dynamic` receivers whose class syntax did not name (constant paths like `Net::IMAP.new` *do* use the posture and discharge, #463); (3) `send` / `public_send` / `__send__` / `call` (explicit rows like `Fiddle::Function#call` still win).

### Rows, postures, and the project edge

- Rows are authoritative; `mutates: receiver` opts into ownership judgment on top. Postures apply the uncatalogued mutation rule.
- Implicit-self calls and posture-answered calls still emit a **project edge**, unioning catalogue + project override when present. With no typer record there is no receiver class to key it on, and the call taints `unevaluated-call` instead.

### Mutator sets, by reference

`mutators: array | hash | string | set` in `core.yml` resolves to the engine's `ARRAY_MUTATORS` / `HASH_MUTATORS` / `StringMutation::MUTATORS` / `SetMutation::MUTATORS` (from `ObjectEffects`), never duplicated in YAML (ADR-135 I11).

## The object-effects table

`Rigor::Effects::ObjectEffects` loads `data/effects/object_effects.yml` at require time (ADR-135 WD3; never opens `data/builtins`, raises if missing/malformed).

- **Rows:** keyed by `(owner, selector)` via `ancestry:` nearest-first, with a separate singleton table. Facets are joined across all forms; `Enumerator::Lazy` has a row for every `Enumerator::Lazy.public_instance_methods(false)` (#3752) so eager `Enumerable`/`Enumerator` rows do not answer for lazy receivers.
- **Projections:** legacy selector constants in `lib/rigor/inference/` and `lib/rigor/effects/` are defined via `ObjectEffects.projection(name)` (`exact` queries with `except:`/`plus:`, or `curated` `names:`/`violations:`), pinned against `spec/fixtures/object_effects/legacy_constants.yml` and `corrections.yml` (135-S2 #3719, `COPYING_CALLS` #3493, `LAZY_NON_ESCAPING` #3752).
- **Oracles & ratchet:** `object_effects_oracle_spec.rb` refutes invalid `reads`/`fresh`/`borrowed`/`immediate`/`holds_self`/`rebinds_self` claims; `closure_escape_timing_oracle_spec.rb` (ADR-138 G3) refutes invalid `:non_escaping` / `MIXIN_NON_ESCAPING` rows; `object_effects_ratchet_spec.rb` (ADR-135 I3) forbids new multi-selector lists in `lib/`.
- **Row consumer:** `Inference::ChainReadStability.core_reader?` reads `receiver: [reads]` (#3807).

### Argument-dependent narrowing

`narrow:` names a `Rigor::Effects::Narrowing` handler reading **only the call's argument literals** (plus literal `Pathname.new(...)` receivers for `path_resolution`), degrading to the row's `effects:` upper bound:

| Handler | Reads | Rows |
| --- | --- | --- |
| `kernel_open` | literal leading `\|` (subprocess) or path + mode literal | `Kernel#open` |
| `file_open` | mode literal at arg 1 or `mode:` | `File.open` |
| `pathname_open` | mode literal at arg 0 or `mode:` (receiver is path) | `Pathname#open` |
| `time_new` | positional arity (0 = `Time.now`, >0 = construct) | `Time.new` |
| `random_new` | positional arity (seed = reproducible) | `Random.new` |
| `uri_open` | scheme literal (`http(s)://`, `file://`, bare path) | `URI.open`, `OpenURI.open_uri` |
| `sql_verb` | leading SQL verb (`SELECT`, `INSERT`/`UPDATE`/DDL, `BEGIN`/`COMMIT`) | plugin `connection.execute` / `exec_query` / `select_all` (#387) |
| `path_resolution` | path args & literal `Pathname.new(...)` receiver (absolute/`__dir__` avoids CWD; `~` or unproven keeps `$HOME`) | `File.expand_path`/`absolute_path`/`realpath`/`realdirpath`, `Pathname#expand_path`/`realpath`/`realdirpath` (#3908) |

An **absent** mode argument defaults to `"r"` (read); target tests read the **literal head** of interpolated strings (`"|#{cmd}"`).

### What is deliberately not a row

Positional-arg `eval` / `instance_eval` / `class_eval` / `module_eval` and bare `binding` taint `opaque-callable`; their block forms use containment.

### The `purity:` prohibition

`data/builtins/ruby_core/*.yml` `purity:` (C-dispatch fold-safety) MUST NOT be read as an effect source; `data/builtins` MUST NOT be opened by the effect loader (ADR-103 WD3).

## Per-file shape and merging

Each file yields a Marshal-clean `FileCollection` (direct summaries, unresolved edges, `superclasses`, `includes`). Merging is associative and commutative; `Runner` MUST fold via one-pass `FileCollection.merge_all` rather than pairwise `#merge` (O(files + methods) vs O(files × methods)).

- **Ancestry:** `superclasses` records as-written names; the propagator resolves to the most-qualified project-defined candidate.
- **`includes`:** records instance-side `include`/`prepend` only where `self` is the opened class (or `main`). `class << self`, `singleton_class` evals, and unplaced blocks (`Class.new`, `Other.class_eval`, `W.class_eval` inside `class W` #1322) are not recorded.

## Propagation

Runs in `Runner#assemble_run_diagnostics` when collection ran:

1. **Edge resolution:** for `(receiver_class, kind, selector)`:
   - *Step 1:* walk receiver's class, `includes`, and superclass chain (cycle-guarded).
   - *Step 2:* join every project-known override in project subclasses (closed-world, ADR-103 WD4).
   - Edges reaching no project definition are **dropped** (not tainted).
   - **Unclaimed bit (#391):** settled by **step 1 alone** (`Propagator::Index#owner_resolved?`); an unclaimed non-`super` edge whose step 1 answers nothing marks the caller unclaimed even if step 2 finds a subclass override.

2. **The `new` rule (#1039):** singleton `new` edges resolve to instance `#initialize` via step 1:
   - Project `def self.new` (through singleton ancestry) wins.
   - Receiver must be project-defined; `Class`, `Module`, `Struct`, `Data` are excluded.
   - Written constant receivers (`FileCollection::Edge#constant_receiver`) drop the step-2 subclass join; non-constant receivers (`self.class.new`, locals, bare `new`) keep it.
   - `FileCollection::OPAQUE_ANCESTOR` (`"<opaque>"`) declines outright and is **sticky** across reopenings/files; recorded by `Effects::AncestryRecorder` for non-constant-path superclasses (`< Struct.new(:a)`, `< Data.define(:a)`, `< DelegateClass(X)`, `< Sequel::Model(:t)`), call-valued constant assignments (`Anon = Class.new(Base)`, `Point = Struct.new(:x)`, `Rec = Data.define(:x)` — keeping `Base` as superclass for subclass indexing), and aliased instance `initialize` (`alias initialize setup`, `alias_method :initialize, :setup`). Checked upward always and downward when subclass join applies.
   - **Localization (#409):** `Propagator.localize` drops `#initialize`'s `writes-this` along `new`-only edges unless `foreign_self` is set (seeded when direct `writes-this` comes from non-`ivar-write` origins, or propagated from non-constructor/non-self calls). Keys with `unknown-ownership` convert callee `writes-this.memo` to `writes-this` (`Propagator.unmemo`).
   - **Closed-project `BasicObject#initialize`:** when no `#initialize` is found and every superclass is project-defined up to `Object`/`BasicObject` with no recorded `include`, the edge resolves to nothing (no synthetic row invented) and the caller is **claimed**. Bounds: partial `paths:` can misclassify an unanalysed `#initialize` as empty; `extend` / singleton `include` is invisible (#1325); unplaced `include`/`alias` is missed (#1322).

3. **`super` edges:** start *above* the enclosing class (instance `includes` then superclasses), **never** apply the closed-world subclass join, and taint `unresolved-super` on the fixpoint seed when unresolved.

4. **Memoisation:** edge resolution memoises on `(receiver_class, kind, selector, super?, constant_receiver?)`; subclass closures memoise on class name.

5. **Fixpoint:** sorted worklist over a finite monotone lattice (no recursion cap):
   - `proven(m) = direct(m) ∪ ⋃ proven(callee)`
   - `undischarged(m) = undischarged_direct(m) ∪ ⋃ undischarged(callee)` (direct origins not discharged by `effects.tolerated:`)
   - `declared(m) = declared_direct(m) ∪ ⋃ declared(callee)` (never joins into `proven`)
   - `exhaustive(m) = direct_exhaustive(m) ∧ ⋀ exhaustive(callee)`
   - `causes(m) = direct_causes(m) ∪ ⋃ causes(callee)`
   - `unclaimed(m) = direct_unclaimed(m) ∨ ⋁ unclaimed(callee)`
   - Lanes store raw sets (`LabelSet` join allocates nothing when unchanged). Rendering drops `declared` labels already in `proven` (`EffectTable::Entry#rendered_declared`, `Snapshot.entry_for`). Output is `Runner#effect_table` (`Rigor::Effects::EffectTable`) and `Runner#effect_collection` (never a diagnostic).

## Envelopes: reading and checking

Normative semantics in [`effect-labels.md`](../type-specification/effect-labels.md) § Effect envelopes.

### Project-side reader (`RbsExtended::EnvelopeScanner`)

Parses project `.rbs` files (`signature_paths:`) and `virtual_rbs` buffers directly rather than reading `RbsLoader`'s built environment because: (1) the env cache replaces `RBS::Location` with `<cached>`, and (2) parsing only project sources structurally prevents gem/core RBS from bounding project methods (ADR-103 WD6).

- **`rbs-inline` anchoring (#432, #452):** `Effects::InlineAnchor` / `RbsExtended.render_annotation_location` maps `virtual:rbs-inline:…rb` lines back to `.rb` comments by ordinal occurrence of the annotation spelling. `rigor-rbs-inline` re-attaches echoed `# @rbs %a{…}` declaration comments before handing the buffer over.
- **Fail-soft:** unparseable signatures are quarantined by the loader; malformed payloads and `pure`/`effect` contradictions record on `RbsExtended::Reporter`; unrecognised labels populate `Effects::Envelope#unknown_labels` alongside `#declared_labels`.

### Unknown labels and the retired residual

- **`effect.unknown-label`:** rides `EnvelopePass` under `effects.check`. Uses `Effects::LabelIntent.evident?` FP gate, `Effects::UnknownLabelCheck`, and `Effects::UnknownLabelReport`. Deduplicated by `[location, spelling, token]`; positioned via `Runner::DeclarationPosition` (config surfaces fall back to `1:1`); `# rigor:disable` comments read from `.rb` files only.
- **`effect.annotations-unchecked`:** retired at v0.5.0 (#409); identifier remains in `CheckRules::ALL_RULES` for config/suppression compatibility.

### Envelopes written in `.rigor.yml`

`Effects::ConfigEnvelopes` owns `effects.envelopes:` (independent of RBS):

- `.build` resolves `effect:` lists against the registry (`LabelSet::TOP` on unknown labels, recording `unknown_labels`).
- `.for_classes` matches `namespace:` segment-by-segment or `match:` against `Runner#effect_sources` (`File.fnmatch?` + `FNM_PATHNAME`); **first match wins**.
- `Effects::EnvelopeCheck.distribute` precedence: per-method annotation > class-level annotation > config entry (config entry keeps its stanza `#rebind` `source`).

### Discharge by policy

`Effects::Discharge` applies `effects.tolerated:` per origin: a bundle is discharged when any of its labels is tolerated.
- `EnvelopeCheck` reads the `undischarged` lane (`proven` when `--no-tolerated-effects` / `apply_tolerated: false`).
- `SnapshotDiff` uses `Snapshot.undischarged_index` for additions (falling back to label-level without an index); removals are judged by label.

### The declared lane at call sites: `EnvelopeIndex`

`Effects::EnvelopeIndex` reads `RbsLoader#each_annotated_method_member` via `RbsExtended::EnvelopeScanner.from_loader` (safe because it never feeds `EnvelopeCheck`/`LiskovCheck`, carries no `location`, and models un-analysed gem contracts per ADR-103 WD6; class-level annotations are not read from the built env). Built once per process (`Runner#effect_envelope_index`, `WorkerSession#effect_envelope_index`).

- `UnitScan#import_envelope` records `:envelope` bundles into `Summary#declared_bundles` (using `owner_class:` for implicit-self calls).
- **Discharge (ADR-103 WD6):** suppresses `dynamic-receiver` (when static facet class has an envelope, while still emitting the project edge) and `unresolved-self-call` (when unit's class has an envelope for the selector). `⊤` envelopes return `nil` from `EnvelopeIndex#[]` and neither import nor discharge.

### Liskov inclusion: `LiskovCheck`

`Effects::LiskovCheck` emits `effect.liskov-widened` inside `EffectEnvelopePass` using `EnvelopeCheck.distribute` over raw per-method annotations (preserving `.rbs`-only abstract base methods), `FileCollection#superclasses` (resolved most-qualified), and `EnvelopeCheck::Positions#for`.

### The plugin stratum

`Effects::PluginFacts` compiles plugin manifest `effect_labels:`, `effect_attributions:`, `effect_edges:`, and `effect_entry_points:` once per process when `configuration.effects_enabled?` (`Plugin::Registry#effect_contributions` is lazy).

#### Attribution

`UnitScan#attribute_plugin` tries all matching receiver shapes (nearest-syntax first): class ancestry (`discovered_superclasses` + `discovered_includes`, capped by `ANCESTRY_CAP`), written receiver path, `within:`-scoped `self` path, and transitive `on_result:` producer class. Bundled-plugin `effect_ancestry:` claims extend chains past gem boundaries (walked after project superclasses; unbundled claims warn and are refused).

| Contributor | Taint | Reading |
| --- | --- | --- |
| first-party bundled plugin, `discharge: true` | none | accepted contract (ADR-103 WD6); bounds `dynamic-receiver`, `unresolved-self-call`, and receiver-mutation ownership (unless explicit `taint:` is set) |
| anyone else | `plugin-attribution` | declared claim, same as `effects.attribution:` |

#### Callee rules (`Effects::CalleeRule`)

- **Call-site `callee:` (#1048, #1065):** closed `case` dispatch reading argument literals, `owner_class:`, and `method_name:`. Produces an edge with `taint_if_unresolved` (propagator seeds taint only if all candidates fail) and optional `callee_fallbacks:` (`FileCollection::Edge#fallback_selectors`, tried in order, taking first non-empty target and stopping at `Analysis::TemplateUnits#declined_unit_keys`; `schema:5`). Returns `nil` -> site tainted as before.
- **`CalleeRule::UNIT_RULES` (`UnitScan#apply_unit_callees`):** emits an edge-only (no label/taint) implicit-render link when: (1) owner reaches receiver; (2) no `responds:` row fired at branching depth 0 (`If`/`Unless`/`Case`/loops/`And`/`Or`/`Rescue` clause/`BlockNode`/`LambdaNode`, exempting `respond_to`/`respond_with` wrapper block); (3) unit is public (`Effects::Visibility.non_public_names`, subtracting `public :foo`); (4) unit is neither nested `def` nor singleton.

#### Edges (`Effects::FrameworkUnits`)

| Strategy | Synthesised on matching project class |
| --- | --- |
| `:activerecord_callbacks` | `Klass#save`/`save!`/`update`/`touch`/`.create`/`.create!` edged to callbacks; `Klass#destroy` to destroy callbacks; `Klass#valid?` to validations; `uniqueness: true` adds `io.db.read` (skipped if no callbacks/uniqueness) |
| `:perform_now` | `Klass.perform_now` edged to `Klass#perform` (`:perform_later` only when `queue_adapter = :inline`) |
| `:mailer_body` | `Klass.<action>` edged to `Klass#<action>` per instance method |

Synthesised units enrich with matching plugin `class_row` attributions (skipping `narrow:`). If the class defines the selector without reaching `super` (`UnitScan#delegates_upward?` is false), the framework claim is dropped for that selector.

#### Entry-point presets

`effect_entry_points:` registers `effects.snapshot.reach:` presets in `Effects::EntryPoints` (`Configuration` validates shape; `Snapshot.expand_reach` checks existence).

### Config attribution (`effects.attribution:`)

Consulted in `UnitScan` beside the catalogue (never claims the call): adds `:attribution` bundles to `Summary#declared_bundles` and `plugin-attribution` taint. Built once per run and passed via `Collector.collect_for(path, attribution:)`.

### Where the check runs

`Runner::EffectEnvelopePass` runs in `#run_analysis` **outside** `#compute_run_diagnostics` (ADR-103 WD12: recomputed every run, never stored in `analysis.run-diagnostics` which excludes `effects:` from its key). Skips discovery tables when no envelopes exist; filters per file via `CheckRules.filter_suppressed` before `apply_severity_profile`.

## The snapshot document

### Layout

Hand-written in a **JSON-compatible YAML subset** (string keys, JSON scalars, flow sequences, no anchors/tags/timestamps). Fields per row: `effects:` (proven), `declared:` (surviving `≤` lane), `exhaustive:` (omitted when `true`), `unresolved:` (taint-cause **count** in schema 2, #434; schema-1 cause arrays still load as their length).

### Direct and reach

| Table | Summary | Membership |
| --- | --- | --- |
| `methods:` | **direct** (body, block literals, catalogued/attributed callees) | every collected unit |
| `reach:` | **transitive** closure | units in files matching `effects.snapshot.reach:` globs (`File::FNM_PATHNAME`) or registered `EntryPoints` presets |

### Omission

`--full` writes all rows. Otherwise a row is omitted when: (1) `trivial?` (exhaustive, empty proven, empty rendered declared); (2) taint-only (no labels in either lane); or (3) every direct origin is a synthesised default (`construct:attr-writer`).

### Header and determinism

Header carries `schema`, `rigor`, `vocabulary`, and `config_digest` (SHA-256 of canonicalised `effects:` block, excluding `effects.lsp`). Any header mismatch is a **regeneration event**. Output is sorted and deterministic across runs and pool vs sequential.

### Judgment

`Effects::SnapshotDiff` applies `effects.tolerated:` and gates:

- **Events:** `label-added`/`removed`, `declared-added`/`removed`, `materialised` (declared → proven), `exhaustive-lost`/`gained`, `symbol-added`/`removed`, `regeneration`, `missing-snapshot`. Non-exhaustive current-side removals are hedged.
- **Gates:** `symmetric` (default) fails on any event; `additions` fails on `symbol-added`, `label-added`, `declared-added`, `exhaustive-lost`, `regeneration`, `missing-snapshot`. Tolerated events (per-origin for additions when `undischarged_index` is present) pass unless `--strict-tolerated`; `--no-tolerated-effects` disables tolerance.
- **`rigor effects explain`:** `Rigor::Effects::PathFinder` shortest-path BFS over `EffectTable::Entry#edges`.

### Positions on a drift row

File comes from `Runner#effect_sources`; line is lazily parsed on drift files only via `Effects::DefinitionLines` (`--format json` emits `sources: [{path, line}]`). Line is omitted for synthesised accessors, unspellable constant nestings, unparseable files, and `symbol-removed` rows.

## Failure isolation

| Level | On exception |
| --- | --- |
| unit scan | unit recorded non-exhaustive with `collector-error`; siblings unaffected |
| file scan | file contributes empty collection marked `failed?`; other files unaffected |
| propagation | table is empty |

## Caching

One cache, two independent identities (`effects:` is absent from `Configuration#to_h`, ADR-103 WD13):

- **Diagnostics identity:** standard key; collection off/on is interchangeable.
- **Effects identity (`Rigor::Effects::Identity.digest` / `.descriptor`):** diagnostics identity + `schema:5` + `Registry#vocabulary_version` + `Catalog#identity` + `effects:` digest (`Snapshot.config_digest`) + `PluginFacts#digest`.

| Store | Slot | Keyed by |
| --- | --- | --- |
| ADR-45 whole-run cache | `analysis.run-effects-table` (propagated table, sources, superclasses; omitted if fail-soft empty) | `Effects::Identity.descriptor` |
| ADR-45 whole-run cache | `analysis.run-effects` (per-file `FileCollection`s, lazy via `Runner#effect_collections_by_path`) | `Effects::Identity.descriptor` |
| ADR-46 incremental snapshot | `Payload#effect_collections` + `Payload#effects_identity` (`SCHEMA` 12) | global fingerprint, then identity check |

### Boot-slim probes and incremental rechecks

- **ADR-87 `rigor check` probe:** declines the whole run whenever `effects:` policy lists or `ANNOTATION_HINT` matches in signature trees could produce `effect.envelope-exceeded`, `effect.liskov-widened`, or `effect.unknown-label` (#428).
- **ADR-104 `Analysis::EffectsCacheProbe`:** `rigor effects` and snapshot verbs serve directly from `analysis.run-effects-table` without loading the engine (`PluginFacts#digest` is computable before `#prepare`).
- **`--incremental`:** `effects_identity` is plugin-blind (`IncrementalSession#current_effects_identity`); `effect_plugin_digest` is checked after plugins load and triggers `rebaseline_recheck` on mismatch. Rechecks pass `served_effect_collections:` to `Runner` so the fixpoint and `EffectEnvelopePass` judge the whole project (#1898).
- **`BleedingEdge` features:** fork the effects identity with their id in the analysis-cache key.

## Parallelism

Collecting runs pin to the `fork` backend when available (marshalling `FileCollection` side tables back with diagnostics) and fall back to sequential `analyze_file` otherwise.
