# frozen_string_literal: true

require_relative "../../../reflection"
require_relative "../../../typing_state"
require_relative "../../external_ancestor_resolution"

module Rigor
  module Inference
    module MethodDispatcher
      module RbsDispatch
        # ADR-116 WD14 (#3487, slice M1) — where the RBS tier finds the declaration a call resolves to:
        # {.lookup_method} (the class's own declaration, then the include, allow-listed ancestor, extend and
        # core/stdlib-ancestor bridges, each behind its shadow guards), {.def_declaration} (the declaration a
        # `def` binds its parameters from) and {.rbs_instance_ancestor_names}. It holds the three lookup memos
        # and names nothing of {RbsDispatch}.
        # rubocop:disable-next Metrics/ModuleLength
        module MethodLookup
          # ADR-43 — ancestor classes whose RBS is authoritative and COMPLETE, so a call a subclass makes
          # that the ancestor's RBS does not declare is a genuine mistake rather than a gap. Membership
          # unlocks inherited-method resolution (and thus `call.undefined-method`) for Ruby-source
          # subclasses of these classes; every other RBS ancestor stays on the Dynamic fallback. Seeded with
          # the plugin contract base — this repo owns both the class and `sig/rigor/plugin/base.rbs`, and
          # the `lib` self-check keeps them in lock-step. NOT a place for third-party/core classes whose
          # objects answer to methods their RBS omits (`ActionController::Base`, `Hash`, …).
          ALLOWED_RBS_COMPLETE_ANCESTORS = ["Rigor::Plugin::Base"].freeze

          # #2681 — the owners whose members every class answers to. A name only they declare is not part of an
          # allow-listed ancestor's contract, so a `def` of it never walks for the declaration it overrides.
          OBJECT_SURFACE_OWNERS = %w[BasicObject Object Kernel Module Class].freeze

          # Per-thread memo, keyed by environment: the Set of the names an allow-listed ancestor's RBS declarations
          # declare outside {OBJECT_SURFACE_OWNERS}. It keeps {.def_declaration} off the ancestor walk for any other
          # `def`.
          #
          # ADR-129 WD1 — a run-scoped Memo: the names are a pure function of the environment the entry is keyed on.
          RBS_COMPLETE_MEMBER_NAMES = TypingState.memo(
            :rbs_complete_member_names,
            run_scoped: true, audit: "rbs complete member names",
            reason: "a WeakKeyMap keyed on the environment; the names are read from its loader " \
                    "and plugin registry alone"
          )
          private_constant :RBS_COMPLETE_MEMBER_NAMES

          # rubocop:disable-next Metrics/ClassLength
          class << self
            # The RBS declaration a `def method_name` on `class_name` (`kind` side) binds its parameters from
            # (`MethodParameterBinder`): the class's own, or nil.
            #
            # #2681 — when `class_name` is a Ruby-source class with no RBS, the declaration the `def` overrides on an
            # ADR-43 allow-listed ancestor, as an empty RBS declaration of the class would inherit it. Nil whenever the
            # call bridge would decline for a reason other than `class_name`'s own definition (no scope, no allow-listed
            # ancestor, a nearer definer between them), and for a declaration one of {OBJECT_SURFACE_OWNERS} makes:
            # `Kernel#load` is every class's, not that ancestor's contract. `initialize` is never bridged: a constructor
            # does not override its superclass's contract, and a subclass routinely takes different arguments.
            def def_declaration(environment, class_name, kind, method_name, scope)
              direct = lookup_method_on(environment, class_name, kind, method_name)
              return direct if direct
              return nil if environment.nil? || scope.nil? || method_name == :initialize
              return nil unless rbs_complete_member_name?(environment, method_name)

              ancestor = allowed_rbs_complete_ancestor(environment, class_name, kind, method_name, scope,
                                                       overriding: true)
              overridden = ancestor && lookup_method_on(environment, ancestor, kind, method_name)
              overridden unless overridden.nil? || object_surface?(overridden)
            end

            def rbs_instance_ancestor_names(name, environment)
              return [] if environment.nil? || !Rigor::Reflection.rbs_class_known?(name, environment: environment)

              definition = Rigor::Reflection.instance_definition(name, environment: environment)
              return [] if definition.nil?

              definition.ancestors.ancestors.map { |ancestor| ancestor.name.to_s.delete_prefix("::") }
            end

            def lookup_method(environment, class_name, kind, method_name, scope = nil, call_node: nil)
              direct = lookup_method_on(environment, class_name, kind, method_name)
              return direct if direct

              # Issue #1173 — the include-edge sibling of the superclass bridges below: a discovered
              # class's `include M` where M is RBS-known resolves M's declaration here. It runs BEFORE
              # them because an include edge precedes the superclass edge in the MRO (`Sub < Hash` with
              # `include M` chains `Sub → M → Hash`): when both a nearer mixin and a bridged ancestor
              # declare the name, the mixin is the method that runs. See {#included_module_method}.
              included = included_module_method(environment, class_name, kind, method_name, scope)
              return included if included

              # ADR-43 — scoped inherited-method resolution. The direct lookup misses when `class_name` is a
              # Ruby-source subclass absent from RBS (so no ancestor walk runs). If its discovered
              # superclass chain reaches an allow-listed RBS-complete ancestor, resolve the method there so
              # inherited contract calls (`self.manifest` on a plugin) resolve and the normal call rules
              # apply. Bounded to the allow-list, so open hierarchies stay on the Dynamic fallback (no false
              # positive on `< ActionController::Base`).
              ancestor = allowed_rbs_complete_ancestor(environment, class_name, kind, method_name, scope)
              return lookup_method_on(environment, ancestor, kind, method_name) if ancestor

              # `extend M` in a class/module body lifts M's INSTANCE surface onto the extending object's
              # singleton — `class F; extend T::Sig; sig { ... }; end` resolves `sig` through
              # `T::Sig#sig`. Same contract as the superclass bridge: only allow-listed (manifest
              # `rbs_complete_extends:`) modules qualify, so open hierarchies stay on Dynamic.
              if kind == :singleton
                mod = allowed_rbs_complete_extended_module(environment, class_name, method_name, scope,
                                                           call_node)
                return lookup_method_on(environment, mod, :instance, method_name) if mod
              end

              # Issue #527 slice 1 — the same shape, one RBS ancestry wider: a Ruby-source subclass of a
              # CORE or STDLIB class (`class SubHash < Hash`, `< StandardError`, `< ::StringScanner`)
              # resolves its inherited calls there. Injected HERE rather than as a new tier because
              # `dispatch_one` keys `self`, `instance`, the type-variable map and `SelfSubstitute` on the
              # RECEIVER's class name, so changing only the lookup gets the correct binding for free.
              core_stdlib_ancestor_method(environment, class_name, kind, method_name, scope)
            end

            private

            def object_surface?(method_definition)
              OBJECT_SURFACE_OWNERS.include?(method_definition.defined_in.to_s.delete_prefix("::"))
            end

            # Whether some allow-listed ancestor's RBS declarations declare `method_name` outside
            # {OBJECT_SURFACE_OWNERS}: the one-probe gate that leaves a `def` no ancestor declares, the common case
            # in a project with no plugin class, on the cost it had before #2681. Read from the declarations, so a
            # gem signature that fails to build reports nothing more than it did.
            def rbs_complete_member_name?(environment, method_name)
              rbs_complete_member_names(environment).include?(method_name)
            end

            def rbs_complete_member_names(environment)
              return collect_rbs_complete_member_names(environment) if MemoAudit.enabled? && MemoAudit.suspended?

              table = TypingState.current.weak_key_map(RBS_COMPLETE_MEMBER_NAMES)
              names = table[environment]
              if names.nil?
                return table[environment] = MemoAudit.key_audit("rbs complete member names") do
                  collect_rbs_complete_member_names(environment)
                end
              end

              MemoAudit.check("rbs complete member names", names, :environment) do
                collect_rbs_complete_member_names(environment)
              end
            end

            def collect_rbs_complete_member_names(environment)
              loader = environment.rbs_loader
              # An RBS-blind environment declares nothing, so no override takes an ancestor's parameters.
              return Set.new.freeze if loader.nil?

              ancestors = ALLOWED_RBS_COMPLETE_ANCESTORS + (environment.plugin_registry&.rbs_complete_ancestors || [])
              ancestors.each_with_object(Set.new) do |ancestor, names|
                names.merge(loader.declared_method_names(ancestor, skip: OBJECT_SURFACE_OWNERS))
              end.freeze
            end

            def lookup_method_on(environment, class_name, kind, method_name)
              case kind
              when :instance
                Rigor::Reflection.instance_method_definition(class_name, method_name, environment: environment)
              when :singleton
                Rigor::Reflection.singleton_method_definition(class_name, method_name, environment: environment)
              end
            end

            # The first allow-listed, RBS-complete ancestor reachable from `class_name` through
            # `scope.discovered_superclasses`, or nil. Returns nil when no scope is threaded, when
            # `class_name` is itself RBS-known (the direct lookup already had authority), or when the
            # discovered chain reaches no allow-listed class. The walk carries a visited set so a malformed
            # cyclic `A < B < A` source cannot loop.
            #
            # ADR-43 WD4 — the allow-list's manifest-declared half: a loaded plugin may name its own
            # contract classes in `rbs_complete_ancestors:` (e.g. rigor-graphql's `GraphQL::Schema::Object`),
            # extending the engine's hard-coded seed without editing this constant.
            #
            # #2681 — `overriding: true` asks for the declaration a `def` on `class_name` overrides (its parameter
            # binding), so `class_name`'s own definition of the name is set aside; every nearer ancestor still shadows.
            def allowed_rbs_complete_ancestor(environment, class_name, kind, method_name, scope, overriding: false)
              return nil if scope.nil?
              return nil if Rigor::Reflection.rbs_class_known?(class_name, environment: environment)

              # A project `def` on the receiver class or on a nearer source ancestor shadows the
              # bridged declaration. RBS dispatch runs before the discovered-method tier, so without
              # this guard the bridge would resolve e.g. `field` on `GraphQL::Schema::Object` while
              # the runtime actually calls a user `def self.field` on an intermediate `BaseObject` —
              # a wrong return type and a false `undefined-method`/arity reading downstream.
              return nil if !overriding && scope.discovered_method?(class_name, method_name, kind)

              registry = environment&.plugin_registry
              each_source_ancestor_candidate(scope, class_name) do |candidate|
                # #2681 — the engine seed's own source (`lib/rigor/plugin/base.rb`, which this repository's plugin
                # check discovers) is the implementation its RBS describes, not a nearer definer. A project `def` on
                # a manifest-declared ancestor is a reopen (`class Grape::API; def self.desc`), which Ruby calls
                # instead of the declaration, so it still shadows.
                seed = ALLOWED_RBS_COMPLETE_ANCESTORS.include?(candidate)
                return nil if !seed && scope.discovered_method?(candidate, method_name, kind)
                next unless seed || registry&.rbs_complete_ancestor?(candidate)

                return nil if shadowed_in_ruby_order?(scope, class_name, kind, method_name, candidate,
                                                      overriding: overriding)

                return candidate
              end
              nil
            end

            # Issue #1572 — the walk above is breadth-first, so it reaches the superclass before a module an included
            # module includes, which Ruby's order puts ahead of it (`class P < Rigor::Plugin::Base; include A` with `A`
            # including `M` calls `M#prepare`, not `Base#prepare`), and it passes over RBS-known modules. True when the
            # bridged `ancestor` is not what Ruby calls: on `class_name`'s {Scope::ResolutionChain} in Ruby's order, a
            # project entry ahead of it records the name ({#project_records_name?}), an external entry ahead of it is a
            # module RBS knows and declares the name in, or the chain does not hold it. An RBS-unknown external ahead is
            # passed over, as the breadth-first walk always did. An unsettled chain withholds too: a mixin edge the
            # tables cannot place (a receiver-form `Demo.include(M)` after the body, an edge in a conditional, a block
            # or a hook) may put a definer ahead of the ancestor.
            # With `overriding`, `class_name`'s own entry is the overriding `def` itself and does not shadow.
            def shadowed_in_ruby_order?(scope, class_name, kind, method_name, ancestor, overriding: false)
              chain = Scope::ResolutionChain.for(scope, class_name.to_s, kind, :methods)
              return true if chain.unsettled?

              entries = chain.entries
              stop = entries.index do |entry|
                entry.external? ? entry.candidates.include?(ancestor) : entry.name == ancestor
              end
              return true if stop.nil?

              entries.first(stop).any? do |entry|
                next false if overriding && !entry.external? && entry.name == class_name.to_s

                if entry.external?
                  rbs_declares_ahead?(scope, entry, method_name)
                else
                  project_records_name?(scope, entry.name, method_name, entry.side)
                end
              end
            end

            # Whether the project entry `owner` holds the name on `kind`'s side. `discovered_methods` carries the
            # `attr_*` and `define_method` rows project-wide, but at dispatch it has no row for a `def` in a module
            # declared in another file, so a `def` is also asked of the project-wide def tables. ADR-46:
            # `user_def_for` / `singleton_def_for` file the method edge, positive or negative, so a file that adds or
            # removes the `def` on an entry ahead of the ancestor re-checks the call.
            def project_records_name?(scope, owner, method_name, kind)
              return true if scope.discovered_method?(owner, method_name, kind)

              return !scope.singleton_def_for(owner, method_name).nil? if kind == :singleton

              !scope.user_def_for(owner, method_name).nil?
            end

            def rbs_declares_ahead?(scope, entry, method_name)
              entry.candidates.any? { |candidate| Rigor::Reflection.rbs_class_known?(candidate, scope: scope) } &&
                !Scope::ResolutionChain::Relevance.external_lacks_on?(scope, entry.candidates, entry.side, method_name)
            end

            # Issue #527 slice 1 — the RBS instance definition a Ruby-source class inherits from a CORE or
            # STDLIB ancestor, or nil. `Oj::EasyHash < Hash` answering `Dynamic[top]` to `has_key?` while
            # `{}.has_key?` folds was the largest single opacity family in the 2026-09-01 corpus sweep.
            #
            # Why this is not ADR-43's rejected alternative A. That ADR declined blanket inherited
            # resolution because firing `call.undefined-method` against a PARTIAL gem RBS "would frighten
            # working code". Two things narrow it here. The ancestry is core / stdlib, whose RBS is the
            # method set every negative rule already trusts for a direct receiver of it. And the negative
            # rules do not reach these receivers anyway: `undefined_method_diagnostic` and
            # `WrongArity.arity_envelope_for` gate on `Reflection.rbs_class_known?` of the RECEIVER, which a
            # Ruby-source subclass never is. So the risk this arm carries is not a new firing but a
            # WRONG PRECISE TYPE propagating one hop — which is what the declines below are about.
            #
            # The declines, in order of what they protect:
            #
            # * `class_name` itself RBS-known — the direct lookup already had authority.
            # * an ADR-26 plugin-declared open receiver, whose surface is larger than its declarations.
            # * the subclass or a nearer SOURCE ancestor declares the name (ADR-110): the runtime calls
            #   the project's `def`, and resolving the inherited declaration would answer about a method
            #   that never runs. Asked of both discovery tables, because neither sees the whole of what a
            #   `def` / `attr_*` / `define_method` / `alias` contributes, and both suppress on budget
            #   exhaustion rather than answering "not declared" from an unfinished walk.
            # * the walked ancestor, or the class the declaration is actually written on, is not core /
            #   stdlib. That is what keeps `class MyController < ActionController::Base` on `Dynamic[top]`
            #   (no RBS at all), and a subclass of an RBS-shipping GEM there too — slice 3's question.
            # * an ADR-17 `pre_eval:` patch declares the name on the receiver or on any ancestor of the
            #   owner: the project has replaced the very method whose declaration this would adopt.
            #
            # Type variables are NOT inferred: a `Nominal[SubHash]` receiver carries no type arguments, so
            # `build_type_vars` yields the empty map and `Hash[K, V]`'s free variables degrade to
            # `Dynamic[top]` per the translator's contract. `SubHash#keys` is `Array[Dynamic[top]]`, which
            # is exactly what a raw `Hash` receiver already answers — honest rather than a loss.
            def core_stdlib_ancestor_method(environment, class_name, kind, method_name, scope)
              return nil if scope.nil? || kind != :instance
              return nil if environment.nil?

              if MemoAudit.enabled? && MemoAudit.suspended?
                return compute_core_stdlib_ancestor_method(environment, class_name, method_name, scope)
              end

              memo = core_stdlib_memo(environment, scope)
              key = [class_name.to_s, method_name.to_sym]
              if memo.key?(key)
                return MemoAudit.check("core stdlib ancestor dispatch", memo[key], key[0], key[1]) do
                  compute_core_stdlib_ancestor_method(environment, class_name, method_name, scope)
                end
              end

              store_unless_recorded(memo, key) do
                MemoAudit.key_audit("core stdlib ancestor dispatch") do
                  compute_core_stdlib_ancestor_method(environment, class_name, method_name, scope)
                end
              end
            end

            # Issue #1173 — the include-edge sibling of {#core_stdlib_ancestor_method}: a discovered
            # class's `include M` where M is RBS-known (a project `sig/`, bundled core / stdlib, or a
            # shipped gem signature) resolves M's declaration here. Ruby inserts an included module into
            # the ancestor chain outright, so adopting its declaration is the dispatch the runtime
            # performs — unlike the superclass arm there is no "which classes may be read as complete"
            # question, only the usual shadow guards: a project `def` on the receiver or a nearer
            # ancestor, an outside-the-body `include` / `class_eval` mark (#992), or an ADR-17 `pre_eval:`
            # patch each mean the declaration found is not the method that runs.
            #
            # The walk reuses {ExternalAncestorResolution} with `mixins: true` — an include edge precedes
            # the superclass edge at each BFS node, matching the MRO — and the answer is adopted ONLY
            # when the resolved owner is an RBS module (`environment.rbs_module?`). A superclass-owned
            # answer keeps declining: a non-core ancestor class is the gap #527's superclass slice
            # deferred, and the walk's ordering already gave every include edge its chance first.
            #
            # `kind` is `:instance` only: an `include`d module's `def self.x` is not callable on the
            # includer (the singleton side is a separate #527 item). `self` needs no help here —
            # `dispatch_one` keys `self` / `instance` on the RECEIVER's class name, so a `-> self`
            # module method answers the includer, matching CRuby.
            def included_module_method(environment, class_name, kind, method_name, scope)
              return nil if scope.nil? || kind != :instance
              return nil if environment.nil?

              if MemoAudit.enabled? && MemoAudit.suspended?
                return compute_included_module_method(environment, class_name, method_name,
                                                      scope)
              end

              memo = mixin_ancestor_memo(environment, scope)
              key = [class_name.to_s, method_name.to_sym]
              if memo.key?(key)
                return MemoAudit.check("mixin ancestor dispatch", memo[key], key[0], key[1]) do
                  compute_included_module_method(environment, class_name, method_name, scope)
                end
              end

              store_unless_recorded(memo, key) do
                MemoAudit.key_audit("mixin ancestor dispatch") do
                  compute_included_module_method(environment, class_name, method_name, scope)
                end
              end
            end

            # The declines are conjunctive and ordered as {compute_core_stdlib_ancestor_method}'s are:
            # the two walks that read the project's tables run LAST, only once an RBS declaration is
            # actually in hand, because they read `Scope#superclass_of` / `#includes_of` and would file a
            # file-granular ancestry edge for every call site otherwise.
            def compute_included_module_method(environment, class_name, method_name, scope)
              return nil if Rigor::Reflection.rbs_class_known?(class_name, environment: environment)
              return nil if environment.plugin_registry&.open_receiver?(class_name)

              definition, owner = Inference::ExternalAncestorResolution.resolve(
                class_name, method_name, :instance,
                scope: scope, environment: environment, record_dependencies: false, mixins: true
              )
              return nil if definition.nil?
              return nil unless environment.rbs_module?(owner)
              return nil if returns_the_walked_ancestry?(definition, owner, environment)
              return nil if dynamic_surface_through_ancestors?(scope, class_name)
              return nil if project_patched_through_ancestors?(environment, scope, class_name, owner, method_name)
              return nil if source_declares_through_ancestors?(scope, class_name, method_name)

              definition
            end

            # The same one-slot memo shape as {#core_stdlib_memo}; see there for why it is one slot keyed
            # on the discovery index's identity, and what a recording run may store in it.
            #
            # ADR-129 WD1 — a run-scoped Memo, keyed as {#ancestor_memo_slot} says.
            MIXIN_ANCESTOR_MEMO = TypingState.memo(
              :mixin_ancestor_dispatch,
              run_scoped: true, audit: "mixin ancestor dispatch",
              reason: "one slot keyed on the identities of the discovery index and environment, and " \
                      "on whether the thread is recording; the answers read nothing else"
            )
            private_constant :MIXIN_ANCESTOR_MEMO

            def mixin_ancestor_memo(environment, scope)
              ancestor_memo_slot(MIXIN_ANCESTOR_MEMO, environment, scope)
            end

            # The declines are conjunctive, so their ORDER is free — and it is chosen so the two that walk
            # the project's tables run LAST, only once a core / stdlib declaration is actually in hand.
            # Every unresolved call on a Ruby-source receiver reaches here (`Widget.new.price` on a plain
            # project class), and those walks read `Scope#superclass_of` / `#includes_of`, which file an
            # ADR-46 ancestry edge. Running them unconditionally turned every cross-class METHOD call into
            # a file-granular ancestry dependency — coarser than the symbol edge ADR-46 slice 4 files, and
            # pinned against by `dependency_recorder_spec`. Reached at all, the edge is genuine: this
            # answer does depend on the project not declaring the name on that ancestry.
            def compute_core_stdlib_ancestor_method(environment, class_name, method_name, scope)
              return nil if Rigor::Reflection.rbs_class_known?(class_name, environment: environment)
              return nil if environment.plugin_registry&.open_receiver?(class_name)

              definition, owner = Inference::ExternalAncestorResolution.resolve(
                class_name, method_name, :instance,
                scope: scope, environment: environment, record_dependencies: false, mixins: false
              )
              return nil if definition.nil?
              return nil unless core_or_stdlib_owned?(environment, owner, definition)
              return nil if returns_the_walked_ancestry?(definition, owner, environment)
              return nil if dynamic_surface_through_ancestors?(scope, class_name)
              return nil if project_patched_through_ancestors?(environment, scope, class_name, owner, method_name)
              return nil if source_declares_through_ancestors?(scope, class_name, method_name)

              definition
            end

            # The blocker this slice was first written without. CRuby PRESERVES THE SUBCLASS where core /
            # stdlib RBS names the base class: `SubHash#merge` returns a `SubHash`, `SubSet#flatten` a
            # `SubSet`, `SubPathname#basename` a `SubPathname`, `SubDate#+` a `SubDate` — verified against
            # the interpreter. Adopting the declaration answers `Nominal[Hash]`, and because `Hash` IS
            # RBS-known the negative rules then read it as a CLOSED surface: `sub.merge({}).own_method`
            # drew an `error`-severity `call.undefined-method` on working code. That is ADR-5's failure
            # exactly, one hop downstream — the propagation this slice's own boundary section names.
            #
            # RBS cannot distinguish the two families. `String#upcase: () -> String` really does return a
            # plain `String` for a `String` subclass (Ruby 3.0 changed that), while `Hash#merge: () ->
            # Hash[K, V]` really does return the subclass, and the two declarations are the same shape.
            # So the answer is DECLINE, which is master's `Dynamic[top]` and therefore provably cannot
            # regress a corpus target — rather than substituting the receiver as if the declaration read
            # `-> self`. That substitution would be right for `merge` and wrong for `upcase`, and its
            # wrongness is not purely a false negative: a `Nominal[SubStr]` that is really a `String`
            # narrows `is_a?` guards and can reach `clause.unreachable` on a branch the runtime takes.
            #
            # `-> self` and `-> instance` returns are NOT affected and keep their precision: those already
            # resolve against the receiver (`SubHash#clear` → `SubHash`, `SubStr#force_encoding` →
            # `SubStr`, `MyError#exception` → `MyError`), which is what CRuby does.
            #
            # The test looks for the owner ANYWHERE in the return type, type arguments included. A first
            # draft unwrapped only the top level, unions and optionals, on the reasoning that a class named
            # inside `Array[...]` describes the elements rather than the returned object — true, and beside
            # the point, because the ELEMENTS are subclass instances too. `Pathname#children: () ->
            # Array[Pathname]` hands back an array of `SubPath`s (likewise `entries`, `each_child`,
            # `ascend`, `descend`, `find`; only `glob` yields a plain `Pathname`), so
            # `sub.children.first.own_method` fired the same `call.undefined-method` one level down.
            # `Date#step`, `Date#upto` and `Set#classify` are the same family and escaped only by the shape
            # of their declarations.
            #
            # The cost of the deeper walk is in the direction WD7 already accepts: `SubStr#chars` →
            # `Array[String]` now declines although CRuby really does yield plain `String`s. `keys`,
            # `to_a` and `classify` are unaffected, their arguments being type variables or `self`.
            #
            # An `Alias` that expands to the owner is not followed; that is a known gap in the FN direction.
            def returns_the_walked_ancestry?(definition, owner, environment)
              names = [owner.to_s.delete_prefix("::"), *rbs_instance_ancestor_names(owner, environment)].to_set
              method_types = definition.respond_to?(:method_types) ? definition.method_types : nil
              return false if method_types.nil?

              method_types.any? do |method_type|
                return_type = method_type.type.respond_to?(:return_type) ? method_type.type.return_type : nil
                mentions_class?(return_type, names)
              end
            rescue StandardError
              # A signature whose return type cannot be read is a gap, and a gap declines.
              true
            end

            # Whether any of `names` appears as a class instance anywhere in `type`, descending through
            # every child an RBS type exposes — union members, the inside of an optional, and type
            # ARGUMENTS. See {returns_the_walked_ancestry?}.
            def mentions_class?(type, names, depth = 0)
              return false if type.nil? || depth > RETURN_TYPE_UNWRAP_DEPTH
              return true if own_class_name_matches?(type, names)
              return false unless type.respond_to?(:each_type)

              type.each_type.any? { |child| mentions_class?(child, names, depth + 1) }
            end

            def own_class_name_matches?(type, names)
              type.is_a?(::RBS::Types::ClassInstance) && names.include?(type.name.to_s.delete_prefix("::"))
            end

            # A guard against a pathological or cyclic signature, not a semantic limit: real return types
            # nest a level or two (`Array[Pathname]`, `Hash[Symbol, Array[String]]`).
            RETURN_TYPE_UNWRAP_DEPTH = 8
            private_constant :RETURN_TYPE_UNWRAP_DEPTH

            # Issue #992's surface mark: a `Klass.include(M)` / `.prepend(M)` / `class_eval` written
            # OUTSIDE the class body, which `ScopeIndexer` records as `ENVELOPE_DYNAMIC_MARK` because it
            # can add members the in-body walks never see. `class Extended < Hash; end` followed by
            # `Extended.include(Ext)` where `Ext#empty?` returns `42` must not adopt `Hash#empty?`. Asked
            # of the receiver and of every SOURCE ancestor between it and the owner, because a mark on an
            # intermediate reaches the receiver just as well.
            def dynamic_surface_through_ancestors?(scope, class_name)
              return true if dynamic_surface?(scope, class_name)

              each_source_ancestor_candidate(scope, class_name) do |candidate|
                return true if dynamic_surface?(scope, candidate)
              end
              false
            end

            def dynamic_surface?(scope, class_name)
              Scope::DiscoveryIndex.rewritten_surface?(scope.parameter_envelopes_of(class_name))
            end

            # ADR-110's precedence, asked of both tables the project's own members land in. Either one
            # answering true is a decline; both suppress (answer true) when their shared
            # `Scope::ANCESTOR_WALK_LIMIT` budget runs out, and record a `BudgetTrace` hit there.
            def source_declares_through_ancestors?(scope, class_name, method_name)
              return true if scope.discovered_method_through_ancestors?(class_name, method_name, :instance)

              !scope.user_def_through_ancestors(class_name, method_name).first.nil?
            end

            # Both ends of the declaration have to be core / stdlib: the ancestor the walk asked (`Hash`,
            # `StringScanner`) and the class the declaration is written on (`Exception` for
            # `StandardError#message`, `Comparable` for a `clamp`). Either being a gem's or the project's
            # own RBS is slice 3's question, not this one's.
            def core_or_stdlib_owned?(environment, owner, definition)
              loader = environment.rbs_loader
              return false if loader.nil? || !loader.respond_to?(:core_or_stdlib_class?)
              return false unless loader.core_or_stdlib_class?(owner)

              declared_on = definition.respond_to?(:defined_in) ? definition.defined_in : nil
              return false if declared_on.nil?

              loader.core_or_stdlib_class?(declared_on.to_s)
            end

            # ADR-17 — a `pre_eval:` file that reopens the receiver, any SOURCE ancestor between it and the
            # owner, or any RBS ancestor of the owner, and redefines the name. The declaration this arm
            # would adopt is then not the method that runs. The source chain is the half the first draft
            # missed: `class Middle < Hash; end; class Leaf < Middle; end` with a `pre_eval:`
            # `class Middle; def key?(k) = 42; end` answered `bool` for a call that returns `42`.
            def project_patched_through_ancestors?(environment, scope, class_name, owner, method_name)
              patched = environment.project_patched_methods
              return false if patched.nil? || patched.empty?

              owners = [class_name.to_s.delete_prefix("::"), *rbs_instance_ancestor_names(owner, environment)]
              each_source_ancestor_candidate(scope, class_name) { |candidate| owners << candidate }
              owners.any? do |name|
                !patched.lookup(class_name: name, method_name: method_name, kind: :instance).nil?
              end
            end

            # Memo for the whole decision. Every call site of a class asks the same `(class, method)`
            # question, and the answer is a pure function of the frozen discovery index and the
            # environment, so it is cacheable on their identity. A run that is RECORDING ADR-46
            # dependency edges stores only the answers whose computation recorded nothing
            # ({#store_unless_recorded}): the shadow probes above read the project's method tables, and
            # serving an answer that read them from the memo would swallow those edges for every later
            # caller.
            #
            # ONE slot, replaced rather than accumulated — see {ExternalAncestorResolution}'s twin for
            # the measurement. A `Scope` hands each analysed file its own discovery index, so an
            # identity-keyed store would pin every file's index, and every RBS definition resolved
            # against it, for the length of the run.
            #
            # ADR-129 WD1 — a run-scoped Memo, keyed as {#ancestor_memo_slot} says.
            CORE_STDLIB_ANCESTOR_MEMO = TypingState.memo(
              :core_stdlib_ancestor_dispatch,
              run_scoped: true, audit: "core stdlib ancestor dispatch",
              reason: "one slot keyed on the identities of the discovery index and environment, and " \
                      "on whether the thread is recording; the answers read nothing else"
            )
            private_constant :CORE_STDLIB_ANCESTOR_MEMO

            def core_stdlib_memo(environment, scope)
              ancestor_memo_slot(CORE_STDLIB_ANCESTOR_MEMO, environment, scope)
            end

            # The slot behind both memos. Whether this thread is recording is part of its key, so a slot
            # filled with every answer is never read by a recording caller, which may only reuse the
            # answers {#store_unless_recorded} lets through.
            def ancestor_memo_slot(memo_slot, environment, scope)
              discovery = scope.discovery
              recording = Rigor::Analysis::DependencyRecorder.recording?
              state = TypingState.current
              slot = state[memo_slot]
              unless slot && slot[0].equal?(discovery) && slot[1].equal?(environment) && slot[2] == recording
                slot = [discovery, environment, recording, {}]
                state[memo_slot] = slot
              end
              slot[3]
            end

            # Computes an answer, stores it under `key` when it may be served again, and returns it.
            # Outside recording every answer is stored. Under ADR-46 recording the block runs in an
            # ADR-84 WD2 capture window, which sees every edge the block files for the current consumer
            # (the reads it withholds are not among them) and every plugin boundary row read meanwhile
            # (ADR-134 WD6). An answer whose window stayed empty is stored:
            # computing it again would read the same frozen tables and file nothing again, so serving it
            # from the memo records exactly what recomputing does. That is most of them, since both
            # computations withhold their ancestry walk and return before any recorded probe unless an
            # RBS declaration answered. Any other answer is recomputed on every call, which files its
            # edges each time, as a recording run always did.
            def store_unless_recorded(memo, key, &)
              return memo[key] = yield unless Rigor::Analysis::DependencyRecorder.recording?

              answer, read_set = Rigor::Analysis::DependencyRecorder.capture(&)
              memo[key] = answer if read_set.equal?(Rigor::Analysis::DependencyRecorder::EMPTY_READ_SET)
              answer
            end

            # BFS over the scope's as-written ancestry tables — include edges first, then the
            # superclass, matching the MRO — yielding every ancestor-name candidate. The tables store
            # names AS WRITTEN — `"::API::Base"`, bare `"Base"` — so each hop resolves through the
            # nesting-aware `ancestor_name_candidates` rather than a raw lookup. Deliberately
            # NOT `external_ancestor_name_candidates`: that walk records `ancestry_sources` edges via
            # `record_class_dependency`, which would mislabel a dispatch lookup as an ancestry edge.
            #
            # Issue #1173 — the walk follows include edges too, because a shadow guard that reads only
            # the superclass chain misses the nearer half of the ancestry: `class C < Base; include M;
            # end` chains `C → M → Base`, and a `def`, an outside-the-body mark, or a `pre_eval:` patch
            # on a source `M` all outrank `Base`'s declaration. A candidate that names a project class /
            # module continues the walk ({Scope#known_user_class?} — a module that defines nothing and
            # mixes nothing in still gates what the arm may adopt); an RBS-known or unresolved one is
            # yielded for the caller's guards but its ancestry is the RBS side's business. The include
            # table is read RAW (`scope.discovered_includes`), the same reason the superclass table is:
            # `Scope#includes_of` files `record_class_dependency` on every read — a miss included —
            # and this walk runs for every unresolved call on a project class (`Widget.new`), so the
            # reader would turn each one into an ancestry edge ADR-46 slice 4 keeps at symbol
            # granularity (`dependency_recorder_spec`).
            def each_source_ancestor_candidate(scope, class_name)
              supers = scope.discovered_superclasses
              includes = scope.discovered_includes
              queue = [class_name.to_s]
              seen = {}
              until queue.empty?
                current = queue.shift
                next if current.nil? || seen[current]

                seen[current] = true
                ((includes[current] || []) + [supers[current]].compact).each do |raw|
                  scope.ancestor_name_candidates(current, raw).each do |candidate|
                    yield candidate
                    queue << candidate if scope.known_user_class?(candidate)
                  end
                end
              end
            end

            # The extend-edge twin of `allowed_rbs_complete_ancestor` (manifest `rbs_complete_extends:`).
            # `extend M` lifts M's INSTANCE surface onto the extending class object's singleton, so a
            # singleton call on a Ruby-source class can resolve through a module the class — or one of
            # its discovered superclasses — extends. Returns the first resolved candidate name that a
            # loaded plugin allow-lists, or nil. Same guards as the superclass bridge, minus the
            # RBS-known receiver exit: the direct lookup has already missed by the time this runs, and
            # a class that is BOTH source-defined and RBS-known (`class F` in `sig/` plus `extend T::Sig`
            # in the body) still carries the source edge — the runtime ancestry contains the module
            # either way, so withholding the bridge would leave a real `sig` opaque. A nearer source
            # `def self.x` still shadows any bridged module method.
            def allowed_rbs_complete_extended_module(environment, class_name, method_name, scope,
                                                     call_node = nil)
              return nil if scope.nil?

              registry = environment&.plugin_registry
              return nil if registry.nil?

              supers = scope.discovered_superclasses
              extends = scope.discovered_extends
              queue = [class_name.to_s]
              seen = {}
              until queue.empty?
                current = queue.shift
                next if current.nil? || seen[current]

                seen[current] = true
                # The class's own `def self.x` sits ahead of every `extend` — once it has run.
                # `singleton_def_shadows_call?` orders the def against the call site, so a `def self.sig`
                # written AFTER this `sig {}` does not suppress the bridge.
                # ADR-119: shadowing already withholds the bridge, so a possible def withholds too.
                return nil if scope.singleton_def_shadows_call?(current, method_name, call_node)

                resolved = rbs_complete_extended_module_for(current, extends, environment, scope,
                                                            registry, method_name, call_node)
                return nil if resolved.equal?(EXTEND_OWNER_STOP)
                return resolved if resolved

                raw = supers[current]
                scope.ancestor_name_candidates(current, raw).each { |c| queue << c } if raw
              end
              nil
            end

            # One walk hop of `allowed_rbs_complete_extended_module`. Each `extend` edge binds to the
            # first resolution candidate that exists at runtime. If that owner DEFINES `method_name`:
            # an allow-listed RBS module is the answer; a project class or a non-allow-listed RBS name
            # owns the call, so the hop returns {EXTEND_OWNER_STOP} and the outer walk must not search
            # later extends or superclasses (a nested `Outer::CustomSig` would otherwise fall through
            # to `T::Sig` and type the call as `nil`). An owner that does not define the method yields
            # to the next extended module — Ruby's singleton ancestry searches every extend in turn.
            def rbs_complete_extended_module_for(current, extends, environment, scope, registry,
                                                 method_name, call_node)
              each_extended_module_name(current, extends, environment) do |mod_name|
                owner = scope.ancestor_name_candidates(current, mod_name).find do |candidate|
                  scope.known_user_class?(candidate) ||
                    Rigor::Reflection.rbs_class_known?(candidate, environment: environment)
                end
                next if owner.nil?
                next unless extend_owner_defines?(owner, method_name, call_node, scope, environment)

                project_owned = scope.known_user_class?(owner)
                return owner if !project_owned && registry.rbs_complete_extends?(owner)

                return EXTEND_OWNER_STOP
              end
              nil
            end

            # ADR-119: "defines" here stops the allow-list walk (a withholding answer), so a possible def stays
            # a definer — treating it as absent would let a later extend bridge a call the def may own.
            def extend_owner_defines?(owner, method_name, call_node, scope, environment)
              return true if scope.instance_def_shadows_call?(owner, method_name, call_node)

              !lookup_method_on(environment, owner, :instance, method_name).nil?
            end

            # Sentinel: a nearer `extend` answers `method_name`, so the allow-list must not continue.
            EXTEND_OWNER_STOP = :__rbs_complete_extends_stop__
            private_constant :EXTEND_OWNER_STOP

            # The module names `current` extends, source table first (`discovered_extends`, stored in
            # singleton-ancestor search order — nearest edge first) then the RBS side
            # (`singleton_extended_modules`, already qualified) — an RBS superclass like `T::Struct`
            # declares `extend T::Props::ClassMethods` in signature, and a source subclass inherits it.
            def each_extended_module_name(current, extends, environment, &)
              (extends[current] || []).each(&)
              (environment&.singleton_extended_modules(current) || []).each(&)
            end
          end
        end
      end
    end
  end
end
