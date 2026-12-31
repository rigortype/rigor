# frozen_string_literal: true

require_relative "type"
require_relative "environment"
require_relative "scope/discovery_index"
require_relative "scope/raise_edge"
require_relative "typing_state"
require_relative "memo_audit"
require_relative "read_audit"
require_relative "scope/resolution_chain"
require_relative "inference/definer_resolution"
require_relative "inference/in_effect_refinements"
require_relative "analysis/fact_store"
require_relative "analysis/dependency_recorder"
require_relative "analysis/carrying_cache"
require_relative "inference/expression_typer"
require_relative "inference/flow_tracer"
require_relative "inference/optimistic_origin"
require_relative "inference/statement_evaluator"
require_relative "inference/def_node_resolver"
# Issue #2608 — read by `MutationWidening` at a remover call, which only an analysis makes; loaded with the engine
# so the engine-free value layer that requires `MutationWidening` stays as small as it was.
require_relative "inference/remover_narrowing"
require_relative "inference/alias_mutation_floor"

module Rigor
  # Immutable analyzer scope: holds local-variable bindings and a reference to the surrounding Environment. State
  # changes return new scopes through explicit transition methods (#with_local). The central query is
  # #type_of(node), the Rigor counterpart of PHPStan's $scope->getType($node).
  #
  # See docs/internal-spec/inference-engine.md for the binding contract.
  # rubocop:disable-next Metrics/ClassLength,Metrics/ParameterLists
  class Scope
    attr_reader :environment, :locals, :fact_store, :self_type,
                :ivars, :cvars, :globals,
                :indexed_narrowings, :method_chain_narrowings,
                :declaration_sourced, :published_constant_sourced,
                :source_path, :discovery, :struct_fold_safe_locals,
                :opaque_block_self, :block_self_unknown, :singleton_class_body, :lexical_nesting,
                :dynamic_origins, :local_origins, :ivar_origins,
                :void_origins, :plugin_typed_calls,
                :optimistic_origins, :optimistic_locals, :optimistic_ivars, :construction_facts, :report_doubts,
                :sequence_doubts, :repeated_or_writes, :match_frame,
                :constant_narrowings, :guard_records, :bot_guard_classes, :declared_refinements

    # ADR-53 Track A — the seed-time discovery tables live on the {DiscoveryIndex} the scope carries by a single
    # reference; the per-table readers stay on Scope so engine call sites and plugins are unaffected by the
    # extraction. The whole index is swapped in one transition through {#with_discovery}.
    #
    # `declared_types` carries the identity-comparing `Prism::Node => Rigor::Type` declaration overrides
    # `ExpressionTyper#type_of(node)` MUST consult before any other dispatch (a `module Foo` / `class Bar` header
    # types as `Singleton[<qualified path>]` rather than `Dynamic[Top]`).
    def declared_types = @discovery.declared_types
    def class_ivars = @discovery.class_ivars
    def class_cvars = @discovery.class_cvars
    def program_globals = @discovery.program_globals
    def discovered_classes = @discovery.discovered_classes
    def in_source_constants = @discovery.in_source_constants
    def discovered_methods = @discovery.discovered_methods
    def discovered_def_nodes = @discovery.discovered_def_nodes
    def discovered_singleton_def_nodes = @discovery.discovered_singleton_def_nodes
    def discovered_def_sources = @discovery.discovered_def_sources
    def discovered_singleton_def_sources = @discovery.discovered_singleton_def_sources
    def discovered_method_visibilities = @discovery.discovered_method_visibilities
    def discovered_parameter_envelopes = @discovery.discovered_parameter_envelopes
    def discovered_superclasses = @discovery.discovered_superclasses
    # Issue #3538 — `{name a compact header has by its nesting => name the fold settled for it}`.
    def header_anchors = @discovery.header_anchors

    # Issue #1097 — `{file path => [[start_offset, end_offset, name, kind, owner], ...]}`, the def /
    # block / lambda body ranges {singleton_def_shadows_call?} / {instance_def_shadows_call?} order a
    # project-defined override against.
    def discovered_deferred_ranges = @discovery.discovered_deferred_ranges
    # Issue #1120 — `{refined class name => {method name => [refining module names]}}`: what each
    # `refine X do … end` block defines, visible only where a `using` of its module is in effect.
    def discovered_refinements = @discovery.discovered_refinements

    # Issue #1673 (ADR-121 WD1) — the in-effect refinements at `node`: the refining-module names whose refinements
    # Ruby applies there, ordered so a later activation comes later (the later one wins), each once at its first
    # position, each `using`'d module expanded through its includes and prepends in CRuby's activation order.
    # `declared` is a block source's modules, appended and expanded on the same terms; it defaults to this scope's
    # {#declared_refinements}, a plugin-declared refined block's (#1667). An entry may be
    # `Inference::InEffectRefinements::UNKNOWN`, which means any refinement may be in effect. A node another file
    # wrote (a callee body typed under this file's scope) answers `declared` alone. Reads include edges, so it records
    # the dependencies `Inference::InEffectRefinements.activated_modules` names; a consumer that asks for a method
    # name also records `refinement:<name>` (`Inference::InEffectRefinements.refining_modules`).
    def in_effect_refinements(node, declared = @declared_refinements)
      Inference::InEffectRefinements.for_node(self, node, declared)
    end

    # Issue #1367 — the project's `Inference::GlobalWriteCensus`, a `Set` of frozen entries.
    def discovered_global_write_census = @discovery.discovered_global_write_census
    def discovered_includes = @discovery.discovered_includes
    # Issue #1123 — `{qualified class or module name => [module names it `prepend`s, as written]}`, in
    # instance-ancestor search order (nearest prepend first). The one table that tells a `prepend` from an
    # `include`: {ResolutionChain} reads it to put a prepended module ahead of the class.
    # The plugin-facing view: each class's prepends once, nearest first. The discovery index itself keeps every
    # statement (a repeated `prepend` is a no-op in Ruby, the first statement winning), and the resolution chain
    # reads that raw list.
    def discovered_prepends = @discovery.discovered_prepends.transform_values { |names| names.uniq.freeze }.freeze
    def discovered_extends = @discovery.discovered_extends
    def discovered_class_sources = @discovery.discovered_class_sources
    # Issue #644 — `{qualified constant name => declaring files}`; seeded only on an ADR-46 recording run.
    def constant_sources = @discovery.constant_sources
    def published_constant_names = @discovery.published_constant_names
    def local_constant_names = @discovery.local_constant_names

    # Issue #617 — the census names sharing `name`'s last segment that bind, spelled as the census spells
    # them (a `*::LIMIT` wildcard included), so the caller still decides which of them a reference resolves
    # to. A `||=`-only name is left out while no other file memoizes its segment: the memoization idiom's
    # own write, however often one file repeats it, is not what binds it.
    def bound_constant_names(name)
      @discovery.constant_writers[name.split("::").last] || EMPTY_BOUND_CONSTANT_NAMES
    end

    # Issue #1290 — the census names sharing `name`'s last segment that some write other than a memo `||=`
    # assigns: the ones that shadow an outer constant of the name, so the lexical ladder stops at them
    # (`Reflection.resolve_constant_type`). That asks once per constant reference, so a bare name is looked up
    # as it stands rather than split, and a qualified one is sliced after its last `::` rather than split into
    # an Array of every segment ([#1502](https://github.com/rigortype/rigor/issues/1502)). The two agree on every
    # name a parsed constant path spells. Only the `Foo::` Prism recovers from a syntax error differs, and no
    # file with a parse error is typed.
    def shadowing_constant_names(name)
      separator = name.rindex("::")
      segment = separator ? name[(separator + 2)..] : name
      @discovery.constant_shadowers[segment] || EMPTY_BOUND_CONSTANT_NAMES
    end

    EMPTY_BOUND_CONSTANT_NAMES = [].freeze
    private_constant :EMPTY_BOUND_CONSTANT_NAMES

    # Issue #667 — the instance-variable names of `class_name` whose class-ivar seed comes from a foreign
    # published constant (`@mode = AppConfig::MODE` in `initialize`, read in a sibling method).
    # `StatementEvaluator#seed_instance_ivars` stamps the flow mark for these at method-body entry, the way
    # ADR-58's seed stamps its own; a method-local write or narrowing then drops it through `with_ivar`.
    def published_constant_ivars_for(class_name)
      @discovery.published_constant_ivars[class_name] || EMPTY_PUBLISHED_CONSTANT_IVARS
    end

    # Issue #3443 — the class-variable twin of {#published_constant_ivars_for}: the cvar names of `class_name`
    # whose class-cvar seed may come from a foreign published constant. `StatementEvaluator#seed_class_cvars`
    # stamps the flow mark for these at method-body entry; a method-local write then drops it through `with_cvar`.
    def published_constant_cvars_for(class_name)
      @discovery.published_constant_cvars[class_name] || EMPTY_PUBLISHED_CONSTANT_IVARS
    end

    # Issue #644 — true when the constant reference `name` (as written: `MODE` or `AppConfig::MODE`) is
    # published by the cross-file value-constant table and is NOT assigned by the file being analysed: a
    # value this file's author cannot see the declaration of. {Analysis::CheckRules::PublishedConstantGuard}
    # is the only caller — a rule MUST ask through the guard rather than re-derive the question here, exactly
    # as ADR-58's mark is asked through `DeclarationSourcedGuard`.
    #
    # The two halves match at deliberately different granularities, because the two errors are not
    # symmetric. The PUBLISHED half matches on the last segment and so over-answers (a reader of a nested
    # `MyApp::MODE` answers true for a top-level `MODE`) — over-answering only ever WITHHOLDS a firing, the
    # safe direction, and it is the grammar the ADR-46 negative keys already use. The LOCAL half is an
    # exemption, so over-answering there would UN-withhold: matching it on the last segment too would let an
    # unrelated `Local::MODE` in this file make a read of `AppConfig::MODE` fire.
    #
    # Issue #3437 — the exemption therefore matches the names the reference can RESOLVE to where it is written,
    # not the spelling, not the last segment and not a suffix. A reference spelled `R` names `<entry>::R` for
    # an entry of {#constant_lookup_namespaces} (this scope's `Module.nesting`, then the enclosing class's
    # project ancestors), or the top-level `R`, and a local assignment exempts it only when it IS one of those
    # names. Inside `module AppConfig`, `Nested::X` is the file's own `AppConfig::Nested::X` and `OWNED` inside
    # `module Owner` is `Owner::OWNED`, so both stay exempt; a top-level `MODE` in a file that assigns
    # `M::MODE` is not, because no rung of its lookup reaches `M`. A reference written with a leading `::`
    # (`rooted:`) names the top level alone, as it does for the typing ladder.
    #
    # Every such name ends with `::` plus the spelling, so the relation is a subset of the suffix relation this
    # replaced (it stays below as the pre-filter): the change can only withhold. It joins already-qualified
    # names and resolves nothing, and is deliberately not a second lexical ladder: the engine's ladder
    # (`Reflection.resolve_constant_type`) answers with a TYPE and not with the candidate that won, and
    # reimplementing the walk here is the very thing that made the receiver resolution wrong once already.
    # Not asking which candidate WINS leaves one over-answer: a file that assigns the top-level `MODE` and reads
    # `MODE` inside `module M`, where another file assigns `M::MODE`, is exempt although the read is the other
    # file's constant.
    #
    # Issue #667 — a third answer sits beside those two. `MODE2 = AppConfig::MODE` is assigned by this file,
    # so the exemption above releases it, yet its value is still one the author never saw: the alias only
    # renames the foreign declaration. `published_constant_alias_names` holds the last segments of exactly
    # those aliases, and matching on the last segment over-answers in the WITHHOLDING direction, which is the
    # safe one.
    #
    # Issue #3199 — the answer turns on another file's publication of the last segment, so the question records
    # the ADR-46 `constant:<segment>` name edge itself, whatever it answers. The guard asks it about spellings no
    # typing step reads (a `defined?(B::X)` probe, a callee body the one hop scans), and an edge left to the read
    # would let an `--incremental` run keep a verdict the moved publication no longer earns.
    def published_constant?(name, rooted: false)
      Analysis::DependencyRecorder.read_last_segment(:constant, name) if Analysis::DependencyRecorder.active?
      names = @discovery.published_constant_names
      return true if published_constant_alias?(name)
      return false if names.empty?
      return false unless names.include?(name.split("::").last)

      !locally_declared_constant?(name, rooted)
    end

    def published_constant_alias?(name)
      aliases = @discovery.published_constant_alias_names
      !aliases.empty? && aliases.include?(name.split("::").last)
    end
    private :published_constant_alias?

    # The top-level name is every unrooted lookup's last rung and a rooted reference's only one. The suffix
    # scan is the relation issue #3437 narrowed, kept as the pre-filter: no namespace can qualify the reference
    # into a local name unless some local name ends with it, so a file that assigns no such name never asks for
    # the chain or the ancestors.
    def locally_declared_constant?(reference_name, rooted)
      local = @discovery.local_constant_names
      return false if local.empty?
      return true if local.include?(reference_name)
      return false if rooted

      suffix = "::#{reference_name}"
      return false unless local.any? { |name| name.end_with?(suffix) }

      constant_lookup_namespaces.any? { |entry| local.include?("#{entry}#{suffix}") }
    end

    # Issue #3437 — the namespaces whose OWN constants an unrooted reference written in this scope can name
    # before the top level, read from what the typing ladder reads: its step 1's `Module.nesting`
    # (`Reflection.lexical_nesting_chain`, the single owner of that chain), then the project entries of the
    # enclosing class's `:constants` resolution chain, which its step 2 walks. The list names candidates and
    # resolves none, so the order the ladder settles between two ancestors does not matter here.
    #
    # A body whose chain was recorded EMPTY is written at the top level and gets no entry: Ruby's cref there is
    # `Object`, and the caller-derived rungs issue #716 keeps below the top level are a deliberate unsoundness
    # of the typing ladder that an exemption must not inherit. An ancestor only RBS declares is left out: the
    # question is about names this file assigns, and the ladder does not expand such an entry either.
    def constant_lookup_namespaces
      nesting = Reflection.lexical_nesting_chain(self)
      owner = self_type.class_name if self_type.is_a?(Type::Nominal) || self_type.is_a?(Type::Singleton)
      return nesting if nesting.empty? || owner.nil? || owner.empty?

      ancestors = ResolutionChain.for(self, owner, :instance, :constants)
      ancestors.record(self)
      nesting + ancestors.entries.filter_map(&:name)
    end
    private :locally_declared_constant?, :constant_lookup_namespaces

    def data_member_layouts = @discovery.data_member_layouts
    def struct_member_layouts = @discovery.struct_member_layouts
    # ADR-67 WD3 — call-site-inferred parameter types, keyed by `[class_name, method_name, kind]`.
    # `build_method_entry_scope` consults this to seed an undeclared `def` parameter with the union of its resolved
    # call-site argument types (precision-additive; an RBS-declared parameter always wins). Empty unless a
    # collection pass seeded it.
    def param_inferred_types = @discovery.param_inferred_types
    # ADR-84 WD2 — the per-run identity token the user-method return memo buckets on (nil outside runner-seeded
    # scopes; the memo then falls back to the per-file `discovered_def_nodes` identity).
    def run_generation = @discovery.run_generation

    # Narrowing key for an indexed read `receiver[key]` where both the receiver and the key are stable enough to
    # address. The value of the map at this key is the narrowed type the next read at the same address MUST
    # observe.
    #
    # - `receiver_kind` ∈ `{:local, :ivar}` — the analyzer only tracks reads against a local or instance variable
    #   today.
    # - `receiver_name` is the variable's Symbol.
    # - `key` is the Ruby value of the literal index (Symbol / String / Integer). Non-literal keys
    #   (`params[field]`) have no stable address for a recorded value. A `key?` guard with a non-literal key
    #   (issue #1703) records an {Inference::KeyPresenceGuard::KeyExpr} here instead, with `receiver_kind`
    #   `:const` allowed; its entry marks presence only.
    IndexedKey = Data.define(:receiver_kind, :receiver_name, :key)

    # Narrowing key for a no-arg / no-block method-call chain `receiver.method_name` (a "single-hop" chain).
    # The value of the map at this key is the narrowed type the next read of the same chain MUST observe —
    # typically the post-`is_a?(C)` narrowing established on a predicate edge.
    #
    # - `receiver_kind` ∈ `{:local, :ivar}` — the analyzer only tracks chains rooted at a local or instance
    #   variable today (Law-of-Demeter-style single-hop).
    # - `receiver_name` is the root variable's Symbol.
    # - `method_name` is the no-arg method invoked on the root.
    #
    # Chains with arguments (`x.first(3)`), with a block (`x.detect { ... }`), or with intermediate links
    # (`x.foo.bar`) are NOT recorded; each loses stability for different reasons (args / block alter the call's
    # return; multi-hop loses the LoD guarantee).
    ChainKey = Data.define(:receiver_kind, :receiver_name, :method_name)

    EMPTY_VAR_BINDINGS = {}.freeze
    EMPTY_INDEXED_NARROWINGS = {}.freeze
    EMPTY_CHAIN_NARROWINGS = {}.freeze
    # ADR-58 WD1 — the set of variable references whose binding's `nil` constituent is *declaration-sourced*: it
    # arrives only via the class-ivar index seed (a ctor `@x = nil` written in another method), never through a
    # method-local write, narrowing, or parameter. Members are frozen `[kind, name]` pairs (`[:ivar, :@x]`,
    # `[:local, :r]`). `possible-nil-receiver` consults this set and declines to fire when the receiver's
    # optionality is purely declaration-sourced — the working program's cross-method invariant is assumed per the
    # robustness principle. Any flow-live touch (write / narrowing) drops the mark, so the diagnostic keeps firing
    # exactly as before on flow-observed nil.
    EMPTY_DECLARATION_SOURCED = Set.new.freeze
    # ADR-48 Struct slice 3 — the per-body set of local names whose struct member reads are fold-safe (provably
    # never mutated / aliased / escaped). A static per-scope context like {#source_path}: inherited unchanged
    # through flow transitions and ignored by `==` / `hash`.
    EMPTY_FOLD_SAFE = Set.new.freeze
    # ADR-82 WD1 — provenance propagation across the receiver-node lookup. `local_origins` / `ivar_origins`
    # map a `name` to the {Inference::DynamicOrigin} cause of the `Dynamic` value currently bound to
    # it, so a downstream dispatch whose receiver is a bare `x` / `@x` read resolves to why that value is
    # dynamic (the cause was recorded on the *assignment*'s rhs node, which the receiver-read node is not).
    # Advisory metadata like {#dynamic_origins}: ignored by `==` / `hash` (never varies a flow decision) and
    # threaded by reference through transitions; reset per method body (a fresh entry scope drops it), so the
    # name keys never collide across bodies.
    EMPTY_ORIGINS = {}.freeze
    # Issue #667 — the set of variable references currently bound to a value COPIED out of a constant the
    # project published and this file does not declare. Members are frozen `[kind, name]` pairs, the same
    # spelling {EMPTY_DECLARATION_SOURCED} uses, but a DELIBERATELY SEPARATE carrier: this mark joins by
    # UNION where ADR-58's kinds intersect, and it answers a different question (what a value's *constancy*
    # rests on, not what a binding's *optionality* rests on) for a different consumer. Folding it into the
    # ADR-58 set would be the third establishing transition its *Non-transitivity* passage reserves as a
    # decision, on a Set that already carries two opposite join policies.
    EMPTY_PUBLISHED_CONSTANT_SOURCED = Set.new.freeze
    # Issue #667 — the empty answer of {#published_constant_ivars_for} (and, #3443, of
    # {#published_constant_cvars_for}), so a class with no such variable (every class in a project that publishes
    # nothing) allocates none.
    EMPTY_PUBLISHED_CONSTANT_IVARS = Set.new.freeze
    # The index `||=` sites of a repeating block body whose slot an earlier run of the body may have filled,
    # keyed by node identity and laid at the body's entry by a block-return pass or by `StatementEvaluator`'s
    # statement and write-back passes ({#with_repeated_or_writes}; `Inference::RepeatedOrWrites` decides which).
    # The memoizing `||=` reading (`StatementEvaluator#index_compound_write_value`) is withheld at such a site.
    # The mark belongs to the site, so no rebind or narrowing of a variable drops it, and a join keeps a site
    # either arm holds: the mark only ever withholds that reading, whose answer is the narrower one.
    EMPTY_REPEATED_OR_WRITES = {}.compare_by_identity.freeze
    # Issue #1429 — the narrowing a guard leaves on a constant reference (`STDOUT.is_a?(StringIO)`, `if CONFIG`),
    # keyed by the reference's spelling ({Inference::Narrowing.constant_key}: `"STDOUT"`, `"::Foo::BAR"`). A constant
    # has no binding of its own in the scope, so the table is what a read in the guarded edge answers
    # (`ExpressionTyper#type_of_constant_read`); a spelling it does not hold resolves as before.
    EMPTY_CONSTANT_NARROWINGS = {}.freeze
    # Issue #1429 — what each global and constant a guard narrowed was bound to before the guard, keyed
    # `[:global, :$name]` / `[:constant, key]`. Ruby may rebind a global (or `const_set` a constant) whenever code the
    # analysis cannot see runs, so a call or block that may run project or unresolved code restores each recorded
    # binding to the union of this pre-guard type and its narrowed one ({#forget_guard_narrowings}). A write drops
    # the record ({#with_global}), and a name the frame-local special-variable machinery owns is never recorded.
    # Issue #1446 — a class guard's narrowing of an instance variable is recorded too, keyed `[:ivar, :@name]`
    # ({#with_guarded_ivar}), since that code may reach `self` and rebind it; a write drops it ({#without_ivar_guard}).
    EMPTY_GUARD_RECORDS = {}.freeze
    # Issue #1446 — the classes a class guard narrowed a receiver to where the narrowing left it `bot`, keyed like
    # {EMPTY_GUARD_RECORDS} with `[:local, :name]` too: `return unless @cb.is_a?(Proc)` binds `@cb` to `bot` when the
    # guard is disjoint from its binding, but the value that passes it is a `Proc` (or a subclass of one), and a call
    # on it dispatches on that class. `Inference::GuardRebinding` reads the class a `bot` receiver runs its methods
    # on from here ({#bot_guard_classes_for}); a `bot` no class guard produced has no entry. A write or another
    # narrowing of the name drops its entry, and a join keeps one only both arms hold.
    EMPTY_BOT_GUARD_CLASSES = {}.freeze
    private_constant :EMPTY_VAR_BINDINGS, :EMPTY_INDEXED_NARROWINGS,
                     :EMPTY_CHAIN_NARROWINGS, :EMPTY_DECLARATION_SOURCED,
                     :EMPTY_FOLD_SAFE, :EMPTY_ORIGINS, :EMPTY_PUBLISHED_CONSTANT_SOURCED,
                     :EMPTY_PUBLISHED_CONSTANT_IVARS, :EMPTY_REPEATED_OR_WRITES,
                     :EMPTY_CONSTANT_NARROWINGS, :EMPTY_GUARD_RECORDS, :EMPTY_BOT_GUARD_CLASSES

    # ADR-129 WD1 — the four advisory tables are bound Tables: each is an identity Hash one file's scopes share by
    # reference (a fresh body scope may start its own; {#with_isolated_side_tables} copies them), so a journal record
    # names the store beside the node. Every entry read and write goes through the methods below, which log it while a
    # capture is open; handing a store to a new Scope is not an entry read.
    DYNAMIC_ORIGINS = TypingState.table(
      :dynamic_origins,
      bound: true,
      reason: "node => DynamicOrigin cause; typing records it and reads it back for receiver provenance"
    )
    VOID_ORIGINS = TypingState.table(
      :void_origins, bound: true, reason: "node => VoidOrigin site; recorded by dispatch, read by the value-use rule"
    )
    PLUGIN_TYPED_CALLS = TypingState.table(
      :plugin_typed_calls, bound: true, reason: "node => true where a plugin's dynamic_return answered the call"
    )
    OPTIMISTIC_ORIGINS = TypingState.table(
      :optimistic_origins,
      bound: true,
      reason: "node => OptimisticOrigin cause; typing records it and reads it back to keep a value nil-free"
    )
    SEQUENCE_DOUBTS = TypingState.table(
      :sequence_doubts,
      bound: true,
      reason: "node => true for a statement list typed a maybe stale nil or false; `&&` => its falsey-edge members"
    )
    private_constant :DYNAMIC_ORIGINS, :VOID_ORIGINS, :PLUGIN_TYPED_CALLS, :OPTIMISTIC_ORIGINS, :SEQUENCE_DOUBTS
    TypingState.store_field(self, :@dynamic_origins, DYNAMIC_ORIGINS)
    TypingState.store_field(self, :@void_origins, VOID_ORIGINS)
    TypingState.store_field(self, :@plugin_typed_calls, PLUGIN_TYPED_CALLS)
    TypingState.store_field(self, :@optimistic_origins, OPTIMISTIC_ORIGINS)
    TypingState.store_field(self, :@sequence_doubts, SEQUENCE_DOUBTS)

    class << self
      def empty(environment: Environment.default, source_path: nil)
        new(environment: environment, locals: {}.freeze,
            fact_store: Analysis::FactStore.empty, source_path: source_path)
      end
    end

    def record_dynamic_origin(node, cause)
      TypingState.current.log_bound_write(DYNAMIC_ORIGINS, @dynamic_origins, node, cause)
      @dynamic_origins[node] = cause
      self
    end

    # The {Inference::DynamicOrigin} cause recorded at `node`, or nil (ADR-129: a logged Table read).
    def dynamic_origin(node)
      log_advisory_read(DYNAMIC_ORIGINS, @dynamic_origins, node)
    end

    # The {Inference::VoidOrigin} recorded at `node`, or nil (ADR-129: a logged Table read).
    def void_origin(node)
      log_advisory_read(VOID_ORIGINS, @void_origins, node)
    end

    # The {Inference::OptimisticOrigin} cause recorded at `node`, or nil (ADR-129: a logged Table read).
    def optimistic_origin(node, report: false)
      Inference::OptimisticOrigin.read(log_advisory_read(OPTIMISTIC_ORIGINS, @optimistic_origins, node), report)
    end

    # ADR-100 WD3 — records that the value introduced at `node` (a call node) is a `top` recovered from an
    # author-declared `-> void` return, keyed by the origin site (`origin`, an {Inference::VoidOrigin}). The
    # value-context check rule `static.value-use.void` consumes this table. Mirrors {#record_dynamic_origin}
    # exactly: identity-keyed advisory metadata, mutated in place on the shared table (threaded by reference
    # through `#join` / `#rebuild`), excluded from `==` / `hash`, so it never forks a flow-dedup or cache key.
    def record_void_origin(node, origin)
      TypingState.current.log_bound_write(VOID_ORIGINS, @void_origins, node, origin)
      @void_origins[node] = origin
      self
    end

    # Issue #653 — records that a plugin's `dynamic_return` answered the return type for `node`, i.e. that
    # `MethodDispatcher`'s plugin tier (which sits ABOVE `RbsDispatch`) is where the site's type came from.
    # `Analysis::CheckRules` consults it so `call.undefined-method` does not then read the receiver's RBS to
    # prove the same call undefined: the engine already decided the plugin outranks the signature here, and a
    # partially-declared receiver is not a closed world (ADR-5). Mirrors {#record_void_origin} exactly —
    # identity-keyed advisory metadata on a table threaded by reference through `#join` / `#rebuild`,
    # excluded from `==` / `hash`, so it never forks a flow-dedup or cache key.
    def record_plugin_typed_call(node)
      TypingState.current.log_bound_write(PLUGIN_TYPED_CALLS, @plugin_typed_calls, node, true)
      @plugin_typed_calls[node] = true
      self
    end

    # Issue #653 — whether a plugin answered the return type for `node` on this run.
    def plugin_typed_call?(node)
      !log_advisory_read(PLUGIN_TYPED_CALLS, @plugin_typed_calls, node).nil?
    end

    # Issue #4145 — records that the statement list `node` was typed as a value that may be a stale `nil` or `false`
    # ({Inference::SequenceDoubt}). Identity-keyed and set-only, as {#record_plugin_typed_call}'s table is, and no type
    # reads it: {Inference::ReportDoubt} withholds reports on it.
    def record_sequence_doubt(node)
      TypingState.current.log_bound_write(SEQUENCE_DOUBTS, @sequence_doubts, node, true)
      @sequence_doubts[node] = true
      self
    end

    def sequence_doubt?(node)
      true.equal?(log_advisory_read(SEQUENCE_DOUBTS, @sequence_doubts, node))
    end

    # Issue #4165 — the same table holds, for an `&&` node, the members of its value that only its falsey edge put
    # there ({Inference::FalseyEdge}). No key is both: a statement list is no `&&`.
    def record_falsey_edge(node, members)
      TypingState.current.log_bound_write(SEQUENCE_DOUBTS, @sequence_doubts, node, members)
      @sequence_doubts[node] = members
      self
    end

    def falsey_edge_members(node)
      entry = log_advisory_read(SEQUENCE_DOUBTS, @sequence_doubts, node)
      entry if entry.is_a?(Array)
    end

    # Whether {#sequence_doubt?} can hold for a node. While a capture is open it always answers yes, so that each node
    # is asked and the read logged.
    def sequence_doubts?
      !@sequence_doubts.empty? || TypingState.current.capturing?
    end

    # Every keyword past the 31st (`match_frame` and those after it) must keep a literal default. A keyword at
    # that index with a non-literal default makes a call that omits it allocate CRuby's unspecified-keywords record
    # during argument setup, and on CRuby 4.0 a GC started by that allocation frees the values already moved into the
    # keyword locals (ruby/ruby Bug #22500, issue #2850): `Scope.new` stored a freed `match_frame`.
    # `spec/rigor/keyword_gc_safety_spec.rb` holds every method under `lib/` and `plugins/*/lib` to this. See the note
    # at {#rebuild} before adding a field.
    def initialize( # rubocop:disable Metrics/AbcSize, Metrics/MethodLength -- one keyword and assignment per field
      environment:, locals:,
      fact_store: Analysis::FactStore.empty,
      self_type: nil,
      ivars: EMPTY_VAR_BINDINGS,
      cvars: EMPTY_VAR_BINDINGS,
      globals: EMPTY_VAR_BINDINGS,
      discovery: DiscoveryIndex::EMPTY,
      indexed_narrowings: EMPTY_INDEXED_NARROWINGS,
      method_chain_narrowings: EMPTY_CHAIN_NARROWINGS,
      declaration_sourced: EMPTY_DECLARATION_SOURCED,
      published_constant_sourced: EMPTY_PUBLISHED_CONSTANT_SOURCED,
      source_path: nil,
      struct_fold_safe_locals: EMPTY_FOLD_SAFE,
      report_doubts: EMPTY_ORIGINS,
      lexical_nesting: nil,
      dynamic_origins: {}.compare_by_identity,
      local_origins: EMPTY_ORIGINS,
      ivar_origins: EMPTY_ORIGINS,
      void_origins: {}.compare_by_identity,
      plugin_typed_calls: {}.compare_by_identity,
      optimistic_origins: {}.compare_by_identity,
      sequence_doubts: {}.compare_by_identity,
      optimistic_locals: EMPTY_ORIGINS,
      optimistic_ivars: EMPTY_ORIGINS,
      construction_facts: EMPTY_ORIGINS,
      repeated_or_writes: EMPTY_REPEATED_OR_WRITES,
      constant_narrowings: EMPTY_CONSTANT_NARROWINGS,
      guard_records: EMPTY_GUARD_RECORDS,
      bot_guard_classes: EMPTY_BOT_GUARD_CLASSES,
      declared_refinements: Inference::InEffectRefinements::EMPTY,
      # Literal defaults only from here on; see the note above.
      match_frame: nil,
      opaque_block_self: false,
      block_self_unknown: false,
      singleton_class_body: false
    )
      @environment = environment
      @locals = locals
      @fact_store = fact_store
      @self_type = self_type
      @ivars = ivars
      @cvars = cvars
      @globals = globals
      @discovery = discovery
      @indexed_narrowings = indexed_narrowings
      @report_doubts = report_doubts
      @method_chain_narrowings = method_chain_narrowings
      @declaration_sourced = declaration_sourced
      @published_constant_sourced = published_constant_sourced
      @source_path = source_path
      @struct_fold_safe_locals = struct_fold_safe_locals
      @opaque_block_self = opaque_block_self
      @block_self_unknown = block_self_unknown
      @singleton_class_body = singleton_class_body
      @lexical_nesting = lexical_nesting
      @dynamic_origins = dynamic_origins
      @local_origins = local_origins
      @ivar_origins = ivar_origins
      @void_origins = void_origins
      @plugin_typed_calls = plugin_typed_calls
      @optimistic_origins = optimistic_origins
      @sequence_doubts = sequence_doubts
      @optimistic_locals = optimistic_locals
      @optimistic_ivars = optimistic_ivars
      @construction_facts = construction_facts
      @repeated_or_writes = repeated_or_writes
      @match_frame = match_frame
      @constant_narrowings = constant_narrowings
      @guard_records = guard_records
      @bot_guard_classes = bot_guard_classes
      @declared_refinements = declared_refinements
      freeze
    end

    # Issue #286 — the {Inference::OptimisticOrigin} cause attached to a call node whose result is nil-free
    # only because `RbsDispatch` reads past `%a{implicitly-returns-nil}` or a plugin answered through
    # `Plugin::Base#optimistic_nil_free` (#3322), or `nil` when the value's nil-freeness is a property of its
    # class. Mirrors {#dynamic_origins} / {#void_origins}: advisory
    # metadata, ignored by `==` / `hash`, and never varying a flow decision on its own.
    def record_optimistic_origin(node, cause)
      TypingState.current.log_bound_write(OPTIMISTIC_ORIGINS, @optimistic_origins, node, cause)
      @optimistic_origins[node] = cause
      self
    end

    # The entry of the advisory table `store` (the bound Table `slot`'s) at `node`, or nil, logged as a Table read: a
    # key the store does not hold logs {TypingState::ABSENT}, so a recorded nil and a miss differ.
    def log_advisory_read(slot, store, node)
      value = store.fetch(node, TypingState::ABSENT)
      TypingState.current.log_bound_read(slot, store, node, value)
      TypingState::ABSENT.equal?(value) ? nil : value
    end
    private :log_advisory_read

    # Issue #1703 — this scope with private copies of the identity-keyed side tables (dynamic, void and optimistic
    # origins, plugin-typed calls, sequence doubts), so a second walk from it — the `key?`-guarded re-walk — records
    # into its own tables and never into the ones the file's analysis reads.
    def with_isolated_side_tables
      rebuild(@construction_facts, @report_doubts, @sequence_doubts.dup,
              dynamic_origins: @dynamic_origins.dup, void_origins: @void_origins.dup,
              plugin_typed_calls: @plugin_typed_calls.dup, optimistic_origins: @optimistic_origins.dup)
    end

    def optimistic_local(name, report: false) = read_mark(@optimistic_locals[name.to_sym], report)
    def optimistic_ivar(name, report: false) = read_mark(@optimistic_ivars[name.to_sym], report)

    def read_mark(mark, report)
      Inference::OptimisticOrigin.read(Inference::OptimisticOrigin.bound_cause(mark), report)
    end
    private :read_mark

    # Issue #1302 — what the value a marked local / ivar is bound to answers on a miss, as its binding recorded
    # it beside the mark, or {Inference::OptimisticOrigin::UNKNOWN_MISS}. The answer lives in the mark's own
    # table entry ({Inference::OptimisticOrigin::BoundMark}), so every transition that keeps or drops the mark
    # keeps or drops the answer with it.
    def optimistic_local_miss(name) = Inference::OptimisticOrigin.bound_miss(@optimistic_locals[name.to_sym])
    def optimistic_ivar_miss(name) = Inference::OptimisticOrigin.bound_miss(@optimistic_ivars[name.to_sym])

    # `miss` is what the bound value answers when the bet fails ({Inference::OptimisticOrigin.miss_answer}); the
    # default records none, so a read through the binding widens as an untold miss does.
    def with_optimistic_local(name, cause, miss: Inference::OptimisticOrigin::UNKNOWN_MISS)
      return self if cause.nil?

      mark = Inference::OptimisticOrigin.bound_mark(cause, miss)
      rebuild(optimistic_locals: @optimistic_locals.merge(name.to_sym => mark).freeze)
    end

    def with_optimistic_ivar(name, cause, miss: Inference::OptimisticOrigin::UNKNOWN_MISS)
      return self if cause.nil?

      mark = Inference::OptimisticOrigin.bound_mark(cause, miss)
      rebuild(optimistic_ivars: @optimistic_ivars.merge(name.to_sym => mark).freeze)
    end

    # Issue #2555 L3 — the construction facts a LOCAL's binding carries: what the engine knows about how the object
    # bound to it was made, as opposed to what its type says about its contents. `:synthesised` means the engine
    # built the object itself (a collection literal, or an `Array.new` / `Hash.new` / `Set.new` / `X[...]`
    # constructor on the core class), so its element types are this engine's own inference and no declaration's
    # claim: the mutation seams may re-grow such a carrier precisely, where a declared one (a parameter, an RBS
    # return) keeps the issue #561 boundary. The table is `{ name => frozen Set[Symbol] }`, so a second fact joins
    # an existing entry without reshaping it.
    #
    # Locals only. An instance variable's binding is seeded across methods from the class-ivar index, whose
    # construction no single body witnesses, so an ivar never carries a fact. Like {#optimistic_locals} the facts
    # are kept by {#with_mutated_local} (the binding still names the same object), dropped by {#with_local} (a
    # source-level rebind names a new one), intersected at a merge, and reset with the locals at a method body's
    # entry. No fact is copied by an alias write (`b = a`): the type is shared, the provenance is not tracked
    # through a second name (issue #2335), and a local that may escape anywhere in its body is never stamped
    # ({Inference::ConstructionEscape}). Within an entry `:synthesised` intersects at a merge and `:grown` (a store
    # has grown the carrier since construction) unions.
    CONSTRUCTION_FACT_SETS = Ractor.make_shareable({ synthesised: Set[:synthesised] })
    NO_CONSTRUCTION_FACTS = Set.new.freeze
    private_constant :CONSTRUCTION_FACT_SETS, :NO_CONSTRUCTION_FACTS

    def construction_fact?(name, fact = :synthesised)
      @construction_facts.fetch(name.to_sym, NO_CONSTRUCTION_FACTS).include?(fact)
    end

    # Records `fact` on the local `name`. Applied AFTER the {#with_local} that binds the value, which drops any
    # fact the old binding held.
    def with_construction_fact(name, fact)
      key = name.to_sym
      existing = @construction_facts[key]
      return self if existing&.include?(fact)

      facts = existing ? (existing | [fact]).freeze : (CONSTRUCTION_FACT_SETS[fact] || Set[fact].freeze)
      rebuild(@construction_facts.merge(key => facts).freeze)
    end

    # ADR-82 WD1 — the propagated origin of the `Dynamic` value currently bound to a local / instance
    # variable, or `nil` when none is tracked. Consulted by `Inference::ProtectionScanner` when a dispatch's
    # receiver is a bare `x` / `@x` read whose own node carries no origin.
    def local_origin(name) = @local_origins[name.to_sym]
    def ivar_origin(name) = @ivar_origins[name.to_sym]

    # Records the cause of the `Dynamic` value being bound to `name`. A `nil` cause is a no-op (the common
    # case — most bindings are concrete or have no recorded origin), so callers need not pre-check.
    def with_local_origin(name, cause)
      return self if cause.nil?

      rebuild(local_origins: @local_origins.merge(name.to_sym => cause).freeze)
    end

    def with_ivar_origin(name, cause)
      return self if cause.nil?

      rebuild(ivar_origins: @ivar_origins.merge(name.to_sym => cause).freeze)
    end

    def local(name)
      @locals[name.to_sym]
    end

    # Issue #1840 — replaces the joined bindings of locals a branch merge only narrowed with their pre-branch
    # binding ({Inference::UntypedRejoin}). Unlike {#with_local} this is not a write: the value is the one the
    # branches started from, so every fact, narrowing and mark the join kept about it still holds.
    def with_rejoined_locals(bindings)
      rebuild(locals: @locals.merge(bindings).freeze)
    end

    def with_local(name, type)
      bind_local(name, type, keep_marks: false)
    end

    # The one body behind {#with_local} and {#with_mutated_local}, which differ only in whether the marks a
    # write drops (construction facts, declaration-sourced, optimistic) survive. Passing the kept sets through
    # unchanged, rather than dropping and re-adding them, keeps a mutation's rebind to the one `rebuild` a write costs.
    def bind_local(name, type, keep_marks:)
      # `rigor trace` — the moment a local enters the scope.
      Inference::FlowTracer.bind(name, type) if Inference::FlowTracer.active?
      new_locals = @locals.merge(name.to_sym => type).freeze
      new_fact_store = fact_store.invalidate_target(Analysis::FactStore::Target.local(name))
      # Rebinding `name` invalidates every "after `receiver[key] ||= default`" narrowing keyed on it — the slot at
      # `name[*]` is reachable through the old binding only, so the next read against the new binding does not
      # inherit the earlier non-nil guarantee. The same logic applies to method-chain narrowings: `x.last` after
      # `x = something_new` is a call on the new binding and any prior `is_a?`-driven narrowing keyed on
      # `(local, :x, :last)` no longer holds.
      new_indexed_narrowings = drop_indexed_narrowings_for(:local, name)
      new_chain_narrowings = drop_chain_narrowings_for(:local, name)
      # ADR-58 WD1 — rebinding a local is a flow-live touch: any prior declaration-sourced mark on `name` no
      # longer holds (the new value may carry a method-local nil). `with_declaration_sourced_local` re-establishes
      # the mark afterward when the RHS is a pure copy of a declaration-sourced ivar read; the default is to drop
      # it.
      rebuild(keep_marks ? @construction_facts : drop_origin(@construction_facts, name),
              locals: new_locals, fact_store: new_fact_store,
              indexed_narrowings: new_indexed_narrowings,
              method_chain_narrowings: new_chain_narrowings,
              declaration_sourced: keep_marks ? @declaration_sourced : drop_local_declaration_marks(name),
              # Issue #667 — rebinding is flow-live for the published-constant mark too: the new value need
              # not be a copy of anything. `with_published_constant_mark` re-stamps afterward when the write's
              # rvalue is one.
              published_constant_sourced: drop_published_constant_sourced_for(:local, name),
              local_origins: drop_origin(@local_origins, name),
              optimistic_locals: keep_marks ? @optimistic_locals : drop_origin(@optimistic_locals, name),
              bot_guard_classes: drop_bot_guard_class(:local, name))
    end
    private :bind_local

    def with_fact(fact)
      rebuild(fact_store: fact_store.with_fact(fact))
    end

    # Slice A-engine. Returns a scope with `self_type` set to `type`, preserving locals and facts.
    # `StatementEvaluator` injects this at class-body and method-body boundaries; `ExpressionTyper` consults it
    # when typing `Prism::SelfNode` and implicit-self `Prism::CallNode` receivers.
    def with_self_type(type)
      rebuild(self_type: type)
    end

    # Issue #1717 — installs the `self` a block body runs with when the engine KNOWS it: an ADR-16
    # `block_as_methods:` match, `define_method`, or a `Class.new` / `refine` body (#319). Like
    # {#with_self_type} it leaves the #316 mark alone; it also sets {#block_self_unknown?} to `keeps_unknown`,
    # passed from {#block_self_narrowing_unknown?}. A nil `type` clears `self_type` and keeps {#block_self_unknown?}.
    #
    # Issue #1695 — instance variables belong to `self`, so a narrowing onto a DIFFERENT `self` than the enclosing
    # scope's also drops every instance-variable binding the body would otherwise inherit ({#without_ivar_bindings}):
    # a `define_method` block in a class body runs on an instance, and the class body's `@label = nil` is the class
    # object's ivar, not the one the block reads. The body's reads answer `Dynamic` until it writes them. A narrowing
    # that keeps the caller's `self` (an ADR-16 `:lexical` entry) keeps them.
    def with_block_self_type(type, keeps_unknown: false)
      unknown = type.nil? ? @block_self_unknown : keeps_unknown
      return rebuild(self_type: type, block_self_unknown: unknown) if type.nil? || type == @self_type

      without_ivar_bindings(type, unknown)
    end

    # Issue #1717 — whether a block-self narrowing for `call_node`, asked from this (the CALLER's) scope, is
    # built on an unknown `self`. `define_method` and an implicit- or `self`-receiver `block_as_methods:` match
    # read the lexical `self`, which inside a block of unknown `self` is the enclosing method's, not the
    # block's; a narrowing keyed on an explicit receiver (`Grape::API.namespace do`) does not depend on it.
    #
    # Issue #1759 — one narrowing is not: a `define_method` written directly in a `refine X` block
    # ({REFINEMENT_BLOCK_SELF}) defines a method of the refinement, which runs on an instance of X, and the
    # `Nominal[X]` it reads off the block's lexical `Singleton[X]` is that `self`.
    def block_self_narrowing_unknown?(call_node)
      return false unless @block_self_unknown
      return false if @block_self_unknown == REFINEMENT_BLOCK_SELF && call_node.name == :define_method

      receiver = call_node.receiver
      receiver.nil? || receiver.is_a?(Prism::SelfNode)
    end

    # Issue #652 — installs the body's REAL `Module.nesting`, innermost first, as recorded at declaration
    # time by `Inference::StatementEvaluator` (`["Admin::UsersController"]` for a compact
    # `class Admin::UsersController`, `["Admin::UsersController", "Admin"]` for the nested spelling). A
    # qualified name cannot be un-flattened back into the chain that produced it, so the chain has to travel
    # with the scope; `Reflection.lexical_nesting_chain` is the single reader.
    #
    # The value is THREE-valued, and issue #716 is what the third state is for:
    #
    # - a non-empty chain — the body's real `Module.nesting`, recorded at declaration time;
    # - `[]` — recorded, and the body is written at the TOP LEVEL. Ruby's `Module.nesting` there is empty,
    #   so a top-level `def helper = Post.new` names `::Post` no matter which namespace calls it.
    #   `Reflection.resolve_constant_type` consults the top level FIRST for such a scope and only then the
    #   caller-derived rungs, instead of letting the caller's namespace answer;
    # - `nil` — NOT recorded, for a scope built outside a declaration walk (a callee body re-entered through
    #   `Scope#evaluate`, a plugin-constructed scope). The reader then peels `self_type`'s class name — a
    #   gradual answer, never a new firing.
    #
    # Collapsing `[]` into `nil` is precisely the bug #716 fixed, so a writer that has an empty chain must
    # pass it rather than skip the stamp.
    def with_lexical_nesting(chain)
      rebuild(lexical_nesting: chain)
    end

    # ADR-28 / ADR-52 slice 5a — per-file source path carried on the scope. The analyzer stamps the current file's
    # path onto the seed scope; nested rebuilds propagate it so plugin rules (`dynamic_return`'s `file_methods:`
    # gate, sigil checks) can resolve "which file does this call site belong to?" without thread-locals.
    def with_source_path(path)
      rebuild(source_path: path)
    end

    # ADR-48 Struct slice 3 — installs the per-body fold-safe-local set ({Inference::StructFoldSafety}). Set once
    # at body entry; inherited unchanged through subsequent flow transitions.
    def with_struct_fold_safe(locals)
      rebuild(struct_fold_safe_locals: locals)
    end

    # Issue #316 — marks a block body whose `self` Rigor does not model. Ruby gives a block no `self` of its
    # own: the yielding method decides, and `instance_eval` / `instance_exec` (the mechanism behind every
    # `self`-rebinding DSL — RSpec example groups, `Class.new { … }`, Rake, Sinatra) is indistinguishable from
    # `Array#each` without knowing the callee. The flag is set at every block entry that leaves `self_type`
    # unnarrowed and is inherited by every scope derived inside the block; it never leaks past the block,
    # because `eval_call` returns the caller's scope unchanged.
    #
    # Entering also sets {#block_self_unknown?} (issue #1717), the separate mark `call.undefined-method` reads.
    def entering_opaque_block
      return self if @opaque_block_self && @block_self_unknown == true

      rebuild(opaque_block_self: true, block_self_unknown: true)
    end

    # Issue #2861 — the {#block_self_unknown?} value a block whose yielding call provably runs it under the
    # caller's own `self` ({Inference::SelfPreservingBlock}) is entered with, when the caller's `self` is not
    # already unmodelled. It reads as unknown everywhere `true` does, so issue #1717's explicit-`self` exemption is
    # unchanged; what it withholds is the #316 opaque mark, and it tells a block nested beneath it that it does
    # not sit under an index walk ({#walked_block_self_unknown?}).
    PRESERVED_BLOCK_SELF = :preserved

    # Issue #2861 — the entry for a block {Inference::SelfPreservingBlock} proves runs under the caller's `self`
    # (`rows.map { … }`, `5.times { … }`). Ruby gives the block the `self` the call site has, so the block is as
    # opaque as the scope around it and no more: it keeps whatever #316 mark the caller's scope carries and adds
    # none, so a cross-file top-level `def` binds there exactly where it binds beside the call
    # ({#bindable_top_level_def_for}). A caller's unknown-`self` mark of `true` or {PRESERVED_BLOCK_SELF} is kept as
    # it is (no rebuild); a {REFINEMENT_BLOCK_SELF} one is not, since the block's `self` is not the refinement module
    # the mark describes.
    def entering_self_preserving_block
      return self if @block_self_unknown == true || @block_self_unknown == PRESERVED_BLOCK_SELF

      rebuild(block_self_unknown: PRESERVED_BLOCK_SELF)
    end

    # True when this scope sits inside a block whose `self` is unmodelled ({#entering_opaque_block}).
    def opaque_block_self? = @opaque_block_self

    # Issue #2861 — true where the unknown-`self` mark came from the index walk or a value-position block
    # ({#with_block_self_unknown}) rather than a block entry: the mark is set, the #316 one is not, and it is not
    # a {PRESERVED_BLOCK_SELF} entry's. A block nested in such a scope keeps the #316 mark off (issue #1717).
    def walked_block_self_unknown?
      !!@block_self_unknown && !@opaque_block_self && @block_self_unknown != PRESERVED_BLOCK_SELF
    end

    # Issue #1717 — true when this scope sits in a block whose `self` the engine does not know, so an explicit
    # `self.m` there is no evidence `m` is missing: the yielding method may `instance_exec` the block on another
    # object. Read ONLY by `call.undefined-method`'s explicit-`self` exemption, and kept apart from
    # {#opaque_block_self?} so that mark's reach (the top-level-def bind gate) is untouched. Set with
    # {#entering_opaque_block} on the evaluator's block entries and by the indexer's walk of an unentered block
    # ({#with_block_self_unknown}); cleared where a block's `self` is narrowed ({#with_block_self_type}) and, on
    # the indexer's walk, at a `def` / `class` / `module` body, which the evaluator starts from a fresh scope.
    def block_self_unknown? = @block_self_unknown ? true : false

    # Issue #1759 — the {#block_self_unknown?} value a `refine X do … end` block body is entered with
    # (`with_block_self_type(Singleton[X], keeps_unknown: REFINEMENT_BLOCK_SELF)`). It reads as unknown everywhere
    # `true` does; what it adds is that the body's lexical `self` is X's singleton, which a `define_method` in it
    # reads correctly ({#block_self_narrowing_unknown?}). A block nested in the body takes plain `true`.
    REFINEMENT_BLOCK_SELF = :refinement

    # Issue #1763 — true directly in a `refine X do … end` block body ({REFINEMENT_BLOCK_SELF}). The body's
    # `self_type` is the `Singleton[X]` its implicit-self calls and `define_method` read, but the block runs on the
    # refinement module, so a `self` read as a value (`x = self`) types as `Dynamic[top]` there.
    def refinement_block_self? = @block_self_unknown == REFINEMENT_BLOCK_SELF

    # The join of two arms' {#block_self_unknown?} values: `true` if either has it, else either's mark.
    def merged_block_self_unknown(other)
      return true if @block_self_unknown == true || other == true

      @block_self_unknown || other
    end
    private :merged_block_self_unknown

    # Issue #1717 — sets {#block_self_unknown?} to `flag`, leaving every other field (the #316 mark included).
    def with_block_self_unknown(flag)
      return self if @block_self_unknown == flag

      rebuild(block_self_unknown: flag)
    end

    # Issue #963 — marks the body of a `class << ...` as such. Inside it `self` is the SINGLETON class, which
    # Rigor models with the same `Singleton[X]` carrier a `class X` body gets, so the carrier alone cannot say
    # which of the two a scope came from. The distinction decides what `define_method` does: in a `class << self`
    # body it defines a CLASS method (`self` there is the singleton class), while in every other body reached
    # with a `Singleton[X]` self — a `class X` body, `def self.x`, a `def` inside `class << self` — `self` is the
    # class object and the same call defines an INSTANCE method.
    #
    # The mark is stamped at singleton-class-body entry and inherited by every scope derived inside it, blocks
    # included; a `def` body starts from a fresh scope and therefore clears it by construction, which is exactly
    # the boundary the distinction needs. A meta-class body (`Class.new do ... end`) clears it explicitly: that
    # block is a class body of its own, whatever encloses it.
    def with_singleton_class_body(flag)
      return self if @singleton_class_body == flag

      rebuild(singleton_class_body: flag)
    end

    # Issue #1667 (ADR-121 WD5) — this scope with `names` appended to {#declared_refinements}, each once at its first
    # position: the modules a plugin-declared refined block (`block_as_methods:` `refinements:`) runs under. Stamped
    # at block entry and inherited by every scope derived inside the body, nested blocks included, and by a `def` or
    # class body written in it (`StatementEvaluator#build_fresh_body_scope`), as CRuby's cref is.
    def with_declared_refinements(names)
      return self if names.empty?

      merged = (@declared_refinements | names).freeze
      return self if merged == @declared_refinements

      rebuild(declared_refinements: merged)
    end

    # True when this scope IS a `class << ...` body (not merely inside one lexically — a `def` reached from it
    # answers false).
    def singleton_class_body? = @singleton_class_body

    # True when `name`'s `Struct` member reads are fold-safe in this body (the local is provably never mutated /
    # aliased / escaped).
    def struct_fold_safe?(name)
      @struct_fold_safe_locals.include?(name.to_sym)
    end

    # ADR-53 Track A — swaps the whole discovery index in one transition. The sole seeding path; the per-table
    # writers it replaced are derived off-`Scope` through `scope.discovery.with(table_name: table)`.
    def with_discovery(index)
      rebuild(discovery: index)
    end

    # Slice 7 phase 1 — instance/class/global variable bindings. `ivar(name)` / `cvar(name)` / `global(name)`
    # return the type currently bound for the named variable, or `nil` when the variable has not been written in
    # the analyzed slice of the program. Each `def` enters with a fresh binding map seeded from the class-level
    # accumulators ({#class_ivars_for}, {#class_cvars_for}).
    def ivar(name)
      @ivars[name.to_sym]
    end

    def cvar(name)
      @cvars[name.to_sym]
    end

    def global(name)
      @globals[name.to_sym]
    end

    def with_ivar(name, type)
      bind_ivar(name, type, @guard_records)
    end

    # The one body behind {#with_ivar} and {#with_guarded_ivar}, which differ only in the guard records they leave.
    def bind_ivar(name, type, guard_records)
      new_indexed_narrowings = drop_indexed_narrowings_for(:ivar, name)
      new_chain_narrowings = drop_chain_narrowings_for(:ivar, name)
      # ADR-58 WD1 — a method-local ivar write or narrowing is flow-live: drop any declaration-sourced mark so
      # subsequent reads of `@name` observe flow-live provenance and fire as before. The seed path uses
      # `seed_declaration_sourced_ivar` to (re-)establish the mark.
      rebuild(ivars: @ivars.merge(name.to_sym => type).freeze,
              indexed_narrowings: new_indexed_narrowings,
              method_chain_narrowings: new_chain_narrowings,
              declaration_sourced: drop_declaration_sourced_for(:ivar, name),
              published_constant_sourced: drop_published_constant_sourced_for(:ivar, name),
              ivar_origins: drop_origin(@ivar_origins, name),
              optimistic_ivars: drop_origin(@optimistic_ivars, name),
              guard_records: guard_records,
              bot_guard_classes: drop_bot_guard_class(:ivar, name))
    end
    private :bind_ivar

    # Issue #1695 — this scope with no instance-variable binding and none of the per-ivar state that rides on one:
    # the narrowings keyed on or rooted at an ivar, its ADR-58 and #667 marks, ADR-82 origins, #286 optimistic marks
    # and #1446 guard records, the state {#bind_ivar} drops for one name. It installs {#with_block_self_type}'s
    # `self_type` and unknown-`self` mark in the same rebuild.
    def without_ivar_bindings(self_type, block_self_unknown)
      rebuild(
        self_type: self_type,
        block_self_unknown: block_self_unknown,
        ivars: EMPTY_VAR_BINDINGS,
        indexed_narrowings: reject_kept(@indexed_narrowings) { |k, _| ivar_indexed_key?(k) },
        method_chain_narrowings: reject_kept(@method_chain_narrowings) { |k, _| k.receiver_kind == :ivar },
        declaration_sourced: reject_kept(@declaration_sourced) { |ref| ref[0] == :ivar },
        published_constant_sourced: reject_kept(@published_constant_sourced) { |ref| ref[0] == :ivar },
        ivar_origins: EMPTY_ORIGINS,
        optimistic_ivars: EMPTY_ORIGINS,
        guard_records: reject_kept(@guard_records) { |key, _| key[0] == :ivar },
        bot_guard_classes: reject_kept(@bot_guard_classes) { |key, _| key[0] == :ivar }
      )
    end
    private :without_ivar_bindings

    # `collection` without the entries the block selects, or `collection` itself when it selects none. It keeps the
    # collection's class: `Set#reject` answers an Array, which a Set carrier's readers (`merge`, `|`, `==`) reject.
    def reject_kept(collection, &)
      return collection if collection.empty? || collection.none?(&)

      collection.dup.delete_if(&).freeze
    end
    private :reject_kept

    # An indexed narrowing of an ivar, or of a `key?` guard's key read from one ({#key_guard_rooted_at?}).
    def ivar_indexed_key?(indexed_key)
      return true if Inference::IndexedNarrowing::SlotWrite.receiver_kind(indexed_key.receiver_kind) == :ivar

      key = indexed_key.key
      key.is_a?(Inference::KeyPresenceGuard::KeyExpr) && key.root[0] == :ivar
    end
    private :ivar_indexed_key?

    # ADR-58 WD1 — used by the method-entry seed to mark an ivar whose only provenance is the class-ivar index.
    # Unlike `with_ivar` this binds the type AND records the declaration-sourced mark in one transition.
    def seed_declaration_sourced_ivar(name, type)
      rebuild(ivars: @ivars.merge(name.to_sym => type).freeze,
              declaration_sourced: add_declaration_sourced(:ivar, name))
    end

    # ADR-58 WD1 — a local assignment `r = @right` whose RHS is a pure read of a declaration-sourced ivar inherits
    # the mark, so the survey's exact rotation/traversal shape (`r = @right; r.key`) does not fire. Binds the type
    # and stamps the local's mark in one transition (the plain `with_local` would have dropped it).
    def with_declaration_sourced_local(name, type)
      written = with_local(name, type)
      written.with_local_declaration_mark(name)
    end

    # ADR-58 WD1 — re-stamp the local mark on a scope produced by `with_local` (which always drops it). Public so
    # the sibling `with_declaration_sourced_local` can call it across the new post-write receiver without reaching
    # into a private method.
    def with_local_declaration_mark(name)
      rebuild(declaration_sourced: add_declaration_sourced(:local, name))
    end

    # Issue #3517 — stamp the popped-element mark on the local `name`, bound from a core `Array#pop`
    # ({Inference::PoppedElement}): its `nil` stays in the type but is withheld as diagnostic fuel. A distinct ADR-58
    # kind with `:local`'s lifecycle, plus the block back edge ({#entering_block_without_back_edge_marks}).
    # Issue #4207 stamps it too, for the `nil` of an unmatched `case` ({Inference::UnmatchedCase}).
    def with_popped_element_mark(name)
      marks = add_declaration_sourced(:popped_element, name)
      return self if marks.equal?(@declaration_sourced)

      marks = (marks.dup << POPPED_HINT).freeze unless marks.include?(POPPED_HINT)
      rebuild(declaration_sourced: marks)
    end

    # Issue #3517 — the {GRADUAL_HINT} of the popped-element mark.
    POPPED_HINT = [:popped_element_hint].freeze
    private_constant :POPPED_HINT

    # Issue #1287 — rebinds `name` for an in-place mutation of the object it already holds: a mutator's widening
    # (`r << x`), a content floor after a closure or callee mutated it, an element or member write through it. The
    # binding still names the same object, so this is not a flow-live write, and the marks `with_local` drops stay:
    # ADR-58's declaration-sourced mark and issue #286's optimistic nil-freeness mark, with the miss answer issue
    # #1302 records in it, and the #2555 construction facts. A source-level write keeps going through `with_local`,
    # which drops all of them.
    #
    # Two other per-local tables are deliberately still dropped. An ADR-82 `local_origins` cause explains the
    # `Dynamic` the ASSIGNMENT bound, and a floor's `Dynamic[top]` has a different cause. Issue #667's
    # published-constant mark can never be live here: only a frozen scalar publishes, and a frozen value is not
    # mutated in place.
    def with_mutated_local(name, type)
      bind_local(name, type, keep_marks: true)
    end

    # Issue #667 — record that `name` is currently bound to a value copied out of a foreign published
    # constant. Always applied AFTER the `with_local` / `with_ivar` that binds the value (both drop the mark
    # unconditionally), exactly as {#with_local_declaration_mark} is.
    def with_published_constant_mark(kind, name)
      rebuild(published_constant_sourced: add_published_constant_sourced(kind, name))
    end

    # Issue #667 — true when `(kind, name)`'s current binding is a copy of a constant the project published
    # and this file does not declare. Asked through
    # {Analysis::CheckRules::PublishedConstantGuard}, never directly from a rule.
    def published_constant_sourced?(kind, name)
      return false if @published_constant_sourced.empty?

      @published_constant_sourced.include?([kind.to_sym, name.to_sym])
    end

    # ADR-58 WD1 — true when `(kind, name)`'s binding optionality is purely declaration-sourced (no flow-live
    # write/narrowing has touched it).
    def declaration_sourced?(kind, name)
      return false if @declaration_sourced.empty?
      # Issue #3517 — every popped-element mark sits beside its hint, so a scope without one answers allocation-free.
      return false if kind == :popped_element && !@declaration_sourced.include?(POPPED_HINT)

      @declaration_sourced.include?([kind.to_sym, name.to_sym])
    end

    # ADR-67 WD6b — stamp the "inferred, not declared" provenance mark on a parameter local seeded from the
    # call-site parameter-inference table ({Inference::ParameterInferenceCollector}). Rides the ADR-58 WD1
    # declaration-sourced side-mark machinery under a distinct `:inferred_param` kind (never a carrier field,
    # so the displayed type is unchanged) so the negative in-body rules can decline on a receiver / argument
    # whose type is an open-call-site *lower bound* — firing against a lower bound is a false positive by
    # construction (the ADR-67 WD1 reasoning at the parameter boundary, carried one hop into the body). The
    # distinct kind keeps the inferred-param sites separable from ADR-58's ivar-copy `:local` mark, which a
    # later un-guarding slice (WD6b) needs — and the two kinds behave OPPOSITELY on both axes: `:local` is
    # dropped by `with_local` and intersected by `join`, while `:inferred_param` is sticky across `with_local`
    # and unioned by `join`. See {#without_inferred_param_mark} below for the clearing contract, and
    # `docs/internal-spec/inference-engine.md` § "Declaration-sourced provenance mark (ADR-58)" for the
    # normative statement of both.
    def with_inferred_param_mark(name)
      rebuild(declaration_sourced: add_declaration_sourced(:inferred_param, name))
    end

    # ADR-67 WD6b — explicitly clear the inferred-parameter taint on `name`. The mark is deliberately STICKY:
    # `with_local` (used by both narrowing and reassignment) does NOT drop it, so it survives the narrowing /
    # join transitions between a lower-bound value's definition and its use (`v = param[i]-1; if 0<=v and v<n`
    # — the `and` narrows `v` between the two comparisons). It is cleared only at a genuine source-level local
    # write whose RHS does not derive from an inferred parameter ({StatementEvaluator#eval_local_write}), so a
    # local rebound to an independent value stops being treated as a lower bound. Over-retention (a mark that
    # outlives a rebind the write-path did not catch) only ever suppresses a diagnostic — the FP-safe
    # direction — so stickiness is the conservative choice. Zero-alloc when no mark is present.
    def without_inferred_param_mark(name)
      dropped = drop_declaration_sourced_for(:inferred_param, name)
      dropped.equal?(@declaration_sourced) ? self : rebuild(declaration_sourced: dropped)
    end

    # ADR-67 WD6b — true when `name`'s local binding is a pristine inferred parameter (the call-site union
    # seeded at method entry, untouched by a flow-live write). The guard predicate the negative in-body rules
    # consult.
    def inferred_param?(name)
      @declaration_sourced.include?([:inferred_param, name.to_sym])
    end

    # Issue #2656 — stamp the gradual-narrowing mark on the local `name`: a class guard narrowed it from a `Dynamic`
    # value, so its `Nominal` reading is the guard's, not a contract the value was checked against. Rides the ADR-58
    # side-mark machinery under a distinct `:gradual_narrowing` kind, as `:inferred_param` does: the displayed type
    # stays the narrowed `Nominal`, which dispatch reads. `call.argument-type-mismatch` consults the mark
    # ({Analysis::CheckRules::DeclarationSourcedGuard.gradual_narrowed?}), and so do the three call rules for a receiver
    # it narrowed to `Object` or `BasicObject` ({Analysis::CheckRules::DeclarationSourcedGuard.open_guard_narrowed?}).
    # Like the `:local` mark it is dropped by `with_local` and intersected by `join`. Applied after the binding.
    def with_gradual_narrowing_mark(name)
      marks = add_declaration_sourced(:gradual_narrowing, name)
      return self if marks.equal?(@declaration_sourced)

      marks = (marks.dup << GRADUAL_HINT).freeze unless marks.include?(GRADUAL_HINT)
      rebuild(declaration_sourced: marks)
    end

    # Issue #4373 — records that the local `name` passed an exact test against `Object` or `BasicObject`
    # (`instance_of?`): its class is known there, so the call rules judge it despite a gradual-narrowing mark
    # ({Analysis::CheckRules::DeclarationSourcedGuard.open_guard_narrowed?}). The mark itself stays, so a join with a
    # path the test did not pass keeps the mark and drops this record. Dropped by `with_local`.
    def with_exact_surface(name)
      marks = add_declaration_sourced(:exact_surface, name)
      marks.equal?(@declaration_sourced) ? self : rebuild(declaration_sourced: marks)
    end

    # Issue #4375 — stamp the number-Range mark on the local `name`: a Range `when` or `===` with a number endpoint read
    # a value Rigor knew nothing about as `Numeric`, which the program never wrote. The binding stays `Numeric`; the
    # call rules consult the mark ({Analysis::CheckRules::DeclarationSourcedGuard.range_numeric?}). Like
    # the gradual-narrowing mark it is dropped by `with_local` and intersected by `join`. Applied after the binding.
    def with_range_narrowing_mark(name)
      marks = add_declaration_sourced(:range_narrowing, name)
      return self if marks.equal?(@declaration_sourced)

      marks = (marks.dup << GRADUAL_HINT).freeze unless marks.include?(GRADUAL_HINT)
      rebuild(declaration_sourced: marks)
    end

    # Issue #2656 — a ref stamped beside every gradual-narrowing mark, so {#gradual_narrowing_names} can answer "none"
    # with one hash lookup instead of a walk of the set, which the ADR-67 marks keep non-empty in most bodies. It is a
    # hint: a drop leaves it, and the walk then finds no mark; a join keeps it only where both arms carry it.
    GRADUAL_HINT = [:gradual_narrowing_hint].freeze
    private_constant :GRADUAL_HINT

    # Issue #2656 — this scope without the gradual-narrowing mark of every local `block_node` writes: a block may run
    # again after its own write (`loop do mode(x); x = "zz".dup; end`), and its entry does not see that back edge, so
    # a mark from before the block must not reach a read the write may precede. Issue #3517 — the popped-element mark
    # too (`n.times do v.upcase; v = nil end`), whose write `E | nil` absorbs. The block is walked only while a live
    # mark of either kind remains: the hints are sticky, so a hint alone does not pay for the walk.
    def entering_block_without_back_edge_marks(block_node)
      return self unless @declaration_sourced.include?(GRADUAL_HINT) || @declaration_sourced.include?(POPPED_HINT)

      live = @declaration_sourced.select { |ref| BACK_EDGE_KINDS.include?(ref[0]) }
      return self if live.empty?

      written = Inference::OperandEffects.written_variables(block_node).map(&:to_sym)
      dropped = live.reduce(@declaration_sourced) do |marks, (kind, name)|
        written.include?(name) ? drop_local_kind_mark(marks, kind, name) : marks
      end
      dropped.equal?(@declaration_sourced) ? self : rebuild(declaration_sourced: dropped)
    end
    BACK_EDGE_KINDS = %i[gradual_narrowing popped_element].freeze
    private_constant :BACK_EDGE_KINDS

    # Issue #2656 — the locals carrying the gradual-narrowing mark, empty when none does.
    def gradual_narrowing_names
      return EMPTY_GRADUAL_NAMES unless @declaration_sourced.include?(GRADUAL_HINT)

      @declaration_sourced.filter_map { |ref| ref[1] if ref[0] == :gradual_narrowing }
    end
    EMPTY_GRADUAL_NAMES = [].freeze
    private_constant :EMPTY_GRADUAL_NAMES

    # Issue #4375 — the locals carrying the number-Range mark, empty when none does. Read behind the same hint.
    def range_narrowing_names
      return EMPTY_GRADUAL_NAMES unless @declaration_sourced.include?(GRADUAL_HINT)

      @declaration_sourced.filter_map { |ref| ref[1] if ref[0] == :range_narrowing }
    end

    # Issue #2656 — true when the local `name`'s binding is a class guard's narrowing of a `Dynamic` value.
    def gradual_narrowing?(name)
      return false if @declaration_sourced.empty?

      @declaration_sourced.include?([:gradual_narrowing, name.to_sym])
    end

    # Issue #3443 — a write is flow-live for the published-constant mark, as {#with_ivar}'s is: the new value need
    # not be a copy of anything, and `with_published_constant_mark` re-stamps afterward when it is.
    def with_cvar(name, type)
      rebuild(cvars: @cvars.merge(name.to_sym => type).freeze,
              published_constant_sourced: drop_published_constant_sourced_for(:cvar, name))
    end

    # Issue #3443 — {#with_cvar}, then, when `copy` holds, the #667 published-constant mark on the cvar: the write
    # (`StatementEvaluator#eval_cvar_write`) or the method-entry seed (`#seed_class_cvars`) of a copy of a constant
    # another file publishes.
    def with_cvar_copy(name, type, copy)
      bound = with_cvar(name, type)
      copy ? bound.with_published_constant_mark(:cvar, name) : bound
    end

    # Issue #1362 — a write or narrowing of a global is flow-live, so it drops the ADR-58 `:global` mark
    # {#seed_declaration_sourced_global} stamped on the program-global seed.
    #
    # Issue #1429 — `$stdout` and `$>` are one variable, so a write to either also restores a guard's narrowing of the
    # other ({#forget_guard_narrowing_of}).
    def with_global(name, type)
      name = name.to_sym
      written = rebuild(globals: @globals.merge(name => type).freeze,
                        declaration_sourced: drop_declaration_sourced_for(:global, name),
                        guard_records: drop_guard_record(:global, name),
                        bot_guard_classes: drop_bot_guard_class(:global, name))
      written = written.without_report_doubt([:forgotten_match, name])
      alias_name = STDOUT_ALIASES[name]
      alias_name ? written.forget_guard_narrowing_of(:global, alias_name) : written
    end

    STDOUT_ALIASES = { :$stdout => :$>, :$> => :$stdout }.freeze
    private_constant :STDOUT_ALIASES

    # Issue #1429 — {#forget_guard_narrowings} for the one name `[kind, name]`. Issue #1596 — an `:ivar` kind too,
    # for a self-call proven to write only some instance variables.
    def forget_guard_narrowing_of(kind, name)
      key = [kind, name]
      pre_guard = @guard_records[key]
      return self if pre_guard.nil?

      if kind == :ivar
        current = @ivars[name]
        ivars = current ? @ivars.merge(name => Type::Combinator.union(pre_guard, current)).freeze : @ivars
        rebuild(ivars: ivars, guard_records: @guard_records.except(key).freeze)
      elsif kind == :global
        current = @globals[name]
        globals = current ? @globals.merge(name => Type::Combinator.union(pre_guard, current)).freeze : @globals
        rebuild(globals: globals, guard_records: @guard_records.except(key).freeze)
      else
        current = @constant_narrowings[name]
        constants = if current
                      @constant_narrowings.merge(name => Type::Combinator.union(pre_guard, current)).freeze
                    else
                      @constant_narrowings
                    end
        rebuild(constant_narrowings: constants, guard_records: @guard_records.except(key).freeze)
      end
    end

    # Issue #1429 — binds the global `name` to `type` on a guard's edge, recording `pre_guard`, the binding the guard
    # narrowed, unless an earlier guard already recorded one ({EMPTY_GUARD_RECORDS}). `record: false` is the
    # frame-local specials' form, which binds without a record: their own machinery forgets them.
    def with_guarded_global(name, type, pre_guard, record: true)
      name = name.to_sym
      records = record ? add_guard_record([:global, name].freeze, pre_guard) : drop_guard_record(:global, name)
      bound = rebuild(globals: @globals.merge(name => type).freeze,
                      declaration_sourced: drop_declaration_sourced_for(:global, name),
                      guard_records: records,
                      bot_guard_classes: drop_bot_guard_class(:global, name))
      bound.without_report_doubt([:forgotten_match, name])
    end

    # Issue #1446 — binds the instance variable `name` to `type` on a class guard's edge, recording `pre_guard` as
    # {#with_guarded_global} does. The truthiness, `nil?`, `&.` and `respond_to?` guards narrow an instance variable
    # through {#with_ivar} and record nothing.
    def with_guarded_ivar(name, type, pre_guard)
      name = name.to_sym
      bind_ivar(name, type, add_guard_record([:ivar, name].freeze, pre_guard))
    end

    # Issue #1446 — this scope with no guard record for the instance variable `name`: what a write to it leaves.
    # {#with_ivar} keeps the record, since a narrowing binds through it too.
    def without_ivar_guard(name)
      records = drop_guard_record(:ivar, name.to_sym)
      records.equal?(@guard_records) ? self : rebuild(guard_records: records)
    end

    # Issue #1446 — true when a class guard's narrowing of the instance variable `name` is live.
    def guard_narrowed_ivar?(name)
      !@guard_records.empty? && @guard_records.key?([:ivar, name.to_sym])
    end

    # Issue #1429 — the type a guard narrowed the constant reference `key` to, or nil.
    def constant_narrowing(key)
      return nil if @constant_narrowings.empty?

      @constant_narrowings[key]
    end

    # Issue #1429 — the constant reference `key` read as `type` on a guard's edge, recording `pre_guard` as
    # {#with_guarded_global} does.
    def with_constant_narrowing(key, type, pre_guard)
      rebuild(constant_narrowings: @constant_narrowings.merge(key => type).freeze,
              guard_records: add_guard_record([:constant, key].freeze, pre_guard),
              bot_guard_classes: drop_bot_guard_class(:constant, key))
    end

    # Issue #1446 — this scope with `class_names` recorded as the classes a class guard narrowed the receiver `[kind,
    # name]` to, where the guard left it `bot` ({EMPTY_BOT_GUARD_CLASSES}). Call it after the narrowing, which drops
    # any earlier entry.
    def with_bot_guard_classes(kind, name, class_names)
      key = [kind, kind == :constant ? name : name.to_sym].freeze
      rebuild(bot_guard_classes: @bot_guard_classes.merge(key => class_names.dup.freeze).freeze)
    end

    # Issue #1446 — the classes a class guard narrowed the `bot` receiver `[kind, name]` to, or nil.
    def bot_guard_classes_for(kind, name)
      return nil if @bot_guard_classes.empty?

      @bot_guard_classes[[kind, name]]
    end

    # Issue #1429 — every constant reference whose last segment is `name` with no narrowing: what a write to a constant
    # named `name` leaves, since `Foo::BAR` and `BAR` may name the one it wrote.
    def without_constant_narrowings_named(name)
      keys = @constant_narrowings.keys.select { |key| key.split("::").last == name }
      return self if keys.empty?

      records = @guard_records.reject { |(kind, key), _| kind == :constant && keys.include?(key) }
      classes = @bot_guard_classes.except(*keys.map { |key| [:constant, key] }).freeze
      rebuild(constant_narrowings: @constant_narrowings.except(*keys).freeze, guard_records: records.freeze,
              bot_guard_classes: classes)
    end

    # Issue #1429 — the constant reference `key` with no narrowing.
    def without_constant_narrowing(key)
      return self unless @constant_narrowings.key?(key)

      rebuild(constant_narrowings: @constant_narrowings.except(key).freeze,
              guard_records: @guard_records.except([:constant, key]).freeze,
              bot_guard_classes: drop_bot_guard_class(:constant, key))
    end

    # True when a guard's narrowing of a global, constant or instance variable is live, the state
    # {#forget_guard_narrowings} drops and so the gate on every scan that decides whether to.
    def guard_narrowed?
      !@guard_records.empty?
    end

    # Issue #1429 — this scope past code that may rebind a global or a constant: each one a guard narrowed reads
    # the union of its narrowed type and the binding the guard narrowed, and no record is left. The union, not the
    # pre-guard binding alone, because the code may leave the value as it was: `$stdout.is_a?(StringIO)`, then a
    # helper, reads `IO | StringIO`, which keeps `$stdout.string` quiet as the guard intended.
    #
    # Issue #1446 — an instance variable a class guard narrowed is restored the same way.
    def forget_guard_narrowings
      return self if @guard_records.empty?

      tables = { global: @globals, constant: @constant_narrowings, ivar: @ivars }
      @guard_records.each do |(kind, name), pre_guard|
        table = tables.fetch(kind)
        current = table[name]
        tables[kind] = table.merge(name => Type::Combinator.union(pre_guard, current)) if current
      end
      globals, constants, ivars = tables.values_at(:global, :constant, :ivar).map { |t| t.frozen? ? t : t.freeze }
      rebuild(globals: globals, constant_narrowings: constants, ivars: ivars, guard_records: EMPTY_GUARD_RECORDS)
    end

    # Issue #1362 (ADR-58 parity, ADR-117 Decision point 2) — used by the method-entry and top-level seeds to bind a
    # global Ruby's own signatures declare to its declared type joined with the file's writes, and to record that the
    # binding is still that seed. The declared members are real type information but not diagnostic fuel
    # ({Analysis::CheckRules::DeclarationSourcedGuard}); a write or narrowing drops the mark ({#with_global}).
    def seed_declaration_sourced_global(name, type)
      rebuild(globals: @globals.merge(name.to_sym => type).freeze,
              declaration_sourced: add_declaration_sourced(:global, name))
    end

    # Issue #1362 — a local written from a read of a marked global (`sep = $/`) carries ADR-58's `:local` mark, and
    # this records the globals it may copy, so a consumer can compare against the file's writes to them
    # ({#declaration_sourced_global_copies}). Applied after {#with_declaration_sourced_local}; the local's next
    # rebinding drops both ({#bind_local}), and a join of two copies keeps both branches' globals.
    def with_global_copy_marks(name, globals)
      name = name.to_sym
      added = globals.map { |global| [:global_copy, name, global.to_sym].freeze }
                     .reject { |ref| @declaration_sourced.include?(ref) }
      return self if added.empty?

      rebuild(declaration_sourced: @declaration_sourced.dup.merge(added).freeze)
    end

    # Issue #1362 — this scope with the local `name`'s ADR-58 mark and copy record dropped and its binding kept: a
    # retried pass that re-enters with a binding the accumulated one accepts, but from another source.
    def without_local_declaration_marks(name)
      dropped = drop_local_declaration_marks(name)
      dropped.equal?(@declaration_sourced) ? self : rebuild(declaration_sourced: dropped)
    end

    # The globals the local `name` is a marked copy of ({#with_global_copy_marks}), empty for a local that copies
    # no marked global.
    def declaration_sourced_global_copies(name)
      return EMPTY_GLOBAL_COPIES unless declaration_sourced?(:local, name)

      name = name.to_sym
      @declaration_sourced.filter_map { |ref| ref[2] if ref[0] == :global_copy && ref[1] == name }
    end
    EMPTY_GLOBAL_COPIES = [].freeze
    private_constant :EMPTY_GLOBAL_COPIES

    # Mark `nodes`, index `||=` sites, as ones whose slot an earlier run of a repeating block body may have
    # filled ({EMPTY_REPEATED_OR_WRITES}).
    def with_repeated_or_writes(nodes)
      return self if nodes.all? { |node| @repeated_or_writes.key?(node) }

      marked = @repeated_or_writes.dup
      nodes.each { |node| marked[node] = true }
      rebuild(repeated_or_writes: marked.freeze)
    end

    # True when {#with_repeated_or_writes} marked the index `||=` node `node` (by identity).
    def repeated_or_write?(node)
      return false if @repeated_or_writes.empty?

      @repeated_or_writes.key?(node)
    end

    UNBOUND_MARK_KINDS = Set[:reentered, :forgotten_match].freeze
    EMPTY_NAMES = [].freeze
    private_constant :UNBOUND_MARK_KINDS, :EMPTY_NAMES

    # Regex match-data globals (`$~`, `$&`, `$1..$N`, the pre/post-match and last-paren back-references). Narrowed
    # on a successful-`=~` / `case`-`when` match edge (see `RegexMatch.regex_match_predicate_scopes`). They live in
    # the method frame's special-variable slot, which the method's blocks and closures share (issue #1358), so a
    # later call that may run a match in this frame — a match-capable call, a block that may match, a call once
    # the frame has made a closure that may — rebinds every one of them, and `eval_call` forgets the narrowed
    # facts here. Always safe — only drops facts, so a subsequent read falls back to the default `String | nil`.
    # Program-level `$GLOBAL = ...` seeds use other names and are untouched.
    # Issue #1384 — the numbered groups are matched by name, not listed: a regex may carry more than nine captures, and
    # `$10` and above are the same slot as `$1`..`$9`, so forgetting must clear them too. Issue #3735 — so do each
    # `$~[key]` group slot (`Inference::Narrowing::RegexMatch.group_slot`) and the `$~()` group-count slot.
    MATCH_DATA_GLOBAL_NAME = /\A\$(?:~(?:\[.*\]|\(\))?|&|`|'|\+|[1-9]\d*)\z/m
    private_constant :MATCH_DATA_GLOBAL_NAME

    # Issue #1477 — true when `name` is a match-data global: what a guard narrows without a record (the
    # `record: false` form of {#with_guarded_global}), since the match machinery forgets a narrowed binding itself
    # ({#forget_match_globals}) and a stale record would outlive it.
    def match_data_global?(name)
      MATCH_DATA_GLOBAL_NAME.match?(name.to_s)
    end

    def forget_match_globals
      bound = match_global_binding?
      return self unless bound || !@report_doubts.empty?

      # A match that follows binds them afresh, so an {Inference::ReportDoubt} mark goes with the binding. A mark that
      # stands for no binding goes where none is bound too: that of a loop's head, which a join past the loop keeps over
      # unbound globals, and that of a forgotten global (issue #4131). Any other mark stays there, since the rows it
      # withholds over a later binding may be false ones (a `:retry` mark).
      doubts = @report_doubts.reject do |(kind, name), _|
        (UNBOUND_MARK_KINDS.include?(kind) || (bound && kind == :global)) && match_data_global?(name)
      end
      kept = doubts.size == @report_doubts.size
      return self if kept && !bound

      rebuild(@construction_facts, kept ? @report_doubts : doubts.freeze,
              globals: @globals.reject { |name, _| MATCH_DATA_GLOBAL_NAME.match?(name.name) }.freeze)
    end

    # This scope with the match-data globals, and their marks, as `other` holds them.
    def with_match_globals_of(other)
      return self unless match_globals_bound? || other.match_globals_bound?

      mark = ->((kind, name), _) { UNBOUND_MARK_KINDS.include?(kind) || (kind == :global && match_data_global?(name)) }
      globals = @globals.reject { |name, _| match_data_global?(name) }
      globals.merge!(other.globals.select { |name, _| match_data_global?(name) })
      rebuild(@construction_facts, @report_doubts.reject(&mark).merge(other.report_doubts.select(&mark)).freeze,
              globals: globals.freeze)
    end

    # {#forget_match_globals} for a caller that asked {#match_globals_bound?} first. Where only a forgotten global's
    # mark made that true, the marks of that kind alone go: issue #4131's marks MUST move no other mark, and without
    # them such a caller does not reach a `:reentered` one (issue #4474).
    def forget_gated_match_globals
      return forget_match_globals if match_global_binding?
      return self unless forgotten_match_mark?

      doubts = @report_doubts.reject { |(kind, _), _| kind == :forgotten_match }
      rebuild(@construction_facts, doubts.freeze)
    end

    # This scope with a `:match` {Inference::ReportDoubt} mark on every bound match-data global, whose types stay: a
    # match the analyzer does not follow may have rebound them.
    def doubt_match_globals
      doubted = self
      @globals.each_key do |name|
        doubted = doubted.with_report_doubt([:global, name], :match) if match_data_global?(name)
      end
      doubted
    end

    # Issue #4131 — this scope with a `:match` mark on each of `names`, match globals it has forgotten. Such a mark is
    # kept under `:forgotten_match`, so it is read over the unbound global, unlike {#doubt_match_globals}'s, and
    # binding or forgetting the name drops it.
    def doubt_forgotten_match_globals(names)
      names.reduce(self) { |acc, name| acc.with_report_doubt([:forgotten_match, name], :match) }
    end

    # The match globals {#doubt_forgotten_match_globals} marked and nothing has bound or forgotten since.
    def forgotten_match_doubts
      return EMPTY_NAMES if @report_doubts.empty?

      @report_doubts.keys.filter_map { |ref| ref[1] if ref[0] == :forgotten_match }
    end

    # Issue #1361 — this scope with every bound match-data global rebound to `Dynamic[top]`, and an unbound one left
    # unbound: the view a `define_method` / `define_singleton_method` body enters with
    # ({Inference::FreshFrameBlocks.entry}). The body reads the defining frame's slot whenever the method is called,
    # which the narrowing where it is written neither proves nor refutes, so it is neither narrowed nor flagged.
    def untyped_match_globals
      return self unless match_globals_bound?

      untyped = Type::Combinator.untyped
      rebound = @globals.each_with_object({}) do |(name, _), acc|
        acc[name] = untyped if MATCH_DATA_GLOBAL_NAME.match?(name.name)
      end
      rebuild(globals: @globals.merge(rebound).freeze)
    end

    # True when any match-data global holds a binding, which a match edge or {#untyped_match_globals} makes: the only
    # state {#forget_match_globals} can drop, and so the gate on every scan that decides whether to.
    # A forgotten one's mark ({#doubt_forgotten_match_globals}) counts too: a later forget must drop it.
    def match_globals_bound?
      match_global_binding? || forgotten_match_mark?
    end

    # Asked past every node, so it allocates nothing.
    def forgotten_match_mark?
      return false if @report_doubts.empty?

      @report_doubts.each_key { |ref| return true if ref[0] == :forgotten_match }
      false
    end
    private :forgotten_match_mark?

    def match_global_binding?
      !@globals.empty? && @globals.any? { |name, _| MATCH_DATA_GLOBAL_NAME.match?(name.name) }
    end
    private :match_global_binding?

    # Issue #1359 — the last line read, `$_`, lives in the same frame slot as the match globals, and so on the same
    # terms: a `gets`-family call, a write, or a block or closure of the frame that may run either rebinds it
    # ({Inference::LastLine}). It is bound only where a condition on a reader narrows it, or where code writes it.
    LAST_LINE = :$_
    private_constant :LAST_LINE

    def forget_last_line
      return self unless last_line_bound?

      rebuild(globals: @globals.except(LAST_LINE).freeze)
    end

    # The `$_` half of {#untyped_match_globals}: a bound `$_` rebound to `Dynamic[top]`, an unbound one left alone.
    def untyped_last_line
      return self unless last_line_bound?

      rebuild(globals: @globals.merge(LAST_LINE => Type::Combinator.untyped).freeze)
    end

    # The gate on every scan that decides whether to forget `$_`, as {#match_globals_bound?} is for the match globals.
    def last_line_bound?
      !@globals.empty? && @globals.key?(LAST_LINE)
    end

    # Issue #1360 — the exception being rescued, `$!`, and its backtrace, `$@`. Ruby finds them through the nearest
    # rescue frame of the running execution context, not through the method frame, so they are bound only inside a
    # `rescue` clause or a rescue modifier's fallback and read their earlier binding again once it exits
    # ({Inference::ErrorInfo}). `$?`, the status of the last child process, is thread-local, and is bound after a
    # subprocess call ({Inference::LastStatus}).
    ERROR_INFO_GLOBALS = %i[$! $@].freeze
    LAST_STATUS_GLOBALS = %i[$?].freeze
    private_constant :ERROR_INFO_GLOBALS, :LAST_STATUS_GLOBALS

    # This scope with `$!` and `$@` unbound: the view of a body that runs outside the rescue clause it is written in.
    def forget_error_info = forget_globals(ERROR_INFO_GLOBALS)

    # This scope with a bound `$!` or `$@` rebound to `Dynamic[top]`, and an unbound one left unbound, as
    # {#untyped_match_globals} gives a `define_method` body.
    def untyped_error_info = untyped_globals(ERROR_INFO_GLOBALS)

    # This scope with `$?` unbound: the view of a body that may run on another thread.
    def forget_last_status = forget_globals(LAST_STATUS_GLOBALS)

    # The `$?` half of {#untyped_error_info}.
    def untyped_last_status = untyped_globals(LAST_STATUS_GLOBALS)

    def forget_globals(names)
      return self if @globals.empty? || names.none? { |name| @globals.key?(name) }

      rebuild(globals: @globals.except(*names).freeze)
    end

    def untyped_globals(names)
      return self if @globals.empty? || names.none? { |name| @globals.key?(name) }

      untyped = Type::Combinator.untyped
      rebound = names.each_with_object({}) { |name, acc| acc[name] = untyped if @globals.key?(name) }
      rebuild(globals: @globals.merge(rebound).freeze)
    end
    private :forget_globals, :untyped_globals

    # Issue #1358 — stamps the frame `body` runs in ({Inference::MatchRebinding::Frame}) on a method, class or
    # file body's entry scope; a method passes its `parameters` too, whose defaults run in the same frame. Every
    # scope derived from it, a block's included, runs in that frame.
    def with_match_frame(body, parameters = nil)
      rebuild(match_frame: Inference::MatchRebinding::Frame.new(body, parameters))
    end

    # True when this scope's frame makes a closure that may rebind its match globals whenever it is invoked
    # ({Inference::MatchRebinding.matching_closure?}). False where no body stamped a frame.
    # The frame keeps its first answer, so `keep: false` asks without storing one, as a question does that no match
    # global's binding raises: one of #4131's, or one over marks alone ({#doubt_forgotten_match_globals}).
    def match_rebinding_closure?(keep: true)
      !@match_frame.nil? && @match_frame.matching_closure?(self, keep: keep && match_global_binding?)
    end

    # True when this scope's frame makes a closure that may set its `$_` whenever it is invoked
    # ({Inference::LastLine.closure?}). False where no body stamped a frame.
    def last_line_closure?
      !@match_frame.nil? && @match_frame.last_line_closure?(self)
    end

    # Slice 7 phase 2 — class-level ivar accumulator. Keyed by the qualified class name (e.g. `"Rigor::Scope"`);
    # the value maps every ivar that appears as a write target inside any def body of that class to its type.
    # `StatementEvaluator#build_method_entry_scope` seeds the method body's `ivars` map from this
    # table so a `def get; @x; end` reads the type written in a sibling `def init; @x = 1; end`.
    #
    # `ScopeIndexer` populates the table once at index time through a separate pre-pass over the program. The map
    # is frozen and shared by structural reference across every derived scope.
    def class_ivars_for(class_name)
      return EMPTY_VAR_BINDINGS if class_name.nil?

      @discovery.class_ivars[class_name.to_s] || EMPTY_VAR_BINDINGS
    end

    # Slice 7 phase 6 — class-level cvar accumulator (same shape as `class_ivars` but populated from
    # `Prism::ClassVariableWriteNode` writes, and seeded on BOTH instance and singleton method bodies because Ruby
    # cvars are visible from each).
    def class_cvars_for(class_name)
      return EMPTY_VAR_BINDINGS if class_name.nil?

      @discovery.class_cvars[class_name.to_s] || EMPTY_VAR_BINDINGS
    end

    # Slice 7 phase 12 — in-source method discovery. Maps a qualified class name to a table of
    # `method_name => :instance | :singleton`. Populated by `ScopeIndexer` from every `Prism::DefNode` and
    # recognised `define_method` invocation inside class/module bodies. The `rigor check` undefined-method and
    # wrong-arity rules consult this map to suppress diagnostics for methods the user has defined dynamically,
    # even when no RBS sig describes them.
    # A name defined on both sides of one class records {DiscoveryIndex::METHOD_KIND_BOTH} and matches either kind.
    #
    # Issue #2121 — a hit is an ADR-46 read. The table carries what no `def` symbol edge covers — an `attr_*`, an
    # `alias` or a `define_method` (a cross-file `def` is withheld from it) — so an answer that read a hit records
    # the class edge to the files declaring `class_name` and the name edge `defines:<method_name>`: deleting the
    # `attr_accessor` re-checks the caller it silenced, whether or not the deleting file declares the class. A miss
    # records nothing here; the readers that act on one record their own negative edges.
    def discovered_method?(class_name, method_name, kind)
      table = @discovery.discovered_methods[class_name.to_s]
      return false unless table

      recorded = table[method_name.to_sym]
      return false unless recorded == kind || recorded == DiscoveryIndex::METHOD_KIND_BOTH

      record_discovered_method(class_name, method_name) if Analysis::DependencyRecorder.active?
      true
    end

    # Issue #2555 — whether the project defines a method named `method_name` anywhere: on any class or module,
    # instance or singleton side (the def-node tables, which hold a plain cross-file `def` on an RBS-declared class
    # that `discovered_methods` withholds, and `discovered_methods`), or in a `refine` block. The name set is built
    # once per discovery index. The answer depends on every file, so an incremental run records the name either way:
    # a file that starts or stops defining it re-analyses the reader (issue #1459's `defines:` edge).
    def project_method_name?(method_name)
      Analysis::DependencyRecorder.read_name(:defines, method_name) if Analysis::DependencyRecorder.active?
      return true if project_method_names.include?(method_name.to_sym)

      false
    end

    # The name set {#project_method_name?} reads, held per discovery index. ADR-129 G2: a hit is checked against a
    # fresh collection under `RIGOR_MEMO_AUDIT=1`, and an audit recomputation bypasses the table.
    def project_method_names
      return collect_project_method_names if memo_audit_bypass?

      table = TypingState.current.weak_key_map(PROJECT_METHOD_NAMES)
      names = table[@discovery]
      if names.nil?
        return table[@discovery] = Inference::MemoAudit.key_audit("project method names") do
          collect_project_method_names
        end
      end

      Inference::MemoAudit.check("project method names", names, :discovery) { collect_project_method_names }
    end
    private :project_method_names

    # ADR-129 G2 — true while a MemoAudit recomputation runs: the memos wired here are then bypassed, neither read
    # nor written. One boolean check when the audit is off.
    def memo_audit_bypass? = Inference::MemoAudit.enabled? && Inference::MemoAudit.suspended?
    private :memo_audit_bypass?

    def collect_project_method_names
      names = Set.new
      [@discovery.discovered_methods, @discovery.discovered_def_nodes, @discovery.discovered_singleton_def_nodes,
       @discovery.discovered_refinements].each do |by_owner|
        by_owner.each_value { |methods| methods.each_key { |method_name| names << method_name.to_sym } }
      end
      names.freeze
    end
    private :collect_project_method_names

    # ADR-129 WD1 — a run-scoped Memo ({TypingState}): emptied when a run ends, so an edited project is read afresh.
    PROJECT_METHOD_NAMES = TypingState.memo(
      :project_method_names,
      run_scoped: true, audit: "project method names",
      reason: "a WeakKeyMap keyed on the discovery index; the name set reads only its tables"
    )
    private_constant :PROJECT_METHOD_NAMES

    def record_discovered_method(class_name, method_name)
      record_class_dependency(class_name)
      Analysis::DependencyRecorder.read_name(:defines, method_name)
    end
    private :record_discovered_method

    # ADR-34 § "Decision" — predicate identifying a toplevel-shaped scope (no enclosing `class` / `module` body).
    # True at the top of a file AND inside a top-level `def` body (since toplevel defs leave `self_type` nil per
    # the existing scope-construction contract — the same nil-`self_type` signal ADR-24's self-call return
    # adoption historically keyed on before ADR-57 opened the gate unconditionally). Used by
    # `CheckRules::UnresolvedToplevel.diagnostic` to gate the `call.unresolved-toplevel` rule so it fires only
    # outside class / module bodies, where Rails-DSL metaprogramming leniency (ADR-24 WD3 → WD4) does not apply.
    def toplevel?
      @self_type.nil?
    end

    # ADR-119 WD1 — the RAW slot of the def tables for `class_name` and `method_name`: the instance side by default,
    # the singleton side for `kind: :singleton`. The slot is a live `Prism::DefNode` or a {Inference::DefHandle}
    # (ADR-85 WD3), returned as stored: no dependency recording and no handle resolution. ADR-119 C1d/C2 decide how
    # a contested slot answers here. Callers that need a node go through {#user_def_for} or {#singleton_def_for}.
    # The `same_slot` census reads of this slot stay justified: certainty reaches them through the declaration
    # signature the producer fingerprints (C1d-a), not through this accessor.
    def def_node_slot(class_name, method_name, kind = :instance)
      table = kind == :singleton ? discovered_singleton_def_nodes : discovered_def_nodes
      per_class = table[class_name]
      per_class && per_class[method_name]
    end

    # v0.0.2 #5 — per-class table mapping `method_name → Prism::DefNode`. Populated by `ScopeIndexer`
    # alongside `discovered_methods` for instance-side defs only (singleton-side and `define_method`-introduced
    # methods do not contribute a static body the engine can re-type). Consumed by `ExpressionTyper` to do
    # inter-procedural return-type inference when the receiver class is user-defined and has no RBS sig.
    def user_def_for(class_name, method_name)
      table = @discovery.discovered_def_nodes[class_name.to_s]
      # ADR-85 WD3 — the value is either a live `Prism::DefNode` (cold / re-walked file) or a `DefHandle`
      # (unchanged file, bundle-rebuilt index). Dependency recording keys on the table's PRESENCE (both are
      # truthy), so it is sound regardless of resolution; only the returned node is resolved lazily.
      entry = table && table[method_name.to_sym]
      record_cross_file_method(class_name, method_name, entry) if Analysis::DependencyRecorder.active?
      Inference::DefNodeResolver.resolve(entry)
    end

    # Issue #2515 — `[class_name, open]` for each class or module whose instance def table holds `method_name`, in
    # table order (frozen; empty when no user def has the name). The callee floor's hand-off on a receiver it cannot
    # type reads every def of the name, so the answer depends on the whole project's defs of that name: a recorder
    # files the `defines:<name>` name edge, which fires when a file starts or stops defining it. `open` is true when
    # the real receiver may not be the class the def sits on: the owner is a module (an includer's methods are
    # called from it), or a project class names it as its superclass (a subclass may override what the def calls).
    # A recorder files `subclass_of:<owner>` for the second.
    def user_instance_def_owners(method_name)
      Analysis::DependencyRecorder.read_name(:defines, method_name) if Analysis::DependencyRecorder.active?
      name = method_name.to_sym
      # `each` with a lazily built array, not `filter_map`: this runs once per call on every discovered class, and
      # `Hash#filter_map` allocates a `[key, value]` pair per entry (#2895 cost 3.35% of the release gate's
      # allocations that way).
      owners = nil
      @discovery.discovered_def_nodes.each do |class_name, defs|
        next unless defs.key?(name) && class_name != Inference::ScopeIndexer::TOP_LEVEL_DEF_KEY

        (owners ||= []) << [class_name, open_to_override?(class_name)].freeze
      end
      owners.nil? ? EMPTY_OWNERS : owners.freeze
    end

    EMPTY_OWNERS = [].freeze
    private_constant :EMPTY_OWNERS

    # Issue #2515 — `[opaque, keys]`: whether the project holds a subclass relation the superclass table does not
    # spell as `class X < Name`, so that no owner can be called free of an override. It holds when a class takes
    # `Class.new(Parent)` ({DiscoveryIndex::ENVELOPE_META_SUPERCLASS_MARK}), when a class's superclass expression is
    # unreadable (`nil` in the table), or when a written superclass is not a declared class and some file assigns a
    # constant of that name (`H2 = Helper; class Sub < H2`; the writer census {#bound_constant_names} or this file's
    # constant table).
    # `keys` are the frozen ADR-46 name keys a recorder files for the answer; the caller files them, since the answer
    # is memoised per discovery.
    def subclassing_opacity
      keys = OPACITY_KEYS.dup
      opaque = @discovery.discovered_parameter_envelopes.each_value.any? do |bucket|
        bucket.key?(DiscoveryIndex::ENVELOPE_META_SUPERCLASS_MARK)
      end
      segments = {}
      @discovery.discovered_superclasses.each_value do |parent|
        opaque = true if parent.nil? || alias_superclass?(parent, segments, keys)
      end
      [opaque ? true : false, keys.each(&:freeze).freeze].freeze
    end

    # True when `parent`, a written superclass that is no declared class, names a constant some file assigns. Files
    # the `constant:<segment>` key for it once per segment.
    def alias_superclass?(parent, segments, keys)
      return false if @discovery.discovered_classes.key?(parent)

      cut = parent.rindex("::")
      segment = cut ? parent.byteslice(cut + 2, parent.bytesize - cut - 2) : parent
      return false if segments.key?(segment)

      segments[segment] = true
      keys << "constant:#{segment}"
      @discovery.constant_writers.key?(segment) || @discovery.in_source_constants.key?(parent)
    end
    private :alias_superclass?

    OPACITY_KEYS = %w[subclass_of:* mark:*].freeze
    private_constant :OPACITY_KEYS

    def open_to_override?(class_name)
      Analysis::DependencyRecorder.read_last_segment(:subclass_of, class_name) if Analysis::DependencyRecorder.active?
      return true if @discovery.discovered_parameter_envelopes[class_name]&.key?(DiscoveryIndex::ENVELOPE_MODULE_MARK)

      @discovery.discovered_superclasses.any? do |child, parent|
        child != class_name && parent && names_class?(parent, class_name)
      end
    end
    private :open_to_override?

    # True when a superclass written as `written` (`Helper`, `A::Helper`, `::Helper`) may name `qualified`.
    def names_class?(written, qualified)
      written = written[2..] if written.start_with?("::")
      return true if written == qualified
      return false unless qualified.end_with?(written)

      qualified.getbyte(qualified.bytesize - written.bytesize - 1) == 58
    end
    private :names_class?

    # Module-singleton call resolution (ADR-57 follow-up) — companion of {#user_def_for} for SINGLETON-side defs
    # (`def self.x`, `def Foo.x`, `class << self` bodies, and `module_function` defs). Returns the
    # `Prism::DefNode` for `class_name.method_name` invoked on the module/class constant itself, or nil. The
    # `discovered_def_nodes` table is deliberately instance-side only (its ancestor walk binds `self` as
    # `Nominal`), so singleton bodies live in a parallel table the `ScopeIndexer` populates alongside it. Records
    # the same cross-file dependency edge as the instance path (ADR-46).
    def singleton_def_for(class_name, method_name)
      table = @discovery.discovered_singleton_def_nodes[class_name.to_s]
      entry = table && table[method_name.to_sym] # live node or DefHandle (ADR-85 WD3)
      record_cross_file_method(class_name, method_name, entry, singleton: true) if Analysis::DependencyRecorder.active?
      Inference::DefNodeResolver.resolve(entry)
    end

    # ADR-46 slice 1 — note the cross-file dependency this resolution creates: the file defining
    # `class_name#method_name` (the consumer's analysis reads its body via `infer_user_method_return`), or, when
    # unresolved, a negative edge so a later definition re-checks the consumer. Gated on the recorder being
    # active — no-op on a normal run. `singleton:` selects the singleton-side source table + a `"Class.method"`
    # symbol key (vs the instance `"Class#method"`), so a class/singleton-method body edit produces a changed
    # symbol pair and scopes to the method's call sites the same way an instance-method edit does — the source
    # site is read from `discovered_singleton_def_sources`, the mirror the ScopeIndexer now records (ADR-46
    # slice 4 singleton extension). Both keys share the format `Runner#symbol_fingerprints` emits.
    def record_cross_file_method(class_name, method_name, node, singleton: false)
      symbol = "#{class_name}#{singleton ? '.' : '#'}#{method_name}"
      if node
        # ADR-46 slice 4 — pass the symbol so the recorder tracks this as a method-call (symbol-granularity) edge
        # rather than a file-level edge.
        source_table = singleton ? @discovery.discovered_singleton_def_sources : @discovery.discovered_def_sources
        Analysis::DependencyRecorder.read_site(source_table.dig(class_name.to_s, method_name.to_sym), symbol)
      else
        Analysis::DependencyRecorder.read_missing(:method, symbol)
      end
    end
    private :record_cross_file_method

    # v0.0.3 A — top-level def lookup for implicit-self calls. Returns the `Prism::DefNode` for a top-level (or
    # DSL-block-nested, outside any class body) `def <method_name>` in the file, or nil. The sentinel key is owned
    # by `Inference::ScopeIndexer::TOP_LEVEL_DEF_KEY`; consumers should treat its presence as an opaque
    # implementation detail and go through this accessor.
    def top_level_def_for(method_name)
      table = @discovery.discovered_def_nodes[Inference::ScopeIndexer::TOP_LEVEL_DEF_KEY]
      entry = table && table[method_name.to_sym] # live node or DefHandle (ADR-85 WD3)
      record_cross_file_toplevel(method_name, entry) if Analysis::DependencyRecorder.active?
      Inference::DefNodeResolver.resolve(entry)
    end

    # Issue #2515 — why the `<toplevel>` table's def for `method_name` may not be the method a receiverless call of that
    # name runs, or nil when the project's own tables show nothing else that could be. The table keeps one def per name
    # (the last writer's) and also files the defs of an anonymous `Class.new` body, so:
    #
    # - `:contested` — a def in a block or under a condition wrote the slot last;
    # - `:several` — the project holds more than one ownerless definition row of the name: two top-level defs (across
    #   files, or redefined), a def in a block or in another def, `define_method` or `alias_method` of the name;
    # - `:main_singleton` — a `def self.name` (or a `class << self` def) at the top level defines it on `main`;
    # - `:aliased` — an `alias` statement or `alias_method` call names it as the new name;
    # - `:anonymous` — an anonymous class body defines it;
    # - `:object` — `Object` itself defines it (`class Object; def name`, `define_method`) or has a module prepended,
    #   which Ruby searches ahead of the top-level def. A module included at the top level is searched after `Object`'s
    #   own methods, so it is no reason.
    #
    # A name with no row at all (a scope built without the project pre-pass) is not `:several`: the rows say nothing.
    # The answer depends on every file, so an incremental run records the `defines:<name>` edge and the census edge of
    # an alias either way. The two project-wide scans are built once per table, not per call.
    def toplevel_def_ambiguity(method_name)
      name = method_name.to_sym
      record_toplevel_ambiguity_reads(name) if Analysis::DependencyRecorder.active?
      key = Inference::ScopeIndexer::TOP_LEVEL_DEF_KEY
      return :contested if @discovery.contested_discovered_def_nodes.include?([key, name])

      rows = toplevel_definition_rows[name]
      return :main_singleton if rows == MAIN_SINGLETON_ROWS
      return :several if rows > 1
      return :aliased if method_alias_names.include?(name)

      return :anonymous if @discovery.discovered_def_nodes.any? do |class_name, defs|
        defs.key?(name) && class_name.start_with?(Type::AnonymousClassName::PREFIX)
      end

      :object if object_answers_first?(name)
    end

    # True when `Object` defines `name` itself or has a module prepended (see {#toplevel_def_ambiguity}).
    def object_answers_first?(name)
      !user_def_for("Object", name).nil? || discovered_method?("Object", name, :instance) ||
        !(@discovery.discovered_prepends["Object"] || EMPTY_PREPENDS).empty?
    end
    private :object_answers_first?

    EMPTY_PREPENDS = [].freeze
    private_constant :EMPTY_PREPENDS

    # True for a class or module the project declares, even one with no method of its own.
    def declared_class?(class_name) = @discovery.discovered_classes.key?(class_name.to_s)

    def record_toplevel_ambiguity_reads(name)
      Analysis::DependencyRecorder.read_name(:defines, name)
      Analysis::DependencyRecorder.read_name(:global_census, "method_alias:#{name}")
      Analysis::DependencyRecorder.read_last_segment(:class, "Object")
      record_class_dependency("Object")
    end
    private :record_toplevel_ambiguity_reads

    # Issue #2336 — whether the project gives `method_name` a body through an ownerless definition row
    # ({#toplevel_definition_rows}): a `define_method` / `define_singleton_method` / `alias_method` call with that
    # literal name on any receiver, a def in a block, or (with `top_level:`) a def outside every class body. The
    # callee mutation floor reads a call no def table answers as one such body may run. The answer depends on every
    # file, so an incremental run records the `defines:<name>` edge either way.
    def ownerless_definition?(method_name, top_level: true)
      Analysis::DependencyRecorder.read_name(:defines, method_name) if Analysis::DependencyRecorder.active?
      name = method_name.to_sym
      return true if top_level ? toplevel_definition_rows.key?(name) : deferred_definition_names.include?(name)

      false
    end

    # The names of the ownerless rows that claim no side ({#ownerless_definition?} without `top_level:`): a definer
    # call's literal name and a def in a block. Held by the table's identity, as {#toplevel_definition_rows} is.
    def deferred_definition_names
      ranges = @discovery.discovered_deferred_ranges
      return collect_deferred_definition_names(ranges) if memo_audit_bypass?

      state = TypingState.current
      slots = (state[DEFERRED_NAMES] ||= [])
      slot = slots.find { |entry| entry[0].equal?(ranges) }
      if slot
        return Inference::MemoAudit.check("deferred definition names", slot[1], :ranges) do
          collect_deferred_definition_names(ranges)
        end
      end

      names = Inference::MemoAudit.key_audit("deferred definition names") { collect_deferred_definition_names(ranges) }
      slots.unshift([ranges, names]).slice!(2..)
      names
    end
    private :deferred_definition_names

    def collect_deferred_definition_names(ranges)
      names = Set.new
      ranges.each_value do |entries|
        entries.each { |(_start, _finish, name, kind, owner)| names << name if name && kind.nil? && owner.nil? }
      end
      names.freeze
    end
    private :collect_deferred_definition_names

    # Issue #2336 — {#module_function_def?}'s `:both` reading for a def in any file: whether `def_node`, an instance
    # def of `owner`, is a module function by a deferred-range row over it (`module_function def x`, or a bare
    # `module_function` before it), which the singleton def table does not mirror for the argument form.
    def module_function_row_def?(def_node, owner)
      start = def_node.location.start_offset
      name = def_node.name
      owner = owner.to_s
      discovered_deferred_ranges.each_value.any? do |entries|
        entries.any? do |(row_start, _finish, row_name, kind, row_owner)|
          row_start == start && kind == :both && row_name == name && row_owner == owner
        end
      end
    end

    # `{ name => ownerless definition rows }` over `discovered_deferred_ranges`, {MAIN_SINGLETON_ROWS} for a name with
    # a singleton row. Held by the table's identity (a file's merged copy and the seed), released with the run.
    def toplevel_definition_rows
      ranges = @discovery.discovered_deferred_ranges
      return collect_toplevel_definition_rows(ranges) if memo_audit_bypass?

      state = TypingState.current
      slots = (state[TOPLEVEL_ROWS] ||= [])
      slot = slots.find { |entry| entry[0].equal?(ranges) }
      if slot
        return Inference::MemoAudit.check("toplevel definition rows", slot[1], :ranges) do
          collect_toplevel_definition_rows(ranges)
        end
      end

      rows = Inference::MemoAudit.key_audit("toplevel definition rows") { collect_toplevel_definition_rows(ranges) }
      slots.unshift([ranges, rows]).slice!(2..)
      rows
    end
    private :toplevel_definition_rows

    def collect_toplevel_definition_rows(ranges)
      rows = Hash.new(0)
      ranges.each_value do |entries|
        entries.each do |(_start, _finish, name, kind, owner)|
          next if name.nil? || !owner.nil?

          rows[name] = kind == :singleton || rows[name] == MAIN_SINGLETON_ROWS ? MAIN_SINGLETON_ROWS : rows[name] + 1
        end
      end
      rows.freeze
    end
    private :collect_toplevel_definition_rows

    # The names an `alias` statement or `alias_method` call introduces, from the global write census; held by the
    # census's identity as {#toplevel_definition_rows} is.
    def method_alias_names
      census = @discovery.discovered_global_write_census
      return collect_method_alias_names(census) if memo_audit_bypass?

      state = TypingState.current
      slots = (state[METHOD_ALIASES] ||= [])
      slot = slots.find { |entry| entry[0].equal?(census) }
      if slot
        return Inference::MemoAudit.check("method alias names", slot[1], :census) { collect_method_alias_names(census) }
      end

      names = Inference::MemoAudit.key_audit("method alias names") { collect_method_alias_names(census) }
      slots.unshift([census, names]).slice!(2..)
      names
    end
    private :method_alias_names

    def collect_method_alias_names(census)
      census.each_with_object(Set.new) { |entry, acc| acc << entry[1] if entry[0] == :method_alias }.freeze
    end
    private :collect_method_alias_names

    MAIN_SINGLETON_ROWS = -1
    # ADR-129 WD1 — three run-scoped Memos, each a two-entry list of `[table, derived]` held by the identity of the
    # table the derived value reads (the deferred ranges, or the global write census).
    TOPLEVEL_ROWS = TypingState.memo(
      :toplevel_definition_rows,
      run_scoped: true, audit: "toplevel definition rows",
      reason: "[deferred ranges, rows] entries keyed on the identity of the ranges table, the only input the rows read"
    )
    METHOD_ALIASES = TypingState.memo(
      :method_alias_names,
      run_scoped: true, audit: "method alias names",
      reason: "[census, names] entries keyed on the identity of the global write census, the only input the names " \
              "read"
    )
    DEFERRED_NAMES = TypingState.memo(
      :deferred_definition_names,
      run_scoped: true, audit: "deferred definition names",
      reason: "[deferred ranges, names] entries keyed on the identity of the ranges table, the only input the names " \
              "read"
    )
    private_constant :MAIN_SINGLETON_ROWS, :TOPLEVEL_ROWS, :METHOD_ALIASES, :DEFERRED_NAMES

    # Issue #316 — the CONFIDENCE-GATED companion of {#top_level_def_for}, and the only accessor the type
    # inference may bind through. {#top_level_def_for} stays unrestricted because it also serves the
    # *suppression* side (`call.unresolved-toplevel`, `call.undefined-method`): a name the project defines at
    # the top level must never be reported as unresolved, whatever this gate decides.
    #
    # Returns nil — decline to bind, stay silent — when BOTH hold:
    #
    # 1. The call site sits inside a block whose `self` is unmodelled ({#opaque_block_self?}) and no narrowed
    #    `self_type` says otherwise. A top-level `def` is a private method on `Object`, so it is *callable*
    #    from any `self`; what the analyzer cannot see is whether the block's real `self` gained a PUBLIC
    #    same-named method by `include` / `extend`, which wins the MRO over the private `Object` def. RSpec's
    #    `output` / `include` / `match` matchers against a project's own `def output` are exactly this.
    # 2. The `def` lives in a DIFFERENT file from the call site. Collocation is the evidence that the two
    #    belong to one lexical structure — the `RSpec.describe do; def helper; end; it { helper } end` case
    #    v0.0.3 A and #319 deliberately serve. Cross-file, the two share only a name.
    #
    # Both conditions are required, so a top-level helper called from genuine top-level code keeps resolving
    # (cross-file included), and a helper defined beside its DSL-block call site keeps resolving too. When the
    # project pre-pass recorded no source for the name, the file test cannot be answered and the historical
    # bind is kept.
    def bindable_top_level_def_for(method_name)
      node = top_level_def_for(method_name)
      return node if node.nil?
      return node unless @opaque_block_self && @self_type.nil?

      same_file_top_level_def?(method_name) ? node : nil
    end

    # ADR-119 WD1 errata, deliberately unchanged: this compares the recorded site's FILE with the call's file, and
    # which file a def sits in does not depend on whether it executes. The `<toplevel>` slots are contested
    # truthfully (ADR-119 C1d-a) but unread until C2 makes the top-level reader decline on them.
    def same_file_top_level_def?(method_name)
      key = Inference::ScopeIndexer::TOP_LEVEL_DEF_KEY
      site = discovered_def_sources.dig(key, method_name.to_sym)
      return true if site.nil? || @source_path.nil?

      File.absolute_path(site.sub(/:\d+\z/, "")) == File.absolute_path(@source_path)
    end
    private :same_file_top_level_def?

    # ADR-46 slice 3 — a top-level (`def helper` outside any class) call has NO class ancestry to walk, so unlike
    # {#user_def_for} a miss here records no positive ancestry edge that would re-check the consumer when the
    # method later appears. Record the cross-file edge explicitly: the file defining the top-level method
    # (symbol-granularity, so a body / removal edit re-checks the caller), or, on a miss, a negative `toplevel:`
    # edge so a later top-level definition re-checks this consumer (the `call.unresolved-toplevel`
    # stale-diagnostic gap).
    def record_cross_file_toplevel(method_name, node)
      key = Inference::ScopeIndexer::TOP_LEVEL_DEF_KEY
      if node
        Analysis::DependencyRecorder.read_site(
          @discovery.discovered_def_sources.dig(key, method_name.to_sym),
          "#{key}##{method_name}"
        )
      else
        Analysis::DependencyRecorder.read_missing(:toplevel, method_name)
      end
    end
    private :record_cross_file_toplevel

    # Companion to {#user_def_for}: returns the `"path:line"` where the project defines `class_name#method_name`
    # (instance-side), or nil. Populated only by the cross-file project pre-pass
    # ({Inference::ScopeIndexer.discovered_def_index_for_paths}) — a `Prism::Location` hides its source file, so
    # the site is recorded at scan time. `CheckRules::UndefinedMethod.diagnostic` consults this to name the
    # defining file when a project monkey-patch on a core/stdlib/gem class is called cross-file, so the diagnostic
    # can point at `pre_eval:` (ADR-17) instead of reading as a bare unresolved call.
    def user_def_site_for(class_name, method_name)
      table = @discovery.discovered_def_sources[class_name.to_s]
      site = table && table[method_name.to_sym]
      # ADR-88 WD3 — record the SAME instance-side cross-file method edge {#user_def_for} records, so a
      # move / body-edit of `class_name#method_name`'s definition re-checks the consumer that named the
      # defining file. `CheckRules::UndefinedMethod.diagnostic` reads this to set `project_definition_site`
      # (`"path:line"`) on a `call.undefined-method` for a project monkey-patch; without the edge, a line-shift
      # in the defining file left the cached diagnostic pointing at a stale line (the ADR-46 symbol-granularity
      # closure never re-checked the caller). Recording keys on the source-entry PRESENCE (truthy `site`),
      # sound whether or not the caller also went through {#user_def_for}.
      record_cross_file_method(class_name, method_name, site) if Analysis::DependencyRecorder.active?
      site
    end

    # Issue #735 — the singleton-side mirror of {#user_def_site_for}: the `"path:line"` where the project
    # defines `class_name.method_name`, or nil. Records the same cross-file edge, keyed `"Class.method"`.
    def user_singleton_def_site_for(class_name, method_name)
      table = @discovery.discovered_singleton_def_sources[class_name.to_s]
      site = table && table[method_name.to_sym]
      record_cross_file_method(class_name, method_name, site, singleton: true) if Analysis::DependencyRecorder.active?
      site
    end

    # Issue #1097 — whether `class_name`'s own singleton `def method_name` has RUN by the time `call_node`
    # executes. Such a def precedes every `extend` in the singleton ancestry, so once it exists it owns the
    # call — but `sig { ... }` written BEFORE `def self.sig` in the same body still resolves through the
    # already-extended module, because `def` takes effect at execution. The site table stores
    # `"path:line"`: ordering applies only to calls executed eagerly in the same file's class body — a
    # call inside a def body runs at invocation time, and a def in another file can never be ordered
    # against the call site, so both conservatively count as shadowing. A nil `call_node`
    # (position-less dispatch probes) does the same.
    def singleton_def_shadows_call?(class_name, method_name, call_node)
      def_shadows_call?(user_singleton_def_site_for(class_name, method_name), class_name, method_name,
                        :singleton, call_node)
    end

    # The instance-side twin of {#singleton_def_shadows_call?}: whether `class_name`'s `def method_name`
    # has run by call time — for `extend M` edges, where M's instance surface is what answers.
    def instance_def_shadows_call?(class_name, method_name, call_node)
      def_shadows_call?(user_def_site_for(class_name, method_name), class_name, method_name, :instance,
                        call_node)
    end

    # Issue #1569 — whether `def_node`, written in this file, is a module function of `class_name`: a `:both`
    # deferred-range row over the def (a bare `module_function` before it, or `module_function def x`;
    # `ModuleFunctionState.prescan_deferred`), or a `:singleton` row for the name after the def
    # (`module_function :x`) whose singleton copy is this def (`ModuleFunctionState.each_singleton_copy`).
    def module_function_def?(class_name, def_node)
      path = source_path
      return false if path.nil?

      ranges = discovered_deferred_ranges[path]
      return false if ranges.nil?

      start = def_node.location.start_offset
      ranges.any? do |(row_start, _finish, name, kind, owner)|
        next false unless name == def_node.name && owner == class_name.to_s

        (kind == :both && row_start == start) ||
          (kind == :singleton && row_start > start &&
           singleton_def_for(class_name, name)&.location&.start_offset == start)
      end
    end

    # Shared ordering half of the two `*_def_shadows_call?` predicates, over this file's
    # `discovered_deferred_ranges` (issue #1097). `exists` — a recorded `"path:line"` site or the
    # method-existence table — says a def of `method_name`/`kind` on `class_name` is known at all; a
    # discovered def with no site (an `attr_*` sibling, a bundle seed that predates the table) counts
    # through `discovered_method?`. The ranges then answer the timing questions, and can supply defs
    # the site table missed (a `module_function`-installed `sig` never enters the singleton-def
    # table). A foreign-file site cannot be ordered against the call — shadowing. A nil `call_node`
    # (position-less dispatch probes) or a file the index never saw falls back to `exists`.
    def def_shadows_call?(site, class_name, method_name, kind, call_node)
      exists = !site.nil? || discovered_method?(class_name, method_name, kind)
      return exists if call_node.nil?

      path = source_path
      return exists unless path

      if site
        site_path, = site.rpartition(":")
        return true unless site_path == path
      end

      ranges = @discovery.discovered_deferred_ranges[path]
      return exists if ranges.nil?

      deferred_ranges_shadow_call?(ranges, method_name.to_sym, kind, class_name.to_s,
                                   call_node.location, exists)
    end
    private :def_shadows_call?

    # The range scan behind {#def_shadows_call?}. A call CONTAINED in any def / block / lambda /
    # `END` range is deferred — it runs at invocation time — so it is shadowed iff a matching def is
    # known (`exists`, or a row the site table missed). An EAGER call is shadowed iff the earliest
    # same-name, same-kind (`:both` matches either), same-OWNER row starts before it: owner scoping
    # keeps `class A`'s defs from ordering `class F`'s calls, and earliest-of keeps
    # `def self.sig; sig {}; def self.sig` honest where the def-node table is later-wins. With no
    # matching row the answer is `exists` — "a def exists but cannot be ordered" stays conservative,
    # "no def at all" stays permissive.
    def deferred_ranges_shadow_call?(ranges, method_name, kind, class_name, call_loc, exists)
      contained = false
      matching = false
      earliest = nil
      ranges.each do |(start, finish, name, def_kind, owner)|
        contained ||= start <= call_loc.start_offset && call_loc.end_offset <= finish
        next unless deferred_row_orders_call?(name, def_kind, owner, method_name, kind, class_name)

        matching = true
        earliest = start if earliest.nil? || start < earliest
      end
      return exists || matching if contained

      earliest.nil? ? exists : earliest <= call_loc.start_offset
    end
    private :deferred_ranges_shadow_call?

    # Whether a range row can order the call: same method name, same qualified owner, and a def kind
    # that answers this predicate's side (`:both` — `module_function` — matches either).
    def deferred_row_orders_call?(name, def_kind, owner, method_name, kind, class_name)
      name == method_name && owner == class_name && (def_kind == kind || def_kind == :both)
    end
    private :deferred_row_orders_call?

    # ADR-24 slice 2 — per-class table mapping a fully qualified user-class name to its superclass name AS WRITTEN
    # at the `class Foo < Bar` declaration (`"Bar"`, possibly a qualified `"A::B"`). Populated by `ScopeIndexer` —
    # per-file plus the cross-file project pre-pass — and consumed by
    # `Inference::CallLadder::UserMethod` to walk the superclass chain when an implicit-self call does not
    # resolve against the enclosing class's own defs. The as-written name is resolved to a qualified class at walk
    # time against the call's lexical nesting.
    def superclass_of(class_name)
      record_class_dependency(class_name) if Analysis::DependencyRecorder.active?
      @discovery.discovered_superclasses[class_name.to_s]
    end

    # ADR-48 — per-class table mapping a fully qualified class name to its ordered `Data.define` / `Struct.new`
    # member-name list. Populated by `ScopeIndexer` for both the constant-assigned form
    # (`Point = Data.define(:x, :y)`) and the named-subclass form (`class Point < Data.define(:x, :y)`). Consumed
    # by {Inference::MethodDispatcher::DataFolding} so `Point.new(...)` on a `Singleton[Point]` receiver
    # materialises a precise member instance. Returns nil when the class has no recorded layout.
    def data_member_layout(class_name)
      layout = @discovery.data_member_layouts[class_name.to_s]
      # Record the ancestry dependency only on a hit — DataFolding consults this for every `Singleton[*].new`,
      # and a miss (the common case: an ordinary class) must not manufacture a spurious cross-file edge.
      record_class_dependency(class_name) if layout && Analysis::DependencyRecorder.active?
      layout
    end

    # ADR-48 Struct follow-up — the `{ members:, keyword_init: }` layout recorded for a `Struct.new(...)`-defined
    # class, in the constant form (`Point = Struct.new(:x, :y)`) and the named-subclass form
    # (`class Point < Struct.new(:x, :y)`). Consumed by {Inference::MethodDispatcher::StructFolding} so
    # `Point.new(...)` on a `Singleton[Point]` receiver materialises a member instance. Returns nil when the class
    # has no recorded struct layout. Mirrors {#data_member_layout}'s dependency-recording contract.
    def struct_member_layout(class_name)
      layout = @discovery.struct_member_layouts[class_name.to_s]
      record_class_dependency(class_name) if layout && Analysis::DependencyRecorder.active?
      layout
    end

    # ADR-24 slice 2 — per-class/module table mapping a fully qualified user class or module to the list of
    # module names it `include`s / `prepend`s, in instance-ancestor SEARCH order: prepended modules first
    # (Ruby inserts them ahead of the class itself), then included modules nearest-first — `include A;
    # include B` searches B before A, while `include A, B` keeps `["A", "B"]` (each statement's argument
    # list lands as one unit, ahead of the earlier statements'). Populated by `ScopeIndexer` (per-file
    # plus the cross-file pre-pass) and consumed by `ExpressionTyper#resolve_user_def_through_ancestors` so an
    # implicit-self call resolves against an included module's `def`s, not just the superclass chain.
    # As-written names are resolved to qualified classes at walk time. Issue #1173 — the list was call
    # order until then, a divergence from Ruby's later-include-wins the order-sensitive consumers (the
    # BFS mixin step, the external-ancestor walk, override visibility) silently absorbed.
    def includes_of(class_name)
      record_class_dependency(class_name) if Analysis::DependencyRecorder.active?
      @discovery.discovered_includes[class_name.to_s] || []
    end

    # Issue #2986 — the modules `class_name` prepends, as written, in search order: the prepended part of
    # {#includes_of}, which lists them ahead of the included ones. An ActiveSupport::Concern's `prepended do … end`
    # block runs for a prepend edge only, and its `included do … end` block for an include edge only.
    def prepends_of(class_name)
      record_class_dependency(class_name) if Analysis::DependencyRecorder.active?
      @discovery.discovered_prepends[class_name.to_s] || EMPTY_PREPENDS
    end

    # Issue #898 — the module names `extend`ed onto `class_name`'s SINGLETON, as written, gathered up the
    # as-written superclass chain because a singleton class inherits its superclass's singleton class
    # (`class Base; extend Comparable; end; class Widget < Base; end` leaves `Widget.is_a?(Comparable)`
    # true). Empty for a class the project never extends, and for every scope that saw no seeding pass.
    #
    # This is EVIDENCE FOR a singleton ancestor, never against one: the walk sees only what a constant
    # argument to a receiverless `extend` (or, since #915, a receiverless `include` / `prepend` inside a
    # `class << self` body) written inside a declaration body spells, or, since #2094, `Widget.extend(M)` and
    # `Widget.singleton_class.include(M)` with a constant receiver, so a runtime `Widget.extend(m)` and an
    # `extend` in a file outside the analysed set are both absent from it, as is an `extend` declared only
    # in RBS — that one reaches the same consumer through `Environment#singleton_extended_modules` instead.
    # Its one consumer ({Inference::Narrowing.narrow_class}) therefore reads it
    # only to WITHHOLD a `Bot`, and never to assert that a guard matches.
    def singleton_extends_of(class_name)
      table = @discovery.discovered_extends
      return [] if table.empty?

      names = []
      current = class_name.to_s
      seen = {}
      while current && !seen[current] && seen.size <= ANCESTOR_WALK_LIMIT
        seen[current] = true
        record_class_dependency(current) if Analysis::DependencyRecorder.active?
        names.concat(table[current] || [])
        current = @discovery.discovered_superclasses[current]
      end
      names.uniq
    end

    # ADR-24, amended for #1567 / #1568 / #1570 / #1571 — every reader below answers in Ruby's linearised
    # ancestor order, read from {ResolutionChain} (an internal class: `Scope`'s own surface is the plugin API
    # `spec/rigor/public_api_drift_spec.rb` pins, and the chain is not part of it). None walks `includes_of` /
    # `superclass_of` / the extends table itself; `spec/rigor/scope/ancestry_walker_detection_spec.rb` fails on
    # a method that does. Each keeps its signature and its return type exactly: only WHICH definer it answers
    # moved. `name_memo:` is still accepted and no longer needed — the chain memoises name resolution itself.
    UNUSED_NAME_MEMO = {}.freeze
    private_constant :UNUSED_NAME_MEMO
    #
    # Every reader below asks {ResolutionChain#settle} whether its chain answer stands, and where it does not
    # answers what the walk it replaced answered ({ResolutionChain::MasterOrder}) — the tables cannot say which
    # world ran, and a disagreement is no reason to answer anything new.

    # ADR-24 slice 2 — the user-side method lookup: the first project `def` of `method_name` along
    # `class_name`'s instance chain, as `[def_node, owner]`, or `[nil, nil]` when nothing the project declares
    # defines it. An external ancestor is passed over, as before: a caller asking "does the project define
    # this" must not read an RBS module's declaration as absence (#1572 is the typing read that will stop
    # there).
    #
    # It lives HERE, not in a consumer, because it reads nothing but this scope's frozen discovery index — the
    # property that lets `ExpressionTyper` memoise its results run-wide. `ExpressionTyper#compute_user_def_with_owner`
    # wraps it in that memo for the dispatch hot path, and {Inference::MethodDispatcher::StructMaterialization}'s
    # `.with` guard reads the same answer (#598 review).
    #
    # #1567 — the walk was breadth-first until the chain replaced it: `class C < Base; include A` with `A`
    # including `M` answered `Base#foo` where Ruby calls `M#foo`. The prepend wedge #1123 added (a prepended
    # module searched ahead of the class's own `def`s) and the include search order #1173 fixed are both
    # positions on the chain now, at every class on it.
    def user_def_through_ancestors(class_name, method_name, name_memo: UNUSED_NAME_MEMO) # rubocop:disable Lint/UnusedMethodArgument
      chain = ResolutionChain.for(self, class_name.to_s, :instance, :methods)
      found = first_user_def(chain, method_name)
      owner = found&.last
      if chain.settle(self, owner, owner: owner) { |retro| first_user_def(retro, method_name)&.last } == :master
        found = master_user_def(class_name.to_s, method_name)
      end
      return found if found

      chain.record_external_absence
      chain.truncated? ? ancestor_walk_gave_up : [nil, nil]
    end

    def first_user_def(chain, method_name)
      chain.search(self) do |entry|
        next if entry.external?

        node = user_def_for(entry.name, method_name)
        [node, entry.name] if node
      end
    end

    def master_user_def(class_name, method_name)
      names = ResolutionChain::MasterOrder.definer_sequence(self, class_name)
      names.each { |name| record_class_dependency(name) } if Analysis::DependencyRecorder.active?
      names.each do |name|
        node = user_def_for(name, method_name)
        return [node, name] if node
      end
      nil
    end
    private :first_user_def, :master_user_def

    # Issue #731 — the singleton-side twin of {#user_def_through_ancestors}: the first `def self.` /
    # `class << self` body of `method_name` along `class_name`'s singleton chain, as `[def_node, owner]`, or
    # `[nil, nil]` — each class object's own table, then the modules it extends in Ruby's order, then the
    # superclass's. `ScopeIndexer` folds an extended module's own `def`s into the extender's table, so those
    # answer at the extender; a module the extended one includes is its own entry (#1567's singleton shape:
    # `class C < Base; extend A` with `A` including `M` is `M#foo`, not `Base.foo`). Where the chain does
    # not stand, the answer is the class objects' alone, as the superclass-only walk this replaced gave.
    def singleton_def_through_ancestors(class_name, method_name, name_memo: UNUSED_NAME_MEMO) # rubocop:disable Lint/UnusedMethodArgument
      chain = ResolutionChain.for(self, class_name.to_s, :singleton, :methods)
      found = first_singleton_def(chain, method_name)
      owner = found&.last
      if chain.settle(self, owner, owner: owner) { |retro| first_singleton_def(retro, method_name)&.last } == :master
        found = first_singleton_def(chain, method_name, :singleton)
      end
      return found if found

      chain.record_external_absence
      chain.truncated? ? ancestor_walk_gave_up : [nil, nil]
    end

    def first_singleton_def(chain, method_name, side = nil)
      chain.search(self, side: side) do |entry|
        next if entry.external?

        name = entry.name
        node = entry.side == :singleton ? singleton_def_for(name, method_name) : user_def_for(name, method_name)
        [node, entry.name] if node
      end
    end
    private :first_singleton_def

    # Issue #633 — the ancestors a project class reaches that the project itself does NOT declare: the
    # `< StandardError` / `< Array` superclasses and the `include Comparable` mixins, as the CANDIDATE LIST for
    # each as-written name ({#ancestor_name_candidates}: the nesting spellings first, the bare name last), in
    # Ruby's order along the instance chain — the order the caller that adopts the FIRST answering one (#1173)
    # depends on. Resolving a candidate means asking the RBS environment, which this frozen-index read does
    # not do; the caller takes the first candidate its own oracle knows. Where the chain does not stand, the
    # groups are the depth-first ones the walk this replaced emitted.
    #
    # Issue #527 slice 1 — `mixins: false` answers the superclass edge only: a consumer resolving one KIND of
    # inheritance edge at a time (the dispatch arm lands `< Hash` before `include Enumerable`) narrows it, and
    # records only the superclass chain it read.
    def external_ancestor_name_candidates(class_name, name_memo: UNUSED_NAME_MEMO, mixins: true) # rubocop:disable Lint/UnusedMethodArgument
      chain = ResolutionChain.for(self, class_name.to_s, :instance, :methods)
      groups = external_groups(chain, mixins)
      if chain.settle(self, groups) { |retro| external_groups(retro, mixins) } == :master
        groups = ResolutionChain::MasterOrder.external_groups(self, class_name.to_s, mixins)
      end
      if Analysis::DependencyRecorder.active?
        mixins ? chain.record(self) : chain.level_classes.each { |name| record_class_dependency(name) if name }
      end
      # Issue #527 — the cut is a budget event, not an answer: consumers read the groups as "the ancestors
      # this class reaches", so a short list must be visible in `--stats` beside the other walks' exhaustions.
      Inference::BudgetTrace.hit(Inference::BudgetTrace::ANCESTOR_WALK_LIMIT) if chain.truncated?
      groups
    end

    def external_groups(chain, mixins)
      chain.entries.filter_map { |entry| entry.candidates if entry.external? && (mixins || entry.superclass_edge) }
    end
    private :external_groups

    # The budget {ResolutionChain::LIMIT} enforces; a hierarchy past it gives up rather than reading an answer
    # off a cut chain (ADR-41 WD4).
    ANCESTOR_WALK_LIMIT = ResolutionChain::LIMIT

    EMPTY_HEADER_NESTING = [].freeze
    private_constant :EMPTY_HEADER_NESTING

    def ancestor_walk_gave_up
      Inference::BudgetTrace.hit(Inference::BudgetTrace::ANCESTOR_WALK_LIMIT)
      [nil, nil]
    end
    private :ancestor_walk_gave_up

    # Issue #723 — the question {#user_def_through_ancestors} asks, asked of the DISCOVERY table rather than
    # the def-node table: does the project define `method_name` on `class_name` or on any ancestor the project
    # itself declares? The two tables are not interchangeable — `discovered_methods` also carries
    # `define_method`, `attr_*` and the whole singleton side, none of which contributes a `Prism::DefNode` —
    # and the suppression probe shared by the `call.*` check rules needs the broader one.
    #
    # Why it must walk at all: `ReceiverPredicates.source_declared_method?` asked `discovered_method?`,
    # which is keyed on the receiver's OWN name, while the typer resolves the same call through this
    # ancestry. A project class whose `sig/` declares it without its project superclass therefore drew
    # `call.undefined-method` on a method `dump_type` resolved on the same line of the same run — writing
    # MORE RBS made the run worse, the incentive #653 removed for plugin-typed calls.
    #
    # `kind: :singleton` reads the singleton chain: the class objects' own methods (an extended module's are
    # folded into its extender's) and the instance methods of the modules they extend and those modules'
    # includes. Existence is a union, so the chain's two worlds, which hold the same modules, agree on it.
    def discovered_method_through_ancestors?(class_name, method_name, kind, name_memo: UNUSED_NAME_MEMO) # rubocop:disable Lint/UnusedMethodArgument
      return false if class_name.nil?

      chain = ResolutionChain.for(self, class_name.to_s, kind == :singleton ? :singleton : :instance, :methods)
      found = chain.search(self) do |entry|
        next false if entry.external?

        discovered_method?(entry.name, method_name, entry.side == :singleton ? :singleton : kind_for(kind))
      end
      return true if found

      record_discovered_miss(chain, method_name) if Analysis::DependencyRecorder.active?
      # Budget exhaustion is uncertainty, not absence: answering "not declared" here would hand a
      # `call.undefined-method` a fired verdict it has no evidence for. Suppress and record the hit.
      return false unless chain.truncated?

      Inference::BudgetTrace.hit(Inference::BudgetTrace::ANCESTOR_WALK_LIMIT)
      true
    end

    # Issue #2689 — the ADR-46 negative edges of a discovery-walk miss: the answer is "no project entry on the chain
    # defines it", so a later edit that defines it on any of them, or a new file that reopens one of them (and may
    # change the chain, `include` a module that defines it), turns it. Each project entry files the `method:` key
    # `Incremental.appeared_symbols` emits for that definition (`Name.method` for a class object's own side,
    # `Name#method` for an instance-chain entry and for a module on the singleton chain, which answers with its
    # instance methods) and the `class:` key a declaring file appearing fires — the edges the def walk files for the
    # same miss (`#user_def_for` per entry, `ResolutionChain#settle` for the classes). A hit files none: existence is
    # a union, so no other entry gaining the method can turn a found answer.
    # An external entry (an ancestor declared with no methods, or not yet) files its `class:` key
    # ({ResolutionChain#record_external_absence}), as the def walks do on a miss.
    def record_discovered_miss(chain, method_name)
      chain.record_external_absence
      chain.entries.each do |entry|
        next if entry.external?

        separator = entry.side == :singleton ? "." : "#"
        Analysis::DependencyRecorder.read_missing(:method, "#{entry.name}#{separator}#{method_name}")
        Analysis::DependencyRecorder.read_missing(:class, entry.last_segment)
      end
    end
    private :record_discovered_miss

    # A module entry on the singleton chain answers with its INSTANCE methods; on the instance chain, the
    # caller's kind stands.
    def kind_for(kind) = kind == :singleton ? :instance : kind
    private :kind_for

    # Pushes `current`'s direct ancestors onto a breadth-first queue: included / prepended modules first, then
    # the superclass, each resolved against the nesting `current`'s declaration header is written in; names
    # that resolve to no project class/module are dropped. `mixins: false` gives the superclass alone. No
    # reader in the engine walks this way any more (they read {ResolutionChain}); it stays for the plugin
    # surface, with the ADR-46 class edge the walk it served always filed.
    def enqueue_ancestors(current, queue, name_memo, mixins: true) # rubocop:disable Lint/UnusedMethodArgument
      record_class_dependency(current) if Analysis::DependencyRecorder.active?
      queue.concat(ResolutionChain.direct_ancestors(self, current.to_s, mixins))
    end

    # Issue #682 — the candidate names an ancestor spelled `raw_ancestor` can denote in `subclass_qualified`,
    # in Ruby's lookup order, most-qualified first and the bare name last. The single owner of the question:
    # three walks resolved a superclass / include name apiece (the method walk, the constant ladder's
    # ancestor rung, and `Analysis::CheckRules`' override-visibility rule — all three now {ResolutionChain}),
    # and each derived the order by PEELING the subclass's qualified name one `::` segment at a time.
    #
    # That peel is the NESTED spelling's answer, given to both spellings. Ruby evaluates a superclass
    # expression before entering the body, so the cref that governs it is the one the declaration's HEADER
    # is written in — `Module.nesting` minus the declaration's own entry. For `module Admin; class Widget <
    # Base` that is `["Admin"]` and the peel agrees; for the compact `class Admin::Widget < Base` written at
    # the top level it is EMPTY, and the peel searched an `Admin::Base` Ruby never looks at — a wrong class
    # for the ancestor rung of constant lookup and for method dispatch alike.
    #
    # The header nesting is a property of the DECLARATION, not of the reader, so it is read from the
    # discovery table `Inference::ScopeIndexer` records it in rather than from this scope's own
    # `#lexical_nesting`. Answering off the reader's chain would be wrong past the first hop of the ancestor
    # chain (the chain describes the reader's class, not the ancestor being resolved) and would silently
    # corrupt the {ResolutionChain} memo and the ones layered on it (`Inference::ExpressionTyper#class_graph_buckets`,
    # `Reflection.ancestor_constant_scopes`), all of which key on the class name alone because this walk is
    # a pure function of the frozen discovery tables.
    #
    # The peel survives as the FALLBACK, for a class no declaration walk recorded — a scope seeded without
    # the table, an anonymous `Class.new` name, a class reached only through RBS. It is the same answer this
    # walk gave before, so an unrecorded class is unchanged rather than degraded.
    #
    # An include / prepend name is written INSIDE the body, so Ruby also tries `<subclass>::<raw>` ahead of
    # everything here. That rung is deliberately still missing — it was missing from the peel too, and
    # adding it is a widening this change does not need.
    def ancestor_name_candidates(subclass_qualified, raw_ancestor)
      # Issue #722 residue 1 / #637 — a ROOTED ancestor name is anchored at the top level and has no
      # candidate list: `class Rooted < ::Base` names `::Base` wherever it is written, exactly as
      # `Source::ConstantPath.declaration_prefix` already re-anchors a rooted HEADER. The marker is the
      # leading `::` `Inference::ScopeIndexer::SharedWalkTables.recorded_ancestor_name` preserves.
      raw = raw_ancestor.to_s
      return [raw.delete_prefix("::")] if raw.start_with?("::")

      recorded = @discovery.discovered_header_nestings[subclass_qualified.to_s]
      entries = recorded ? recorded_header_nesting(recorded, raw) : peeled_header_nesting(subclass_qualified)
      if !entries.empty? && DiscoveryIndex.ambiguous_header_nesting?(entries)
        return ambiguous_ancestor_candidates(entries, raw_ancestor)
      end

      entries.map { |entry| "#{entry}::#{raw_ancestor}" } << raw_ancestor.to_s
    end

    # Issue #986 — the candidate list for a raw name two declaration sites of ONE class wrote in different
    # crefs (the compact-header rename pass landed both on this key). Each alternative chain gets its own
    # candidate list, in the order this walk would have used for that site alone.
    #
    # When two of them resolve to two DIFFERENT project classes there is no candidate list to return: at
    # runtime both `include`s run, and which of the two same-named modules ends up nearer in the MRO is the
    # load order of the two files, which this walk cannot know. Answering with either is a WRONG ANCESTOR,
    # and a wrong ancestor is a false-positive source rather than a missed one — two same-named modules can
    # declare the same method at different arities, and `call.wrong-arity` then fires on a correct program.
    # The empty list declines instead: the name resolves to no project class, the receiver's methods stay
    # `Dynamic`, and every rule reading this walk goes quiet.
    #
    # Where the alternatives AGREE, or only one of them resolves at all, there is nothing to adjudicate: the
    # answer is the union of their chains, most-qualified first — the same list a class whose sites needed
    # no rename gets — so an unambiguous collision is unchanged, and an EXTERNAL ancestor keeps the full
    # candidate list `#external_ancestor_name_candidates` hands the gem / RBS probe.
    def ambiguous_ancestor_candidates(alternatives, raw_ancestor)
      return [] if ambiguous_ancestor_resolutions_of(alternatives, raw_ancestor).size > 1

      entries = alternatives.reduce([], :|).sort_by { |entry| [-entry.split("::").size, entry] }
      entries.map { |entry| "#{entry}::#{raw_ancestor}" } << raw_ancestor.to_s
    end

    def ambiguous_ancestor_resolutions_of(alternatives, raw_ancestor)
      alternatives.filter_map do |chain|
        (chain.map { |entry| "#{entry}::#{raw_ancestor}" } << raw_ancestor.to_s)
          .find { |candidate| known_user_class?(candidate) }
      end.uniq
    end
    private :ambiguous_ancestor_candidates, :ambiguous_ancestor_resolutions_of

    # Issue #986 — the several project classes an ancestor name resolves to when the compact-header rename
    # collision left it ambiguous, and `EMPTY_HEADER_NESTING` for every other name. {#ancestor_name_candidates}
    # declines such a name because no ONE class is its answer; a caller that also knows which METHOD it is
    # looking up can do better than that decline, and a rule that reports on a method must, because the
    # decline otherwise silences it for the whole receiver — its own `def`s and its unambiguous ancestors
    # included.
    #
    # Both of these classes are ancestors at runtime: both `include`s run, and only their MRO ORDER is the
    # load order this walk cannot see. So a method only one of them declares is answered by that one
    # whatever the order, and only a method they BOTH declare is unanswerable.
    # `Analysis::CheckRules::SourceArity` reads this for exactly that: it takes both as mixin levels and
    # declines on the disagreement its own envelope join already knows how to spot.
    def ambiguous_ancestor_resolutions(subclass_qualified, raw_ancestor)
      raw = raw_ancestor.to_s
      return EMPTY_HEADER_NESTING if raw.start_with?("::")

      recorded = @discovery.discovered_header_nestings[subclass_qualified.to_s]
      return EMPTY_HEADER_NESTING if recorded.nil?

      entries = recorded_header_nesting(recorded, raw)
      return EMPTY_HEADER_NESTING if entries.empty? || !DiscoveryIndex.ambiguous_header_nesting?(entries)

      resolved = ambiguous_ancestor_resolutions_of(entries, raw_ancestor)
      resolved.size > 1 ? resolved : EMPTY_HEADER_NESTING
    end

    # Issue #728 — the chain of the declaration site that WROTE `raw`, which is the cref Ruby resolves that
    # one name in. A class's sites need not agree: `class Foo < Base` at the top level and a rooted
    # `class ::Foo; include Helper; end` inside `module Outer` are two sites of `Foo`, and the union of
    # their chains put `Outer::Base` — a class Ruby never looks at — ahead of `::Base` for the superclass
    # the top-level site wrote. That is a WRONG CLASS, not a wider candidate list.
    #
    # The unkeyed entry is the union, and answers a name no site recorded under its own key: an `include`
    # attributed to this class from OUTSIDE its declaration (`Recv.class_eval { include M }`, which
    # `Inference::ScopeIndexer::MixinTables.walk_class_includes` names but the header walk cannot see), or a dynamic
    # mixin argument. It is the pre-#728 answer, so those are unchanged rather than degraded.
    def recorded_header_nesting(bucket, raw)
      bucket[raw] || bucket[DiscoveryIndex::UNKEYED_HEADER_NESTING] || EMPTY_HEADER_NESTING
    end
    private :recorded_header_nesting

    # The pre-#682 reading of a qualified class name: every proper prefix of it, innermost first, as if the
    # class had been declared one `module` keyword per segment.
    def peeled_header_nesting(subclass_qualified)
      segments = subclass_qualified.to_s.split("::")
      (segments.length - 1).downto(1).map { |i| segments[0, i].join("::") }
    end
    private :peeled_header_nesting

    # Issue #723 — `discovered_methods` is in the list because the other three miss a class whose only
    # project-side content is CLASS methods: `class Base; def self.build = :built; end` records no instance
    # def node, no superclass and no include, so the ancestor-name resolver did not recognise `Base` as a
    # project class at all and every walk through it ended one hop early. The table that answers "the
    # project defines something here" on both sides is this one.
    def known_user_class?(name)
      discovered_superclasses.key?(name) || discovered_def_nodes.key?(name) ||
        discovered_includes.key?(name) || discovered_methods.key?(name)
    end
    # `known_user_class?` is PUBLIC (issue #530): `Inference::ExpressionTyper`'s external-gem ancestry probe
    # has to ask the same "is this name a project class?" question this walk asks, and answering it with a
    # narrower predicate (`discovered_classes` alone) would read a project class as having left the project
    # and attribute its root name to a same-named locked gem — a WRONG provenance label, which is the one
    # direction ADR-82 forbids.

    # Records, for a resolved cross-class ancestry read, every file that declares `class_name` (its declaration /
    # reopening / superclass / include sites). The `discovered_class_sources` table it reads is populated by the
    # cross-file project pre-pass ({Inference::ScopeIndexer.discovered_def_index_for_paths}); a scope built
    # without one holds none, and the read then files nothing. No-op when the class is not a project class
    # (core / stdlib / gem names never appear in the source map). Gated by the caller on the recorder being
    # active.
    def record_class_dependency(class_name)
      sites = @discovery.discovered_class_sources[class_name.to_s]
      return if sites.nil?

      sites.each { |site| Analysis::DependencyRecorder.read_site(site) }
    end
    private :record_class_dependency

    # Issue #639 — the EXISTENCE edge for a bare class reference, `class:<last segment>`, the hit-side twin of
    # the miss-side key `Inference::ExpressionTyper` already records. ADR-46 slice 1c left the existence hit
    # edgeless on the reasoning that a file merely referencing `Post` depends on `Post`'s methods, not on its
    # bare existence; that stops holding the moment the DECLARING FILE IS DELETED, because existence is then
    # exactly what changed and a reference-only consumer had recorded nothing to be re-checked by.
    #
    # NAME-keyed rather than a positive edge to the declaring file, which is the distinction the ADR's cost
    # argument turns on: the declared-class set of a file does not move when a method body in it is edited,
    # so a bare referent is re-checked when the class appears or disappears and at no other time. A file edge
    # would have re-checked every bare referent of every class the file declares on any edit to it.
    def record_class_existence(class_name)
      Analysis::DependencyRecorder.read_last_segment(:class, class_name.to_s)
    end

    # Issue #644 — the positive ADR-46 edge for a cross-file VALUE constant. `Reflection.constant_type_at`
    # calls this the moment a candidate resolves through `in_source_constants`, so the reader depends on the
    # file that wrote the constant: editing the literal, or deleting the file, re-checks the reader. Recorded
    # WITHOUT a symbol (a file-granularity / ancestry edge) because a constant's published value is a
    # declaration-level fact of the whole file, which is also the granularity
    # `ScopeIndexer::DeclarationSignature#append_constant_signature` moves the declaration signature at.
    #
    # `constant_sources` is seeded when dependency recording is on and in the editor publish's discovery seed
    # (ADR-124), where the recorder is inactive; elsewhere the table is empty and this is one Hash miss. The caller
    # gates on the recorder being active.
    def record_constant_dependency(name)
      sites = @discovery.constant_sources[name]
      return if sites.nil?

      sites.each { |site| Analysis::DependencyRecorder.read_site(site) }
    end

    # Issue #992 — one class's `discovered_parameter_envelopes` bucket (`{[kind, method_name] => envelope}` plus
    # the class-wide marks), or an empty Hash. Records the ADR-46 class edge first: a verdict read off the
    # bucket depends on every file that declares the class, and a `memoize :f` added to one of them moves it.
    #
    # Issue #1833 — and the name edge `mark:<last segment>`: a file that does not declare the class may still mark it
    # (`x.singleton_class.prepend(Comparable)`, `o.extend(Helper)` in a method body, a `refine` block), and
    # `IncrementalSession#mark_affected` fires the key when such a mark appears or vanishes.
    def parameter_envelopes_of(class_name)
      if Analysis::DependencyRecorder.active?
        record_class_dependency(class_name)
        Analysis::DependencyRecorder.read_last_segment(:mark, class_name.to_s)
      end
      @discovery.discovered_parameter_envelopes[class_name.to_s] || EMPTY_PARAMETER_ENVELOPES
    end

    EMPTY_PARAMETER_ENVELOPES = {}.freeze
    private_constant :EMPTY_PARAMETER_ENVELOPES

    # v0.1.2 — per-class table mapping `method_name → :public | :private | :protected`. Populated by
    # `ScopeIndexer` for every `def` and `attr_*` member it sees inside a class body, with the visibility taken from
    # a wrapping `private def` / `private attr_reader` call, else the surrounding `private` / `protected` / `public`
    # modifier state, plus any post-hoc `private :name, ...` named-argument calls. Consumed by the
    # `def.method-visibility-mismatch` rule so explicit-non-self calls to a private method surface a diagnostic.
    # `singleton: true` reads the class's singleton slot for the name (`[:singleton, name]`).
    #
    # Issue #2134 — every answer is an ADR-46 read of the slot, so it records `visibility:<class>#<method_name>`
    # whichever way it answers ({Analysis::DependencyRecorder.read_visibility}). A `private :foo` can be written from
    # a reopening or a `class_eval` block in a file the reader has no other edge to, and adding or removing it must
    # re-check the reader.
    def discovered_method_visibility(class_name, method_name, singleton: false)
      Analysis::DependencyRecorder.read_visibility(class_name, method_name) if Analysis::DependencyRecorder.active?
      table = @discovery.discovered_method_visibilities[class_name.to_s]
      return nil unless table

      table[singleton ? [:singleton, method_name.to_sym] : method_name.to_sym]
    end

    # Closes the "`params[:f] ||= []; params[:f] << x`" precision gap. After `receiver[key] ||= default`, the next
    # read at `receiver[key]` is known non-nil; recording the post-`||=` type keyed on
    # `(receiver_kind, receiver_name, literal_key)` lets the ExpressionTyper's `[]` dispatch hand back the
    # narrowed type. Receiver-rebind and `[]=`/mutator invalidation rules are documented at the call sites in
    # `Inference::StatementEvaluator`.
    def indexed_narrowing(receiver_kind, receiver_name, key)
      return nil if @indexed_narrowings.empty?

      @indexed_narrowings[indexed_key(receiver_kind, receiver_name, key)]
    end

    # The {Inference::ReportDoubt} marks, by ref (`[kind, name]`, `[kind, name, key]`; the rest are listed there), each
    # the set of its reasons. `reasons` are added to the ones the mark has.
    def with_report_doubt(ref, *reasons)
      current = @report_doubts[ref]
      return self if current && reasons.all? { |reason| current.include?(reason) }

      marked = (current ? current | reasons : Set.new(reasons)).freeze
      rebuild(@construction_facts, @report_doubts.merge(ref.freeze => marked).freeze)
    end

    def without_report_doubt(ref)
      @report_doubts.key?(ref) ? rebuild(@construction_facts, @report_doubts.except(ref).freeze) : self
    end

    def with_indexed_narrowing(receiver_kind, receiver_name, key, type)
      new_table = @indexed_narrowings.merge(
        indexed_key(receiver_kind, receiver_name, key) => type
      ).freeze
      rebuild(indexed_narrowings: new_table)
    end

    def without_indexed_narrowing(receiver_kind, receiver_name, key)
      return self if @indexed_narrowings.empty?

      lookup = indexed_key(receiver_kind, receiver_name, key)
      filled = Inference::IndexedNarrowing::SlotWrite::FILLED[lookup.receiver_kind]
      # The filled entry of the slot goes with its narrowing.
      filled &&= indexed_key(filled, receiver_name, key)
      return self unless @indexed_narrowings.key?(lookup) || (filled && @indexed_narrowings.key?(filled))

      new_table = @indexed_narrowings.reject { |k, _| k == lookup || k == filled }.freeze
      rebuild(indexed_narrowings: new_table)
    end

    def without_indexed_narrowings_for(receiver_kind, receiver_name)
      new_table = drop_indexed_narrowings_for(receiver_kind, receiver_name)
      return self if new_table.equal?(@indexed_narrowings)

      rebuild(indexed_narrowings: new_table)
    end

    # Closes the "stable receiver method-chain narrowing" gap (2026-05-28 Redmine survey). After
    # `if x.last.is_a?(Array)` the dominated body's `x.last` reads MUST observe the truthy-narrowed type; the same
    # chain reaching the falsey edge observes the negative narrowing.
    #
    # Address shape mirrors {.indexed_narrowing}: stable root variable + no-arg single-hop method name. See
    # {ChainKey} for the precise contract.
    def method_chain_narrowing(receiver_kind, receiver_name, method_name)
      return nil if @method_chain_narrowings.empty?

      @method_chain_narrowings[chain_key(receiver_kind, receiver_name, method_name)]
    end

    def with_method_chain_narrowing(receiver_kind, receiver_name, method_name, type)
      new_table = @method_chain_narrowings.merge(
        chain_key(receiver_kind, receiver_name, method_name) => type
      ).freeze
      rebuild(method_chain_narrowings: new_table)
    end

    def without_method_chain_narrowing(receiver_kind, receiver_name, method_name)
      return self if @method_chain_narrowings.empty?

      lookup = chain_key(receiver_kind, receiver_name, method_name)
      return self unless @method_chain_narrowings.key?(lookup)

      new_table = @method_chain_narrowings.reject { |k, _| k == lookup }.freeze
      rebuild(method_chain_narrowings: new_table)
    end

    def without_method_chain_narrowings_for(receiver_kind, receiver_name)
      new_table = drop_chain_narrowings_for(receiver_kind, receiver_name)
      return self if new_table.equal?(@method_chain_narrowings)

      rebuild(method_chain_narrowings: new_table)
    end

    def facts_for(target: nil, bucket: nil)
      fact_store.facts_for(target: target, bucket: bucket)
    end

    def local_facts(name, bucket: nil)
      facts_for(target: Analysis::FactStore::Target.local(name), bucket: bucket)
    end

    def type_of(node, tracer: nil)
      Inference::ExpressionTyper.new(scope: self, tracer: tracer).type_of(node)
    end

    # ADR-89 WD2 — the inferred return type of `def_node` called with `receiver` / `arg_types`, computed
    # against THIS scope's discovery index (so cross-file dispatches in the body resolve). The incremental
    # session re-drives a declaration-stable changed callee at each previously-observed call key to prove its
    # return is unchanged before skipping its symbol dependents.
    def user_method_return(def_node, receiver, arg_types, positionals_unknown: false)
      typer = Inference::ExpressionTyper.new(scope: self)
      typer.return_type_for(def_node, receiver, arg_types, positionals_unknown: positionals_unknown)
    end

    # Statement-level evaluation: returns the pair `[type, scope']` where `type` is what the node produces and
    # `scope'` is the scope observable after the node has run. The receiver scope is never mutated. See
    # {Rigor::Inference::StatementEvaluator} for the catalogue of nodes that thread scope; everything else defers
    # to {#type_of} and returns the receiver scope unchanged.
    def evaluate(node, tracer: nil)
      Inference::StatementEvaluator.new(scope: self, tracer: tracer).evaluate(node)
    end

    # Joins this scope with another at a control-flow merge point. The joined scope is bound to every local that
    # BOTH branches bind, with the type widened to the union of both sides. Names bound in only one branch are
    # dropped from the joined scope; `Inference::StatementEvaluator` is responsible for
    # nil-injecting half-bound names where the language semantics demand it. The two scopes MUST share the same
    # Environment.
    def join(other)
      raise ArgumentError, "join requires a Rigor::Scope, got #{other.class}" unless other.is_a?(Scope)

      unless environment.equal?(other.environment)
        raise ArgumentError, "join requires both scopes to share the same Environment"
      end

      joined_locals = join_bindings(locals, other.locals)
      joined_ivars = join_bindings(ivars, other.ivars)
      joined_cvars = join_bindings(cvars, other.cvars)
      joined_globals = unbind_split_last_line(join_bindings(globals, other.globals), other)
      build_joined_scope(joined_locals, joined_ivars, joined_cvars, joined_globals, other)
    end

    # Issue #1429 — a join keeps a guard record while the joined scope still narrows its name: a global both arms
    # bind, a constant both arms narrow (one an arm does not narrow reads its resolved type after the join, so its
    # narrowing is gone), and an instance variable both arms bind (#1446). An arm without a record contributes nothing
    # to the restore target, whose union with the joined binding {#forget_guard_narrowings} takes, so it still covers
    # that arm's binding.
    # `joined` maps each record kind to the joined scope's table of that kind.
    def join_guard_records(other, joined)
      mine = @guard_records
      theirs = other.guard_records
      return EMPTY_GUARD_RECORDS if mine.empty? && theirs.empty?

      merged = mine.merge(theirs) { |_key, left, right| Type::Combinator.union(left, right) }
      kept = merged.select { |(kind, name), _| joined.fetch(kind).key?(name) }
      kept.empty? ? EMPTY_GUARD_RECORDS : kept.freeze
    end
    private :join_guard_records

    # Issue #1359 — arms that bind `$_` apart join with it unbound rather than to their union. The arms of a reader
    # condition bind `String` and `nil`, and `String?` after `if gets … end` would report correct code that proves the
    # line some other way (`ok = gets ? true : false; return unless ok; line = $_; line.chomp`).
    def unbind_split_last_line(joined, other)
      return joined unless joined.key?(LAST_LINE) && @globals[LAST_LINE] != other.globals[LAST_LINE]

      joined.except(LAST_LINE).freeze
    end
    private :unbind_split_last_line

    def ==(other)
      other.is_a?(Scope) &&
        environment.equal?(other.environment) &&
        @locals == other.locals &&
        fact_store == other.fact_store &&
        self_type == other.self_type &&
        @ivars == other.ivars &&
        @cvars == other.cvars &&
        @globals == other.globals &&
        @indexed_narrowings == other.indexed_narrowings &&
        @method_chain_narrowings == other.method_chain_narrowings &&
        same_marks?(other)
    end
    alias eql? ==

    def hash
      [Scope, environment.object_id, @locals, fact_store, self_type, @ivars, @cvars, @globals].hash
    end

    private

    # The marks {#==} compares: ADR-58's, issue #667's, the repeated `||=` sites, #2555's construction facts (they
    # change what a mutation seam answers), and #1429's guard state.
    def same_marks?(other)
      @declaration_sourced == other.declaration_sourced &&
        @published_constant_sourced == other.published_constant_sourced &&
        @repeated_or_writes == other.repeated_or_writes &&
        @construction_facts == other.construction_facts &&
        same_guard_state?(other)
    end

    def same_guard_state?(other)
      @constant_narrowings == other.constant_narrowings && @guard_records == other.guard_records &&
        @bot_guard_classes == other.bot_guard_classes
    end

    # `construction_facts`, `report_doubts` and `sequence_doubts` are the positional parameters. CRuby records which
    # keywords a call left out in a bit field indexed by each keyword's position among ALL the method's keywords,
    # required and optional (`VM_KW_SPECIFIED_BITS_MAX`, 31); a keyword past that index whose default is not a literal
    # makes every call that omits it allocate the record instead. A 32nd keyword here did that on every scope
    # transition, about 1% of an analysis's allocations (issue #2555). On CRuby 4.0 that allocation is also unsafe: a GC
    # it starts frees the values already moved into the keyword locals (ruby/ruby Bug #22500, issue #2850).
    # `#initialize` is past the index and keeps literal defaults there for that reason. The next Scope field crosses it
    # in this method again, so it needs a positional slot or a restructuring, not a 32nd keyword.
    def rebuild(
      construction_facts = @construction_facts,
      report_doubts = @report_doubts,
      sequence_doubts = @sequence_doubts,
      locals: @locals, fact_store: @fact_store, self_type: @self_type,
      ivars: @ivars, cvars: @cvars, globals: @globals,
      discovery: @discovery,
      indexed_narrowings: @indexed_narrowings,
      method_chain_narrowings: @method_chain_narrowings,
      declaration_sourced: @declaration_sourced,
      published_constant_sourced: @published_constant_sourced,
      source_path: @source_path,
      struct_fold_safe_locals: @struct_fold_safe_locals,
      opaque_block_self: @opaque_block_self,
      block_self_unknown: @block_self_unknown,
      singleton_class_body: @singleton_class_body,
      lexical_nesting: @lexical_nesting,
      dynamic_origins: @dynamic_origins,
      local_origins: @local_origins,
      ivar_origins: @ivar_origins,
      void_origins: @void_origins,
      plugin_typed_calls: @plugin_typed_calls,
      optimistic_origins: @optimistic_origins,
      optimistic_locals: @optimistic_locals,
      optimistic_ivars: @optimistic_ivars,
      repeated_or_writes: @repeated_or_writes,
      match_frame: @match_frame,
      constant_narrowings: @constant_narrowings,
      guard_records: @guard_records,
      bot_guard_classes: @bot_guard_classes,
      declared_refinements: @declared_refinements
    )
      self.class.new(
        environment: environment, locals: locals,
        fact_store: fact_store, self_type: self_type,
        ivars: ivars, cvars: cvars, globals: globals,
        discovery: discovery,
        indexed_narrowings: indexed_narrowings,
        method_chain_narrowings: method_chain_narrowings,
        declaration_sourced: declaration_sourced,
        published_constant_sourced: published_constant_sourced,
        source_path: source_path,
        struct_fold_safe_locals: struct_fold_safe_locals,
        opaque_block_self: opaque_block_self,
        block_self_unknown: block_self_unknown,
        singleton_class_body: singleton_class_body,
        lexical_nesting: lexical_nesting,
        dynamic_origins: dynamic_origins,
        local_origins: local_origins,
        ivar_origins: ivar_origins,
        void_origins: void_origins,
        plugin_typed_calls: plugin_typed_calls,
        optimistic_origins: optimistic_origins, sequence_doubts: sequence_doubts,
        optimistic_locals: optimistic_locals,
        optimistic_ivars: optimistic_ivars, construction_facts: construction_facts, report_doubts: report_doubts,
        repeated_or_writes: repeated_or_writes,
        match_frame: match_frame,
        constant_narrowings: constant_narrowings,
        guard_records: guard_records,
        bot_guard_classes: bot_guard_classes,
        declared_refinements: declared_refinements
      )
    end

    # A join with an empty side has no key in common (usually both are empty, the common case at a branch merge), so
    # its answer is this one frozen hash rather than a fresh one.
    EMPTY_BINDINGS = {}.freeze
    private_constant :EMPTY_BINDINGS

    def join_bindings(left, right)
      # Keys present in both, unioned. Iterating `left` and probing `right.key?` yields the same keys in the same
      # order as the prior `(left.keys & right.keys)` while avoiding the two key arrays and the intersection
      # array — this is the control-flow join, run at every branch merge, and was a top allocation site (~75% of
      # `Hash#keys`).
      return EMPTY_BINDINGS if left.empty? || right.empty?

      result = {}
      left.each do |name, ltype|
        next unless right.key?(name)

        result[name] = Type::Combinator.union(ltype, right[name])
      end
      result.freeze
    end

    # One keyword per Scope field, each with its join rule beside it; the size is the field count.
    def build_joined_scope(joined_locals, joined_ivars, joined_cvars, joined_globals, other) # rubocop:disable Metrics/AbcSize, Metrics/MethodLength
      self.class.new(
        environment: @environment,
        locals: joined_locals.freeze,
        fact_store: fact_store.join(other.fact_store),
        self_type: self_type == other.self_type ? self_type : nil,
        ivars: joined_ivars,
        cvars: joined_cvars,
        globals: joined_globals,
        discovery: @discovery,
        indexed_narrowings: Inference::IndexedNarrowing::SlotWrite.join(
          join_bindings(@indexed_narrowings, other.indexed_narrowings), @indexed_narrowings, other.indexed_narrowings
        ),
        method_chain_narrowings: join_bindings(@method_chain_narrowings, other.method_chain_narrowings),
        # ADR-58 WD1 — a ref is declaration-sourced after a join only when BOTH branches agree it is. If either
        # path made the binding flow-live (a method-local nil write / failed-guard narrowing), the merge is
        # flow-live and `possible-nil-receiver` fires as before.
        declaration_sourced: join_declaration_sourced(other),
        # Issue #667 — UNION, the opposite of the line above, which is the first reason this mark does not
        # ride the ADR-58 Set. The mark only ever WITHHOLDS a firing, so keeping it when either arm bound the
        # name from a published constant is the false-positive-safe merge: `if c then m = MODE else m = MODE2
        # end; m == :x` must not warn because one arm's copy is invisible to the reader's author. ADR-67
        # WD6b's `:inferred_param` taint takes the same direction for the same reason.
        published_constant_sourced: join_published_constant_sourced(other),
        source_path: @source_path,
        # Issue #589 — the fold-safe set MUST survive a merge. It was simply absent from this constructor
        # call, so it fell back to the empty default and every `if` / `while` in a method silently revoked
        # struct member folding for the whole body after it: `s = S.new("r"); while c; i += 1; end; s.raw`
        # answered `Dynamic[top]` while the straight-line sibling folded to `"r"`. The carrier was never
        # the casualty — `s` still reads `S(raw: "r")` at the merge — only the grant that lets a read
        # consult it, which is why the shape looked like carrier erasure from the outside.
        #
        # The set is a property of the method BODY (a static scan over its root, stamped once by
        # `ScopeIndexer` / `StatementEvaluator` and threaded by `rebuild`), so both arms of a merge
        # normally carry the identical set and the intersection below is that set. Intersecting rather
        # than unioning is the FP-safe direction anyway: the grant licenses a FOLD, so retaining one an
        # arm did not have could fold a stale constant, while dropping one only costs precision.
        struct_fold_safe_locals: join_struct_fold_safe(other),
        # Issue #600 — the sibling omission of the same class, and the same failure mode: absent from this
        # constructor call, the flag fell back to `false`, so ANY merge inside a block re-armed the #316/#319
        # decline gate. `RSpec.describe do; if c; end; output; end` bound a cross-file top-level `def output`
        # again after the `if`, which is the wrong-bind direction the gate exists to prevent — the block's real
        # `self` may have gained a public same-named method by `include`, and that wins the MRO over the
        # private `Object` def.
        #
        # `||`, not `&&`: opacity is the DECLINING state, so keeping it once either arm has it is the FP-safe
        # merge. Like the fold-safe set this is normally a property of the enclosing block (stamped once at
        # block entry by `entering_opaque_block` and inherited through `rebuild`), so both arms usually carry
        # the same value and the `||` is that value.
        opaque_block_self: @opaque_block_self || other.opaque_block_self,
        # Issue #1717 — the same body property, and `||` keeps the exemption it grants (the FP-safe side).
        # A plain `true` outranks the refine body's {REFINEMENT_BLOCK_SELF} for the same reason.
        block_self_unknown: merged_block_self_unknown(other.block_self_unknown),
        # Issue #963 — a body property like the two above, so both arms of an in-body merge carry the identical
        # value and the `||` is that value. `||` is also the safe direction on its own terms: keeping the mark
        # declines the `define_method` narrowing, which is the pre-#963 answer.
        singleton_class_body: @singleton_class_body || other.singleton_class_body,
        # Issue #652 — the recorded `Module.nesting`, stamped once at body entry and threaded by `rebuild`
        # exactly as the fold-safe set is. A join is a control-flow merge INSIDE one body, so both arms
        # always carry the identical chain; taking this scope's is that chain. Dropping it would silently
        # re-enable the name-peel for everything after the first `if` in a body.
        lexical_nesting: @lexical_nesting,
        dynamic_origins: @dynamic_origins,
        local_origins: join_origins(@local_origins, other.local_origins),
        ivar_origins: join_origins(@ivar_origins, other.ivar_origins),
        void_origins: @void_origins,
        plugin_typed_calls: @plugin_typed_calls,
        optimistic_origins: @optimistic_origins,
        sequence_doubts: @sequence_doubts,
        optimistic_locals: join_optimistic_marks(@optimistic_locals, other.optimistic_locals),
        optimistic_ivars: join_optimistic_marks(@optimistic_ivars, other.optimistic_ivars),
        # UNION: past the merge the value may be either arm's, so the arm whose value may be stale is enough for the
        # doubt, and its reasons are united with the other's. Keeping a mark only withholds a report.
        report_doubts: join_report_doubts(other),
        # Issue #2555 L3 — INTERSECTION: a construction fact holds after a merge only when both arms established it.
        construction_facts: join_construction_facts(@construction_facts, other.construction_facts),
        # UNION, the published-constant mark's direction: the mark only withholds the memoizing `||=`
        # reading, so keeping a site either arm holds is the wider answer.
        repeated_or_writes: join_repeated_or_writes(other),
        # Issue #1358 — the frame the body runs in, stamped at its entry like the nesting above, so both arms
        # of a merge inside one body carry the same one; `||` keeps it should either arm lack it, since dropping
        # it only loses the frame's resets.
        match_frame: @match_frame || other.match_frame,
        # Issue #1667 — a body property stamped at block entry like the frame above, so both arms of a merge carry
        # the same list; the union keeps either arm's modules, the declining direction.
        declared_refinements: join_declared_refinements(other),
        # Issue #1429 — the guard narrowings of globals and constants and their pre-guard records, and of instance
        # variables (#1446).
        **join_guard_narrowings(other, joined_globals, joined_ivars)
      )
    end

    def join_declared_refinements(other)
      mine = @declared_refinements
      theirs = other.declared_refinements
      return mine if theirs.equal?(mine) || theirs.empty?
      return theirs if mine.empty?

      (mine | theirs).freeze
    end

    def join_guard_narrowings(other, joined_globals, joined_ivars)
      joined_constants = join_constant_narrowings(other)
      joined = { global: joined_globals, ivar: joined_ivars, constant: joined_constants }
      { constant_narrowings: joined_constants, guard_records: join_guard_records(other, joined),
        bot_guard_classes: join_bot_guard_classes(other) }
    end

    # Issue #1446 — an entry both arms hold, with the classes of either: the joined receiver reads `bot` only where
    # both arms do. One only an arm holds is dropped, so a call on the joined `bot` reads as on an unknown one.
    def join_bot_guard_classes(other)
      mine = @bot_guard_classes
      theirs = other.bot_guard_classes
      return mine if mine.equal?(theirs)
      return EMPTY_BOT_GUARD_CLASSES if mine.empty? || theirs.empty?

      joined = mine.each_with_object({}) do |(key, names), acc|
        other_names = theirs[key]
        acc[key] = (names | other_names).freeze if other_names
      end
      joined.empty? ? EMPTY_BOT_GUARD_CLASSES : joined.freeze
    end

    # Issue #1429 — a constant reference both arms narrow reads the union; one only an arm narrows reads its resolved
    # type again, which the other arm reads too.
    def join_constant_narrowings(other)
      mine = @constant_narrowings
      theirs = other.constant_narrowings
      return mine if mine.equal?(theirs)
      return EMPTY_CONSTANT_NARROWINGS if mine.empty? || theirs.empty?

      joined = join_bindings(mine, theirs)
      joined.empty? ? EMPTY_CONSTANT_NARROWINGS : joined
    end

    # Issue #589 — intersect the struct fold-safe grants. Zero-alloc on the common path, where both arms
    # carry the same frozen set the body scan stamped.
    # A `nil` on EITHER side yields no grants. The field is keyword-defaulted to `EMPTY_FOLD_SAFE` and
    # threaded by `rebuild`, so `nil` should be unreachable — but the two sides are deliberately symmetric
    # rather than one arm trusting the other, because the asymmetric form kept every grant when the OTHER
    # side was nil, which is the one direction that can fold a stale value.
    def join_struct_fold_safe(other)
      mine = @struct_fold_safe_locals
      theirs = other.struct_fold_safe_locals
      return EMPTY_FOLD_SAFE if mine.nil? || theirs.nil?
      return mine if mine.equal?(theirs) || mine == theirs
      return EMPTY_FOLD_SAFE if mine.empty? || theirs.empty?

      intersected = mine & theirs
      intersected.empty? ? EMPTY_FOLD_SAFE : intersected.freeze
    end

    # Branch-join of the {Inference::ReportDoubt} marks: either arm's mark stays, and a name both mark takes both sets
    # of reasons.
    def join_report_doubts(other)
      mine = @report_doubts
      theirs = other.report_doubts
      return mine if mine.equal?(theirs) || theirs.empty?
      return theirs if mine.empty?

      mine.merge(theirs) { |_, a, b| a == b ? a : (a | b).freeze }.freeze
    end

    # ADR-82 WD1 — merge two branches' propagated origins (self wins on a name conflict; advisory metadata, so
    # a disagreement is harmless). Zero-alloc when either side is empty — the common case, keeping the join
    # hot-path cost negligible.
    def join_origins(mine, theirs)
      return mine if mine.equal?(theirs) || theirs.empty?
      return theirs if mine.empty?

      theirs.merge(mine).freeze
    end

    # Issue #286's mark tables join as {#join_origins} does, except for the miss answer a mark may carry (issue
    # #1302): a name both arms mark keeps its answer only when the arms agree on it. A name one arm marks keeps
    # that arm's answer, since a miss runs through that arm only.
    def join_optimistic_marks(mine, theirs)
      return mine if mine.equal?(theirs) || theirs.empty?
      return theirs if mine.empty?

      theirs.merge(mine) { |_name, their_mark, my_mark| Inference::OptimisticOrigin.join_bound_marks(my_mark, their_mark) }
            .freeze
    end

    # Issue #2555 L3 — a fact survives a merge only for a name both arms hold it for, and only the facts both agree
    # on. Zero-alloc when either side is empty or both are the same table.
    def join_construction_facts(mine, theirs)
      return mine if mine.equal?(theirs)
      return EMPTY_ORIGINS if mine.empty? || theirs.empty?

      joined = {}
      mine.each do |name, facts|
        their_facts = theirs[name]
        next if their_facts.nil?

        common = facts == their_facts ? facts : join_fact_sets(facts, their_facts)
        joined[name] = common unless common.empty?
      end
      joined.empty? ? EMPTY_ORIGINS : joined.freeze
    end

    # `:grown` joins by UNION among the names both arms keep: a store on either arm may reach the carrier, and the
    # fact only ever floors it ({Inference::MutationRejoin.floors_grown_carrier?}). Every other fact intersects.
    def join_fact_sets(facts, their_facts)
      common = facts & their_facts
      common << :grown if facts.include?(:grown) || their_facts.include?(:grown)
      common.freeze
    end

    # ADR-82 WD1 — rebinding drops any propagated origin for the name (the new value's provenance is set
    # afterward by `with_local_origin` when it is a `Dynamic` with a recorded cause). Zero-alloc when the name
    # carries no origin — the overwhelming common case, so this stays off the with_local hot-path budget.
    def drop_origin(origins, name)
      key = name.to_sym
      origins.key?(key) ? origins.reject { |k, _| k == key }.freeze : origins
    end

    # Two kinds of mark share this Set with opposite join semantics:
    #
    # - ADR-58 WD1 declaration-sourced optionality (`:ivar` / `:local`) joins by **intersection** — a nil is
    #   assumed a cross-method invariant only when BOTH branches agree its optionality is declaration-sourced.
    # - ADR-67 WD6b inferred-parameter taint (`:inferred_param`) joins by **union** — a local is a lower-bound
    #   value on the branch where it derives from an inferred parameter, so if EITHER branch taints it, a
    #   downstream use could observe the lower-bound value and firing on it is an FP (`x = param else x = 5;
    #   x.foo`). Intersecting would lose the taint at the merge and re-surface the false positive.
    #
    # Issue #1362 — a local both branches mark as copies of global seeds keeps its mark with the union of the globals
    # the two record, so a consumer compares against the writes to every one of them. A `(:local, name)` mark only
    # one branch backs with a record is dropped with it: that branch copies a global and the other an ivar, so no
    # comparison answers for the merge and it is flow-live.
    def join_declaration_sourced(other)
      mine = @declaration_sourced
      theirs = other.declaration_sourced
      return mine if mine.equal?(theirs)

      inferred = Set.new
      mine.each { |ref| inferred << ref if ref[0] == :inferred_param }
      theirs.each { |ref| inferred << ref if ref[0] == :inferred_param }
      intersected =
        if mine.empty? || theirs.empty?
          EMPTY_DECLARATION_SOURCED
        else
          join_copy_records(mine.select { |ref| ref[0] != :inferred_param && theirs.include?(ref) }, mine, theirs)
        end
      merged = inferred.merge(intersected)
      merged.empty? ? EMPTY_DECLARATION_SOURCED : merged.freeze
    end

    # `kept`, the refs both branches carry, with the `[:global_copy, …]` records rejoined ({#join_declaration_sourced}).
    def join_copy_records(kept, mine, theirs)
      mine_copies = global_copy_records(mine)
      theirs_copies = global_copy_records(theirs)
      return kept if mine_copies.empty? && theirs_copies.empty?

      joined = kept.reject { |ref| ref[0] == :global_copy }
      (mine_copies.keys | theirs_copies.keys).each do |name|
        if mine_copies.key?(name) && theirs_copies.key?(name) && joined.include?([:local, name])
          joined.concat(mine_copies[name] | theirs_copies[name])
        else
          joined.delete([:local, name])
        end
      end
      joined
    end

    def global_copy_records(refs)
      refs.each_with_object({}) { |ref, acc| (acc[ref[1]] ||= []) << ref if ref[0] == :global_copy }
    end

    def indexed_key(receiver_kind, receiver_name, key)
      # Positional `new` (field-definition order) skips the keyword hash a keyword `new` allocates.
      IndexedKey.new(receiver_kind.to_sym, receiver_name.to_sym, key)
    end

    def chain_key(receiver_kind, receiver_name, method_name)
      ChainKey.new(receiver_kind.to_sym, receiver_name.to_sym, method_name.to_sym)
    end

    def drop_indexed_narrowings_for(receiver_kind, receiver_name)
      return @indexed_narrowings if @indexed_narrowings.empty?

      sym_kind = receiver_kind.to_sym
      sym_name = receiver_name.to_sym
      filled = Inference::IndexedNarrowing::SlotWrite::FILLED[sym_kind]
      filtered = @indexed_narrowings.reject do |k, _|
        (k.receiver_name == sym_name && (k.receiver_kind == sym_kind || k.receiver_kind.equal?(filled))) ||
          key_guard_rooted_at?(k.key, sym_kind, sym_name)
      end
      filtered.size == @indexed_narrowings.size ? @indexed_narrowings : filtered.freeze
    end

    # Issue #1703 — whether `key` is a `key?` guard's key that is the variable `kind`/`name`, or a chain read from it.
    def key_guard_rooted_at?(key, kind, name)
      return false unless key.is_a?(Inference::KeyPresenceGuard::KeyExpr)

      root = key.root
      root[0] == kind && root[1] == name
    end

    # Issue #667 — the #667 carrier's add/drop pair. Deliberately not reusing
    # {#add_declaration_sourced} / {#drop_declaration_sourced_for}: the two sets are joined by opposite
    # policies, so sharing the storage would make every future edit to either one a decision about both.
    def add_published_constant_sourced(kind, name)
      ref = [kind.to_sym, name.to_sym].freeze
      return @published_constant_sourced if @published_constant_sourced.include?(ref)

      (@published_constant_sourced.dup << ref).freeze
    end

    def drop_published_constant_sourced_for(kind, name)
      return @published_constant_sourced if @published_constant_sourced.empty?

      ref = [kind.to_sym, name.to_sym]
      return @published_constant_sourced unless @published_constant_sourced.include?(ref)

      (@published_constant_sourced - [ref]).freeze
    end

    def join_published_constant_sourced(other)
      mine = @published_constant_sourced
      theirs = other.published_constant_sourced
      return mine if mine.equal?(theirs) || theirs.empty?
      return theirs if mine.empty?

      (mine | theirs).freeze
    end

    def join_repeated_or_writes(other)
      mine = @repeated_or_writes
      theirs = other.repeated_or_writes
      return mine if mine.equal?(theirs) || theirs.empty?
      return theirs if mine.empty?

      mine.merge(theirs).freeze
    end

    # ADR-58 WD1 — set/clear the declaration-sourced provenance mark.
    def add_declaration_sourced(kind, name)
      ref = [kind.to_sym, name.to_sym]
      return @declaration_sourced if @declaration_sourced.include?(ref)

      (@declaration_sourced.dup << ref).freeze
    end

    def drop_declaration_sourced_for(kind, name)
      return @declaration_sourced if @declaration_sourced.empty?

      ref = [kind.to_sym, name.to_sym]
      return @declaration_sourced unless @declaration_sourced.include?(ref)

      dropped = @declaration_sourced.dup
      dropped.delete(ref)
      dropped.freeze
    end

    # The `(:local, name)` mark and, when it was there, the `[:global_copy, name, global]` records that only ever sit
    # beside it ({#with_global_copy_marks}).
    def drop_local_declaration_marks(name)
      dropped = drop_declaration_sourced_for(:local, name)
      dropped = drop_gradual_narrowing_mark(dropped, name)
      dropped = drop_local_kind_mark(dropped, :exact_surface, name)
      dropped = drop_local_kind_mark(dropped, :range_narrowing, name) if @declaration_sourced.include?(GRADUAL_HINT)
      dropped = drop_local_kind_mark(dropped, :popped_element, name) if @declaration_sourced.include?(POPPED_HINT)
      return dropped if dropped.equal?(@declaration_sourced)

      name = name.to_sym
      return dropped unless dropped.any? { |ref| ref[0] == :global_copy && ref[1] == name }

      dropped.dup.delete_if { |ref| ref[0] == :global_copy && ref[1] == name }.freeze
    end

    # `marks` without the local `name`'s `:gradual_narrowing` mark (issue #2656); `marks` itself when it has none.
    def drop_gradual_narrowing_mark(marks, name)
      drop_local_kind_mark(marks, :gradual_narrowing, name)
    end

    # `marks` without the `[kind, name]` ref; `marks` itself when it has none.
    def drop_local_kind_mark(marks, kind, name)
      return marks if marks.empty?

      ref = [kind, name.to_sym]
      return marks unless marks.include?(ref)

      dropped = marks.dup
      dropped.delete(ref)
      dropped.freeze
    end

    def add_guard_record(key, pre_guard)
      return @guard_records if @guard_records.key?(key)

      @guard_records.merge(key => pre_guard).freeze
    end

    def drop_bot_guard_class(kind, name)
      return @bot_guard_classes if @bot_guard_classes.empty?

      key = [kind, kind == :constant ? name : name.to_sym]
      @bot_guard_classes.key?(key) ? @bot_guard_classes.except(key).freeze : @bot_guard_classes
    end

    def drop_guard_record(kind, name)
      return @guard_records if @guard_records.empty?

      key = [kind, name]
      @guard_records.key?(key) ? @guard_records.except(key).freeze : @guard_records
    end

    def drop_chain_narrowings_for(receiver_kind, receiver_name)
      return @method_chain_narrowings if @method_chain_narrowings.empty?

      sym_kind = receiver_kind.to_sym
      sym_name = receiver_name.to_sym
      filtered = @method_chain_narrowings.reject do |k, _|
        k.receiver_kind == sym_kind && k.receiver_name == sym_name
      end
      filtered.size == @method_chain_narrowings.size ? @method_chain_narrowings : filtered.freeze
    end
    FieldPolicy.check!(instance_method(:initialize).parameters.map(&:last)) # ADR-139 EG1: every field has a row
  end
end
