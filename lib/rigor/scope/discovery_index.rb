# frozen_string_literal: true

module Rigor
  class Scope
    # ADR-53 Track A — the seed-time discovery context every Scope snapshot carries by a single reference. Holds
    # the tables the index-time pre-passes (`Inference::ScopeIndexer` per file, plus the cross-file project
    # pre-pass) populate and that no control-flow transition ever varies: `Scope#==` ignores them and
    # `Scope#join` copies them from the receiver unexamined, which is the membership litmus the ADR fixes.
    #
    # Immutable (`Data` instances are frozen); deriving a seeded index goes through `#with(table_name: table)`.
    # `Scope` exposes each table through its existing reader surface, so engine call sites and plugins are
    # unaffected by the extraction.
    DiscoveryIndex = Data.define(
      :declared_types,
      :class_ivars,
      :class_cvars,
      :program_globals,
      :program_global_seeds,
      :discovered_classes,
      :in_source_constants,
      :discovered_methods,
      :discovered_def_nodes,
      :discovered_def_nestings,
      :discovered_singleton_def_nodes,
      :discovered_def_sources,
      :discovered_singleton_def_sources,
      :discovered_method_visibilities,
      :discovered_parameter_envelopes,
      :discovered_superclasses,
      :discovered_deferred_ranges,
      :discovered_refinements,
      :discovered_global_write_census,
      :discovered_surface_writes,
      :discovered_header_nestings,
      :header_anchors,
      :discovered_includes,
      :discovered_prepends,
      :discovered_extends,
      :unpositioned_mixins,
      :discovered_class_sources,
      :constant_sources,
      :constant_writers,
      :constant_shadowers,
      :published_constant_names,
      :local_constant_names,
      :published_constant_alias_names,
      :published_constant_ivars,
      :published_constant_cvars,
      :data_member_layouts,
      :struct_member_layouts,
      :param_inferred_types,
      :run_generation,
      :signed_returns,
      :patched_line_readers,
      :clears_last_status,
      :defines_case_equality,
      :implicit_self_evidence,
      :in_effect_refinements,
      :possible_discovered_methods,
      :possible_discovered_deferred_ranges,
      :contested_discovered_def_nodes,
      :contested_discovered_singleton_def_nodes,
      :contested_discovered_method_visibilities,
      :contested_discovered_parameter_envelopes
    )

    class DiscoveryIndex # rubocop:disable Metrics/ClassLength -- the envelope kinds and marks are one constant each
      # Issue #2330 — identity as a hash key. `Data` hashes and compares structurally, which over these project-sized
      # tables is both costly and wrong for a per-thread memo keyed by "this very index" (an `ObjectSpace::WeakKeyMap`
      # holds the memo while the index lives and drops it with it). `==` stays structural.
      def hash = object_id.hash

      def eql?(other) = equal?(other)

      EMPTY_NODE_TABLE = {}.compare_by_identity.freeze
      EMPTY_TABLE = {}.freeze
      EMPTY_NAME_SET = Set.new.freeze
      private_constant :EMPTY_NODE_TABLE, :EMPTY_TABLE, :EMPTY_NAME_SET

      # ADR-119 WD1 — each member that may one day admit `possible` or `contested` facts, and the sibling that
      # holds them. Every copy path reads this one declaration, so a member never travels without its sibling:
      # {#with} raises on a half pair and {.compact_pairs} drops a pair only when BOTH halves are empty. A sibling
      # holds only what a conditional definer contributes (ADR-119 WD3), and each member keeps its meaning, the union
      # of its certain and possible facts.
      #
      # - `possible_*` has its member's shape and is a subset of it (a `discovered_methods` pair is a
      #   `{class => {name => kind}}` table).
      # - `contested_*` is a Set of key paths into its member, one per entry whose value depends on a possible
      #   fact: `[class, method]`, or `[class, [kind, method]]` for an envelope.
      #
      # The members without a sibling here (`discovered_def_sources`, `discovered_singleton_def_sources`) are site
      # tables (dependency edges, positions, fingerprints): no read takes a definer, visibility, arity or type from
      # them, and certainty does not move a site. The reads whose answer depends on the site are
      # `Scope#same_file_top_level_def?` (file identity, independent of certainty), `#singleton_def_shadows_call?`
      # and `#instance_def_shadows_call?` (a conditional def's site answers "shadows"). Where "shadows" narrows an
      # answer, the caller pairs it with {#possible_method?}: existence is the method table, certainty is the possible
      # table alone (ADR-119 C1d-c).
      SIBLINGS = {
        discovered_methods: :possible_discovered_methods,
        discovered_deferred_ranges: :possible_discovered_deferred_ranges,
        discovered_def_nodes: :contested_discovered_def_nodes,
        discovered_singleton_def_nodes: :contested_discovered_singleton_def_nodes,
        discovered_method_visibilities: :contested_discovered_method_visibilities,
        discovered_parameter_envelopes: :contested_discovered_parameter_envelopes
      }.freeze

      # Either half of a pair to the other.
      PARTNERS = SIBLINGS.flat_map { |member, sibling| [[member, sibling], [sibling, member]] }.to_h.freeze
      private_constant :PARTNERS

      # [#1507](https://github.com/rigortype/rigor/issues/1507) — the kind of fact each member holds, which decides
      # what a reader may conclude from an entry and which gate covers the member (ADR-119 WD4). Each
      # reason describes the table as the code builds it today. `spec/rigor/declaration_facts/member_classes_spec.rb`
      # fails on a member that is unclassified or classified twice, and checks each class's shape on an index built
      # from a fixture project; it pins the few misfilings those checks accept.
      #
      # - `:set_valued` — names, edges, files or rows whose presence is the fact. A reader asks whether an entry is
      #   there.
      # - `:single_valued` — one value per key, which readers use; disagreeing contributions fold by a fixed rule.
      # - `:typed` — the values are types, which already carry uncertainty in the type lattice.
      # - `:syntactic` — read off the parse of the analysed file alone, which is their reference.
      # - `:run_state` — the run's own state, not a fact about the program.
      # - `:sibling` — the `possible_*` / `contested_*` half of a pair in {SIBLINGS}, which travels with its member.
      MEMBER_CLASSES = {
        set_valued: {
          discovered_classes: "the class and module names the project declares; the value is the name's singleton",
          discovered_methods: "which names each class answers, and on which side",
          discovered_refinements: "the methods a refine block adds, keyed by the refined class",
          discovered_global_write_census: "the names any file aliases, defines or mixes in at the top level",
          discovered_surface_writes: "each file's surface-write rows (ADR-137)",
          discovered_includes: "the modules each class includes, prepends among them",
          discovered_prepends: "the modules each class prepends",
          discovered_extends: "the modules each singleton mixes in; the module itself for module_function",
          unpositioned_mixins: "per side, the mixin edges each class records whose order is not a fact, or \"*\"",
          discovered_class_sources: "the files that declare each class, reopenings included",
          discovered_deferred_ranges: "each file's def and block ranges; def rows add owner and module_function side",
          constant_sources: "the files that write each constant",
          constant_writers: "the constant names some write binds, by last segment",
          constant_shadowers: "the constant names a non-memo write assigns, by last segment",
          published_constant_names: "the last segments of the constants the project publishes",
          local_constant_names: "the last segments of the constants the analysed file assigns",
          published_constant_alias_names: "the file's constants copied straight from a published one",
          published_constant_ivars: "the ivars each class seeds from a published constant",
          published_constant_cvars: "the class variables each class seeds from a published constant"
        }.freeze,
        single_valued: {
          discovered_def_nodes: "the def node each instance method resolves to",
          discovered_singleton_def_nodes: "the def node each singleton method resolves to",
          discovered_def_sources: "the first-seen path:line of each instance method, which readers use",
          discovered_singleton_def_sources: "the first-seen path:line of each singleton method, which readers use",
          discovered_method_visibilities: "each method's visibility",
          discovered_parameter_envelopes: "each method's parameter shape, opaque when contributions disagree",
          discovered_superclasses: "each class's superclass as written",
          discovered_header_nestings: "the cref each ancestor name resolves in, an alternatives list when ambiguous",
          header_anchors: "the name the fold settled for each compact header it re-anchored, by the name as written",
          data_member_layouts: "each Data class's member layout",
          struct_member_layouts: "each Struct class's member layout"
        }.freeze,
        typed: {
          declared_types: "the type each declaration node binds",
          class_ivars: "the joined type of each ivar's writes, per class",
          class_cvars: "the joined type of each cvar's writes, per class",
          program_globals: "the joined type of each global's writes",
          program_global_seeds: "a declared global's signature type joined with its writes",
          in_source_constants: "the type each constant's write binds",
          param_inferred_types: "the union of each parameter's call-site argument types"
        }.freeze,
        syntactic: {
          discovered_def_nestings: "the Module.nesting each def is written in, keyed by node identity",
          patched_line_readers: "the gets / readline names the file defines through the define_method family",
          clears_last_status: "whether the analysed file holds a call that may set $? to nil",
          defines_case_equality: "whether the analysed file holds a define_method naming ===",
          in_effect_refinements: "the file's ordered in-effect refinements; built lazily from its tree, never seeded",
          implicit_self_evidence: "where the file's implicit-self readers sit; built lazily from its tree, never seeded"
        }.freeze,
        run_state: {
          run_generation: "the identity token of the current run",
          signed_returns: "which callees a sig-gen run writes a signature for; nil in every other run"
        }.freeze,
        sibling: {
          possible_discovered_methods: "the names and sides of discovered_methods that only a possible definer gives",
          possible_discovered_deferred_ranges: "the rows of discovered_deferred_ranges that only a possible fact gives",
          contested_discovered_def_nodes: "the key paths of discovered_def_nodes that a possible definer may change",
          contested_discovered_singleton_def_nodes:
            "the key paths of discovered_singleton_def_nodes that a possible definer may change",
          contested_discovered_method_visibilities:
            "the key paths of discovered_method_visibilities that a possible fact may change",
          contested_discovered_parameter_envelopes:
            "the key paths of discovered_parameter_envelopes that a possible fact may change"
        }.freeze
      }.freeze

      # The third value a `discovered_methods` entry can hold, beside `:instance` and `:singleton`. One name may
      # legitimately be defined on both sides of the same class (`def helper` plus a `class << self` twin), and the
      # table is keyed by name alone — so before this existed the second `def` overwrote the first's kind and
      # `Scope#discovered_method?` answered false for a method that is right there in the source. That is a false
      # `call.undefined-method` on ordinary Ruby (#239), which outranks any worst-case reading (AGENTS.md
      # § "Implementation Guidelines"). Writers promote to this instead of clobbering; readers treat it as matching
      # either kind.
      METHOD_KIND_BOTH = :both

      # Issue #728 — the key a `discovered_header_nestings` bucket stores its class-wide chain under, beside
      # the per-ancestor-name entries. `nil` is used because every other key in a bucket is an ancestor name
      # as written, and no ancestor name can be nil.
      UNKEYED_HEADER_NESTING = nil

      # Issue #986 — a bucket entry is normally ONE chain (`["Wrap"]`, innermost first). When the
      # compact-header rename pass lands two declarations of one class on a single key and both wrote the
      # same raw ancestor name in DIFFERENT crefs, the entry is instead the LIST of those chains —
      # `[["Wrap"], []]` — because no union of them is Ruby's answer for either site. `Scope` resolves each
      # alternative and declines outright when they name two different project classes: which one wins
      # depends on the runtime load order of the two `include`s, which static analysis cannot know, so
      # picking either is unsound. A chain's entries are Strings and an alternatives list's are Arrays, so
      # the two shapes cannot be confused.
      def self.ambiguous_header_nesting?(entries)
        entries.first.is_a?(Array)
      end

      # Issue #992 — the class-wide keys a `discovered_parameter_envelopes` bucket can carry beside its
      # `[kind, method_name]` entries. Their PRESENCE is the fact; the value is always
      # `Source::ParameterEnvelope::OPAQUE`, so a bucket folds under the one join every other entry does.
      # Symbols, because every per-method key is an Array and none can collide with another.
      #
      # The class marks below and {ENVELOPE_PROJECT_WIDE} are presence facts read only to decline a read; they are
      # never a contested path. Contested envelope paths are always `[class, [kind, name]]`.
      #
      # - {ENVELOPE_MODULE_MARK}: the name is declared with `module` (or `Const = Module.new do … end`) somewhere
      #   in the project. An instance of it is an instance of an unknown includer.
      # - {ENVELOPE_DYNAMIC_MARK}: the class body rewrites its method table in a way no literal argument names
      #   (`class_eval`, a computed `define_method`, `send`, a non-constant mixin), or a constant-receiver form
      #   of those names it from outside.
      # - {ENVELOPE_OBJECT_EXTENDED_MARK}: some method body passes the module to `extend`, so an object of any
      #   class may carry its instance methods ahead of that class's own.
      # - {ENVELOPE_REFINED_MARK}: a `refine` block refines the class, which redefines its methods wherever a `using`
      #   is in effect. Issue #1367 splits it from {ENVELOPE_DYNAMIC_MARK}, which it used to share: an implicit
      #   conversion (`to_str`, `to_int`) ignores a refinement, so the `global.*` rules must tell the two apart.
      #   The readers that ask whether a surface is rewritten read both ({.rewritten_surface?}), except
      #   `call.wrong-arity`'s source envelope (`CheckRules::SourceArity`), which leaves a refinement to the per-call
      #   decline that knows the name and the `using` (issue #1797).
      # Issue #1820 — the kind of a `[ENVELOPE_REMOVED_KIND, method_name]` bucket entry: the project removes the name
      # from the class with a literal `undef`, `remove_method` or `undef_method`, whichever side. A removal is not
      # otherwise distinguishable from an `attr_*` or `define_method`, whose envelope is opaque too, and the
      # refinement own-definer proof must not take a removed method as the one Ruby finds.
      ENVELOPE_REMOVED_KIND = :removed
      # Issue #1820 — a `K = Class.new(Parent)` constant write: the class's superclass is not in the superclass table
      # (the meta-new walk does not route `Parent` through ancestor discovery), so a reader that must place `K` in a
      # hierarchy reads its superclass as unknown, as it reads the `nil` the table records for `class K < <expr>`.
      ENVELOPE_META_SUPERCLASS_MARK = :"<meta-superclass>"
      # Issue #1979 — the kind of a `[ENVELOPE_CONSTRUCTED_KIND, constant_name]` bucket entry: `class K < <expr>` whose
      # superclass expression is a core constructor call (`Data.define(...)`, `Struct.new(...)`, `Class.new(...)`)
      # naming that constant, as the receiver or as `Class.new`'s single bare-constant argument (`Object` for none).
      # Read only by the #1596 proof's subclass walk (`RefinedDispatch::OwnMethod.each_subclass`).
      ENVELOPE_CONSTRUCTED_KIND = :constructed_from
      ENVELOPE_MODULE_MARK = :"<module>"
      ENVELOPE_DYNAMIC_MARK = :"<dynamic>"
      ENVELOPE_OBJECT_EXTENDED_MARK = :"<object-extended>"
      # Issue #3581 — an `include` or `prepend` outside a hook whose receiver is no constant and no lexical `self`
      # (`k = Page; k.prepend(Loud)`, `[Page].each { |k| k.include(Loud) }`, `def wire(k) = k.prepend(Loud)`) mixes the
      # constant argument into a class or module no table names. Every chain then carries a `:class_mixed` mark that
      # lists the marked names the project declares as modules (`ResolutionChain::ClassMixed`), so a read of a name one
      # of them may answer declines.
      ENVELOPE_CLASS_MIXED_MARK = :"<class-mixed>"
      # Issue #3581 — `[ENVELOPE_CLASS_MIXED_VIA_KIND, "K"]` on a module: an `include` or `prepend` on the constant
      # receiver `K` mixes it in. `ResolutionChain::ClassMixed` lists the module when `K` carries
      # {ENVELOPE_CONSTANT_ALIAS_MARK} (`K = Page; K.prepend(Loud)`).
      ENVELOPE_CLASS_MIXED_VIA_KIND = :class_mixed_via
      # The class mark a module carrying any `ENVELOPE_CLASS_MIXED_VIA_KIND` entry carries too, so the reader scans
      # the entries of those buckets alone.
      ENVELOPE_CLASS_MIXED_VIA_MARK = :"<class-mixed-via>"
      # Issue #3762 — a module whose body or method bodies fail `Inference::ScopeIndexer::InertModules`'s closed
      # syntactic test, or one built by `Module.new`; `ResolutionChain::ClassMixed.same_definer?` refuses its closure.
      ENVELOPE_NOT_INERT_MARK = :"<not-inert>"
      # Issue #3762 — the one bucket whose class marks are the names (`:L`, `:"A::L"`, no leading `::`) the program
      # uses a constant as a value under: anywhere but a mixin argument, its own header, a `::` prefix or a `.new`
      # receiver, plus a literal `const_get`-family name; a moved name fires only `mark:<value-used>`.
      ENVELOPE_VALUE_USES = "<value-used>"
      # Issue #3762 — in {ENVELOPE_VALUE_USES}: the project redefines a mixin method (`def self.prepend`, …).
      ENVELOPE_MIXIN_REDEFINED = :"<mixin-redefined>"
      # Issue #3581 — the class mark `:"<class-mixed-on:C>"` ({.class_mixed_on_mark}) on a module: an `include` or
      # `prepend` on the singleton class of a local whose every write is `C.new(...)`
      # (`x = Object.new; x.singleton_class.prepend(Comparable)`) mixes it into one `C` object, so
      # `ResolutionChain::ClassMixed` lists it on `C`'s instance chain alone. The module carries
      # `ENVELOPE_CLASS_MIXED_ON_MARK` too. Both are class marks, not `[kind, name]` entries: an entry on an RBS
      # module's bucket (`Comparable`) would read as a project declaration of it.
      ENVELOPE_CLASS_MIXED_ON_MARK = :"<class-mixed-on>"
      ENVELOPE_CLASS_MIXED_ON_PREFIX = "<class-mixed-on:"

      def self.class_mixed_on_mark(class_name) = :"#{ENVELOPE_CLASS_MIXED_ON_PREFIX}#{class_name}>"
      # Issue #3581 — a constant write whose value may be another class or module (`K = Page`, `K = const_get(n)`,
      # `K = c ? A : B`), on each name the write can denote: a mixin on `K` may then reach a class no table names.
      ENVELOPE_CONSTANT_ALIAS_MARK = :"<constant-alias>"
      # Issue #3581 — the hooks Ruby calls on a module as it is mixed in or on a class as it is subclassed; a listed
      # module that answers one on its singleton may put any name on a class that mixes it in (`ResolutionChain::ClassMixed`).
      #
      # Issue #3761 — by verb, in the order Ruby runs them, each handed the target as its one argument;
      # `spec/rigor/scope/mixin_hook_table_spec.rb` checks the table against the running Ruby.
      MIXIN_HOOKS_BY_VERB = Ractor.make_shareable(
        { include: %i[append_features included], prepend: %i[prepend_features prepended],
          extend: %i[extend_object extended], subclass: %i[inherited] }
      )
      MIXIN_HOOK_NAMES = %i[included extended prepended inherited append_features prepend_features extend_object].freeze

      # Issue #3761 — the class marks `ResolutionChain::ClassMixedHooks` reads (its header says what each says), filed
      # by `Inference::ScopeIndexer::ClassMixinMarks`. All are Symbols, so none declares a surface.
      ENVELOPE_HOOK_MIXES_PREFIX = "<hook-mixes:"
      ENVELOPE_HOOK_EXTENDS_PREFIX = "<hook-extends:"
      ENVELOPE_CLASS_REACHED_MARK = :"<class-reached>"
      ENVELOPE_CLASS_REACHED_VIA_PREFIX = "<class-reached-via:"
      ENVELOPE_CLASS_REACHED_ANY_MARK = :"<class-reached-any>"
      ENVELOPE_HOOK_TARGETS_MARK = :"<hook-targets>"
      ENVELOPE_CLASS_REACHED_VIA_MARK = :"<class-reached-via>"
      # Issue #3761 — the bucket `Inference::ScopeIndexer::HookEscapes` files its marks in: `:"<escaped:M>"`
      # ({.escaped_mark}) for the last segment `M` of each constant occurrence other than an inert one, and
      # {ENVELOPE_CLASS_REACHED_ANY_MARK}. Not a constant character, so no class can be named it.
      ENVELOPE_HOOK_REACH_BUCKET = "<hook-reach>"
      ENVELOPE_ESCAPED_PREFIX = "<escaped:"
      # `:"<inert:M@R>"` ({.inert_mark}): an inert mixin of `M` onto `R`, `:"<inert:class:M@R>"` ({.inert_class_mark})
      # when `R` is the class whose body writes it (a class cannot be mixed in, so its escape spreads nothing);
      # `:"<written:K>"` ({.written_mark}): a constant
      # write of `K` whose value may be a class; {ENVELOPE_WRITTEN_ANY_MARK}: a `const_set` with a computed name;
      # `:"<declared:K>"` ({.declared_mark}): a `class` or `module` of that name, wherever it is written, or an
      # `autoload` or `remove_const` of it, and {ENVELOPE_DECLARED_ANY_MARK} where the name is computed (#2851;
      # `Analysis::CheckRules::ClassObjectUnion` reads both). All last segments, all in {ENVELOPE_HOOK_REACH_BUCKET}.
      ENVELOPE_INERT_PREFIX = "<inert:"
      ENVELOPE_INERT_CLASS_PREFIX = "<inert:class:"
      ENVELOPE_WRITTEN_PREFIX = "<written:"
      ENVELOPE_WRITTEN_ANY_MARK = :"<written-any>"
      ENVELOPE_DECLARED_PREFIX = "<declared:"
      ENVELOPE_DECLARED_ANY_MARK = :"<declared:*>"

      def self.inert_mark(module_name, receiver_name) = :"#{ENVELOPE_INERT_PREFIX}#{module_name}@#{receiver_name}>"

      def self.inert_class_mark(module_name, class_name)
        :"#{ENVELOPE_INERT_CLASS_PREFIX}#{module_name}@#{class_name}>"
      end

      def self.written_mark(constant_name) = :"#{ENVELOPE_WRITTEN_PREFIX}#{constant_name}>"
      def self.declared_mark(constant_name) = :"#{ENVELOPE_DECLARED_PREFIX}#{constant_name}>"
      def self.escaped_mark(constant_name) = :"#{ENVELOPE_ESCAPED_PREFIX}#{constant_name}>"
      def self.hook_mixes_mark(module_name) = :"#{ENVELOPE_HOOK_MIXES_PREFIX}#{module_name}>"
      def self.hook_extends_mark(module_name) = :"#{ENVELOPE_HOOK_EXTENDS_PREFIX}#{module_name}>"
      def self.class_reached_via_mark(constant_name) = :"#{ENVELOPE_CLASS_REACHED_VIA_PREFIX}#{constant_name}>"
      ENVELOPE_REFINED_MARK = :"<refined>"
      # Issue #2793 — a class-body macro defines methods under names its syntax does not spell
      # (`def_delegators :@x, *NAMES`), so no table can enumerate the class's members: `call.undefined-method`
      # treats the class, and every project class that inherits or mixes it in, as open, as it does a source
      # `method_missing`. Not a {.rewritten_surface?} mark: the macro adds names and replaces no method body
      # Rigor reads.
      ENVELOPE_OPEN_NAMES_MARK = :"<open-names>"
      # Issue #2793 — the sided twins of {ENVELOPE_OPEN_NAMES_MARK}: a `define_method` whose name is not a literal
      # (`%i[a b].each { |m| define_method(m) { } }`) where `self` is the class defines instance methods no table can
      # name, and one in a `class << self` body singleton methods. `call.undefined-method` reads the instance mark
      # for an instance receiver and the singleton mark for the class object, each beside the sideless mark.
      ENVELOPE_OPEN_INSTANCE_NAMES_MARK = :"<open-instance-names>"
      ENVELOPE_OPEN_SINGLETON_NAMES_MARK = :"<open-singleton-names>"
      # Issue #2901 — the two halves of a class macro that defines methods under computed names. A
      # `[ENVELOPE_COMPUTED_DEFINER_KIND, side, name]` entry says the class or module's own method `name`, on `side`
      # (`:singleton` or `:instance`, #2975), runs a `define_method` on its `self` whose name is not a literal
      # (`def self.my_attr(*n) = n.each { |x| define_method(x) {} }`, or a module's instance method an `extend` makes a
      # class macro). A
      # `[ENVELOPE_BODY_CALL_KIND, name]` entry says the class body calls `name` on `self` (`my_attr :foo`).
      # `call.undefined-method` reads a class as instance-open when a body call of it resolves, on its singleton
      # chain, to a computed definer. Neither entry names a member, so neither declares a surface.
      ENVELOPE_COMPUTED_DEFINER_KIND = :computed_definer
      ENVELOPE_BODY_CALL_KIND = :body_call
      # Issue #2975 — `[ENVELOPE_HOOK_EXTEND_KIND, "ClassMethods"]` says the module's `self.included(base)` (or
      # `self.prepended(base)`) hook runs `base.extend(ClassMethods)`, the constant as written: an includer's
      # singleton chain then reaches `ClassMethods`, whose computed definers its body calls may resolve to.
      #
      # Issue #2986 — an `extend ActiveSupport::Concern` module records `[ENVELOPE_HOOK_EXTEND_KIND, "ClassMethods",
      # :const_get]`: `Concern#append_features` extends its includer with `const_get(:ClassMethods)`, which searches the
      # module, its ancestors and `Object`, not the lexical scope. A `[ENVELOPE_HOOK_BODY_CALL_KIND, hook, name]` entry
      # says its `included do … end` (`hook` `:included`) or `prepended do … end` (`:prepended`) block calls `name` on
      # `self`, which Ruby runs in the class body of a class that includes (or prepends) the module directly. It is
      # filed only on the module whose body the walk is in, so it is not one of `Incremental`'s diffed class-mark kinds.
      #
      # Issue #1592 — a hook's own entry names the hook as its third element (`[ENVELOPE_HOOK_EXTEND_KIND, "M",
      # :included]`, `:prepended` for `self.prepended` or a `prepended do … end` block), and an `extend` on `self` in a
      # concern's `included do … end` / `prepended do … end` block records one too. The includer's singleton resolution
      # chain inserts each such module for the edge its hook runs on. A `[ENVELOPE_HOOK_EXTEND_OPEN_KIND, hook]` entry
      # says that hook may extend its includer with a module no entry names, or one it may not extend at all (an
      # `extend` that is not a direct statement of the hook body, or whose argument is not a constant).
      ENVELOPE_HOOK_EXTEND_KIND = :hook_extend
      ENVELOPE_HOOK_EXTEND_OPEN_KIND = :hook_extend_open
      # Issue #1592 — `[ENVELOPE_HOOK_DEF_KIND, hook, source]`: one definition of the module's `self.included` /
      # `self.prepended` hook, by its source text. Two entries for one hook mean the hook is defined twice, and which
      # definition Ruby keeps is load order.
      ENVELOPE_HOOK_DEF_KIND = :hook_def
      ENVELOPE_HOOK_BODY_CALL_KIND = :hook_body_call
      # Issue #2992 — `[ENVELOPE_CONCERN_DEPENDENCY_KIND, "Dep"]`: the module's body runs `include Dep` (or `prepend
      # Dep`) after its own `extend ActiveSupport::Concern`, so a concern `Dep` is a dependency of the module, which
      # ActiveSupport includes into the module's final includer instead. Filed only on the module whose body the walk
      # is in, as the hook-body-call entry is.
      ENVELOPE_CONCERN_DEPENDENCY_KIND = :concern_dependency
      # Issue #3005 — the hook a hook-extend, open or hook-body-call entry names when it comes from an `included do …
      # end` / `prepended do … end` block in a body that does not run `extend ActiveSupport::Concern` itself. The
      # block is ActiveSupport's only when some body of the module records the concern entry; a reader takes the
      # gated hook as the plain one then, and as no hook otherwise ({ResolutionChain.effective_hook}).
      CONCERN_BLOCK_HOOKS = { included: :concern_included, prepended: :concern_prepended }.freeze
      # Issue #3005 — the last segment of the module a concern block's `def self.x`s are filed on (`Owner::<included>`),
      # and the spelling its hook-extend entry names.
      HOOK_BLOCK_SEGMENTS = %w[<included> <prepended>].freeze
      # Issue #2979 — `[ENVELOPE_SAME_CLASS_KIND, "Struct::Named"]` on `K`'s bucket, and its mirror on
      # `Struct::Named`'s, say that `K = Struct.new("Named", …)` binds both constants to one class object: the method
      # chain of either name reads the other's tables at its own position ({.same_class_names}). It names no member.
      ENVELOPE_SAME_CLASS_KIND = :same_class
      # Issue #2998 — `[ENVELOPE_SINGLETON_PREPEND_KIND, "P"]` on `K`'s bucket says one of `K`'s `discovered_extends`
      # entries spelt `"P"` is a prepend to `K`'s singleton class (`class << self; prepend P; end`,
      # `singleton_class.prepend P`, `singleton_class.send(:prepend, P)` in `K`'s body), which sits ahead of the class
      # object's own methods where an `extend` sits behind them. The singleton resolution chain reads it.
      ENVELOPE_SINGLETON_PREPEND_KIND = :singleton_prepend
      # Issue #3018 — `[ENVELOPE_OBJECT_SINGLETON_KIND, name]` says a definer written on the constant's object from
      # outside its body defines `name` there: `def K.name`, a literal `K.define_singleton_method(:name)`, or a `def
      # name` in a `K.singleton_class.class_eval` block. Each also files the opaque `[:singleton, name]` entry, which
      # name-rewriting class-body macros (`memoize :name`) file too; this entry is the one the class-object path of
      # `call.undefined-method` reads as evidence the singleton method exists.
      ENVELOPE_OBJECT_SINGLETON_KIND = :object_singleton
      MACRO_KINDS = [ENVELOPE_BODY_CALL_KIND, ENVELOPE_COMPUTED_DEFINER_KIND, ENVELOPE_HOOK_EXTEND_KIND,
                     ENVELOPE_HOOK_EXTEND_OPEN_KIND, ENVELOPE_HOOK_DEF_KIND, ENVELOPE_HOOK_BODY_CALL_KIND,
                     ENVELOPE_CONCERN_DEPENDENCY_KIND, ENVELOPE_SAME_CLASS_KIND,
                     ENVELOPE_SINGLETON_PREPEND_KIND].freeze
      private_constant :MACRO_KINDS

      NO_NAMES = [].freeze
      private_constant :NO_NAMES

      # Issue #2979 — the other names an envelope bucket says its class object is bound to
      # ({ENVELOPE_SAME_CLASS_KIND}), in recording order; empty for nearly every bucket, and allocates nothing then.
      def self.same_class_names(bucket)
        return NO_NAMES if bucket.nil?

        names = nil
        bucket.each_key do |key|
          (names ||= []) << key.last if key.is_a?(Array) && key.first == ENVELOPE_SAME_CLASS_KIND
        end
        names || NO_NAMES
      end

      # Issue #1820 — whether an envelope bucket says the project declares, or rewrites, the name's method table: a
      # per-method entry, the {ENVELOPE_MODULE_MARK} a `module` declaration records, or the {ENVELOPE_DYNAMIC_MARK}
      # (`Comparable.module_eval { define_method(computed) }` gives a module a method no table names, so a reader
      # must keep it on its chain rather than read RBS's surface for it). A bucket that holds only the refined,
      # object-extended or meta-superclass marks is evidence about a name the project may only mention, such as
      # `Comparable` in `x.singleton_class.prepend(Comparable)`.
      DECLARING_MARKS = [ENVELOPE_MODULE_MARK, ENVELOPE_DYNAMIC_MARK].freeze
      private_constant :DECLARING_MARKS

      def self.declares_surface?(bucket)
        !bucket.nil? && bucket.any? { |key, _| declaring_key?(key) }
      end

      # Issue #2901 — a per-method entry declares a member; the macro entries (`MACRO_KINDS`, among them
      # {ENVELOPE_BODY_CALL_KIND} and {ENVELOPE_COMPUTED_DEFINER_KIND}) do not.
      def self.declaring_key?(key)
        return DECLARING_MARKS.include?(key) if key.is_a?(Symbol)

        !(key.is_a?(Array) && (MACRO_KINDS.include?(key.first) || key.first == ENVELOPE_CLASS_MIXED_VIA_KIND))
      end

      # Issue #2968 — the open-names marks of one side: {ENVELOPE_OPEN_NAMES_MARK} and the side's own twin.
      OPEN_NAMES_MARKS = {
        instance: [ENVELOPE_OPEN_NAMES_MARK, ENVELOPE_OPEN_INSTANCE_NAMES_MARK].freeze,
        singleton: [ENVELOPE_OPEN_NAMES_MARK, ENVELOPE_OPEN_SINGLETON_NAMES_MARK].freeze
      }.freeze
      private_constant :OPEN_NAMES_MARKS

      # Issue #2968 — whether an entry of `class_name`'s `kind` chain carries that side's open-names mark: a splatted
      # `Struct.new(*FIELDS)`, `attr_accessor(*NAMES)`, a `define_method` under a computed name, so the side defines
      # methods no table names. A project class with no `def` of its own is an external entry (#2094), so its candidate
      # names are asked too. Read by `Reflection.project_method_defined` and by the implicit-self top-level-`def` veto
      # (`CallLadder::TopLevelDef.instance_self_answers?`), beside `call.undefined-method`'s own reader.
      def self.open_names_on_chain?(scope, class_name, kind)
        marks = OPEN_NAMES_MARKS.fetch(kind)
        chain = ResolutionChain.for(scope, class_name.to_s, kind, :methods)
        found = chain.search(scope) do |entry|
          names = entry.external? ? entry.candidates : [entry.name]
          names.any? do |name|
            bucket = scope.parameter_envelopes_of(name)
            marks.any? { |mark| bucket.key?(mark) }
          end
        end
        !found.nil?
      end

      # Issue #2994 — whether `class_name`'s instance-side chain mixes in a module no table names
      # (`ResolutionChain#unnamed_mixin?`: `include(*MODS)`, `include helper`, a hook's `base.include`). A project class
      # with no `def` of its own is an external entry (#2094) whose ancestry the chain does not walk, so each of its
      # candidate names that the project declares is asked on its own chain. Read beside {.open_names_on_chain?} by
      # `Reflection.project_method_defined` and by the implicit-self top-level-`def` veto.
      def self.unnamed_mixin_on_chain?(scope, class_name)
        chain = ResolutionChain.for(scope, class_name.to_s, :instance, :methods)
        return true if chain.unnamed_mixin?

        found = chain.search(scope) do |entry|
          next false unless entry.external?

          entry.candidates.any? do |name|
            scope.discovered_classes.key?(name) &&
              ResolutionChain.for(scope, name, :instance, :methods).unnamed_mixin?
          end
        end
        !found.nil?
      end

      # Whether an envelope bucket says the project rewrites the class's method table beyond its literal names: a
      # dynamic rewrite, or a refinement.
      def self.rewritten_surface?(bucket)
        bucket.key?(ENVELOPE_DYNAMIC_MARK) || bucket.key?(ENVELOPE_REFINED_MARK)
      end

      # Issue #992 — the class key a WHOLE-PROJECT discovery pass adds to `discovered_parameter_envelopes`
      # (`ScopeIndexer#finalize_def_index`), with an empty bucket. A single file's walk alone — `run_source`,
      # the LSP `prebuilt:` scope — sees one `def` and cannot see the reopening, subclass or `class_eval` in
      # another file that would make it opaque, so `call.wrong-arity` reads an envelope only when this key is
      # present. Not a constant character, so no class can be named it.
      ENVELOPE_PROJECT_WIDE = "<project-wide>"

      # ADR-121 WD7 (issues #1796, #1799) — the wildcard of `discovered_refinements`, standing for what the walk could
      # not read. As a refined-class key it is a class the walk cannot name (`refine(k)`, `refine(self)`); as a method
      # key, names a refine body defines that the walk cannot enumerate (`import_methods`, a computed
      # `define_method`); as a refining module, a module the walk cannot name (a `refine` in an instance method,
      # which any module extending it may run). `{"*" => {"*" => [M]}}` makes `M` opaque: some `refine` of `M` is
      # unreadable. No constant can be named `*`, and method keys are Symbols, so neither axis collides.
      REFINEMENT_WILDCARD = "*"

      # The shared all-empty index `Scope.empty` (and every scope that never sees a seeding pass) points at — one
      # allocation per process.
      EMPTY = new(
        declared_types: EMPTY_NODE_TABLE,
        class_ivars: EMPTY_TABLE,
        class_cvars: EMPTY_TABLE,
        program_globals: EMPTY_TABLE,
        # Issue #1362 — for each global in `program_globals` that Ruby's own signatures declare (`$VERBOSE: bool?`,
        # `$stdout: IO`), its declared type joined with its writes in the file: what every method body and the top
        # level start from, under the ADR-58 `:global` mark. Any other global starts from its `program_globals` entry,
        # which keeps the writes alone for the consumers that compare against them (the mark's gates, and `$;` for
        # `split`). Filled by `Inference::ScopeIndexer.index` from the file's own tree only.
        program_global_seeds: EMPTY_TABLE,
        discovered_classes: EMPTY_TABLE,
        in_source_constants: EMPTY_TABLE,
        discovered_methods: EMPTY_TABLE,
        discovered_def_nodes: EMPTY_TABLE,
        # Issue #681 — `{Prism::DefNode => Module.nesting}` for every `def` the declaration walk reaches,
        # recorded by `Inference::ScopeIndexer` where the declaration is indexed. Read by
        # `Inference::ExpressionTyper#build_user_method_body_scope`, which rebuilds a callee's body scope
        # from the receiver's type alone and so has no prefix of its own to derive one from. Keyed by node
        # IDENTITY, because an inherited body is re-walked with the subclass as receiver while its
        # constants resolve under the declaration that owns it.
        #
        # Issue #716 — PRESENT with `[]` and ABSENT are different facts, and only this table can tell them
        # apart: it is populated by the declaration walk alone, so `[]` means "walked, and written at the top
        # level" (Ruby's `Module.nesting` there) while an absent entry still means "not recorded" and
        # `Reflection.lexical_nesting_chain` keeps its peel fallback for it.
        discovered_def_nestings: EMPTY_NODE_TABLE,
        discovered_singleton_def_nodes: EMPTY_TABLE,
        discovered_def_sources: EMPTY_TABLE,
        discovered_singleton_def_sources: EMPTY_TABLE,
        discovered_method_visibilities: EMPTY_TABLE,
        # Issue #992 — `{qualified class name => {[kind, method_name] => Source::ParameterEnvelope}}`, the
        # parameter envelope of every method the declaration walk records, plus {ENVELOPE_MODULE_MARK} /
        # {ENVELOPE_DYNAMIC_MARK}. Written beside `discovered_methods` by one recorder, so an `alias` / `attr_*`
        # / `define_method` name is always present here as `OPAQUE`, and folded across files and reopenings
        # with `Source::ParameterEnvelope.merge`: one value per name, a real envelope only while every
        # contribution agrees. Read by `call.wrong-arity` for a method no signature declares.
        discovered_parameter_envelopes: EMPTY_TABLE,
        discovered_superclasses: EMPTY_TABLE,
        # Issue #1097 — `{file path => [[start_offset, end_offset, name, kind, owner], ...]}`, every
        # `def` / block / lambda body range in the file. `Scope#*_def_shadows_call?` reads it to tell
        # an eager class-body call (orderable by offset against a same-name, same-owner def entry)
        # from a deferred one (contained in any range — it runs at invocation time, when every
        # class-body def exists). Def entries carry the method name, the `:instance` / `:singleton` /
        # `:both` (module_function) kind, and the qualified owner; block / lambda rows and defs nested
        # inside another deferred range carry nils and answer only the containment half. Plain data,
        # so the ADR-85 seed bundle round-trips it unchanged.
        discovered_deferred_ranges: EMPTY_TABLE,
        # Issue #1120 — `{refined class name => {method name => [refining module names]}}`, the instance
        # methods a `refine X do … end` block defines. They are not X's methods everywhere: Ruby activates them
        # only lexically after a `using` of the refining module, so `call.undefined-method` reads this table
        # together with the call site's file ({Analysis::CheckRules::LexicalMethodSites}) and never through
        # `discovered_methods`. A refinement a `Module.new { … }` block defines has no nameable module; it is
        # keyed by the name the walk gives the block's owner. Plain data, so the ADR-85 seed bundle
        # round-trips it unchanged.
        discovered_refinements: EMPTY_TABLE,
        # Issue #1367 — the project's `Inference::GlobalWriteCensus`: the globals any `alias` names, the
        # `write` / `to_str` / `to_int` / hatch names any file defines (inside a refinement or not), and the
        # modules a top-level mixin names, over every file and inside method bodies too. The `global.*` write rules
        # read it. The project pre-pass seeds the whole project's census and `Inference::ScopeIndexer.index` adds the
        # analysed file's own. Plain data, so the ADR-85 seed bundle round-trips it unchanged.
        discovered_global_write_census: EMPTY_NAME_SET,
        # ADR-137 slice S1 (#3774) — `{file path => [Scope::SurfaceWrite row]}`, every site of the file that may write a
        # method table or an ancestor list (`Inference::ScopeIndexer::SurfaceWrites`). No reader reads it yet: S2 adds
        # the first, with its dependency keys. Deep-frozen plain data, so the seed bundle round-trips it.
        discovered_surface_writes: EMPTY_TABLE,
        # Issue #682 — `{qualified class name => Module.nesting where its declaration HEADER is written}`,
        # innermost first and EXCLUDING the declaration's own entry. Read by `Scope#ancestor_name_candidates`,
        # which resolves a superclass / include name in that cref instead of peeling the subclass's qualified
        # name — the peel is the nested spelling's answer, and it searched an `Admin::Base` that a compact
        # `class Admin::Widget < Base` written at the top level never reaches. An absent entry means "not
        # recorded" and keeps the peel, so a scope that never saw a declaration walk is unchanged.
        #
        # Issue #728 — the value is keyed by the ancestor NAME the site wrote, because a class's declaration
        # sites need not share a cref: `class Foo < Base` at the top level and `class ::Foo; include Helper`
        # inside `module Outer` resolve `Base` and `Helper` in different ones, and a single chain per class
        # gave `Outer` to both. {UNKEYED_HEADER_NESTING} holds the union over every ancestor-naming site, for
        # a name no site recorded under its own key.
        discovered_header_nestings: EMPTY_TABLE,
        # Issue #3538 (ADR-134 slice F4) — `{name a compact header has by its nesting => name the fold settled}`,
        # one row per header the fold re-anchored (`class Outer::Leaf` inside `module Wrap`, where the project
        # declares `Outer` and no `Wrap::Outer`: `"Wrap::Outer::Leaf" => "Outer::Leaf"`). The adjudication reads
        # every declared name of the project, so it is the fold's alone: the per-file build reads the row and never
        # adjudicates a header itself, which is what makes a file's declaration table name its classes as the fold
        # names them. The evaluator does not read it: a header's body keeps its per-node `self` (#3618). Keyed by
        # name and not by path because the adjudication is: two files writing the same header get the same row.
        # Empty for a scope no fold seeded, which keeps every header's per-node name.
        header_anchors: EMPTY_TABLE,
        discovered_includes: EMPTY_TABLE,
        # Issue #1123 — `{qualified class or module name => [module names it `prepend`s, as written]}`,
        # stored in instance-ancestor SEARCH order (nearest prepend first), the `discovered_extends`
        # convention. The instance-side twin `discovered_includes` holds the same names — prepends
        # included — in that order too since #1173: prepends ahead of includes, each nearest-first. The
        # kind still cannot be told apart there, so `Scope#user_def_through_ancestors` reads the wedge
        # from here. An absent entry means "prepends nothing", which is the un-preprended behaviour
        # every scope had before it existed.
        discovered_prepends: EMPTY_TABLE,
        # Issue #898 — the singleton-side twin of `discovered_includes`: `{qualified class or module name =>
        # [module names it `extend`s, as written]}`, built by the same `ScopeIndexer` walk that #526 already
        # ran to fold an extended module's instance defs onto the extending class's singleton. #526 consumed
        # the table inside the indexer and threw it away; `Narrowing` needs it to survive onto the scope,
        # because `Singleton[C]`'s ancestry is exactly what `extend` writes and nothing else records it.
        discovered_extends: EMPTY_TABLE,
        # `{qualified class or module name => {include: [names], extend: [names]}}` — the mixin edges of the three
        # tables above whose ORDER is not a fact, per side (`:include` is the instance side, `include` and
        # `prepend`; `:extend` the singleton side). An edge is listed when it is written anywhere but as a direct
        # statement of the class's own body (or its `class << self` body) in a declaration that is itself a
        # direct statement — inside a `def`, a block, a conditional, or a conditional or deferred declaration —
        # or in the receiver form, and when it shares an argument list with a name the walk could not record
        # (`Inference::ScopeIndexer::MixinAccumulator`). A mixin call the walk cannot record at all (`include
        # helper`, `include(*MODS)`, `send(:include, M)`, `self.include M`, `C.include(M)`,
        # `singleton_class.include M`, a call on a `self.included(base)`-style hook's parameter, an `*_eval` block on
        # one or on an opaque receiver whose body mixes a module in) lists the name
        # `"*"` on the side it reshapes: that side of the owner has no known order. An edge written both ways
        # is listed. Folded by union. A reader that depends on the order of a class's ancestors MUST decline
        # when the owner it asks about, or any ancestor it walks through, lists anything on the side it reads;
        # the three tables themselves are unchanged.
        unpositioned_mixins: EMPTY_TABLE,
        # The files that declare each class, reopenings included. Seeded on every run: the ADR-46 recording
        # accessors read it for their class edges, and an ancestor-order reader reads whether a class is
        # declared in more than one file, where the order of its mixins across the files is load order.
        discovered_class_sources: EMPTY_TABLE,
        # Issue #644 — `{qualified constant name => Set[declaring file]}`, the write attribution behind the
        # cross-file value-constant table. Read only by `Scope#record_constant_dependency` during ADR-46
        # dependency recording, so the runner seeds it only on a recording run; every other run leaves it
        # empty and the edge costs one nil check.
        constant_sources: EMPTY_TABLE,
        # Issue #617 — the censused names that bind (any write other than a memo `||=`, or memos of the
        # segment in two files), grouped by LAST SEGMENT, wildcard keys (`*::LIMIT`) under their segment.
        # `Scope#bound_constant_names` reads it for a constant compound write whose plain read resolves to
        # nothing: such a name is bound, just not to a value the analyzer carries. Seeded on every run, because
        # the question is a typing one rather than a recording one.
        constant_writers: EMPTY_TABLE,
        # Issue #1290 — the censused names some write other than a memo `||=` assigns, grouped by LAST SEGMENT.
        # `Scope#shadowing_constant_names` reads it for the lexical ladder: a candidate no source types but this
        # table holds is where Ruby's lookup stops. Seeded on every run beside `constant_writers`.
        constant_shadowers: EMPTY_TABLE,
        # Issue #644 — the two halves of `Scope#published_constant?`, the question
        # {Analysis::CheckRules::PublishedConstantGuard} asks. `published_constant_names` is the LAST
        # SEGMENTS of the project-wide published table (run-wide, seeded by the runner);
        # `local_constant_names` is the last segments the ANALYSED FILE itself assigns (per file, seeded by
        # `ScopeIndexer.index`). A name in the first and not the second was declared somewhere the reader's
        # author cannot see. Both empty outside a runner-seeded scope, which makes the guard a no-op there.
        published_constant_names: EMPTY_NAME_SET,
        local_constant_names: EMPTY_NAME_SET,
        # Issue #667 — the two per-file tables that carry a published constant's provenance across a COPY,
        # which the name sets above cannot: they answer about a reference's spelling, and a copy has none.
        # `published_constant_alias_names` is the last segments of the constants THIS FILE assigns straight
        # from a foreign published one (`MODE2 = AppConfig::MODE`), which the local-declaration exemption
        # would otherwise release. `published_constant_ivars` is `{class name => Set[ivar name]}` for an ivar
        # whose class-ivar seed is such a copy (`@mode = AppConfig::MODE` in `initialize`), stamped onto the
        # flow carrier at method entry. Both are seeded by `ScopeIndexer.index` and only when the project
        # published something, so a project with no cross-file value constants pays no walk.
        published_constant_alias_names: EMPTY_NAME_SET,
        published_constant_ivars: EMPTY_TABLE,
        # Issue #3443 — the class-variable twin of `published_constant_ivars`: `{class name => Set[cvar name]}` for
        # a cvar whose class-cvar seed may be such a copy (`@@mode = AppConfig::MODE` in `def self.setup`).
        published_constant_cvars: EMPTY_TABLE,
        data_member_layouts: EMPTY_TABLE,
        struct_member_layouts: EMPTY_TABLE,
        # ADR-67 WD3 — the call-site parameter-inference table, keyed by `[class_name, method_name, kind]` (the
        # same `(class, method, kind)` triple {Inference::ParameterInferenceCollector} records and that
        # `build_method_entry_scope` reconstructs from the lexical class path). The value is the
        # union of resolved call-site argument types per parameter name. Empty unless `parameter_inference:` is
        # on or the `coverage --protection` collection pass runs; a run with neither seeds nothing (byte-identical).
        param_inferred_types: EMPTY_TABLE,
        # ADR-84 WD2 — the run-scope identity token `Analysis::Runner#run_analysis` mints per run (a frozen
        # bare Object) and seeds through `project_scope_seed_tables`. The user-method return memo keys its
        # bucket on this token's identity so hits cross consumer-file boundaries within one run but never
        # cross a run boundary (LSP / ADR-62 warm-loop re-runs land in a fresh bucket). Nil on scopes that
        # never see the runner seed (single-file probes, `run_source` before the seed applies): the memo
        # falls back to today's per-file `discovered_def_nodes` identity for those.
        run_generation: nil,
        # #4247 — which callees `SigGen::Generator` writes a signature for: `:public`, or `:all` with private and
        # protected methods. A call of one then types as the signature will read, not as the fold of the call's own
        # arguments ({Inference::ExpressionTyper#signed_return}). Nil in every other run.
        signed_returns: nil,
        # Issue #1359 — the `gets` / `readline` names this file patches in through the `define_method` family
        # (`$stdin.define_singleton_method(:gets) { … }`, `IO.define_method(:gets)`, `alias_method :gets, :x`, or a
        # computed name, which may be either), which `Inference::LastLine.reads_line?` declines on, as it does on a
        # name `BlockCallTiming.project_defines_anywhere?` finds. Filled by `Inference::ScopeIndexer.index` from the
        # file's own tree only.
        patched_line_readers: EMPTY_NAME_SET,
        # Issue #1360 — true when this file holds a call that may set `$?` to nil (`Inference::LastStatus.clears?`: a
        # `wait`-family call with a flags argument, or `waitall`), which may run between any subprocess and a read of
        # `$?`, so `Inference::LastStatus.after` binds it nowhere in the file. Filled by `Inference::ScopeIndexer.index`
        # from the file's own tree only.
        clears_last_status: false,
        # Issue #1360 — true when this file holds a `define_method` or `define_singleton_method` call whose literal
        # name is `===` (`Inference::ErrorInfo.defines_case_equality?`), which may give a class the singleton `===`
        # `rescue` matches with; the class it lands on is not recorded, so no rescued class binds `$!` in the file.
        # Filled by `Inference::ScopeIndexer.index` from the file's own tree only.
        defines_case_equality: false,
        # Issue #1415 — the file's evidence about the `self` its implicit-self `gets` / `readline` readers run with
        # (`Inference::LastLine::SelfEvidence`, read on the first ask), which `Inference::LastLine.reads_line?` reads
        # them by. Filled by `Inference::ScopeIndexer.index` from the file's own tree only; nil, where no file was
        # indexed, declines every such reader.
        implicit_self_evidence: nil,
        # Issue #1673 (ADR-121 WD1) — the file's in-effect refinements (`Inference::InEffectRefinements`, walked on the
        # first ask), which `Scope#in_effect_refinements` reads for the typer and the check rules read off the root's
        # scope. Filled by `Inference::ScopeIndexer.index` from the file's own tree only; nil, where no file was
        # indexed, answers no lexical refinement.
        in_effect_refinements: nil,
        # ADR-119 WD1 — the siblings of the members {SIBLINGS} pairs, empty until a producer admits a possible fact.
        possible_discovered_methods: EMPTY_TABLE,
        possible_discovered_deferred_ranges: EMPTY_TABLE,
        contested_discovered_def_nodes: EMPTY_NAME_SET,
        contested_discovered_singleton_def_nodes: EMPTY_NAME_SET,
        contested_discovered_method_visibilities: EMPTY_NAME_SET,
        contested_discovered_parameter_envelopes: EMPTY_NAME_SET
      )

      # The siblings of an all-empty index, `{sibling name => empty value}`, frozen: what a def-index with no
      # possible fact carries, and a Runner's initial state. Copy it (`dup`) before mutating.
      EMPTY_SIBLINGS = SIBLINGS.each_value.to_h { |sibling| [sibling, EMPTY.public_send(sibling)] }.freeze

      def self.empty_value(name)
        EMPTY.public_send(name)
      end

      def self.empty_siblings = EMPTY_SIBLINGS

      # ADR-119 WD1 — `tables` (a `with(**)` argument Hash) with every pair either complete or absent: a pair whose
      # halves are both missing, nil or empty is dropped, any other pair carries BOTH halves (the half that was
      # absent or nil becomes its empty value). Dropping members one at a time would strand a non-empty sibling,
      # and passing a half would make {#with} raise. Entries outside {SIBLINGS} pass through untouched.
      def self.compact_pairs(tables)
        tables.each_with_object({}) do |(name, table), out|
          partner = PARTNERS[name]
          next out[name] = table if partner.nil?
          next if out.key?(name)

          other = tables[partner]
          next if blank_table?(table) && blank_table?(other)

          out[name] = table.nil? ? empty_value(name) : table
          out[partner] = other.nil? ? empty_value(partner) : other
        end
      end

      def self.paired?(name)
        PARTNERS.key?(name)
      end

      def self.blank_table?(table)
        table.nil? || table.empty?
      end
      private_class_method :blank_table?

      # The six siblings as `{sibling name => table}`, for a caller that rebuilds the paired members and carries
      # their siblings over unchanged.
      def sibling_tables
        SIBLINGS.each_value.to_h { |sibling| [sibling, public_send(sibling)] }
      end

      # ADR-119 WD1/WD2 — whether `class_name` answers `method_name` on `kind` only through a `possible` fact
      # (`possible_discovered_methods`, empty until a producer admits one). Internal to the candidate-set read.
      def possible_method?(class_name, method_name, kind)
        recorded = possible_discovered_methods[class_name.to_s]&.[](method_name.to_sym)
        recorded == kind || (!recorded.nil? && recorded == METHOD_KIND_BOTH)
      end

      # #4180 — whether `class_name` is declared with `module` (or `Const = Module.new`) somewhere.
      def declared_module?(class_name)
        discovered_parameter_envelopes[class_name.to_s]&.key?(ENVELOPE_MODULE_MARK) || false
      end

      # ADR-119 A8 (#143 S2) — whether the def slot of `class_name`'s `method_name` on `kind` (`:instance` or
      # `:singleton`) is possible or contested: the `def` may not run, or another definer of the key (an `attr_*`, a
      # `define_method`, an alias, a later `def`) may stand beside it. The site reader's member-reader condition.
      def uncertain_def_slot?(class_name, method_name, kind)
        member = kind == :singleton ? :discovered_singleton_def_nodes : :discovered_def_nodes
        possible_method?(class_name, method_name, kind) || contested?(member, [class_name.to_s, method_name.to_sym])
      end

      # Issue #681 / #707 — the `Module.nesting` the declaration walk recorded for `def_node`, or nil when it recorded
      # none: {#discovered_def_nestings} first, then its rehydration for a def served from an ADR-85 seed bundle, whose
      # node {Inference::DefNodeResolver} mints from its own parse ({Inference::DefNodeResolver.rehydrated_nesting}).
      # The one reader of the table outside its owners; `ExpressionTyper#recorded_def_nesting` says why the order is
      # safe.
      def recorded_def_nesting(def_node)
        discovered_def_nestings[def_node] || Inference::DefNodeResolver.rehydrated_nesting(def_node)
      end

      # ADR-119 WD1 — whether `path` (`[class, name]`, or `[class, [kind, name]]` for an envelope) is a contested
      # entry of `member`, one of the single-valued members {SIBLINGS} pairs. Internal to the candidate-set read.
      def contested?(member, path)
        public_send(SIBLINGS.fetch(member)).include?(path)
      end

      # Data's `with`, except that a paired member and its sibling are accepted only TOGETHER (ADR-119 WD1): a
      # caller that rebuilt one without the other would leave the sibling describing the old table, so it
      # raises instead. A call with no change returns the receiver.
      def with(**changes)
        return self if changes.empty?

        changes.each_key do |name|
          partner = PARTNERS[name]
          next if partner.nil? || changes.key?(partner)

          raise ArgumentError, "DiscoveryIndex#with: #{name} and #{partner} change together; #{partner} is missing"
        end
        super
      end

      # ADR-134 WD3, slice S2 — the validator registry: every part of the **world** (what an uncached analysis
      # reads) and the validator that sees a change of it. It covers each {DiscoveryIndex} member and the parts that
      # are not one (the RBS environment, the plugin surface, …).
      #
      # It is declared in this file because it is one more attribute of the member declarations above (ADR-116).
      # The registry stands beside `DiscoveryIndex::MEMBER_CLASSES` and is not derived from it: that table says what
      # kind of fact a member holds (it calls the mixin lists `set_valued`), while a validator and a comparable are
      # about how a change is seen and compared. `spec/rigor/scope/discovery_index/world_registry_spec.rb` fails on a
      # member no part names. A `carried` part must list the inputs its builder reads, each with an example that edits
      # that input and compares a warm run with a cold one (invariant I3; #3535 was a part whose entry was present and
      # wrong). An `external` part lists them the same way unless no snapshot is written under it; the spec names the
      # one part that lists none (`discovery_seed`).
      #
      # Nothing reads the registry to decide a reuse yet: `World#moved` waits for gate G-A (ADR-134 decision 6). It
      # is what the read audit (`Rigor::ReadAudit`) reads to choose the members a view covers, and what the purity
      # harness reads to choose the parts it re-derives.
      module WorldRegistry
        # The validators (ADR-134 WD3's table), and what each means.
        VALIDATORS = {
          fold: "a pure function of the per-file seed bundles; re-derived from them and diffed",
          carried: "stored in the incremental snapshot and diffed entrywise",
          identity: "rebuilt whole; a change is a change of everything",
          external: "a file input whose every change moves a fingerprint part or a carried row",
          file_derived: "built for the analysed file inside its recording window; its builder's reads are the rows",
          file_local: "a function of the analysed file's own parse",
          run_state: "the run's own state, not a fact of the program; no cached answer may be a function of it"
        }.freeze

        # The validators whose part is checked by code the part must name (`by:`). Each input such a part lists must
        # have an example; {findings} requires a `carried` part to list at least one.
        INPUT_CHECKED = %i[carried external].freeze

        # One input a part's builder reads, and the example that edits it: `[spec file, example description]`.
        # `stale:` names the issue of an edit the validator is known not to see, which the example pins.
        Input = Data.define(:name, :example, :stale)

        # One part of the world.
        #
        # - `fills`: the {DiscoveryIndex} members the part fills (none for a part that is not a member's).
        # - `by`: the code that validates the part, as `"Constant#method"` or `"Constant.method"`. A `fold` part has
        #   none of its own; a `file_derived` part names its builder; `file_local` and `run_state` name nothing.
        # - `comparable`: `:exact` (order included) unless the part is listed `:unordered`.
        # - `inputs`: for a `carried` or `external` part, what its builder reads (none for an `external` part no
        #   snapshot is written under).
        Part = Data.define(:name, :validator, :fills, :by, :comparable, :inputs, :reason)

        def self.part(name, validator, reason, members: [], by: nil, comparable: :exact, inputs: [])
          Part.new(name: name, validator: validator, fills: members.freeze, by: by, comparable: comparable,
                   inputs: inputs.freeze, reason: reason)
        end
        private_class_method :part

        def self.input(name, spec, example, stale: nil)
          Input.new(name: name, example: [spec, example].freeze, stale: stale)
        end
        private_class_method :input

        PRE_EVAL_SPEC = "spec/rigor/analysis/pre_eval_publication_incremental_spec.rb"
        WORLD_SPEC = "spec/rigor/analysis/world_part_inputs_incremental_spec.rb"
        private_constant :PRE_EVAL_SPEC, :WORLD_SPEC

        PARTS = [
          # -- fold: the cross-file tables, each a function of the bundles alone -------------------------------
          part(:declarations, :fold, "the class and module names and where each is declared",
               members: %i[discovered_classes discovered_class_sources]),
          part(:def_slots, :fold, "each method's def node, its first-seen site and the nodes a possible definer " \
                                  "contests",
               members: %i[discovered_def_nodes discovered_singleton_def_nodes discovered_def_sources
                           discovered_singleton_def_sources contested_discovered_def_nodes
                           contested_discovered_singleton_def_nodes]),
          part(:method_tables, :fold, "which names each class answers, their visibilities and parameter envelopes",
               members: %i[discovered_methods possible_discovered_methods discovered_method_visibilities
                           contested_discovered_method_visibilities discovered_parameter_envelopes
                           contested_discovered_parameter_envelopes]),
          part(:ancestry, :fold, "superclasses, the ordered mixin lists, the edges whose order is not a fact, and " \
                                 "the cref each ancestor name resolves in",
               members: %i[discovered_superclasses discovered_includes discovered_prepends discovered_extends
                           unpositioned_mixins discovered_header_nestings]),
          part(:header_anchors, :fold, "the name the fold settled for each compact header; stored and compared whole " \
                                       "until the fold is diffed (slice F4)",
               members: %i[header_anchors], by: "Rigor::Analysis::HeaderAnchors#moved?"),
          part(:layouts, :fold, "the Data and Struct member layouts",
               members: %i[data_member_layouts struct_member_layouts]),
          part(:censuses, :fold, "the per-file def and block ranges, the refinements, the global-write census and " \
                                 "the surface-write rows",
               members: %i[discovered_deferred_ranges possible_discovered_deferred_ranges discovered_refinements
                           discovered_global_write_census discovered_surface_writes]),
          part(:literal_constants, :fold, "the literal constant table and the write census's projections of it",
               members: %i[in_source_constants published_constant_names constant_sources constant_writers
                           constant_shadowers]),

          # -- carried ---------------------------------------------------------------------------------------
          part(:pre_eval_publication, :carried, "the pre_eval: constants, typed against the project outside the fold",
               members: %i[in_source_constants published_constant_names],
               by: "Rigor::Analysis::PreEvalPublication#stale_readers",
               inputs: [
                 input(:listed_file, WORLD_SPEC, "re-types the publication when a listed pre_eval: file is edited"),
                 input(:project_method, PRE_EVAL_SPEC, "re-checks the reader when the method the constant is typed " \
                                                       "through changes its return (the issue)"),
                 input(:project_constant, PRE_EVAL_SPEC,
                       "re-checks the reader of a pre_eval constant that reads a constant lib defines"),
                 input(:unlisted_writer, WORLD_SPEC,
                       "retracts a pre_eval: constant when an unlisted file starts to assign it"),
                 input(:parameter_inference, WORLD_SPEC,
                       "agrees with a cold run on a pre_eval: constant whose method stores an inferred parameter")
               ]),
          part(:parameter_inference, :carried, "the call-site parameter-inference table",
               members: %i[param_inferred_types],
               by: "Rigor::Analysis::IncrementalSession#param_seed_invalidation",
               inputs: [
                 input(:call_site, WORLD_SPEC,
                       "re-checks a def whose inferred parameter moves with another file's call"),
                 input(:callee_file, WORLD_SPEC, "re-collects the table when the def's own file is edited")
               ]),

          # -- external --------------------------------------------------------------------------------------
          part(:dependency_source_index, :external,
               "the methods, refinements and constants of the gems under dependencies.source_inference",
               members: %i[discovered_refinements],
               by: "Rigor::Cache::IncrementalSnapshot.dependency_source_parts",
               inputs: [
                 input(:gem_version, WORLD_SPEC, "drops the snapshot when a walked gem's version moves"),
                 input(:gem_file_in_place, WORLD_SPEC, "keeps a stale answer for a path: gem edited in place",
                       stale: 3579)
               ]),
          part(:discovery_seed, :external,
               "the tables a caller supplies through discovery_seed: (the editor publish); the caller rebuilds them " \
               "per request and no snapshot is written under one",
               by: "Rigor::LanguageServer::ProjectContext#discovery_seed_for"),

          # -- identity --------------------------------------------------------------------------------------
          part(:rbs_environment, :identity, "the loaded signatures: core, stdlib, gems, the project's sig/",
               by: "Rigor::Cache::IncrementalSnapshot.fingerprint"),
          part(:plugin_surface, :identity, "the loaded plugins and their versions",
               by: "Rigor::Cache::IncrementalSnapshot.fingerprint"),
          part(:configuration, :identity, "the configuration's content",
               by: "Rigor::Cache::IncrementalSnapshot.fingerprint"),
          part(:synthesized_source_rbs, :identity, "the signatures synthesized from in-source annotations",
               by: "Rigor::Analysis::SourceRbsGate#verify"),

          # -- file_derived ----------------------------------------------------------------------------------
          part(:class_ivars, :file_derived, "the joined type of each ivar's writes, another file's writes included",
               members: %i[class_ivars],
               by: "Rigor::Inference::ScopeIndexer::ClassIvarIndex.build_class_ivar_index"),
          part(:class_cvars, :file_derived, "the joined type of each class variable's writes",
               members: %i[class_cvars],
               by: "Rigor::Inference::ScopeIndexer::ClassCvarCensus.build_class_cvar_index"),
          part(:program_globals, :file_derived, "the joined type of each global's writes, and its declared seed",
               members: %i[program_globals program_global_seeds],
               by: "Rigor::Inference::ScopeIndexer::ProgramGlobals.seed_program_globals"),
          part(:published_constant_marks, :file_derived, "the ivars, class variables and local aliases the file " \
                                                         "seeds from a published constant",
               members: %i[published_constant_ivars published_constant_cvars published_constant_alias_names],
               by: "Rigor::Inference::ScopeIndexer::PublishedConstantIvars.seed_published_constant_ivars"),

          # -- file_local ------------------------------------------------------------------------------------
          part(:syntactic, :file_local, "read off the analysed file's own tree",
               members: %i[declared_types discovered_def_nestings local_constant_names patched_line_readers
                           clears_last_status defines_case_equality in_effect_refinements implicit_self_evidence]),

          # -- run_state -------------------------------------------------------------------------------------
          part(:run_generation, :run_state, "the identity token of the current run", members: %i[run_generation]),
          part(:signed_returns, :run_state, "which callees a sig-gen run signs", members: %i[signed_returns])
        ].freeze

        # The members whose table a reader hands to a consumer that takes only a real `Set` or `Hash` (a C-level type
        # check no view can answer), each with that consumer. The read audit gives such a member no view: a sealed
        # view would fail there, loudly, and logging mode must not. Every read of the member is filed as a
        # whole-table read instead, which is what the consumer makes of it. Each entry is a reader to convert before
        # its member can be sealed.
        RAW_HANDOFFS = {
          discovered_global_write_census:
            "Set#subset?(seed) in ScopeIndexer::ProgramGlobals.union_write_census (the per-file build)"
        }.freeze

        # `{member => [Part]}`. A member may have a `fold` and a `carried` part (the constant table joins the literal
        # fold with the `pre_eval:` publication), or a `fold` and an `external` one (the refinements).
        BY_MEMBER = PARTS.each_with_object({}) do |part, table|
          part.fills.each { |member| (table[member] ||= []) << part }
        end.each_value(&:freeze).freeze

        def self.parts_for(member) = BY_MEMBER.fetch(member, [].freeze)

        # The members a recording view covers: every member with a part that is not read off the analysed file's own
        # parse and is not the run's state.
        def self.viewed_members
          BY_MEMBER.select { |_, parts| parts.any? { |part| !%i[file_local run_state].include?(part.validator) } }.keys
        end

        # The `file_derived` parts' builders, `{part name => [owner constant, method name]}`, from each part's `by:`.
        def self.builders
          PARTS.select { |part| part.validator == :file_derived }.to_h do |part|
            owner, name = part.by.split(".", 2)
            [part.name, [owner, name.to_sym].freeze]
          end
        end

        # The members with a part that is a pure fold of the bundles: what the purity harness re-derives. A member
        # with a second part (`carried`, `external`) is among them, and the harness compares its fold half alone.
        def self.fold_members
          BY_MEMBER.select { |_, parts| parts.any? { |part| part.validator == :fold } }.keys
        end

        # Every {DiscoveryIndex} member, as `MEMBER_CLASSES` lists them: the registry attaches to that table, whose own
        # spec fails on a member it leaves out.
        def self.index_members = DiscoveryIndex::MEMBER_CLASSES.each_value.flat_map(&:keys)

        # The findings of a registry over `members`, empty when it holds: a member no part names, a part naming a
        # member that does not exist, an unknown validator or comparable, a `carried`/`external` part with no `by:`,
        # and a `carried` part with no input.
        def self.findings(members: index_members, parts: PARTS)
          named = parts.flat_map(&:fills)
          findings = (members - named).map { |member| "#{member}: no world part names it" }
          findings.concat((named - members).uniq.map { |member| "#{member}: named by a part, not a member" })
          parts.each { |part| findings.concat(part_findings(part)) }
          findings
        end

        def self.part_findings(part)
          findings = []
          findings << "#{part.name}: unknown validator #{part.validator}" unless VALIDATORS.key?(part.validator)
          findings << "#{part.name}: unknown comparable #{part.comparable}" unless
            %i[exact unordered].include?(part.comparable)
          return findings unless INPUT_CHECKED.include?(part.validator)

          findings << "#{part.name}: a #{part.validator} part names no validator (by:)" if part.by.nil?
          findings << "#{part.name}: a carried part lists no input" if part.validator == :carried && part.inputs.empty?
          findings
        end
        private_class_method :part_findings
      end
    end
  end
end
