# Effect summaries — collection and propagation

Status: **Draft.** This document specifies how Rigor *produces* effect summaries: when collection runs, what the collector may and may not observe, how a file's contribution is shaped and merged, how the whole-project closure is computed, and what happens when any of it fails. The label language it produces values in — the grammar, subsumption, the registry, the lanes and the taint-cause enum — is normative in [`docs/type-specification/effect-labels.md`](../type-specification/effect-labels.md) and binds whenever a description here would conflict with it. The rationale is [ADR-103](../adr/103-effect-labels.md); the research is [`docs/design/20260816-effect-labels.md`](../design/20260816-effect-labels.md).

"Effect label", "effect summary" and "effect envelope" are trapped compounds ([`CONTEXT.md`](../../CONTEXT.md)). Bare "effect" still names `Rigor::FlowContribution`'s flow-effect bundle.

## The discriminating property

Collection is **observational**. It records decisions the typer makes anyway and MUST NOT ask it to make more. Concretely, the collector MUST NOT:

- trigger an on-demand method walk that would not otherwise run;
- resolve a call the dispatcher declined;
- mutate a `Scope`, or write anything a later `type_of` could read back.

This is what makes the two settings of the switch interchangeable for `rigor check`: a per-file diagnostics result computed with collection on is valid with it off, and vice versa. The gate is a **byte-identical diagnostic stream** with the feature present and collection off, and again with collection on.

## Activation

Collection runs unless the loaded configuration writes `effects: false` — **presence, not truthiness**, with an absent key reading as `effects: {}` since v0.5.0 ([ADR-103](../adr/103-effect-labels.md) WD15, WD18; `Configuration::DEFAULTS["effects"]` is `{}`, and the loader records whether the file wrote the key so `Configuration#effects_written?` can tell the default from a written block). `effects: {}` and a bare `effects:` key both enable it. `rigor lsp` analyses with `Configuration#for_editor`, which turns collection off unless the block writes `lsp: true`. `rigor effects` enables it for its own run even under `effects: false`, by applying an implicit empty block (`Configuration#with_effects_enabled`).

Nothing but the configuration decides. In particular an `%a{rigor:v1:effect …}` or `%a{pure}` annotation in a project's RBS MUST NOT turn collection on under `effects: false`: an annotation must not create a project-wide cost cliff.

`Runner`, `WorkerSession` and `PoolCoordinator` each derive activation from the configuration they already hold, so no flag can drift between a worker and its parent.

### Cost when off

The recorder follows the `Analysis::DependencyRecorder` shape: a module-level activation count, so `Effects::Collector.active?` is a plain integer read rather than a `Thread.current` lookup, and a per-thread accumulator that isolates the recording itself.

There are three recording sites, and only one of them is on the per-dispatch hot path:

| Site | What it records | Guard |
| --- | --- | --- |
| `ExpressionTyper#call_type_for`, after the receiver type is computed | the receiver's class projection, whether it was `Dynamic`, and the `DynamicOrigin` cause behind it | `Collector.active?` — the integer read |
| `ExpressionTyper#unresolved_call_result` | that every dispatch tier declined | `Collector.active?` |
| `Runner#analyze_file_body` / `WorkerSession#analyze_body`, after a successful parse | the file's AST root | inside the recorder — a per-file site, where one `Thread.current` read is already nothing |

## Identity

Effect units are keyed by the existing symbol tables:

| Unit | Key |
| --- | --- |
| instance method | `Class#method` |
| singleton method (`def self.x`, a `def` in `class << self`, and the other shapes in § Which side a definition lands on) | `Class.method` |
| `def` outside any class body | `<toplevel>#method` (`ScopeIndexer::TOP_LEVEL_DEF_KEY`) |
| `define_method(:literal) { … }` | `Class#literal`, or `Class.literal` where `self` is the singleton class; the block as its body |
| `attr_reader` / `attr_accessor` reader | `Class#name`, synthesised ∅ (`Class.name` where `self` is the singleton class) |
| `attr_writer` / `attr_accessor` writer | `Class#name=`, synthesised `writes-this` (`Class.name=` and `writes-global` where `self` is the singleton class, since it writes the class object's ivar) |
| a **template unit** (#392) | `view:<logical_name>` — the whole compiled file as one unit |

Reopenings **union**: every `def` of one key, in any file, joins into one summary. Runtime last-wins is unknowable at analysis time, so the union is the sound reading.

### Which side a definition lands on

A unit is keyed on the side Ruby defines the method on. It also carries a second bit: whether its body runs on a class. That is the singleton bit § Origins and § Ownership read. For every unit the scanner keys, the two agree: a method of the singleton class runs on the class, and a method of the class runs on an instance. `Effects::DefinitionContext` computes them from two facts that Ruby keeps apart:

- A receiver-less `def` lands on the **default definee**. That is the class the lexically enclosing body opened, or its singleton class inside `class << self`. A method body does not move it, and neither does an ordinary block. So `def inner` inside `def self.outer` defines `Class#inner`, and inside a `def` in `class << self` it defines `Class.inner`.
- `define_method` and `attr_*` are calls on **`self`**. They define instance methods of whatever module `self` is. A `define_method` inside `def self.setup`, where `self` is the class, defines `Class#x`, and one inside `class << self`, where `self` is the singleton class, defines `Class.x`. A `define_method` block keeps the default definee it closed over. The scanner synthesises `attr_*` only where a class body calls it, on the side a `define_method` there would take.

A nested unit's side is read from the context at its definition, never from the enclosing unit's bit. `def self.outer` runs on the class, but a `def` nested in it defines an instance method.

Only syntax that names the new `self` moves either fact. That is `class << self` on the class, and a block given to `class_eval`, `instance_eval` or one of their aliases (`class_exec`, `module_eval`, `module_exec`, `instance_exec`) whose receiver is `self`, spelled or implicit, or `singleton_class`. `class_eval` makes its receiver both `self` and the definee. `instance_eval` makes its receiver `self` and the receiver's singleton class the definee. So a `def` inside `instance_eval` in a class body is `Class.x` while a `define_method` there is `Class#x`, and inside `singleton_class.instance_eval` a `define_method` or `attr_*` is `Class.x`. These are the rules [`macro-substrate.md`](macro-substrate.md) states for `ScopeIndexer`'s tables. Those tables record fewer of these shapes (no nested `def`, for one), and where they record a shape they put it on the same side.

Where the syntax does not say which class or object a definition lands on, the definition is **not a unit**:

- the block of `Class.new`, `Module.new`, `Struct.new` or `Data.define`, which defines into a class or module the call creates;
- an eval on any other receiver (`Other.class_eval { def x }`, `base.class_eval`, `obj.instance_eval`), and `class << expr` for any `expr` but `self` on the class;
- a `def obj.x` whose receiver is neither `self` nor a constant (a `def Const.x` is keyed on the enclosing class, as it always was);
- a method on one object: `def self.x`, `class << self` or `instance_eval` in an instance method, and `def self.x` or `class << self` at the top level, where `self` is `main`;
- a `def` whose definee is the singleton class's own singleton class: `def self.x` inside `class << self`, and a `def` in `instance_eval` on the singleton class;
- a `define_method` or `attr_*` where `self` is not a class. In an instance method that raises unless the object is a module; at the top level `define_method` defines a public method of `Object`, which the scanner does not key.

The list over-drops a few spellings that do name the class: `W.class_eval { … }` and `class << W` inside `class W` itself, and `self.class.class_eval { … }` in an instance method. The scanner does not resolve a constant against the enclosing class, so it reads them as any other receiver. Dropping a unit never adds a label; its callers lose the edge, as for any other unresolved call.

Whatever is nested inside such a definition or block is unplaced too, except a `class` or `module` body, which starts afresh: `class Inner` inside a `Class.new` block in `class Host` opens `Host::Inner`, as Ruby's lexical scope does, and is keyed there. The enclosing method still stops at the definition, and the definition's body belongs to no summary; an edge to it is dropped like any other unresolved ordinary edge (§ Propagation). Filing it under the enclosing class instead would join it to that class's real method of the same name, and put its effects on that method's callers. That is the common case, not a coincidence, because a `Class.new(self)` subclass overrides its parent's methods by design.

A `define_method` with a literal name is a discovery extension made in the effects scanner, not in `ScopeIndexer`: the def-node tables skip it, and nothing outside effects needs it yet.

A `view:` key is deliberately **not** a `MethodKey` shape — because a template has no owner class and no selector, and spelling one would put a method in the snapshot that no call site can name. The scanner takes the file's whole body as that one unit rather than minting one per `def` (`Scanner#scan_template_unit`), resolving the unit's implicit-self calls against the plugin's declared `self_type:`; `Runner#effect_sources` traces the key back to the template file the user wrote.

`MethodKey.split` cannot be used to test for one, and #393 found out the hard way: the format segment gives the key a dot, so `MethodKey.owner("view:users/show.html")` answers `"view:users/show"` — a class name no run ever produced. Anything grouping keys by their **envelope-bearing owner** asks `MethodKey.envelope_owner` instead, which answers the unit key itself for a template unit, so a `view:` key is an `effects.envelopes:` subject in its own right. A `match:` entry selects it through the file `Runner#effect_sources` already recorded, and `EffectEnvelopePass` positions the finding at that template rather than at the configuration file (a view has no `def` for `EnvelopeCheck::Positions` to find). A `namespace:` entry never selects one, which is right — a view is not in a constant namespace. The seam is specified in [`macro-substrate.md`](macro-substrate.md) § Template units, including its cache identity and the bound that template units are re-analysed on every run rather than participating in `--incremental` dependents.

## What a unit's scan records

The scan walks one method body. Two rules shape it:

- **Containment.** A block literal's origins always join the enclosing method's summary — whether the callee invokes the block now, later, or never — because an envelope is a contract about the method's *code*. The walk therefore descends into block literals and stops only at a nested `def` or at a `define_method` with a literal name, each of which is a unit of its own.
- **Observation.** Everything the scan knows about a receiver is what the typer recorded at that call node.

Besides the origin bundles, the ancestry and the taints, the scan records one further bit per unit, the **unclaimed** bit (#391). A call site is *claimed* when the catalogue, a plugin row or an imported envelope says what the callee does; a site none of them bounded is unclaimed. Because whether an unclaimed site matters depends on resolution the file cannot perform, the bit travels on the `Edge` (`FileCollection::Edge#unclaimed`) and the unit is marked directly only where there is no receiver class to key an edge on. It is **not a taint**: it does not enter `causes`, it does not move the exhaustiveness bit, and it is read by `rigor sig-gen`'s annotation emission and by nothing else — not the report, not the snapshot, not any diagnostic, not `Summary#trivial?`. See [`effect-labels.md`](../type-specification/effect-labels.md) § Emission for why emission alone needs it.

### Origins

Each bundle of labels is keyed by an **origin**: the pair of what coloured it and which source did the colouring — `:catalogue` or `:construct` in the proven lane, `:attribution` or `:envelope` in the declared one. Origins are **line-free**, so a summary is stable under a line move and a snapshot diff shows a change of behaviour rather than of formatting. Call sites are kept per run for the report only, never in the summary.

Language constructs, by origin name:

| Construct | Origin | Labels |
| --- | --- | --- |
| `` `cmd` ``, `%x(cmd)` | `xstring` | `io.process` |
| `$g` read, except the frame-local `$~` and `$_`, and `$!` and `$@` (§ The special variables) | `gvar-read` | `reads-global` |
| `$g = …`, its operator forms, and `$g` as a multiple-assignment, `for` or `rescue =>` target, except the frame-local `$~` and `$_` outside a `define_method` body (§ The special variables) | `gvar-write` | `writes-global` |
| `@@cv` read | `cvar-read` | `reads-global` |
| `@@cv` write | `cvar-write` | `writes-global` |
| `@iv` write in a body that runs on an instance (§ Which side a definition lands on) | `ivar-write` | `writes-this` |
| the same write in the memo shape, when every write to that `@iv` in the method has it (`Effects::MemoShape`: `@iv ||= …`, `@iv = … unless @iv` / `unless defined?(@iv)`, `return @iv if @iv` then `@iv = …` in the same statement list; a statement, not a parenthesised operand or a value; never a literal `true` / `false` / `nil`; an `instance_variable_set(:@iv, …)` counts as a write; ADR-103 WD20) | `ivar-write` | `writes-this.memo` |
| `@iv` write in a body that runs on a class | `ivar-write` | `writes-global` |
| `alias` / `undef` in a body | `alias` / `undef` | `writes-global` |
| `define_method` in a body | `define-method` | `writes-global` |
| a mutating call, by receiver ownership | `receiver-mutation` | `writes-this` / `writes-args` / `writes-global`, or none for a frame-owned receiver |
| an `attr_writer`'s synthesised body | `attr-writer` | `writes-this` (`writes-global` where `self` is the singleton class) |

Catalogued origins are keyed by the callee key the row matched (`catalogue:Kernel#puts`, `catalogue:Time.now`).

### The special variables

Not every `$` name is global state ([#1363](https://github.com/rigortype/rigor/issues/1363)); [`global-variables.md`](../type-specification/global-variables.md#special-variable-slots) states where each one lives, and [`control-flow-analysis.md`](../type-specification/control-flow-analysis.md) how each is bound.

- `$~` and `$_` are **frame-local** (§ Regexp match-predicate narrowing, § Last-line (`$_`) narrowing there). Ruby keeps them in the special-variable slot of the method, class, module or file body that runs them. The blocks that body creates reach the same slot, except the root block of a `Thread.new`, `Fiber.new` or `Ractor.new`, which has a slot of its own. A call into a method defined with `def` has its own slot too. A read of one is not `reads-global`. A write in any form (`$_ = line`, `$~ = nil`, `$_ ||= …`, `$_, rest = …`, `for $_ in …`, `rescue => $_`) binds only that slot, so it earns no label, as a local-variable write earns none. The exception is a `define_method` body (below). The rest of the match family (`$&`, `` $` ``, `$'`, `$+`, `$1`…) are back- and numbered-reference nodes that the scan does not colour, and none of them can be assigned.
- `$!` and `$@`, the exception being rescued and its backtrace, are **not frame-local** (§ Rescue and subprocess globals there). A read of `$!` reaches the dynamically enclosing rescue clause, whichever frame runs it. That may be a caller's, or a callee's that yields to a block written in this body: in `with_rescue { $! }` the block reads the exception `with_rescue` rescued. So `$!` is an implicit argument of the running call rather than program state, and a read of it is not `reads-global`. A read of `$@` reads that exception's backtrace as `e.backtrace` would, and a read of an object's state is never labelled. A write is the other side of that asymmetry: `$@ = bt` changes the exception object, and the rescuing frame observes the change (`rescue => e` there sees the new backtrace), so the write stays `writes-global`. Ruby refuses a write to `$!` (`NameError`).
- `$?`, the status of the last child process the thread waited for, is **thread-local**, and a subprocess that a callee runs sets it for the caller. A read of it stays `reads-global`.

A `define_method` block runs on the slot of the body that calls `define_method`, not on a slot of its own. Two methods that one class body defines that way share one `$_` and one `$~`: after `define_method(:set) { |v| $_ = v }` and `define_method(:get) { $_ }`, a `set("shared")` makes `get` answer `"shared"`. A write to `$~` or `$_` in a `define_method` unit's body therefore stays `gvar-write` / `writes-global`, in every form above. The scan carries this as a bit on the unit (`UnitScan`'s `shared_slot:`), set for a literal-named `define_method` in a class body and for one that a method body runs. A `def` nested in either still has a slot of its own. A read in such a body is still not `reads-global`: most such reads are of a match the same body just ran, and the scan cannot tell that from a sibling's write.

### Ownership

A mutating call is claimed only when the selector settles it: `[]=` and an attribute writer on any receiver, and the per-class mutator sets (`MutationWidening::ARRAY_MUTATORS` / `MutationClassifier::HASH_MUTATORS` / `StringMutation::MUTATORS` / `SetMutation::MUTATORS`) when the typer named the receiver's class. `<<` on an unnamed class is deliberately **not** claimed — it is `Integer`'s bit shift and `IO`'s write as readily as `Array`'s append.

The Hash set is the one union the effect side keeps. The widening splits Hash mutators by what they change about a `HashShape`: `MutationWidening::HASH_MUTATORS` changes the pair set, and `HashLookupMutation::MUTATORS` (`compare_by_identity`, `default=`, `default_proc=`) changes what a read of the pairs answers. Either is a write to the receiver, and the classifier asks only that, so it reads both tables. It adds `rehash`, which is in neither because it changes no read a shape can state, but which rebuilds the receiver's table in place. `@h.compare_by_identity` is therefore `writes-this`, and the predicate `@h.compare_by_identity?` is nothing. The set is exactly the public `Hash` methods that raise `FrozenError` on a frozen receiver, and a spec holds it there.

The label then follows the receiver's ownership, which is a syntactic question:

| Receiver | Label |
| --- | --- |
| `self`, an `@ivar`, or an implicit receiver | `writes-this` (`writes-global` in singleton context) |
| a `@@cvar` | `writes-global` |
| a parameter | `writes-args` |
| a local whose every assignment allocates and which never escapes the body | **no label** — the receiver is frame-owned |
| an allocation itself (`{}.compare_by_identity`, `[].push(x)`, `Hash.new.rehash`) | **no label** — the receiver is frame-owned |
| anything else | **nothing** — the `unknown-ownership` taint |

A local is frame-owned only when it is freshly allocated (`[]`, `{}`, `""`, `+""`, `.new` on a class object as below, `.dup`, `.clone`, a lambda) and never escapes. The escape analysis is flow-insensitive and whole-body: a local that escapes anywhere disqualifies, even after the mutation. That is strictly more conservative than "escaped before the mutating call", which is the direction the false-positive budget runs ([ADR-5](../adr/5-robustness-principle.md)).

A receiver that is itself one of those allocations (`{}.compare_by_identity`, `raw.dup.force_encoding(e)`) is frame-owned with no escape analysis: each evaluation allocates a new object, and a core mutator hands its receiver to no other code, so nothing can observe the object change. Without this, `@refs = {}.compare_by_identity` read as `unknown-ownership`, and so did every method that built an identity hash, with the taint reaching each constructor caller through `.new`.

`new` witnesses an allocation only on a receiver the author wrote as a class object: a constant path (`Foo.new`, `Foo::Bar.new`), a `class` call (`self.class.new`, `other.class.new`), or `self`, explicit or implicit, in a body that runs on a class (`LocalOwnership.constructor?`). On any other receiver it may be a method that only shares the name. An ActiveRecord association's `new` builds a record into the association's own target, so `user.posts.new.title = "x"` changes an object the caller reaches through `user`; the gem's `new` gives no edge that would carry that to the caller, so the write could read as frame-owned, unlabelled, exhaustive and trivial. `self` in an instance method is the same receiver spelt differently, because an association extension's `new` is the association's. Each is `unknown-ownership` instead, in both the receiver form and the local form (`post = user.posts.new`). The price is a class the spelling does not show: one held in a variable (`klass.new`), returned by a call (`formatter_for(x).new`, `Class.new(Base).new`), chosen by an expression (`(cond ? A : B).new`), or `self` in a method that runs on a class although it is an instance method of a module. That module is extended onto the class at run time (`module ClassMethods` with `base.extend`, ActiveSupport's `class_methods do`), and the syntax of the method does not say onto which class. A method whose only write is to such an object is no longer trivial, and `sig-gen` withholds the `%a{pure}` it used to emit for it. Across the survey corpus the narrowing moved 5 of 45,437 units, every one already non-exhaustive for another reason, and changed no unit's exhaustiveness. It cannot change a finding in either direction: a taint never produces one, and a frame-owned write carries no label for an envelope to reject. What it corrects is the proven lane that `rigor effects --pure`, the report's trivial reading and the snapshot's omission rule read. `sig-gen` reads that lane too, but its unclaimed-callee gate already withheld `%a{pure}` from the association case unless that `new` carries a bound of its own. With rigor-activerecord loaded it does carry one, and the bound is `writes-this`, not `%a{pure}`: the plugin types an association reader as `Relation`, and the proxy it returns builds into the association's target. So the `new` call adds a declared `writes-this` that withholds the annotation as well. `dup` and `clone` stay allocating on any receiver ([ADR-76](../adr/76-effect-modeling-freeze-dup-shape-preservation.md)).

The receiver form rests on the same allocation witness as the local rule, and shares its remaining holes. A class's `new` can still return an object something else holds (a caching `def self.new`), an `initialize` can publish `self` (`@@all << self`), an object can override `class` to answer something that is not a class, and a project `dup` can return `self`. The singleton gate reads the bit the unit's body is scanned with (§ Which side a definition lands on), and there is one bit per unit. Two places are left where that bit says a class and Ruby's `self` is not one. The first is a block inside the body that rebinds `self`: it keeps the unit's bit, so in a singleton method `posts.instance_exec { new }` reads the proxy's `new` as the class's. The second is a `def Const.x` whose constant holds a plain object (`def EMPTY.next_node`), which is keyed and scanned as a singleton method of the enclosing class. (The price listed above is the opposite direction, a bit that says an instance where `self` is a class, and never proves a label it should not.) Where that method is the project's own, its summary still reaches the caller through its edge (`writes-this`, `writes-global`), so the caller is not trivial on the strength of the frame-owned reading alone; a gem's method gives no such edge.

An unprovable ownership MUST taint rather than produce a proven write label or the frame-owned reading.

### `super`

A `super` is a dispatch and contributes an **edge**, in every shape it takes — bare, `super()`, `super(args)`, and each of those inside a block or a rescue, both of which the containment walk descends into. The edge is the one thing the syntax settles about it: the enclosing unit's own class and selector, marked `super_call:`. Which definition sits above that class is a whole-project question, so it is resolved in § Propagation like any other edge and, unlike any other edge, taints when nothing answers.

`UnitScan#delegates_upward?` reads the same node for an unrelated question — whether a class that wrote a body for a selector has *replaced* the framework's implementation or wrapped it (§ Framework units) — and the two must not be conflated: that bit is about the class, the edge is about what the parent does.

### The receiver's class projection

The tracer records one receiver class per call site, projected from the type the typer computed: a `Nominal` / `Singleton` names itself, a `Tuple` is an `Array`, a `HashShape` a `Hash`, a `Constant` its value's class, and a `Dynamic` whatever its static facet projects to. A type that projects to nothing costs an edge; it never produces a wrong one.

A **union** projects to a class exactly when its non-`nil` arms all project to the same one. This is not a corner: [ADR-58](../adr/58-ivar-field-typing.md) contributes a declaration-sourced `nil` to every instance variable `initialize` does not write, so *every cross-method instance-variable read is a union*, as is every `find_by`-shaped return read through `&.`. Whether the `nil` arm means the call happens at all is `possible-nil-receiver`'s question and says nothing about what the call does when it does happen, which is the only question here.

Arms that disagree project to nothing, because the record has room for one receiver class and answering with either arm would state an effect no single execution need perform. Arms that *cannot be named* — a union carrying a `Dynamic` — are the same knowledge as a bare `Dynamic` receiver in a different shape, and MUST taint accordingly: a summary whose receiver was admittedly unknown may not read exhaustive.

### Taints

| Cause | When the tracer records it |
| --- | --- |
| `dynamic-receiver` | the typer's receiver type was `Dynamic`, **or a union one of whose arms is** (§ The receiver's class projection), and no envelope bounds the class its static facet named (§ The declared lane at call sites); the detail is the `DynamicOrigin` cause name, when one was recorded |
| `dynamic-send` | `send` / `public_send` / `__send__` with a non-literal selector (a literal one is an ordinary edge) |
| `opaque-callable` | `.call` on a receiver that is neither a lambda literal nor the unit's own block parameter and whose class is unknown or `Proc` / `Method`; or a `&expr` block argument that is neither a symbol nor the unit's block parameter |
| `unresolved-self-call` | an implicit-self call for which **every** dispatch tier declined, and whose selector the unit's own class carries no envelope for; the detail is the selector |
| `unresolved-super` | a `super` whose target the project's own ancestry does not define; the detail is the selector. Recorded by the **propagator**, not the tracer — only the merged ancestry can answer it (§ Propagation) |
| `unknown-ownership` | a mutating call whose receiver ownership is not classifiable |
| `collector-error` | the scan of that unit raised |

`plugin-attribution` and `template-not-analysed` are recorded by the **plugin stratum** (§ The plugin stratum): the first at any non-discharging row's site, the second by a row that carries `taint:` — at the site when its `callee:` rule declined, and by the propagator when the rule's edge resolved to nothing. `method-missing` and `budget` are in the enum and have no producer.

Taint never produces a finding. A non-exhaustive summary reads "these effects, and possibly more".

### Known bounds of this slice

- An implicit-self call the dispatcher resolves optimistically through the user-class ancestor fallback does **not** taint, even when the project defines no such method. That shape is exactly what `call.self-undefined-method` covers, and it is off by default on false-positive grounds ([ADR-24](../adr/24-self-method-call-resolution.md) slice 4).
- An uncatalogued call on a receiver whose class the catalogue does not list contributes nothing and does not taint. A class the catalogue *does* list answers its posture — see § The catalogue below.
- Class bodies are not effect units. Their statements run at load time, which is a unit of its own that no slice models yet.

## The catalogue

`Rigor::Effects::Catalog` loads `data/effects/core.yml` — a hand-audited table of core and stdlib classes, memoised per process and inherited as-is across the fork pool. A missing or unreadable file degrades to an empty catalogue (fail-open, matching `Registry.load_file`); a file that is present but malformed raises, because that is a packaging bug rather than a choice.

**Rows are upper bounds.** An argument-blind row on a world-facing class MUST be the parent label: `IO#write` is `io`, not `io.files.write`, because the channel is a socket as readily as a file. Precision returns only where the call's own arguments prove it.

Every row carries a one-line `why:`, and the loader rejects one that does not. The justification is the audit record: this file is data, and the reasoning that put a label on a row lives beside the row rather than in a commit message.

A row MAY be the empty label set, which is not the same as having no row: an explicit ∅ says the catalogue knows the call and knows it contributes nothing, which is what stops `Thread.new` from reading as unresolved while its block joins the enclosing method by containment.

### Postures

Ruby's core surface is far larger than any catalogue will finish, so a class carries a **posture** — what an uncatalogued method of it contributes — named from the file's own `defaults:` table. Three tiers matter:

| Class | Reading of an uncatalogued method |
| --- | --- |
| listed, `posture: value` | ∅ |
| listed, any world-facing posture (`world` → `io`, and the narrower `fs` / `net` / `http` / `ipc` / `process` / `signal` / `global` / `env` / `nondet` / the three standard streams; `global` reads as `[reads-global, writes-global]`, `env` as `[reads-global.env, writes-global.env]` and `nondet` as `[nondeterministic]`) | that posture's labels |
| **not listed at all** | nothing, and no taint — the reading for every project and gem class |

The posture set is wider than "value ∅ / world `io`" because `io` is not an upper bound of `nondeterministic.random`: a class whose unlisted methods are non-deterministic gets a `nondet` posture (`nondeterministic`) rather than a wrong `io` one. A class with a genuinely mixed surface (`Time`, `Pathname`, `Random`, `Logger`) is `value` with its world-facing rows spelt out, because a blanket `io` over its path algebra and accessors would be a wrong label, and a wrong label is worse than a missing one ([ADR-5](../adr/5-robustness-principle.md)).

Two refinements keep a posture from putting a **wrong** label on an ordinary call:

- a **universal selector list** — the `Object`-level names that exist on every receiver and touch nothing (`class`, `respond_to?`, `frozen?`, `inspect`, `to_s`, `hash`, `tap`, …) — is consulted after a class's own rows and before its posture, so `socket.class` is ∅ rather than `io.network`. A class's own row still wins over the list.
- a class MAY carry `singleton_posture:` when its two sides differ. `Kernel` is the case: its instance side is the process boundary, but `Kernel.x` is the `module_function` copy and what is actually called that way is the pure conversion family (`Kernel.Float`), so its singleton side is `value`.

A posture MUST NOT answer in three places, each of which would swallow a more specific reading the tracer already had:

- an **implicit-self** (or `self.`) call. Every unqualified call in a project body spells `Kernel#name`, so the `world` default would colour the whole world.
- a **`Dynamic` receiver** *whose class the syntax did not name*. The class the typer projected to is a guess there, and `dynamic-receiver` is the truthful answer. A **constant path** is not a guess — the receiver of `Net::IMAP.new` is that constant, exactly — so the posture answers and the site discharges like any other catalogue claim ([#463](https://github.com/rigortype/rigor/issues/463)). `UnitScan#catalog_target` already trusted the written constant for the row lookup; the two disagreeing made the catalogue's reach a function of whether the bundled rbs happens to ship a signature for the class, which is why `Net::HTTP.get` proved `io.network.http`, `Net::IMAP.new` proved nothing, and the `Net::FTP` row had never once fired.
- **`send` / `public_send` / `__send__` / `call`**, whose own taints (`dynamic-send`, `opaque-callable`) are the more specific reading of the same site. An explicit ROW still wins, so `Fiddle::Function#call` is `ffi`.

### Rows, postures and the project edge

A **row** is authoritative about what its call does; `mutates: receiver` is how it asks for the ownership judgment (§ Ownership) on top. So `ENV["k"] = v` is `writes-global.env` and deliberately not a receiver mutation, while `Time#localtime` is both. A **posture** states nothing about the selector, so the uncatalogued path's own mutation rule applies to it unchanged.

Two claimed shapes still contribute their **project edge**, and the summary is then the union of the catalogue's reading and the project definition's:

- an implicit-self call, because an unqualified name resolves against self's ancestry first and a project method of the same name wins at run time. `Kernel#format` is a real row and Redmine's `CustomField#format` is a real method; only the union reads both.
- a posture answer, because a core class the project reopens must still propagate its override's summary.

An edge that reaches no project definition is dropped by the propagator, so keeping one costs nothing and dropping one costs a callee.

### Mutator sets, by reference

A value class names `mutators: array | hash | string | set` and the loader resolves it to `MutationWidening::ARRAY_MUTATORS` / `MutationClassifier::HASH_MUTATORS` / `StringMutation::MUTATORS` / `SetMutation::MUTATORS` — the same sets `MutationClassifier` reads, so no mutator list is kept twice and a posture's answer cannot disagree with the classifier's (§ Ownership). The data file MUST NOT re-spell a selector list; a spec pins the agreement in both directions. Each of the four sets is a projection of the object-effects table (§ The object-effects table), the very object the table answers, and the table loads before the catalogue: the catalogue opens no file but its own (ADR-135 I11).

## The object-effects table

`Rigor::Effects::ObjectEffects` loads `data/effects/object_effects.yml` once, when it is required, and requires nothing of Rigor's: it is ADR-135 WD3's table of what a core method does to its receiver, what its result is, what it does with its arguments and when its block runs. It never opens `data/builtins` (ADR-103 WD3), and a missing or malformed file raises, because the seams' selector lists are defined from it.

**Rows.** One row per (owner, selector), the owner being the module that defines the method in CRuby; a class's rows are looked up through its `ancestry:`, nearest first, so `Array#tap` is `Kernel`'s row. The singleton side is a table of its own. A row's answer is the join over every form of the selector. Its facets and their values are listed in the data file's header; a facet a row does not state is unknown, and a selector with no row is not catalogued. `Enumerator::Lazy` has an ancestry through `Enumerator` and a row for every method it defines itself, so no eager row of the method it redefines (`Enumerator#with_index`, `Enumerable#map`) answers for a lazy receiver: a chaining method's row states `block: deferred` and nothing else, and a spec holds the row set equal to `Enumerator::Lazy.public_instance_methods(false)` (#3752).

**Projections.** Every legacy selector list of the mutation seams (the mutator, reader, element-reader, self-returner, keeper, non-escaping-block and opaque-sink constants of `lib/rigor/inference/` and `lib/rigor/effects/`) is defined as `ObjectEffects.projection(name)`, a named query of the file's `projections:`. An exact projection answers the selectors of its classes whose rows match its query, less its `except:` rows and with its `plus:` rows, each a disagreement between a legacy list and the rows with its reason; a group of a `groups` projection may union `sources:`, each a query of its own. A curated projection answers its `names:`, a list whose miss costs only precision, each name a row its query must hold for unless a `violations:` entry says why not. A projection MUST answer the value its constant held before 135-S1 (#3559) with the 135-S2 corrections applied: `spec/rigor/effects/object_effects_projections_spec.rb` pins each against `spec/fixtures/object_effects/legacy_constants.yml` and `spec/fixtures/object_effects/corrections.yml`, and a change that moves one is a behaviour change, recorded there with its issue and reason. A list that became a projection when it was written, rather than in 135-S1 (the language server's `InlayHintProvider::Collector::COPYING_CALLS`, #3493), is pinned there at the value it landed with, and so is `ClosureEscapeAnalyzer::LAZY_NON_ESCAPING` (`lazy_non_escaping`, #3752), the eager names of `enumerable_non_escaping` a lazy enumerator runs inside the call.

**The 135-S2 corrections (#3719).** 135-S1 recorded the places a legacy list disagreed with the rows; 135-S2 settles all but one by what CRuby does. `delete_at` is a nil remover (`NIL_REMOVERS`), and the removers that take out what equals their argument (`delete`, `delete?`) are a projection of their own (`ARGUMENT_REMOVERS`), read as taking a `nil` out only when the argument may be `nil`; `flatten!` is a value rewriter (`VALUE_REWRITING_MUTATORS`, neutral: `RewriteMutation.values_mode` already answers it); `Hash#default_proc=` keeps its argument (`UnmodelledUse::KEEPERS`, neutral); `Set#delete?` is type-preserving (`SelfSubstitute::TYPE_PRESERVING`, neutral). `CalleeWriteCensus::RECEIVER_RESULTS` reads a writer of Array, Hash, Set or String as left to its mutator table, which widens the receiver at the call, and Kernel's own self-returners whatever they write, so `extend` stays and `scrub!` goes. The construction readers whose blockless form answers an Enumerator holding the receiver (`index`, `find_index`, `map`, `select`, `filter`, `reject`, `sort_by`) are readers only with a literal block or a Symbol block argument (`ConstructionEscape::BLOCK_READERS`). `ClosureEscapeAnalyzer::ENUMERABLE_NON_ESCAPING` leaves out `tally`, which takes no block, and the `chunk` family, whose block runs once the Enumerator is consumed (#1311). The one left stays an `except:`: `Array#fill` is out of `RefinementMutation::EMPTY_PRESERVING`. Its own write never empties a non-empty Array, but its block, or an argument it converts with `to_int`, runs the program's code, which can (`a.fill { a.clear; 0 }` leaves `a` empty), and the witness has no reader of that code.

**Checking.** `spec/rigor/effects/object_effects_oracle_spec.rb` runs WD4's oracles over every row whose class `spec/support/object_effects_oracle.rb` has samples for (the four classes, the modules they include, and the Integer, Range and IO rows of the block lists): a frozen receiver refutes `reads`; a result `equal?` to the receiver, an argument, the block's value or a part refutes a row that omits it; a result the receiver is reachable from refutes one without `holds_self`; an argument reachable afterwards refutes `borrowed`; a block that ran only once its result was consumed refutes `immediate`, and one run with the receiver as `self` refutes a row silent on `rebinds_self`. An oracle refutes a row; none proves one, so every `reads`, `fresh`, `borrowed` and `immediate` claim names its `samples:`, and the spec checks the oracle's samples called the row. It also holds every curated name to its query, every recorded divergence to being real, and prints the public methods of Array, Hash, Set and String that have no row. `Enumerator::Lazy` is sampled there too.

`spec/rigor/inference/closure_escape_timing_oracle_spec.rb` is ADR-138 G3's timing oracle (`spec/support/closure_timing_oracle.rb`). Its rows are not the table's: they are every `(class, side, selector)` `ClosureEscapeAnalyzer.classify` answers `:non_escaping` for, asked of every public method of samples of each `NON_ESCAPING` key and of the class object, plus `MIXIN_NON_ESCAPING` on a class that only includes the module. Each is called under the interpreter with a counting block, and two things refute a row: the block ran after the call returned, once the result was drained; or the result or the receiver still reaches the block. It also pins the rows a core subclass instance refutes under its parent's key (a lazy enumerator typed `Enumerator`, which a declared `Enumerator` may hold; a core method declared to return an `Enumerator` no longer answers one on a receiver typed `Enumerator::Lazy`, #3800).

**What the table does not do yet.** One seam reads a row: `Inference::ChainReadStability.core_reader?` asks whether a selector's row has `receiver: [reads]` and nothing else, and who owns the row, to keep a method-chain fact across a core reader ([#3807](https://github.com/rigortype/rigor/issues/3807); [`inference-engine.md`](inference-engine.md)). Every other consumer reads a projection, which answers what its legacy list did. Voiding a row under a project definer (WD4, I7) and the uses a row decides (WD2) are later slices; I7's definer routes are rows of the soundness matrix (`spec/fixtures/oracle_rows/mut_soundness_matrix.yml`). A source ratchet (`spec/rigor/effects/object_effects_ratchet_spec.rb`, ADR-135 I3) pins every list in `lib/` that spells two or more of the table's selectors, so a new list outside the table fails.

### Argument-dependent narrowing

A row's `narrow:` names a handler in `Rigor::Effects::Narrowing`, which reads **the call's own argument literals and nothing else** (`path_resolution` also reads the literal argument of a `Pathname.new(...)` receiver, the one receiver shape whose path the source itself states). No dataflow: the scan is observational, and a narrowing that consulted inference would make the catalogue's answer a function of analysis quality rather than of the source in front of it. Every handler is total and degrades to the row's own `effects:` — its unnarrowed upper bound — rather than guessing.

| Handler | Reads | Rows |
| --- | --- | --- |
| `kernel_open` | a literal leading `\|` is a subprocess; otherwise a path whose mode literal decides the direction | `Kernel#open` |
| `file_open` | the mode literal at argument 1, or `mode:` | `File.open` |
| `pathname_open` | the same one argument to the left, the receiver being the path | `Pathname#open` |
| `time_new` | positional arity: none is `Time.now`, any constructs | `Time.new` |
| `random_new` | positional arity: a seed makes the generator reproducible | `Random.new` |
| `uri_open` | the scheme literal: `http(s)://`, `file://` or a bare path | `URI.open`, `OpenURI.open_uri` |
| `sql_verb` | the SQL statement's leading verb literal: `SELECT` reads, `INSERT` / `UPDATE` / DDL writes, `BEGIN` / `COMMIT` is a transaction | plugin rows for `connection.execute` / `exec_query` / `select_all` (#387) |
| `path_resolution` | each path argument (and a literal `Pathname.new(...)` receiver's): a settled absolute literal or `__dir__` decides no CWD is consulted (`__FILE__` settles nothing — it is the path as invoked); a `~` that may reach (literal head, or anything unproven, including an unproven receiver) keeps `$HOME` | `File.expand_path`, `File.absolute_path`, `File.realpath` / `realdirpath`, `Pathname#expand_path`, `Pathname#realpath` / `realdirpath` (#3908) |

Two readings the handlers fix. An **absent** mode argument is not an unknown one — Ruby's default is `"r"`, so it reads, where a computed mode or an integer flag answers the subsystem parent. And the target tests read the **literal head** of an interpolated string, because `open("|#{cmd}")` writes the part that decides the subsystem even when the rest is computed.

### What is deliberately not a row

`eval` / `instance_eval` / `class_eval` / `module_eval` with a positional argument, and a bare `binding`, taint `opaque-callable`: there is no upper bound to state for code the analyzer will not read. The block forms are containment and do not taint.

### The `purity:` prohibition

The generated `data/builtins/ruby_core/*.yml` `purity:` facet is **not** an effect source, and the loader MUST NOT open `data/builtins` at all. That facet answers fold-safety in the C-dispatch sense — `Random#rand` is `leaf`, `Array#push` is `leaf` — and reading it as effect freedom would be wrong in both directions (ADR-103 WD3). What the existing catalogues DO contribute is evidence, cited per row: the `c_effects: mutate` / `block` markers, the hand-audited `mutating_selectors:` blocklists in `lib/rigor/inference/builtins/*_catalog.rb`, `MethodCatalog::NON_REPRODUCIBLE_SELECTORS`, `MutationWidening`'s mutator sets and `ClosureEscapeAnalyzer`'s escape tables.

## Per-file shape and merging

A file contributes a `FileCollection`: its units' direct summaries, the calls it recorded as unresolved edges, and the ancestry (`superclasses`, `includes`) the propagator needs. Every field is Marshal-clean — frozen Hashes of Strings, `LabelSet`s over frozen Arrays, and `Data` edges — because the fork pool marshals a worker's collections back with the file's diagnostics.

Merging is **associative and commutative** in every table: summaries join per key, edge lists union, ancestry merges. Folding a run's files in pool-completion order therefore yields exactly the table sequential analysis yields.

A run's collections MUST be folded in **one pass** (`FileCollection.merge_all`), not by a `reduce` over pairwise `#merge`. Each pairwise merge rebuilds and re-freezes the whole accumulated table, so a per-file fold costs O(files × methods) — which is what put collection at +50 % wall on mastodon and +230 % on gitlab before it was measured ([`docs/notes/20260817-effect-collection-perf.md`](../notes/20260817-effect-collection-perf.md)). This is a cost contract, not a semantic one: both spellings produce the same table.

An ancestry name is recorded **as written** (`class Loud < Base` inside `module Tracer` names `Base`), so the collection carries the candidate list Ruby's own lexical lookup would try, most-qualified first, and the propagator picks the one the merged project defines.

The `includes` table is the **instance** ancestry that edge resolution, `super` and the `new` rule walk. `include` and `prepend` are calls on `self`, as `define_method` is (§ Which side a definition lands on). So one is recorded only where the syntax shows that `self` is the class the body opened, or `main` at the top level. Inside `class << self`, or a `class_eval` / `instance_eval` block on `singleton_class`, it mixes the module into the singleton class. That is what `extend` does, and the collection is as blind to it as to `extend` (§ Propagation). An `include` in an `instance_eval` block in a class body is recorded, because `instance_eval` moves the definee and leaves `self` the class.

Where that section leaves a definition unplaced (the block of `Class.new` and its kin, an eval on another receiver, `class << expr`), the syntax does not name the class the module goes into, and nothing is recorded either. Filing the module under the enclosing class would put it where `super` and the `new` rule look for that class. The class Ruby does put it in misses it, as it would miss an `extend`. That is `Other` for `Other.class_eval { include M }` and `K` for `K = Class.new(Base) { include M }`. It is also `W` itself for `W.class_eval { include M }` inside `class W`, which the context reads as an eval on any other receiver ([#1322](https://github.com/rigortype/rigor/issues/1322)). Unlike a dropped unit, a missed include can remove labels (§ Propagation, the `new` rule's bounds).

The same rules decide an aliased `initialize` (below). `alias` works on the default definee and `alias_method` on `self`, so either one inside `class << self` aliases a class method, as does `alias` in an `instance_eval` block. None of these records the opaque sentinel, and neither does an alias in an unplaced block. A block that rebinds `self` at run time without the syntax showing it is read as the enclosing body. An `include` in ActiveSupport's `class_methods do … end` therefore still files under the concern, although Ruby puts the module in `ClassMethods`, which the including class extends. One in `included do … end` files under the concern too, and the including class reaches it through the concern, in a different order from Ruby's.

## Propagation

Propagation runs in the post-pool aggregation slot of `Runner#assemble_run_diagnostics`, beside `conforms_to_diagnostics`, and only when collection ran. It has two steps.

**Edge resolution.** For a recorded `(receiver class, kind, selector)`:

1. resolve the definition through the receiver's own class, then its includes, then its superclass chain, recursively and cycle-guarded;
2. **join every project-known override** of the same selector in a project subclass of the receiver's class. Ruby has no `final`, and the analyzer already takes this closed-world posture for types (ADR-103 WD4).

The subclass index resolves each as-written superclass to a single parent — the most-qualified candidate the project defines — so two same-named classes in different namespaces cannot share overrides.

An edge that reaches no project definition is **dropped**, not tainted: most such calls are ordinary inherited ones the catalogue has no row for, and tainting them would make the bit carry no information.

**The `new` rule** ([#1039](https://github.com/rigortype/rigor/issues/1039)). `new` is the one selector in Ruby whose dispatch target is spelled under a different key: the collector records `Const.new` as `(Const, :singleton, "new")`, because that is what the typer saw, and the constructor the call runs is `Const#initialize`. A singleton `new` edge is therefore resolved as `initialize` on the instance side, through step 1's walk and nothing else:

- a project `def self.new` **wins**, resolved through the singleton ancestry so an inherited one wins too. It is the definition the call actually reaches;
- the receiver must be a class the project defines — it has a method, a declared superclass, or a recorded instance-side `include`. A gem class the project only calls `new` on is as undescribed as it was;
- `Class`, `Module`, `Struct` and `Data` are excluded by name. `Class.new` builds an anonymous class and runs `Class#initialize`, not the `#initialize` of a class the project happens to have reopened under that name;
- the closed-world subclass join is dropped **for a written constant receiver, and only for one**. `Base.new` names the class object it constructs, so `Sub#initialize` cannot run and joining it would put a proven label on the caller that no execution of that site can produce — the `super` argument rather than the ordinary-call one. An edge is keyed on the receiver's *type*, though, and `self.class.new`, a `Singleton[Base]` local's `.new` and a receiver-less `new` in a singleton body carry the identical tuple while genuinely constructing a subclass; `FileCollection::Edge#constant_receiver` (set by the scan from the Prism receiver node, and part of the resolution memo key) is what separates them. Every shape that is not a written constant keeps the join, over a subclass's `#initialize` and its `.new` alike;
- an ancestry the scan could not read declines outright. `FileCollection::OPAQUE_ANCESTOR` (`"<opaque>"`) is recorded by `Effects::AncestryRecorder` for three shapes: a superclass expression that is not a constant path (`class K < Struct.new(:a)`, `< Data.define(:a)`, `< DelegateClass(X)`, `< Sequel::Model(:t)`); a **call-valued constant assignment** (`Anon = Class.new(Base)`, `Point = Struct.new(:x)`, `Rec = Data.define(:x)`), which is the same shape spelled the other way round — without it a later `class Point; …; end` reopening is all the scan sees, and the class reads as project-known with no ancestry at all; and a class body that aliases the instance-side `initialize` (`alias initialize setup`, `alias_method :initialize, :setup`, either spelled with symbols or with strings — the scan models no aliases; one that aliases the singleton class's `initialize`, or sits in a block the syntax does not place, records nothing, § Per-file shape and merging). The sentinel matches no summary key, so every other walk steps over it; the constructor rule asks for it by name, because a load-time-built or aliased constructor is the opposite of an absent one. It is **sticky**: neither a later `class Anon < Base` reopening nor another file's spelling of the same class displaces it (`FileCollection.merge_all` keeps it), because `Anon = Class.new(Base) { def initialize; … end }` puts the constructor in a block the scan files under the enclosing namespace and cannot attribute to `Anon`, and because the answer must not depend on which file a run reads first. For `Class.new(Base)` the named superclass is recorded *beside* the sentinel, so the subclass index still files `Anon` under `Base` and a `self.class.new` in `Base` sees the unreadable constructor below it. It is asked for **upward** through the ancestry always, and **downward** through the subclass closure wherever the join applies — a subclass whose own constructor is unreadable is a key the join cannot find, and the join is the only reason a non-constant receiver may construct that subclass at all.

**What the edge carries** ([#409](https://github.com/rigortype/rigor/issues/409)). The `#initialize` a `Const.new` edge resolves to runs on the object `new` just allocated, which the caller owns and nothing else has seen. So the propagator drops that callee's `writes-this` along the edge (`Propagator.localize`), in every lane — unless the callee's `foreign_self` bit is set. The bit is seeded on a key whose direct summary carries `writes-this` from any origin but the `ivar-write` construct (a receiver mutation, a catalogue row, a declared bound), set on a key that took a `writes-this` along a call on another receiver, and passed along implicit-self, `super` and constructor edges; a receiver-less `new` counts as a constructor edge, not a self call. So only a constructor whose `writes-this` is plain `@x = …` assignment localizes. `PathFinder` looks past an `#initialize`'s `ivar-write` origin after a constructor hop, so the message names what blocked the localization. Beside it, a key whose direct causes include `unknown-ownership` receives a callee's `writes-this.memo` as `writes-this` (`Propagator.unmemo`). Every other label the constructor carries — I/O, a mutated argument (`writes-args`), a global or class-level write — travels unchanged. Only the `#initialize` keys the rewrite resolved are read this way, never a subclass's own `.new` (whose `self` is the class), and only when the caller reaches that `#initialize` through `new` alone: a caller that also reaches it by an ordinary edge or a `super` keeps the label as written. The callee's own row keeps `writes-this`, because in its own body `self` is the receiver. A path explanation (`rigor effects explain`) does not follow the rebinding: it does not report the `writes-this` the edge dropped.

When the walk finds no `#initialize` and the ancestry **closes inside the project** — every superclass is a class the project defines, up to an implicit or explicitly written `Object` / `BasicObject`, and no class in the chain has a recorded instance-side `include` — the constructor is `BasicObject#initialize`, whose footprint is ∅. The edge then resolves to nothing *and* the caller is claimed: the callee was read and there is nothing in it. **No summary row is invented** for `BasicObject#initialize`; a row would list a method of the project in the snapshot, in `rigor effects` and in the pure report for a definition the project does not contain, and the answer belongs to the edge, which is already what `owner_resolved?` is asked about. An ancestry that leaves the project — a gem's base class, or any recorded `include`, whose as-written candidate spellings the collection flattens and so cannot attribute to a project module — resolves to nothing and keeps marking its caller unclaimed, because the constructor it inherits really was not read.

Three bounds on that reading, because this rule is the first place where a partial analysis can make emission *more* generous rather than less:

- **"the project" means the analysed set.** A narrowed `paths:`, or a run over a subdirectory, can leave a class's `#initialize` in a file the run never read while the class itself is known from a file it did — and the answer is then "claimed, empty" for a constructor that is neither. Every other resolution answer degrades the safe way under a partial run (an unresolved edge is dropped and its caller stays unclaimed); this one does not. A project that emits annotations should do it from a run over its whole source.
- **`extend` is invisible**, and so is an `include` or `prepend` inside `class << self` or a block on `singleton_class`, which mixes in the same way (§ Per-file shape and merging). The collection records neither, so a singleton `new` supplied by either is not found by the `def self.new` step, and the rule resolves to `#initialize` instead. When the ancestry has no `#initialize` and closes inside the project, that is the empty constructor, and the caller is claimed even where the mixin's `new` does work. `rigor sig-gen` can then write `%a{pure}` on that caller ([#1325](https://github.com/rigortype/rigor/issues/1325)). The same blindness bounds singleton `super` resolution (§ Propagation, `resolve_super`). The walk steps over the module, so a singleton `super` reaches the superclass chain's definition without the module's labels, and taints only when the chain has none.
- **An include or alias the scan leaves unplaced is missed by the class Ruby puts it in** (§ Per-file shape and merging), on the instance side too. For `W.class_eval { include M }` or `W.class_eval { alias_method :initialize, :setup }` inside `class W` that class is `W` ([#1322](https://github.com/rigortype/rigor/issues/1322)). Then `W.new` can be claimed empty although `M#initialize` or the aliased `setup` does work, and a `super` in `W` that Ruby sends into `M` resolves past it and stays exhaustive without `M`'s labels. A dropped unit only loses an edge, but a missed include or alias can remove labels.

`EnvelopeIndex` serves the call-site import question and so drops entries without a `namespace:` and refuses a ⊤ bound; an emitter asking "did the author write about this method" needs neither restriction, and asks `EnvelopeIndex#annotated?` plus `ConfigEnvelopes.selects?` against the candidate's own defining file. It must also be resolvable on a run that analysed no file: a warm whole-run cache hit serves the propagated table directly, so the index is built on demand from the run's resolved environment rather than left empty.

It is this step that settles the **unclaimed** bit (#391). An unclaimed non-`super` edge whose *step 1* resolution — the receiver's own ancestry — answers nothing marks its caller unclaimed. The question is deliberately step 1 alone and not "did the edge resolve to anything": step 2's closed-world override join makes an edge resolve whenever any project subclass overrides the selector, while the receiver's own dispatch target is still a body nobody described. `B.run` on a `B` typed as a project subclass of a gem class runs the gem's implementation whatever a sibling subclass overrides. `Propagator::Index#owner_resolved?` exposes step 1's answer, memoised on the same tuple as the targets.

A **`super` edge** is resolved by the same walk with two differences, and each is load-bearing:

1. the walk starts *above* the enclosing class — its includes, then its superclass chain, with the class itself excluded, because a method never `super`s into itself. The includes are consulted for an instance-side `super` only: `include M` puts `M#m` where `super` looks, while `M.m` is a singleton method `include` never contributes. An `include M` where `self` is the singleton class is not in the table at all, because it puts `M#m` above the singleton class, where an instance `super` never looks;
2. **no closed-world override join.** `super` in `C#m` dispatches into `C`'s ancestors, and a subclass of `C` is never among them however the receiver was constructed, so joining `D#m` would put a proven label on `C#m` that no execution of `C#m` can produce. Ruby's lack of `final` is the argument for the join at an ordinary call site and says nothing here.

And a `super` edge that resolves to nothing **taints** `unresolved-super` where an ordinary one is dropped. The parent is then in a gem, in Ruby's core, or in a module prepended at run time: the call is not merely unresolved but unread, and a row that stayed exhaustive would assert a completeness it has not earned. The taint is applied to the fixpoint's seed rather than to the direct summary, so it reaches this method's callers exactly as a collected cause does — a snapshot's `methods:` table records direct summaries and does not show it; `reach:`, the report and the judgment read the closure and do.

Edge resolution is memoised on `(receiver class, kind, selector, super?, constant receiver?)`, and the transitive subclass closure on the class name. Both are required, not incidental: one tuple is asked for once per call site, and a Rails root class's subclass forest is otherwise re-walked thousands of times.

**Fixpoint.** A worklist in sorted key order, to a true fixpoint:

- `proven(m) = direct(m) ∪ ⋃ proven(callee)`
- `undischarged(m) = undischarged_direct(m) ∪ ⋃ undischarged(callee)`
- `declared(m) = declared_direct(m) ∪ ⋃ declared(callee)`
- `exhaustive(m) = direct_exhaustive(m) ∧ ⋀ exhaustive(callee)`
- `causes(m) = direct_causes(m) ∪ ⋃ causes(callee)`
- `unclaimed(m) = direct_unclaimed(m) ∨ ⋁ unclaimed(callee)`

`undischarged_direct(m)` is the join of the direct summary's origin bundles that `effects.tolerated:` does **not** discharge (§ Discharge by policy). Carrying it as a second lane of the same fixpoint is what makes per-origin discharge cost nothing structurally: an origin belongs to exactly one unit's direct summary, so the transitive union of surviving bundles is the closure of the seeded ones, and no method ever has to materialise a set of transitive origins. With no `tolerated:` list the two lanes are seeded identically and the second costs one allocation-free join per edge visit.

The **declared lane is a lane of this fixpoint, not a per-method fact** ([`effect-labels.md`](../type-specification/effect-labels.md) § Effect summaries): it travels edges exactly as the proven one does, so a controller two hops above an attributed gem call reads the claim rather than only the taint that call left behind. It is joined into itself and never into `proven` — that separation is why a claim can never produce a finding, and it is a property of the fixpoint rather than of any consumer's care.

Every lane is a `LabelSet` join, which returns the receiver untouched when the source adds nothing, so a converged region costs a comparison per lane and no allocation.

`direct_unclaimed(m)` is the unit bit joined with the edge-resolution verdict above; the lane is a monotone boolean OR like `exhaustive`'s AND, so it converges with the rest and no consumer but emission observes it.

The lattice is finite (label sets over a closed vocabulary × two bits × a closed cause enum) and every step is monotone, so a recursive or mutually recursive cycle converges on its own. **No recursion cap is used or wanted here** — unlike the return-type walk's Kleene iteration, there is no widening to force.

A key's closure moving can only move the closures of the methods that **call** it, so each pass re-visits exactly the callers of what changed in the previous one — never the whole table. Joining a lane along an edge MUST NOT allocate when it adds nothing, which is what makes a pass over a converged region free.

Sorted iteration order is what makes a pooled run and a sequential run produce the same table rather than merely equivalent ones. (The lattice is finite and every step monotone, so the least fixpoint is unique and visit order could not change it; the sorted pass makes the *work* reproducible too.)

The lanes on the table are **raw**. The rendering rule — a declared label the same row's proven set already admits is dropped, because the proven lane says strictly more — is applied where output is produced (`EffectTable::Entry#rendered_declared`, `Snapshot.entry_for`) and never to the table, since a further join has to see what was actually declared.

The result is a `Rigor::Effects::EffectTable` on the runner (`Runner#effect_table`), with the merged direct collections available separately (`Runner#effect_collection`). **It is not a diagnostic**: it never enters `rigor check`'s stream, and the run's exit code is identical whether or not it was computed ([ADR-102](../adr/102-unused-code-reachability-report.md)'s report-versus-diagnostic line).

## Envelopes: reading and checking

The label language of an envelope, and what the bound means, are normative in [`effect-labels.md`](../type-specification/effect-labels.md) § Effect envelopes. What is analyzer-internal is *where* the envelopes come from and *when* the check runs.

### The reader parses, it does not read the built environment

`RbsExtended::EnvelopeScanner` parses the project's own signature sources directly — every `.rbs` under the configured `signature_paths:` (or the `sig/` default), plus the loader's `virtual_rbs` entries, which is how rbs-inline's `# @rbs %a{…}` comments and a plugin's `source_rbs` synthesis arrive. It does **not** walk `RbsLoader`'s built environment, which is the obvious route and the one `ConformanceChecker` takes.

Two reasons, and both are binding:

- **The env cache destroys locations.** `Cache::RbsEnvironmentMarshalPatch` dumps every `RBS::Location` to a zero-range `<cached>` sentinel, so a warm run cannot say which file a declaration came from, let alone which line. The diagnostic has to name where the bound was written, and a check that silently stopped firing on the second run of the day would be worse than one that never fired.
- **It enforces the trust rule structurally.** ADR-103 WD6 makes project-authored envelopes the checked stratum. Reading only the project's own sources means a `%a{pure}` in rbs core or in a gem's shipped RBS cannot bound a project method that happens to share its key — no path filter to get wrong.

The cost is one parse of a tree the run already globs, paid only when `effects.check` is on.

**A synthesized buffer is re-anchored where the envelope is built, not where it is rendered.** A `virtual:rbs-inline:…rb` buffer is `RBS::Inline::Writer`'s output — a fresh document, with the bodies gone and every annotation re-emitted above the *signature* it belongs to — so its line numbers describe something nobody has, while the buffer name still says `.rb`. `Effects::InlineAnchor` maps one back onto the Ruby source, and `RbsExtended.render_annotation_location` applies it before the `path:line` string ever reaches an `Envelope`. Correcting the value at construction is what makes every consumer agree — the two check diagnostics, `effect.unknown-label`, `rigor explain`, the JSON formatter, LSP hover — instead of each learning the mapping and drifting ([#432](https://github.com/rigortype/rigor/issues/432)).

There is no line table to consult: upstream's writer keeps no mapping, and the synthesized text is what the RBS parser saw. What the two documents share is the annotation's own spelling, which reaches the buffer verbatim, and their order, because members are emitted in source order — so the k-th `%a{pure}` of the buffer is the k-th `%a{pure}` of the `.rb`. Matching on that ordinal is what a plain text search cannot do: a file with several identically-bounded methods would point all of them at the first one, which is the same class of wrong answer as the synthesized line. Two filters make the lists comparable — in the buffer only a line that *is* the annotation counts, because the writer also echoes the author's `# @rbs %a{…}` comment above it, and in the `.rb` only a comment line counts, so a `%a{…}` inside a string is never mistaken for a declaration. Every step degrades to the buffer line: an unreadable `.rb`, an unmatched spelling, or a future writer that stops preserving order costs a position, never an exception on a run that had a finding to report.

**A declaration's own annotation is re-attached before the buffer is handed over.** `RBS::Inline::Writer` emits a *member's* annotations as real annotation lines and a *declaration's* as nothing at all: it echoes the author's comment block above `class Foo` and stops there. So a class- or module-level bound — the cheapest one to write, and the only one that needs no per-method annotation — reached the reader as a comment, bounding nothing and saying nothing about it, while the identical `%a{pure}` above the same `class` in a `.rbs` file worked. `rigor-rbs-inline` rewrites the rendered buffer before returning it, re-emitting an echoed `# @rbs %a{…}` as an annotation line at the declaration's own indentation ([#452](https://github.com/rigortype/rigor/issues/452)). It reads only what the writer itself emitted, and three properties keep it literal rather than clever: a comment block is echoed only when its member is emitted, so an annotation the author detached with a blank line — which upstream drops — is never re-attached either; any non-comment line ends the pending run, so a member's own annotation, which the writer *does* emit between the echo and the `def`, cannot be claimed by a declaration and nothing is attached twice; and that same property makes the rewrite contribute nothing the day upstream emits the declaration annotation itself.

The reader is fail-soft at every level: an unparseable signature contributes no envelope (the loader already quarantines it and reports `rbs.coverage.quarantined-signature`), a malformed payload and a `pure`/`effect` contradiction are recorded on a `RbsExtended::Reporter` the scan owns, and an unrecognised label rides out on `Effects::Envelope#unknown_labels` — with the tag's full token list beside it on `#declared_labels`, which is what lets the diagnostic ask whether the list as a whole was written in this vocabulary. A malformed payload and an unrecognised label are different conditions with different handling and must not be merged: the first violated the grammar, the second obeyed it.

### Unknown labels and the retired residual

`effect.unknown-label` reads the seam the envelope reader leaves. It is computed where it is because of the same cache rule as the envelope check.

**`effect.unknown-label`** rides the envelope pass, its `effects.check` gate and its single walk of the project's signatures. Grouping it with enforcement is the point: it reports that a declaration STOPPED enforcing, so the switch that turns enforcement on is the right switch for the diagnostic that keeps enforcement honest.

- `Effects::LabelIntent.evident?` is the FP gate — the four signals of [`effect-labels.md`](../type-specification/effect-labels.md) § Unknown labels. It is a pure predicate over `(token, registry, siblings)`, so the config-side and declaration-side producers cannot drift apart.
- `Effects::UnknownLabelReport` renders; `Effects::UnknownLabelCheck` walks. The check answers value objects, never diagnostics and never the filesystem, and takes the `subject` / `consequence` phrasing from its caller — which is what lets the four `.rigor.yml` label surfaces (`tolerated:`, `labels:`, `envelopes[].effect`, `attribution:` values) each name the place a reader has to edit, through one walker.
- Findings are deduplicated by **where they were written** (`[location, spelling, token]`), not by the method key they bound: a `def self?.x` member declares two keys off one annotation, and there is one typo to fix.
- Positioning is the declaration, and `Runner::DeclarationPosition` only splits the `Envelope`'s `location` into `[path, line]`: the re-anchoring already happened in the reader (§ The reader parses…), so `.rbs` and rbs-inline arrive equally usable. It used to happen here too, and being downstream of the value is what made it wrong — with only a spelling to go on it took the first `%a{…}` in the file, so two identically-bounded methods reported one line. A config value has no location at all and lands at the loaded configuration file's `1:1` (`.rigor.yml` when none was loaded — #2742), the `rbs.coverage.quarantined-signature` precedent.
- Suppression comments are read only out of `.rb` files. Parsing an `.rbs` or a `.rigor.yml` as Ruby to look for a `# rigor:disable` would be a lie dressed as a feature; those positions are suppressible through `disable:` and the baseline.

**`effect.annotations-unchecked`** is retired at v0.5.0 ([#409](https://github.com/rigortype/rigor/issues/409)). It was `Runner::EffectAnnotationResidualPass`, gated to the exact complement of the envelope pass — no `effects:` block at all — and read a project's own signatures for an annotation that nothing would check. Once an absent block collects, that gate can only hold under `effects: false`, a deliberate opt-out, so the pass, the run-level `effect_annotation_carrier` fact that carried its rbs-inline stratum out of every analysis path (#441), and the probe's reproduction of it are gone. The identifier stays in `CheckRules::ALL_RULES` and the rule catalogue so a `disable:` entry, `severity_overrides:` key or suppression token naming it keeps resolving; nothing emits it.

### Envelopes written in `.rigor.yml`

`effects.envelopes:` is the second envelope stratum — the same `Effects::Envelope` value, reached without an annotation ([`effect-labels.md`](../type-specification/effect-labels.md) § Envelopes by convention). `Effects::ConfigEnvelopes` owns it, in two steps that are kept apart on purpose:

- **`.build`** resolves each entry's `effect:` list against the run's registry once, producing the entry's bound — `LabelSet::TOP` when any member is unrecognised, which is the same fail-open degradation an annotation takes — and the `unknown_labels` the `effect.unknown-label` producer reads.
- **`.for_classes`** decides which classes each entry selects, over the class names the effect table actually carries. A `namespace:` glob matches the fully-qualified name segment by segment; a `match:` glob matches any file that defines one of the class's methods, from `Runner#effect_sources`, relativised against the project root and compared with `File.fnmatch?` + `FNM_PATHNAME` — the `unused --entry-point` and `effects.snapshot.reach:` semantics, spelled once. The **first** entry that selects a class wins.

The result is a class-keyed envelope map, and `Effects::EnvelopeCheck.distribute` applies the three strata in one place: a per-method annotation wins over a class-level annotation, which wins over a configured entry. A configured envelope is the only one whose `#rebind` keeps its own `source`, because distribution is what it *is* — the fact worth naming in the message is the stanza (`.rigor.yml effects.envelopes[2]`), not the class it was distributed to.

The configured stratum does **not** depend on the RBS walk. A project with no signature tree gets its conventions judged: the annotation scan is skipped when there is no loader or it finds nothing, and the pass proceeds on the config entries alone. That is the surface's whole point — one stanza checks an architectural layer on day one, before any RBS exists.

### Discharge by policy

`effects.tolerated:` is applied by `Effects::Discharge`, at judgment time and nowhere else. The rule is per origin: **a bundle is discharged when any of its labels is tolerated**, because an origin is one callee or one construct and tolerating what it was *for* frees the transport it came with. Two consumers, one policy object:

- the **envelope check**, through the propagator's `undischarged` lane above. `EnvelopeCheck.run(apply_tolerated: false)` reads `proven` instead, which is `--no-tolerated-effects`.
- the **snapshot diff**, through `Snapshot.undischarged_index` — `{table => {symbol => [label]}}` for the current side, built beside the snapshot and never stored in it. An *added* label is then tolerated exactly when every origin introducing it is discharged; a *removal* has no current-side origin left to consult and stays judged by label. Without the index (a caller with no table) both fall back to the label reading.

The record on disk stays undischarged in both directions, and the collector attributes undischarged labels: policy is a lens over facts, never a filter on them.

### The declared lane at call sites: `EnvelopeIndex`

`Effects::EnvelopeIndex` answers the other question about an envelope. `EnvelopeScanner` and `EnvelopeCheck` ask "what bounds THIS method's body?", and answer it from the project's own sources alone, because that is the stratum a contract can be checked against. The index asks "what does the thing I am calling promise?" ([`effect-labels.md`](../type-specification/effect-labels.md) § The declared lane at call sites), and so reads one stratum more.

**Where the import happens.** In `Effects::UnitScan#import_envelope`, beside `#attribute` and on the same `(owner, selector)` the catalogue is looked up under — with one difference, which is the whole reason the method exists: a receiver-less call is spelled `Kernel#name` for the catalogue, and the envelope carrier for it is the enclosing unit's own class, so the scan is handed `owner_class:`. What it produces is a bundle in `Summary#declared_bundles` under an `Origin` of source `:envelope` named for the callee key. It runs beside the catalogue rather than instead of it and never claims the call.

**Exhaustive by envelope.** The returned envelope is also what tells the uncatalogued path the site is bounded rather than unknown, and that is the discharge of [ADR-103](../adr/103-effect-labels.md) WD6:

- a `Dynamic` receiver whose static facet still names a class contributes **no** `dynamic-receiver` taint when that class's method carries an envelope, and does contribute its project edge — so the closed world's proven lane still travels through the overrides the project defines, and only the unknowable remainder is answered by the bound;
- an implicit-self call every dispatch tier declined contributes no `unresolved-self-call` taint when the unit's own class carries an envelope for that selector, because the project has declared both the method and its bound.

A ⊤ envelope is not an envelope: `EnvelopeIndex#[]` returns nil for one, so a tag degraded by an unknown label can neither import nor discharge.

**The second envelope source, and why it is read-only.** The accepted stratum comes from `Environment::RbsLoader#each_annotated_method_member` — a walk of the **built** `RBS::Environment` yielding every method member that carries an annotation — through `RbsExtended::EnvelopeScanner.from_loader`. Three properties make it safe to read RBS the project did not write:

- It cannot reach a contract check. `EnvelopeCheck` and `LiskovCheck` are handed `EnvelopeScanner.scan`'s project-source tables and never this one, so the exclusion is structural rather than a filter to get wrong.
- It carries no `location`, because the ADR-54 env cache dumps every `RBS::Location` to a `<cached>` sentinel. A diagnostic could not name where such a bound was written even if one wanted to — which is the same fact that made the project-side reader parse rather than walk the env, read from the other end.
- There is no body to check. A gem method is un-analysed by definition; WD6 trusts its declaration for the same reason ADR-1 already trusts its types.

The project's own signatures are in the built environment too, so they appear in the accepted table as well. That is harmless: the project strata are consulted first, and both discharge. Class-level annotations are deliberately not read from the environment — distribution needs "every method of the class discovery knows", which is a project fact.

The index is built **per process**, once, off the first environment the analysis resolves (`Runner#effect_envelope_index`, `WorkerSession#effect_envelope_index`), and carried on the collection window exactly as the attribution table is (`Collector.collect_for(path, attribution:, envelopes:)`). A worker derives it from the same configuration and the same signature content as the parent, so the two agree without a channel to keep in sync. It participates in the effects cache identity through the `effects:` digest and, for the RBS strata, through the signature files the diagnostics identity already covers.

### Liskov inclusion: `LiskovCheck`

`Effects::LiskovCheck` decides `effect.liskov-widened`, and it rides `EffectEnvelopePass`'s single resolution of the strata and single force of the discovery tables — the two contracts differ in *which* bound they hold a method to, not in where bounds come from or where a finding is positioned.

- The envelopes it resolves are `EnvelopeCheck.distribute`'s, over a base of the raw per-method annotations. The base matters for one shape: a base class whose method exists only in `.rbs` — an abstract `def find: (Integer) -> User` with no Ruby body — has no key in the effect table and therefore no distributed entry, and its bound is exactly the one an override inherits.
- The ancestry is `FileCollection#superclasses`, the collector's own as-written candidate lists, resolved here the way `Propagator::Index#build_descendants` resolves them: the most-qualified candidate the project defines wins, so `A::Base` and `B::Base` cannot share the bare spelling `Base`. Reading the same table as the closed-world override join is what stops the Liskov relation and the proven lane from disagreeing about who inherits from whom.
- Positions come from `EnvelopeCheck::Positions#for`, which is where "the Ruby `def`, falling back to the class's file" is spelled once for both rules.

### The plugin stratum: framework attribution and framework edges

**Status: normative as of #387.** A plugin that models a framework contributes three things the project's own source cannot supply, all through frozen manifest fields (`docs/internal-spec/plugin.md` § Effect contributions): **labels** (`effect_labels:`), which join the run's vocabulary through `Registry.for_configuration(configuration, plugin_facts:)`; **attributions** (`effect_attributions:`), which colour calls into the framework; and **edges** (`effect_edges:`), which are the calls the framework makes that no syntax at the call site contains.

The compiled form is `Effects::PluginFacts`, built once per process behind `configuration.effects_enabled?` and carried on the collection window (`Collector.collect_for(path, plugin_facts:)`) exactly as the attribution table and the envelope index are, and for the same reason: a fork-pool worker MUST scan under the same tables the parent does. `Plugin::Registry#effect_contributions` is lazy, because a plugin MAY derive its rows from project facts — rigor-activejob reads `config.active_job.queue_adapter` through its `IoBoundary` — and a run with collection off must not pay that read.

#### Attribution

Consulted in `UnitScan#attribute_plugin`, beside the catalogue and beside `effects.attribution:`, on the same call. Three receiver shapes are tried, nearest-syntax first, and **every** shape is tried rather than the first that applies: a class name matched through the project's own superclass chain (`ActiveRecord::Base#save` reaching `user.save` on a `User < ApplicationRecord < ActiveRecord::Base`), a receiver path matched as written (`Rails.cache` + `read`), a self path scoped by `within:` (`self.session` + `[]=` inside a controller), and a `on_result:` row matched on the class that produced the receiver (`UserMailer.welcome(u).deliver_now`). The ancestry walked is the cross-file pre-pass's `discovered_superclasses` **and `discovered_includes`**, capped and cycle-guarded; the RBS ancestor chain is deliberately not consulted.

Included and prepended modules are ancestors here because a framework's contract is as often a module as a base class: a Sidekiq worker is `class TriggerWebhookWorker; include Sidekiq::Job`, with no base class at all, so a superclass-only walk could match no row about it however the plugin spelled one ([#456](https://github.com/rigortype/rigor/issues/456)). `Scope::ResolutionChain` resolves a self-call through both tables; the two disagreeing about what an ancestor is was the defect.

A chain that leaves project source is continued only by an **`effect_ancestry:` claim from a bundled plugin** ([#465](https://github.com/rigortype/rigor/issues/465)): `class UserMailer < Devise::Mailer` stops at a gem class, and `Devise::Mailer < ActionMailer::Base` is a line `rigor-devise` knows and the project never wrote. `parent:` need only be a **true** ancestor — the sole use of the ancestry is to make a row reachable and no plugin row is ever keyed on a project class, while insisting on the immediate parent would force a claim that is sometimes false (`Devise::SessionsController`'s real parent is `DeviseController`, whose own parent is the configurable `Devise.parent_controller`). Claims are walked **after** the project's own superclass, so a project declaration always wins the first-match race. Bundled plugins only, on the same grant `discharge:` reads: a claim carries no labels and so looks harmless, but it makes *other* plugins' rows reachable, and a third-party plugin asserting `Foo < ActiveRecord::Base` would pull first-party discharging rows onto `Foo`. A refused claim is warned about, never silent. The `PluginFacts` digest covers the claims, so a plugin upgrade that moves one re-colours summaries. The walk is breadth-first with modules ahead of the superclass — close to Ruby's order but not it (a module an included module includes comes after the superclass here, before it in Ruby; `Scope::ResolutionChain` is the exact order, which this walk over the plugin facts' own copy of the tables does not yet read) — and `ANCESTRY_CAP` therefore bounds **work rather than depth** — it was 24 while only superclasses were walked, and Rails concerns make breadth ordinary enough (Mastodon's `Account` includes 21 modules) that a cap reachable by ordinary code silently drops the base class the row is written about.

The class an `on_result:` row keys on is resolved from the receiver **transitively**: the constant when the producing call names one, the unit's own class when the producing call is implicit-self, and the next link out when the producer is itself a builder. Between them those are how mail is actually sent — `issue_add(user, issue).deliver_later` inside a mailer's own `def self.deliver_*` wrapper, and `AdminMailer.with(recipient: a).new_trends(…).deliver_later!`, ActionMailer's parameterized form — and stopping at the first link found neither. A row still has to match the producer's ancestry AND the selector, so a chain ending somewhere unrelated contributes nothing rather than a wrong label.

The labels land in `Summary#declared_bundles` under an `Origin` of source `:plugin` — never the proven lane, on ADR-103 WD17's ruling. Whether the site is **tainted** is what separates the two authorities:

| Contributor | Taint | Reading |
| --- | --- | --- |
| first-party bundled plugin, `discharge: true` | none | "this is what it does" — the accepted-signature standing of ADR-103 WD6 |
| anyone else | `plugin-attribution` | "declared this, and possibly more" — identical to `effects.attribution:` |

A discharging row additionally **bounds the site**, exactly as an imported envelope does: it suppresses the `dynamic-receiver` taint (a Rails app with no Rails RBS types `Rails` as `Dynamic`, and a taint no annotation could ever clear is noise), the `unresolved-self-call` taint (an implicit-self `render` rightly does not resolve — the definition is in Action Pack), and the ownership judgment on a receiver mutation (`session[:user_id] = id` writes an object nothing types, and the row's `writes-global.session` is both more precise than `unknown-ownership` and already trusted). A row MAY still carry an explicit `taint:` of `template-not-analysed` or `opaque-callable`, which states the one thing the framework model genuinely cannot see.

#### Callee rules: an attribution that is also an edge

A row may name a `Effects::CalleeRule` rule in `callee:`, which turns the site into a **call-graph edge** as well as a coloured call ([#1048](https://github.com/rigortype/rigor/issues/1048)). `render :show` inside `UsersController` runs `view:users/show.html`, a unit of the very same table; `Propagator::Index#walk_ancestors` resolves `("view:users/show", :singleton, "html")` with no change, because a `view:` key is already in `@summaries` and the split is at the first dot.

The module is shaped exactly like `Narrowing`: module functions dispatched by a `case` over a closed name set, never a Hash of procs, because the tables are built once per process and inherited across the fork pool. A rule reads the call's argument literals, `owner_class:` and `method_name:` (which is the unit key for a template unit) and nothing else — no dataflow, no filesystem, no typer question, so `UnitScan` stays observational.

Applied in `UnitScan#callee_edge_taken?`, beside the label contribution. Three outcomes, and the second is the one the FP-first ordering turns on:

- the rule answers a callee — an edge is recorded, carrying the row's `taint:` in `FileCollection::Edge#taint_if_unresolved` rather than at the site;
- the rule answers **nil** — no edge, and `UnitScan` taints the site exactly as it did before the field existed. `render foo`, `render json: @user` and `render formats: computed` all land here;
- the edge resolves to nothing at propagation — `Propagator.taint_unresolved_callee` seeds the carried cause into the caller's state, the same way `taint_unresolved_super` does and for the same reason: only the merged table can answer. A `render partial: @thing` whose name is computed is the measured case; a layout was one until [#1047](https://github.com/rigortype/rigor/issues/1047) gave it a unit, and a `.js.erb` rendering an HTML-only partial was one until [#1065](https://github.com/rigortype/rigor/issues/1065) gave the edge a fallback.

**Fallback selectors** ([#1065](https://github.com/rigortype/rigor/issues/1065)). An edge MAY carry `FileCollection::Edge#fallback_selectors`, copied by the rule from the row's `callee_fallbacks:` table (`docs/internal-spec/plugin.md` § `callee_fallbacks:`). `Propagator::Index#resolve` asks `targets_for` the edge as recorded and, only when that answers nothing, asks it again with each fallback selector in order, taking the **first** non-empty answer. The requested selector therefore always wins where its unit exists, and a fallback never joins a second target beside it — the framework runs one template, and a second edge would put a label on the caller that no execution of the render produces. A candidate is not tried past a **declined** requested key — a key the run knows a template file for and has no summary for, supplied by `Analysis::TemplateUnits#declined_unit_keys` — because the file the framework runs is the one that produced nothing. `taint_if_unresolved` is seeded only when every candidate failed, so the step stays monotone and independent of visit order. The member is in `freeze_edges`' sort key and bumped the cache identity to `schema:5`.

The taint is therefore **added where the edge failed, never subtracted where it succeeded**, so every step of the fixpoint stays monotone and no consumer has to reason about a cause that might be removed later in the pass.

`CalleeRule::UNIT_RULES` answer for a whole unit instead of a site, and are applied once in `UnitScan#apply_unit_callees` after the walk. Rails' implicit render is the whole of the case: the producing fact is a body that made no call, which neither a class-body harvest (`FrameworkUnits` cannot see which of a class's methods responded) nor a call-site rule can observe. Such a row contributes an **edge and nothing else** — no label, no taint — so an edge that resolves to nothing costs exactly nothing.

Four conditions, and each of them exists because breaking it is a false positive:

- **the unit's owner reaches the row's receiver** — the ordinary ancestry match;
- **no `responds:` row fired at the unit's top level.** `responds:` marks a row whose call supplies the unit's answer; an action that called `render :edit` or `redirect_to` outright did not take the implicit render. **Conditional does not count**: `redirect_to root_path if @user.nil?` leaves the other path taking it, and a unit that recorded the response there would drop the template edge *and* read exhaustive — the one combination an effect summary may never produce. `UnitScan` counts branching ancestors and only a depth of zero records a response. Those are `If` / `Unless` / `Case` / loops / `And` / `Or` (modifier forms included, since Prism spells `render :x if y` as an `IfNode`), `Rescue` — which is the rescue **clause**, not the body it guards, so a `render` in the `begin` half of `begin … rescue … end` sits at depth zero, correctly, because that half runs — and a **`BlockNode`** or a **`LambdaNode`**, whose body a call may never make: `User.transaction { redirect_to "/" }`, `[1].each { redirect_to "/" }`, `x.presence&.then { … }` and `@after = -> { redirect_to "/" }` are the shapes that matter. The one exempt block is `respond_to` / `respond_with`'s own, which is a format dispatcher rather than a branch; its **arms** (`format.html { … }`) are ordinary branching blocks, so a `render json:` in the JSON arm no longer stands the HTML arm's implicit render down. Two residual over-approximations, both of which keep an edge that is not needed rather than dropping one that is: an `if`/`else` whose every branch responds, and a response inside a format arm. `redirect_to … and return` is a third, through `AndNode`; the corpus has no site of it;
- **the unit is public.** `Effects::Visibility.non_public_names` reads a class body's `private` / `protected` regions and the `private def foo` / `private :foo` forms in source order, and a marked member is skipped: Rails' `action_methods` is a controller's public instance methods, so a `private def card` is never rendered as `users/card` however much a template of that name exists. `public :foo` **subtracts**, because `private; def reopened; end; public :reopened` is a public action; the array form (`private %i[a b]`) is read and a splat (`private(*names)`) is not, so a splatted member stays public; a `def self.x` in a private region marks nothing, because a region hides no singleton method and the instance method of that name is a different one;
- **the unit is not a nested `def` and not a singleton method.** Neither is ever an action.

#### Edges

`effect_edges:` names a **closed engine-side strategy enum**; the plugin supplies only the base class. The strategies materialise as **synthetic effect units on the framework class itself** (`Effects::FrameworkUnits`), harvested by the scanner from the class body during the same walk:

| Strategy | Synthesised on a project class whose ancestry reaches the base |
| --- | --- |
| `:activerecord_callbacks` | `Klass#save` / `#save!` / `#update` / `#touch` / `.create` / `.create!` edged to the class body's `before_save :sym`, `validate :sym`, `after_commit :sym`, …; `Klass#destroy` to the destroy callbacks; `Klass#valid?` to the validation ones. `validates … uniqueness: true` adds an `io.db.read` bundle to the same units. A trigger with no callbacks and no uniqueness validator is not synthesised. |
| `:perform_now` | `Klass.perform_now` edged to `Klass#perform`. |
| `:mailer_body` | `Klass.<action>` edged to `Klass#<action>`, one per instance method the class defines. |

Synthesising on the class rather than at the call site is what makes this work at all: the call site is in another file, and a per-file collection window sees one file. The propagator then resolves an ordinary `(User, :instance, "save")` edge to the synthetic unit through the same ancestry and closed-world override join every other edge takes, so a subclass picks up its own callbacks for free and a project that defines `User#save` itself joins with the synthetic unit.

A synthesised unit stands for the **whole** of the selector, not for the callbacks alone, so it MUST also carry the loaded plugins' own attribution row for that `(class, singleton, selector)` — the same `class_row` lookup a call site performs, with the same origin (`plugin:ActiveRecord::Base#save`), the same `taint:`, and the same `plugin-attribution` cause when the contributing plugin does not discharge. A row carrying a `narrow:` is skipped: narrowing reads an argument at a call site, and a synthesised unit has none. Without this the write was attributed at every *call site* and never on the row that names the method, and `AuthSource#save: ≤ io.db.read` — "save does not write to the database" — was what a Rails reviewer read. This enriches units that the rule above already creates; it does **not** create new ones, because a `Klass#save` row for every model in the project is precisely the noise that rule exists to prevent.

The one exemption: when the class body itself defines the selector and that body never reaches `super`, the plugin's claim is dropped for that selector. Such a body has replaced the framework's implementation, and `def save = false` must keep reporting that it persists nothing. The exemption is per selector — the siblings the class did not override keep the claim — and a body that does reach `super` keeps it, since an override that delegates upward still runs whatever the superclass does. `Effects::UnitScan#delegates_upward?` is the bit, and it is the *only* thing this exemption reads: the edge the same `super` contributes (§ `super`) answers what the parent does, which is a different question from whether the framework's claim about the selector still holds.

The enum has **no `perform_later` → `perform`**, which is the mechanical enforcement of ADR-103 WD4's "attribution follows the code, not the clock". The one edge that looks like it — `target: :perform_now, method: :perform_later` — is emitted only by a plugin that has read the project's own `queue_adapter = :inline`, where Rails genuinely runs the job on the caller's stack.

#### Entry-point presets

`effect_entry_points:` names `effects.snapshot.reach:` presets, registered into `Effects::EntryPoints` when `PluginFacts` is compiled. Because presets are named by plugins and plugins load *from* the configuration being validated, `Configuration` validates only the SHAPE of a `reach:` entry; `Snapshot.expand_reach` performs the existence check and raises there.

### Attribution: the declared lane's second producer

`effects.attribution:` is consulted in `Effects::UnitScan`, on the same `(owner, selector)` the catalogue is looked up under — the owner the syntax names for a constant-path receiver, and the class the typer projected the receiver to otherwise. It runs **beside** the catalogue rather than instead of it and never claims the call: a catalogued row states what Ruby's own surface proves, an attribution states what the project claims about a body Rigor never read, and a call that is both honestly reads as both.

What it produces is a bundle in `Summary#declared_bundles` under an `Origin` of source `:attribution`, plus a `plugin-attribution` taint at the site. Never a proven label, never a discharged taint (ADR-103 WD6). Two consequences fall out and both are load-bearing: an envelope can never fire because of an attribution, and a method whose only colour is attributed reads "∅, and possibly more" rather than "clean". The claim then propagates, because `declared` is a lane of the fixpoint above: every caller that reaches the attributed call carries it.

The table is built once per run from the configuration and carried on the collection window (`Collector.collect_for(path, attribution:)`), so a fork-pool worker scans under exactly the claims the parent does. It participates in the effects cache identity through the `effects:` digest, so editing the table re-collects rather than reusing summaries coloured under the old one.

### Where the check runs

`Runner::EffectEnvelopePass`, in `#run_analysis`, **outside** `#compute_run_diagnostics` — deliberately, and not beside `conforms_to_diagnostics` where the other project-level streams sit.

The reason is the cache. `assemble_run_diagnostics`' result is what the ADR-45 whole-run diagnostics slot stores, and the `effects:` block is deliberately absent from that slot's identity (§ Caching) — which is what lets a project turn collection on without invalidating its check. An envelope finding written into that entry would therefore outlive the configuration that produced it: flipping `effects.check: false` would not move the key, and the warm entry would keep serving the finding. Running the pass over whatever table the run ended up with — warm or cold — is ADR-103 WD12's "recomputed every run, never stored", and it also means the warm path, which never assembles at all, still emits.

The pass is ordered so a project pays for what it uses: it reads the envelopes first and stops there when there are none, and only a project that declared one forces the cross-file discovery tables (`ensure_project_discovery`) that map a method key to its Ruby `def`, or merges the run's collections for the superclass table `effect.liskov-widened` reads. Positions come from `discovered_def_sources` / `discovered_singleton_def_sources`, falling back to `discovered_class_sources` for a synthesized accessor, which has no `def` of its own. Both contracts — a method against its own bound, and an override against the one it inherits — ride that single resolution.

Findings run through `CheckRules.filter_suppressed` per file before they leave the pass, with that file's comments and the project's `disable:` list, so `# rigor:disable effect.envelope-exceeded` on the `def` line behaves exactly as it does for a per-file rule. Everything downstream — severity resolution, the baseline, `--format json` — applies because the diagnostics join the ordinary stream before `apply_severity_profile`.

## The snapshot document

The committed effect snapshot is the primary validation mode ([ADR-103](../adr/103-effect-labels.md) WD7). Its label language is normative in [`effect-labels.md`](../type-specification/effect-labels.md); its file contract is here.

### Layout

The file is written in a **JSON-compatible YAML subset** — string keys, JSON scalars, flow sequences, no anchors, no tags, no timestamps — so `YAML.safe_load` of it round-trips through `JSON` unchanged and a sibling implementation reads it without a YAML resolver. It is rendered by a hand-rolled writer rather than `YAML.dump` precisely because that guarantee, the leading comment and the key order are all part of the contract.

```yaml
# .rigor-effects.yml — generated by `rigor effects update`. Commit it; review its diff.
schema: 1
rigor: "0.3.3"
vocabulary: 1
config_digest: "9ec82bfc…"
methods:
  "PaymentGateway#charge":
    effects: ["io.network.http", "telemetry"]
  "Reports::Nightly#perform":
    effects: ["io.db.read"]
    exhaustive: false
    unresolved: 1
reach:
  "OrdersController#create":
    effects: ["io.db.read", "io.network.http", "job.enqueue"]
```

Per row: `effects:` is the proven lane, `declared:` the `≤` lane, `exhaustive:` the bit, and `unresolved:` **how many** taint causes sit behind a false one. Both label lanes are read at **that table's** reading — `methods:` records the direct declared set, `reach:` the transitive one — and the rendering rule drops a declared label the row's own `effects:` already admits. A field the reader can default is omitted — `declared:` when empty, `exhaustive:` when true, `unresolved:` when there is nothing to say.

`unresolved:` is a **count**, and schema 2 is where it stopped being the causes themselves (#434). The causes are rendered `cause` or `cause(detail)`, not call names — the collector keeps causes, and for the causes that have a detail the detail already is the call name (`unresolved-self-call(save!)`) — but a record is the wrong place for them: on redmine they were 144,572 of the file's 326,964 bytes, on lines up to 821 characters, and they churn whenever an unrelated call moves. This document already makes that argument about origins ("a record keyed by them would churn on every refactor"); the causes are the same class of thing. What a reviewer ratchets against is the stable fact that the row is not exhaustive and by how much, which is the count; `rigor effects explain` names the causes on demand against the live table, including for an `exhaustive → not` drift row. Regenerating redmine's record under schema 2 took it from 326,964 to 197,968 bytes.

A schema-1 record still **loads**: its cause list is read as its length, so the only difference the comparison reports is the `schema:` field itself — one regeneration event, which is the migration.

### Direct and reach

| Table | Summary | Membership |
| --- | --- | --- |
| `methods:` | **direct** — the unit's own body, block literals and catalogued / attributed callees; never a project callee, which is an edge | every unit the run collected |
| `reach:` | **transitive** — the closure the propagator computed, in both label lanes | every unit defined in a file matching `effects.snapshot.reach:` |

Direct is what keeps a diff attributable: an entry moves only when its own lines, the catalogue or an attribution moved. Reach is where a leaf change is *supposed* to fan out, and the fan-out is the information.

A `reach:` entry is either a file glob — anything carrying a path or glob character, matched project-relative through `File.fnmatch?` with `File::FNM_PATHNAME`, the `unused --entry-point` semantics — or the bare name of a preset registered on `Rigor::Effects::EntryPoints`. Presets are contributed by the plugin that models a framework; **none ships in this slice**, and an unknown name is a tier-2 configuration error rather than a glob that silently matches nothing. Because an entry-point glob selects a *file*, every unit written in it is an entry point.

### Omission

`--full` records everything. Otherwise a row is omitted when

- its summary is exhaustive, its proven set empty — the reading of `%a{pure}` — and its declared lane survives the rendering rule empty (`Summary#trivial?` for `methods:`, `EffectTable::Entry#trivial?` for `reach:`). A surviving `≤` bound makes the row non-trivial: `≤ io.db` is what a reviewer reads a diff for, and omitting the row would say "clean" about a method that claims otherwise; or
- it is **taint-only**: it carries no label in either lane, so the row says nothing but `exhaustive: false` and its `unresolved:` causes. That is a question `rigor effects` and `rigor effects explain` answer against the live graph, not a fact a reviewer ratchets a committed record against, and on a Rails application it is the majority of the table (2,021 of redmine's 3,581 `methods:` rows at the time of the decision — 660 KB down to 296 KB). An exhaustiveness transition stays visible for every row that carries a label or a declared bound; one whose labels all disappear reads as a removed symbol rather than an `exhaustive-lost` event, and still gates. A method that later proves a label arrives as an added symbol; or
- its direct summary is a **synthesised default**: every origin is a synthesised accessor construct (`construct:attr-writer` today; the `Struct` / `Data` accessors join it when discovery synthesises them). Such a row restates the `attr_accessor` line. A hand-written `def name=` keeps its row, because its origins are not the synthesised construct.

The file lists the interesting, so a method that *becomes* impure arrives as an added key.

### Header and determinism

The header carries `schema` (this document's shape), `rigor` (`Rigor::VERSION`), `vocabulary` (`Registry#vocabulary_version`) and `config_digest` — the SHA-256 of the canonicalised `effects:` block, keys sorted at every depth and rendered as JSON, so the digest does not depend on the order the block was written in. `effects.lsp` is left out: it decides whether the editor collects (`docs/internal-spec/language-server.md` § "Effects in the editor"), not what a summary means, so toggling it moves neither the header nor the cache identity. A mismatch on any of the four is a **regeneration event**: the record was written under different rules and the two sides are not comparable.

Output is deterministic by construction: keys and labels sorted, no timestamps, and every rendering derived from the sorted `EffectTable`. Two `update`s over one tree, and a pooled run against a sequential one, are byte-identical.

### Judgment

The record is **undischarged**. `effects.tolerated:` and the gate apply in `Effects::SnapshotDiff`, never while writing, so `update --no-tolerated-effects` and `update` write the same bytes and a policy change diffs the config rather than the record.

Event categories, per symbol and table: `label-added` / `label-removed`, `declared-added` / `declared-removed`, `materialised` (a declared label became proven — one event, never a removal plus an addition), `exhaustive-lost` / `exhaustive-gained`, `symbol-added` / `symbol-removed`, plus `regeneration` and `missing-snapshot`. A removal whose current side is non-exhaustive is **hedged**: "possibly more" cannot prove an absence. A symbol carrying nothing produces no event (it exists only under `--full`) but is still counted in the footer, so a rename balances as one addition and one removal.

The gate reads those categories. `symmetric` (default) fails on any event; `additions` fails only on `symbol-added`, `label-added`, `declared-added`, `exhaustive-lost`, `regeneration` and `missing-snapshot` — the last two under both gates, because an incomparable record is not something to ratchet against. An event is **tolerated** when the policy discharges every label it carries (a symbol event carries the symbol's whole set); a tolerated event is reported under its own heading and does not gate unless `--strict-tolerated`. `--no-tolerated-effects` judges as if the list were empty. An event carrying no label — an exhaustiveness transition, a regeneration — can never be tolerated. Additions are judged per origin when the caller supplies the current side's undischarged index (§ Discharge by policy); everything else is judged by label.

`rigor effects explain` answers the reach half from the same graph: a breadth-first walk over `EffectTable::Entry#edges` to the first method whose *direct* summary proves the label, ending at that method's origin (`Rigor::Effects::PathFinder`). Shortest, so a reviewer gets the tightest explanation available. A `methods:` change has no path — the label came from the unit's own body — so what explains it is the origin itself.

The snapshot commands run the same analysis the report runs, and neither emits a diagnostic nor enters `rigor check`'s stream.

### Positions on a drift row

Every row that names a symbol names where that symbol is defined: `Change#init_path  + io.files.write  (app/models/change.rb:41)`, one parenthetical carrying the position and — under `tolerated:`, which pools both tables — the event's own table. The `--format json` events carry the same thing as a `sources` array of `{path, line}`, because a bot annotating a pull request is the consumer with the most use for a position and the least ability to find one itself.

The two halves come from different places, and that is the whole design. The **file** is `Runner#effect_sources`, which rides the cached summary entry and costs nothing. The **line** is in no value these commands hold: the `def`-position tables `EnvelopeCheck::Positions` reads are built by one Prism parse of every project file, which is exactly what [ADR-104](../adr/104-effects-boot-slim-probe.md) removed from this path — a warm `rigor effects check` is fast *because* it never parses the project. So `Effects::DefinitionLines` parses the drift's own files and nothing else, indexing a file the first time a printed row asks about it: a fresh report parses nothing, and the cost is proportional to the drift rather than to the project. That is [#479](https://github.com/rigortype/rigor/pull/479)'s `DeferredPositions` shape one layer up, and it can be one layer up because the caller already knows the file.

A served run and an analysing one name the same line for the same reason the served table is trusted at all: the entry is validated against its dependency files' digests, so a source file that moved since the recorded run is a decline, not a stale position.

Three answers are deliberately absent, and each keeps the file rather than inventing a line: a method with no Ruby `def` (a synthesized accessor — the same degradation `Positions` makes when it falls back to the class's own source), a key the file's constant nesting cannot spell without the resolution an engine-free path does not have, and a file that does not parse. **A `symbol-removed` row carries no position at all**, and cannot: `effect_sources` is the current run's, and a method the run no longer sees was never defined by it. Recording positions into the document would answer that one row, at the cost of making the record a function of where code sits — the property [§ Origins](#origins) keeps it free of, and the one [#434](https://github.com/rigortype/rigor/issues/434) shrank the file by 39 % to protect.

## Failure isolation

The collector and the propagator are fail-soft at three levels, and none of them may alter or fail a check:

| Level | On an exception |
| --- | --- |
| one unit's scan | that method is recorded non-exhaustive with `collector-error`; its siblings are unaffected |
| one file's scan | the file contributes an empty collection marked `failed?`; other files are unaffected |
| propagation | the table is empty |

## Caching

One cache, two identities, one extra slot (ADR-103 WD13). There is no second store: both existing stores already digest the whole resolved configuration, so a project that adds `effects:` invalidates nothing — the block is deliberately **absent** from `Configuration#to_h`, and that absence is what makes the two identities independent rather than a redundancy to be tidied away.

The **diagnostics identity** is the ordinary one. Collection is observational, so a diagnostics entry computed with collection on is valid for a run with it off and vice versa, and nothing in this section may invalidate, rewrite or reshape that entry.

The **effects identity** is the diagnostics identity plus the five inputs that change what a summary *means* without moving one analyzed byte: the **summary schema version** (a literal component, currently `schema:5`, bumped whenever a field is added to what a `FileCollection` persists or whenever edge resolution itself moves — an entry written before `Summary#unclaimed?` existed restores with the bit false, which is the direction emission must never guess, and an entry written before the `new` rule in § Propagation serves a closure resolved under the old one, so such an entry must not be served at all rather than read carefully), the vocabulary version (`Registry#vocabulary_version`), the catalogue identity (`Catalog#identity` — its schema and a content digest of `data/effects/core.yml`), the digest of the `effects:` block, and the **plugin fact digest** (`PluginFacts#digest` — every compiled label, attribution, edge and preset with the plugin that contributed it, #387; a plugin upgrade that re-colours `perform_later` re-colours summaries the source never moved). `Rigor::Effects::Identity` is the one place it is computed, in two spellings of the same inputs: `.digest` (a hex string, for a store with no descriptor of its own) and `.descriptor` (the run's key descriptor composed with one `configs:` entry carrying that digest). `Snapshot.config_digest` — the snapshot header's `config_digest` — is the same method, so the committed record and the cache key can never disagree about which `effects:` block produced it.

The unit of persistence is the **per-file `FileCollection`** — that is what per-file reuse is sound over, and it is all the ADR-46 incremental snapshot may carry: a recheck re-collects a partial closure, which a stored table cannot serve. The whole-run cache additionally persists the **propagated table**, because its invalidation already is what a stored closure needs — every analyzed file through the post-run dependency descriptor, every meaning input through the effects identity — so a warm hit re-runs neither the merge nor the fixpoint. An empty table stored over non-empty summaries would freeze one run's fail-soft propagation failure into every warm hit, so the writer stores no table in that corner and the hit re-runs the fixpoint from the collections instead.

The whole-run cache spends **two entries under one key descriptor and one dependency descriptor** (#482), because what a warm run reads and what a warm run stores are different sets. The summary entry carries the table, the unit sources and the merged as-written superclass table — everything a warm consumer asks for; the collections entry carries the per-file form that only an incremental recheck and the fail-soft re-propagation need. Splitting them is what lets a warm run skip a blob that is 4.8 MB on a monorepo, and the collections stay reachable behind a **loader**, forced by `Runner#effect_collections_by_path`, so a consumer the split did not anticipate loads them rather than reading an empty table. The summary is written last: a run interrupted between the two leaves collections whose summary miss simply re-collects, never a summary whose collections are absent.

Three slots carry it:

| Store | Slot | Keyed by |
| --- | --- | --- |
| ADR-45 whole-run cache | producer `analysis.run-effects-table` — the table, sources and ancestry a warm run serves from | `Effects::Identity.descriptor` — the `analysis.run-diagnostics` key descriptor plus the effects entry |
| ADR-45 whole-run cache | producer `analysis.run-effects` — the per-file collections, read lazily | the same descriptor |
| ADR-46 incremental snapshot | `Payload#effect_collections` + `Payload#effects_identity` (`SCHEMA` 12) | the snapshot's own global fingerprint, then the identity compared on restore |

A run with collection **on** is no longer excluded from the whole-run result cache. It consults the effects slots first, because those are what can force work, and in cost order: the summary entry serves outright; its absence is not yet a miss, because a fail-softed run and a pre-split entry both leave collections alone, so the second lane adopts those and re-runs the fixpoint over them; only when neither answers does the run re-analyze (collection is observational, so the only way to collect is to analyze) and write both. Either way the diagnostics slot decides for itself — an effects miss whose diagnostics entry is warm serves the warm diagnostics, and both effects entries validate against the same post-run dependency descriptor, so exactly the file set that invalidates diagnostics invalidates summaries.

An entry whose effects slot is missing, differently identified, or corrupt is a miss **for effects consumers only**. A run with collection **off** never reads or writes the slot: `rigor check` is byte-identical, its cache key is unchanged, and the ADR-87 boot-slim probe still serves it from `analysis.run-diagnostics` without loading the engine.

### The boot-slim probe and the two out-of-band passes

The envelope judgment is recomputed every run and never stored (§ *Where the pass runs*), so `analysis.run-diagnostics` is exactly the slot that does **not** carry it. `rigor check`'s ADR-87 WD4 probe serves that slot without loading the engine, which is the code that would have appended them — so for its first three releases it dropped every `effect.envelope-exceeded` a project could earn on every warm run, and only on a warm run (issue #428). Silence read as success, and the manual's recommended CI setup — cache `.rigor/cache` between builds — is precisely the configuration in which the check never ran after the first build.

A probe that serves a slot answers for what the slot omits. `effect.envelope-exceeded`, `effect.liskov-widened` and `effect.unknown-label` read the propagated table and the cross-file discovery tables; nothing engine-free can recompute them, and serving the slot without them is the false negative above, so the probe **declines** the whole run for a project that could earn one. (Until v0.5.0 a second out-of-band pass, the retired `effect.annotations-unchecked`, was a glob and a regex and the probe reproduced it.)

The decline is measured off the **declarations** — the four `effects:` policy lists, and whether the signature tree carries an `ANNOTATION_HINT` match at all — never off what they would judge to, because the judgment is the thing the probe cannot reach. Over-declining costs a fast lane for a run the full path still serves out of its two warm slots — measured on redmine (347 files, one `app/helpers/**/*.rb` stanza, 343 findings), a warm run goes 0.25 s → 0.93 s against 8 s cold — and under-declining is the bug. A project with `effects:` on and no declaration anywhere keeps the fast path unchanged, which is also the shape [#409](https://github.com/rigortype/rigor/issues/409)'s default-on flip lands in. Reproducing the residual costs the signature walk on every hit instead: unmeasurable at 200 `.rbs` files, about 40 ms at 2,000.

Consequently `rigor effects` and the snapshot verbs go through the same cache `rigor check` does: after a `rigor check` under a configured `effects:` block, `rigor effects check` in the same job is a warm hit, and never re-collects.

Those surfaces have a probe of their own (ADR-104, `Analysis::EffectsCacheProbe`), and it is the same shape one question further out: the report and the snapshot verbs read the summary entry directly and never load the engine at all. What makes an engine-free key possible is that the effects identity is a pure function of things the engine does not produce — the diagnostics key descriptor the ADR-87 probe already computes, the shipped vocabulary and catalogue, the `effects:` block, and `PluginFacts#digest`, which is computed from the plugins' class-level declarations before the project's superclass table is even assigned to the object, so a run with no discovery tables digests the same value as one with them. `#prepare` is therefore not run: a plugin's contributions are fixed by `init`, which the loader runs, and `#prepare` is the half that parses routes and walks worker trees.

What the surfaces may serve is bounded by the same rule the two out-of-band passes above illustrate: **a probe may serve a surface only when every answer that surface can give is reproducible from stored values and declarations alone.** The report qualifies because it reads the table and the sources and nothing else — the envelope diagnostics an analysing run also computes are discarded by it — and the snapshot verbs because `Snapshot.build` takes exactly the table, the sources and the vocabulary, with `explain`'s edge paths already inside the stored table. Adding an effects answer computed from live analysis state means adding a field to the summary entry or a decline to the probe, in the same commit; the specs pin it by asserting `$LOADED_FEATURES` carries no engine entry on a served run, against an analysing control that loads ~90.

The `--incremental` snapshot's `effects_identity` is deliberately **plugin-blind** (`IncrementalSession#current_effects_identity` omits `plugin_facts:`), because it is compared on restore, before any plugin is loaded, and a sighted digest would never match a blind one. The plugins' contribution is gated separately, after the plugins load. The snapshot also carries `effect_plugin_digest`, the `PluginFacts#digest` of the run that collected its collections. A recheck compares that digest with its own runner's once the run is done. If they differ, or the stored one is unknown, and the recheck served any collection, it discards its answer and re-baselines (`IncrementalSession#rebaseline_recheck`, which `--incremental` reports as cold). The gate matters because a plugin stamps its attributions and edges into a file's collection when the file is collected, and what it contributes can follow project state no file digest covers: rigor-activejob's `perform_later` edge follows `config.active_job.queue_adapter`. The language server's in-process session runs the same comparison on every recheck. A plugin whose contribution moves without moving `PluginFacts#digest` is outside this gate; the digest covers every attribution, edge, label, entry point and declared ancestry a plugin hands over.

An ADR-46 recheck re-collects only the changed closure and serves every other file's collection from the snapshot; the fixpoint runs over the merged whole, so a leaf edit moves the reach of a caller in a file the recheck never opened. A restored snapshot whose `effects_identity` differs from this run's — a vocabulary bump, a re-audited catalogue row, an `effects:` edit, or a snapshot written with collection off — declines reuse and takes a full baseline: a recheck re-collects only the closure, so a partial re-collection could not be closed into a whole-project fixpoint. That is the incremental spelling of "an effects miss recomputes effects", and it is never paid by a run with collection off. The recheck's own runner closes its graph over that same merged whole: the session hands it the collections it serves for the files outside the closure (`Runner` `served_effect_collections:`, the effects twin of `served_per_file_diagnostics:`), and the `--verify-incremental` subset run likewise, so the envelope pass a recheck runs judges the whole project. Before [#1898](https://github.com/rigortype/rigor/issues/1898) it judged only the closure's collections, and a recheck that left the declaring file out — no change at all, or an unrelated edit — dropped the `effect.envelope-exceeded` row the baseline reported.

Typing consumers (WD9) fork the identity as `BleedingEdge`-style features with their id in the analysis-cache key. Collection being on must never fork it.

## Parallelism

A collecting run is pinned to the fork backend when `fork` is available, for the same reason a `record_dependencies` run is: only the fork path marshals per-worker side tables back, and the Ractor messages carry no side-table channel. Without `fork` it degrades to sequential, which collects correctly through the runner's own `analyze_file`.
