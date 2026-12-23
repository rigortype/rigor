# frozen_string_literal: true

require "did_you_mean"
require "digest"
require "json"
require "prism"

require_relative "manifest"
require_relative "node_context"
require_relative "optimistic_return"
require_relative "../analysis/diagnostic"
require_relative "../analysis/parse_error_filter"
require_relative "../analysis/run_disclosure_credit"
require_relative "../cache/engine_source"
require_relative "../cache/plugin_key_entries"
# `producer generation_cap:` defaults to (and validates against) `Cache::Store::UNBOUNDED_GENERATIONS`, and a
# plugin class body can be evaluated before anything else pulled the cache layer in.
require_relative "../cache/store"
require_relative "../source/node_walker"
require_relative "../source/project_parse"
require_relative "../rooted_glob"

module Rigor
  module Plugin
    # Base class every Rigor plugin subclasses. The plugin gem subclasses {Base}, declares its identity
    # through {.manifest}, registers the subclass with {Rigor::Plugin.register}, and overrides {#init} to wire
    # up any state it needs from the injected service container.
    #
    # This class implements all plugin protocol hooks: per-call return-type contributions (`dynamic_return`),
    # narrowing-fact contributions (`narrowing_facts`), AST node rules (`node_rule`), and producer/cache
    # hooks. Cumulative implementation per the ADR-37 / ADR-52 slice chain.
    #
    # Example plugin:
    #
    #   class MyRailsPlugin < Rigor::Plugin::Base
    #     manifest(
    #       id: "rails",
    #       version: "0.1.0",
    #       description: "Rails framework support for Rigor"
    #     )
    #
    #     def init(services)
    #       @reflection = services.reflection
    #       @type = services.type
    #     end
    #   end
    #
    #   Rigor::Plugin.register(MyRailsPlugin)
    class Base # rubocop:disable Metrics/ClassLength
      # Issue #701 — the kind wrapper a `dynamic_return receivers:` entry may carry, spelled as RBS spells a
      # class object and as the `call.undefined-method` message prints one, so an author writes the gate the
      # way the diagnostic they are answering names the receiver. Declared on the class rather than inside
      # `class << self` because both the load-time validator and the per-dispatch gate read it.
      SINGLETON_RECEIVER_PATTERN = /\Asingleton\((.+)\)\z/
      private_constant :SINGLETON_RECEIVER_PATTERN

      class << self
        # Declares the plugin's manifest. Called once at class definition time — the resulting {Manifest} is
        # cached on the class so {Rigor::Plugin::Loader} reads it without constructing the plugin.
        def manifest(**fields)
          if fields.empty?
            raise ArgumentError, "plugin #{self} did not declare a manifest" unless defined?(@manifest) && @manifest

            return @manifest
          end

          @manifest = Manifest.new(**fields)
        end

        # ADR-7 § "Slice 6-A" — DSL declaration of a cached producer. Plugin authors write
        #
        #   class MyPlugin < Rigor::Plugin::Base
        #     manifest(id: "rails", version: "0.1.0")
        #
        #     producer :schema_table do |params|
        #       schema = io_boundary.read_file("db/schema.rb")
        #       parse(schema, params)
        #     end
        #   end
        #
        # The block runs through `instance_exec` so `self` inside the body is the plugin instance —
        # `io_boundary`, `services`, `manifest`, `config` are all in scope. The block receives the call-site
        # `params` Hash as its sole argument; the same params Hash mixes into the cache key per
        # `Cache::Descriptor#cache_key_for`.
        #
        # `serialize:` / `deserialize:` apply to the producer's return VALUE (the cache layer wraps them
        # around the record-and-validate entry pair itself). Default round-trip is `Marshal.dump` /
        # `Marshal.load` per the v0.0.9 callable surface; producers whose return values are not Marshal-clean
        # must supply their own pair.
        #
        # `watch:` (ADR-60 WD3) declares the glob coverage of a discovery-style producer — the files whose
        # addition / removal / edit must invalidate the cached value even when the producer block never read
        # them individually (e.g. it globbed a directory itself). It is either
        #
        # - a static Array of `[roots, pattern, ...]` tuples (`roots` a String or Array of Strings; one or
        #   more glob-pattern suffixes per tuple — the same shape {#glob_descriptor} takes), or
        # - a Proc, run through `instance_exec` on the plugin instance at `cache_for` invocation time (NEVER
        #   at class-definition time — search roots are typically computed in `#init` from config), returning
        #   the same tuple Array.
        #
        # The evaluated tuples become {Cache::Descriptor::GlobEntry} rows in the dependency descriptor
        # recorded after the block runs; `Descriptor#fresh?` re-globs + re-digests on the next run.
        #
        # Producer ids are auto-prefixed `plugin.<manifest.id>.` at the cache layer (slice 6-C) so plugin-side
        # ids cannot collide with built-in producers.
        #
        # `generation_cap:` declares how many generations of this producer's entries survive
        # `Cache::Store#evict!`'s compaction pass. The default —
        # `Cache::Store::UNBOUNDED_GENERATIONS` — suits the usual plugin producer, which keys per file or per
        # discovered unit and keeps many entries live at once; only the size-based LRU pass bounds it. A
        # producer whose entries are WHOLE-PROJECT and content-keyed (each run's inputs produce a fresh key
        # and orphan the previous one) should declare a small positive Integer instead, so the orphans are
        # reclaimed rather than accumulating under the global byte cap.
        def producer(id, watch: nil, serialize: nil, deserialize: nil,
                     generation_cap: Cache::Store::UNBOUNDED_GENERATIONS, &block)
          raise ArgumentError, "Plugin::Base.producer requires a block body" if block.nil?

          validate_producer_watch!(watch)
          validate_producer_generation_cap!(id, generation_cap)
          @producers ||= {}
          @producers[id.to_sym] = {
            block: block, watch: watch, serialize: serialize, deserialize: deserialize,
            generation_cap: generation_cap
          }.freeze
          id.to_sym
        end

        # A bad `generation_cap:` is caught at class-definition time (plugin load) rather than at the first
        # `cache_for` round-trip, so the plugin author sees it before any caching happens.
        def validate_producer_generation_cap!(id, generation_cap)
          return if generation_cap == Cache::Store::UNBOUNDED_GENERATIONS
          return if generation_cap.is_a?(Integer) && generation_cap.positive?

          raise ArgumentError,
                "Plugin::Base.producer #{id.inspect} generation_cap: must be a positive Integer or " \
                "#{Cache::Store::UNBOUNDED_GENERATIONS.inspect}, got #{generation_cap.inspect}"
        end
        private :validate_producer_generation_cap!

        # ADR-60 WD3 — `watch:` is nil (no glob coverage), a static tuple Array, or a Proc evaluated per
        # `cache_for` call.
        def validate_producer_watch!(watch)
          return if watch.nil? || watch.is_a?(Array) || watch.respond_to?(:call)

          raise ArgumentError,
                "Plugin::Base.producer watch: must be nil, an Array of [roots, pattern, ...] tuples, " \
                "or a Proc returning one, got #{watch.inspect}"
        end
        private :validate_producer_watch!

        # Frozen snapshot of the producer table. Inherited producers from a superclass are intentionally NOT
        # surfaced — Plugin::Base subclasses do not chain producers, and the loader instantiates one subclass
        # per registration.
        def producers
          (@producers || {}).dup.freeze
        end

        # ADR-37 slice 1 — declares a node-scoped diagnostic rule. The engine owns a single AST walk per file
        # (see {#node_rule_diagnostics}) and dispatches each node to the rules registered for its type, so a
        # plugin author writes the check, never the traversal:
        #
        #   class MyPlugin < Rigor::Plugin::Base
        #     manifest(id: "demo", version: "0.1.0")
        #
        #     node_rule Prism::CallNode do |node, scope, path|
        #       next [] unless node.name == :transition_to
        #       [diagnostic(node, path: path, message: "…", rule: "x")]
        #     end
        #   end
        #
        # `node_type` is a `Prism::Node` subclass; the rule fires for every node where
        # `node.is_a?(node_type)`. The block runs through `instance_exec` so `self` is the plugin instance —
        # `config`, `services`, `io_boundary`, `diagnostic`, and the cross-plugin `services.fact_store` are
        # all in scope. It receives `(node, scope, path, file_context, context)` — the fourth argument is the
        # value built by {.node_file_context} for a two-pass plugin (`nil` otherwise); the fifth is a
        # {Rigor::Plugin::NodeContext} carrying the node's lexical ancestors (enclosing class / method / block
        # DSL). Trailing arguments may be omitted from the block's parameter list. The block MUST return an
        # Array of `Rigor::Analysis::Diagnostic` (an empty array to fire nothing); the runner stamps
        # `plugin.<id>` provenance.
        #
        # Multiple rules for the same `node_type` are allowed and run in declaration order. This is the
        # {.producer}-style class DSL rather than a manifest field because a rule carries logic that needs the
        # plugin instance, not pure data.
        def node_rule(node_type, &block)
          raise ArgumentError, "Plugin::Base.node_rule requires a block body" if block.nil?
          unless node_type.is_a?(Class) && node_type <= Prism::Node
            raise ArgumentError,
                  "Plugin::Base.node_rule node_type must be a Prism::Node subclass, got #{node_type.inspect}"
          end

          @node_rules ||= []
          @node_rules << { node_type: node_type, block: block }.freeze
          node_type
        end

        # Frozen snapshot of the declared node rules, in declaration order. Not inherited from a superclass —
        # like {.producers}, the loader instantiates one subclass per registration.
        def node_rules
          (@node_rules || []).dup.freeze
        end

        # ADR-37 slice 1c — declares a per-file context builder for a two-pass (collect-then-validate)
        # plugin. The block runs once per analysed file (via `instance_exec`, so the plugin instance is
        # `self`) BEFORE any node rule fires, receives `(root, scope)`, and returns an arbitrary file-local
        # value that is threaded to every {.node_rule} block as its fourth argument:
        #
        #   node_file_context do |root, _scope|
        #     collect_declared_states(root)        # the "collect" pass
        #   end
        #
        #   node_rule Prism::CallNode do |node, _scope, path, states|
        #     next [] unless transition_call?(node)
        #     validate(node, path, states)         # the "validate" pass
        #   end
        #
        # This is what lets a same-file two-pass plugin drop its hand-rolled validate walk: the collect pass
        # computes the closed namespace once (it MUST complete before validation because a reference may
        # precede its declaration), and the engine owns the validate walk. A cross-file collect belongs in
        # `#prepare` + `services.fact_store` instead — a node rule reads the fact directly and needs no
        # per-file context.
        #
        # Only one builder per plugin; a second declaration replaces the first. The block result is `nil`
        # when none is declared.
        def node_file_context(&block)
          raise ArgumentError, "Plugin::Base.node_file_context requires a block body" if block.nil?

          @node_file_context_block = block
        end

        # The declared per-file context builder block, or nil.
        def node_file_context_block
          defined?(@node_file_context_block) ? @node_file_context_block : nil
        end

        # ADR-37 slice 2 / ADR-52 WD2 — declares a per-call-site return-type contribution, gated by receiver
        # class, method name, or both. The narrow successor to the `return_type` slot of the deleted
        # `flow_contribution_for` hook (ADR-52 WD3):
        #
        #   # receiver-gated only:
        #   dynamic_return receivers: ["ActiveRecord::Base"] do |call_node, scope|
        #     # self = plugin instance; return a Rigor::Type or nil
        #   end
        #
        #   # receiver + method gated (preferred for focused rules):
        #   dynamic_return receivers: ["Result"], methods: [:unwrap, :unwrap!] do |call_node, scope|
        #     # fires only for Result#unwrap / Result#unwrap!
        #   end
        #
        #   # method-gated only (ADR-52 WD2 — receiver-independent rules,
        #   # e.g. a unit-dimension DSL whose receiver carrier is a
        #   # refinement, not a nominal class):
        #   dynamic_return methods: [:kilometers, :per_hour, :in_meters] do |call_node, scope|
        #     # fires for any receiver when the method name matches;
        #     # the block reads the receiver's shape itself
        #   end
        #
        # `receivers:` is a non-empty Array of class names; the engine calls the block only when the call's
        # receiver type's class equals or inherits from one of them (via `Environment#class_ordering`) AND
        # is of the kind the entry names. It MAY be omitted — then the rule is receiver-independent and
        # fires on `methods:` alone.
        #
        # Issue #701 — an entry carries the receiver KIND in RBS's own spelling. `"Widget"` matches an
        # INSTANCE receiver; `"singleton(Widget)"` matches the class object itself; a rule that wants both
        # lists both:
        #
        #   dynamic_return receivers: ["Widget"], methods: [:price]                  # Widget#price
        #   dynamic_return receivers: ["singleton(Widget)"], methods: [:build]       # Widget.build
        #   dynamic_return receivers: ["Widget", "singleton(Widget)"]                # either
        #
        # An instance rule that also answered on the class typed a call the plugin never modelled, and since
        # #653 a plugin's answer suppresses `call.undefined-method` — so the class-level miss went silent on
        # the say-so of a rule written for the instance.
        #
        # `methods:` is an Array of Symbol method names. When provided, the block is skipped unless
        # `call_node.name` is in the list — declarative and cheaper than an in-block guard (the engine
        # compiles it into the registry's contribution table, ADR-52 WD1). It is REQUIRED when `receivers:`
        # is omitted: a rule gated on neither would fire on every dispatch, which is exactly the ungated cost
        # the `flow_contribution_for` escape valve carries — `dynamic_return` declines to reintroduce it.
        #
        # Method-name and type-shape refinement can still be done inside the block. The block runs through
        # `instance_exec`, so `config` / `services` are in scope.
        # ADR-52 slice 3 — `receivers:` may also be a **callable** (a `-> { ... }` resolved once per run,
        # lazily, the first time the rule is consulted — always after `#prepare`) for a receiver set the
        # plugin only knows at run time:
        #
        #   dynamic_return receivers: -> { attachment_index.model_names } do |call_node, scope|
        #     # fires when the receiver class is one a `prepare`-time scan
        #     # found; the block does the precise per-call lookup
        #   end
        #
        # A callable's entries carry the kind the same way — `-> { names.map { "singleton(#{_1})" } }` for a
        # discovered set of class-level receivers.
        #
        # The callable runs through `instance_exec`, so it reads the plugin's own `#prepare`-built indexes.
        # It MUST be idempotent and post-`#prepare`-safe — reference a lazily-built / memoised index (as
        # activestorage's `attachment_index` and activerecord's `model_index` are), never a value captured at
        # class-definition time. The resolved set is a safe over-approximation of the block's own filter (it
        # admits subclasses too), so the block stays the precise gate and diagnostics are unchanged.
        #
        # ADR-52 slice 4 — `methods:` may ALSO be a callable, for a method-name set the plugin only knows at
        # run time (a Sorbet catalog's keys, a config-derived DSL method name):
        #
        #   dynamic_return methods: -> { catalog.method_names } do |call_node, scope|
        #     ...
        #   end
        #
        # Same contract as a callable `receivers:` — `instance_exec`'d, resolved lazily after `#prepare`,
        # memoised, idempotent. A callable method set cannot be compiled into the registry's name gate (it is
        # unknown at registry-build time), so the plugin is consulted on every dispatch and the name filter
        # runs in this instance path instead — the block still only fires for a listed name, so diagnostics
        # are unchanged.
        # ADR-52 slice 5a — `file_methods:` is the per-file specialisation of the run-time `methods:`
        # callable, for a name set that varies per analysed file (rigor-rspec's `let` names — the names
        # depend on each file's `describe`/`let` structure, so one run-wide set cannot exist). The callable
        # receives the file path, runs through `instance_exec`, and is memoised per `(rule, path)`:
        #
        #   dynamic_return file_methods: ->(path) { let_names_for(path) } do |call_node, scope|
        #     ...
        #   end
        #
        # Same idempotence contract as the other callables, plus: it MUST tolerate any path the engine
        # analyses (return `[]` / nil for a file it has no names for — never raise). Like a callable
        # `methods:`, it cannot compile into the registry name gate, so the plugin is consulted on every
        # dispatch and filtered here. `file_methods:` replaces `methods:` (declaring both is rejected — they
        # are the same gate at two scopes); it MAY combine with `receivers:`.
        def dynamic_return(receivers: nil, methods: nil, file_methods: nil, &block)
          raise ArgumentError, "Plugin::Base.dynamic_return requires a block body" if block.nil?

          validate_dynamic_return_gate!(receivers, methods, file_methods)
          validate_dynamic_return_receivers!(receivers) unless receivers.nil?
          validate_dynamic_return_methods!(methods)
          validate_dynamic_return_file_methods!(file_methods, methods)

          @dynamic_returns ||= []
          @dynamic_returns << {
            receivers: normalize_dynamic_return_receivers(receivers),
            methods: normalize_dynamic_return_methods(methods),
            file_methods: file_methods,
            block: block
          }.freeze
          nil
        end

        # A class-name Array is frozen element-wise; a run-time callable (ADR-52 slice 3) is stored verbatim
        # and resolved per instance.
        def normalize_dynamic_return_receivers(receivers)
          return nil if receivers.nil?
          return receivers if receivers.respond_to?(:call)

          receivers.map { |r| r.dup.freeze }.freeze
        end
        private :normalize_dynamic_return_receivers

        # A method-name Array is symbol-normalised + frozen; a run-time callable (ADR-52 slice 4) is stored
        # verbatim and resolved per instance.
        def normalize_dynamic_return_methods(methods)
          return nil if methods.nil?
          return methods if methods.respond_to?(:call)

          methods.map(&:to_sym).freeze
        end
        private :normalize_dynamic_return_methods

        # Frozen snapshot of the declared dynamic-return rules. Memoised: `@dynamic_returns` is built once at
        # class-definition time (via `dynamic_return`) and never mutated during analysis, and every element
        # is already frozen, so a fresh `dup.freeze` per call was pure waste — the engine calls this for
        # every plugin on every dispatch (`collect_plugin_contributions`), making it a top allocation site on
        # plugin-heavy projects. The cached frozen array is immutable, so sharing one instance across callers
        # is safe.
        # rubocop:disable Naming/MemoizedInstanceVariableName -- the natural name `@dynamic_returns` is the
        # canonical (mutable-at-definition) store this snapshots; the memo must be distinct.
        def dynamic_returns
          @dynamic_returns_snapshot ||= (@dynamic_returns || []).dup.freeze
        end
        # rubocop:enable Naming/MemoizedInstanceVariableName

        # ADR-52 WD2 — a rule must gate on something. `receivers:` alone, `methods:` alone, or both are
        # valid; neither is not (it would fire on every dispatch).
        def validate_dynamic_return_gate!(receivers, methods, file_methods)
          return unless receivers.nil? && file_methods.nil?
          return if (methods.is_a?(Array) && !methods.empty?) || methods.respond_to?(:call)

          raise ArgumentError,
                "Plugin::Base.dynamic_return requires receivers:, methods:, or file_methods: — a rule " \
                "gated on none would fire on every dispatch (that is what flow_contribution_for is for)"
        end

        # ADR-52 slice 5a — `file_methods:` must be a callable, and is mutually exclusive with `methods:`
        # (one name gate, two scopes — declaring both is a contradiction, not a composition).
        def validate_dynamic_return_file_methods!(file_methods, methods)
          return if file_methods.nil?

          unless file_methods.respond_to?(:call)
            raise ArgumentError,
                  "Plugin::Base.dynamic_return file_methods: must be a callable receiving the file path, " \
                  "got #{file_methods.inspect}"
          end
          return if methods.nil?

          raise ArgumentError,
                "Plugin::Base.dynamic_return file_methods: replaces methods: — declare one name gate, " \
                "not both"
        end

        def validate_dynamic_return_receivers!(receivers)
          # ADR-52 slice 3 — a run-time callable is resolved per instance after `#prepare`; its shape is
          # checked at resolution time.
          return if receivers.respond_to?(:call)
          return if receivers.is_a?(Array) && !receivers.empty? &&
                    receivers.all? { |r| valid_dynamic_return_receiver?(r) }

          raise ArgumentError,
                "Plugin::Base.dynamic_return receivers: must be a non-empty Array of class-name Strings " \
                "(\"Foo\" for an instance receiver, \"singleton(Foo)\" for the class itself) or a " \
                "callable, got #{receivers.inspect}"
        end

        # Issue #701 — the entry grammar: a non-empty class name, optionally wrapped in RBS's own
        # `singleton(...)`. A bare `singleton()` is rejected rather than read as a class literally named
        # that, so a typo in the kind wrapper fails at load instead of never matching.
        def valid_dynamic_return_receiver?(entry)
          return false unless entry.is_a?(String) && !entry.empty?
          return SINGLETON_RECEIVER_PATTERN.match?(entry) if entry.start_with?("singleton(")

          true
        end

        def validate_dynamic_return_methods!(methods)
          return if methods.nil?
          # ADR-52 slice 4 — a run-time callable resolves to the name set per instance after `#prepare`; its
          # shape is checked then.
          return if methods.respond_to?(:call)
          return if methods.is_a?(Array) && !methods.empty? &&
                    methods.all? { |m| m.is_a?(Symbol) || (m.is_a?(String) && !m.empty?) }

          raise ArgumentError,
                "Plugin::Base.dynamic_return methods: must be a non-empty Array of Symbol/String, a callable, " \
                "or nil, got #{methods.inspect}"
        end

        private :validate_dynamic_return_gate!, :validate_dynamic_return_receivers!,
                :validate_dynamic_return_methods!, :validate_dynamic_return_file_methods!,
                :valid_dynamic_return_receiver?

        # ADR-37 slice 2 — declares a predicate/assertion narrowing contribution, method-gated. The narrow
        # successor to the `post_return_facts` slot of the deleted `flow_contribution_for` hook (ADR-52 WD3):
        #
        #   narrowing_facts methods: [:assert_kind_of] do |call_node, scope|
        #     # return an Array of post-return facts, or nil
        #   end
        #
        # `methods:` is a non-empty Array of method names; the engine calls the block only when
        # `call_node.name` is one of them. The block returns the same `post_return_facts` the merger applies.
        #
        # This hook supplies post-return *narrowing facts* — the predicate/assertion edges a call establishes
        # about its arguments or receiver, e.g. `assert_kind_of(String, x)` ⇒ `x` is narrowed to `String` on
        # the continuation. It does NOT give a call a *type*; for that use {dynamic_return} (per-call-site)
        # or contribute RBS via the manifest `signature_paths:`. `dynamic_return` is the type slot, this is
        # the fact slot.
        #
        # Renamed from `type_specifier` (ADR-80): the old name read as a parallel to `dynamic_return` (a
        # type) when it actually returns facts. The old verb was a deprecating alias through 0.2.x and is
        # gone in 0.3.0 — `narrowing_facts` is the only spelling.
        def narrowing_facts(methods:, &block)
          raise ArgumentError, "Plugin::Base.narrowing_facts requires a block body" if block.nil?
          unless methods.is_a?(Array) && !methods.empty? &&
                 methods.all? { |m| m.is_a?(Symbol) || (m.is_a?(String) && !m.empty?) }
            raise ArgumentError,
                  "Plugin::Base.narrowing_facts methods: must be a non-empty Array of Symbol/String, " \
                  "got #{methods.inspect}"
          end

          @narrowing_facts_rules ||= []
          @narrowing_facts_rules << { methods: methods.map(&:to_sym).freeze, block: block }.freeze
          nil
        end

        # Frozen snapshot of the declared narrowing-facts rules. Memoised for the same reason as
        # {dynamic_returns} — consulted per plugin per dispatch, over an array fixed at class-definition
        # time.
        # rubocop:disable-next Naming/MemoizedInstanceVariableName -- see dynamic_returns
        def narrowing_facts_rules
          @narrowing_facts_rules_snapshot ||= (@narrowing_facts_rules || []).dup.freeze
        end
      end

      attr_reader :services, :config

      def initialize(services:, config: {})
        @services = services
        @config = merge_config_defaults(config).freeze
        # ADR-52 slice 3 — per-rule cache of resolved run-time `dynamic_return receivers:` callables. Created
        # here (before any subclass `initialize` freezes the instance) so the lazy memo-on-first-dispatch is
        # a Hash-content mutation, sound even on a self-freezing plugin.
        @dynamic_return_runtime_cache = {}
        # ADR-60 WD4 — nil-inclusive memo tables for the authoring helpers ({#read_fact} / {#producer_value}
        # / {#producer_error}). Allocated here, before any subclass `initialize` self-freeze, for the same
        # reason: a populate is a Hash-content mutation.
        @fact_cache = {}
        @producer_value_cache = {}
        @producer_errors = {}
        # Issue #1051 — the run-scoped disclosure table ({#disclose_once}, and since #1060 {#emit_once}).
        # Allocated here for the same reason as the three memos above: a registration is a Hash-content
        # mutation, so it stays sound on a plugin that freezes itself in `initialize`.
        @run_disclosures = {}
      end

      # Override in subclasses to wire any state the plugin needs from the injected service container.
      # Default is a no-op so plugins that only contribute through later-slice protocol hooks do not have to
      # define an explicit body.
      def init(services) # rubocop:disable Lint/UnusedMethodArgument
        nil
      end

      # NOTE: (ADR-52 WD3): the legacy ungated per-call hook `flow_contribution_for` was DELETED here pre-1.0
      # after its five production users migrated. Per-call return types are declared via the gated
      # {.dynamic_return} DSL (static / run-time / per-file name sets, static / run-time receiver sets);
      # post-return narrowing facts via {.narrowing_facts}. See the CHANGELOG migration note for the
      # idiom-by-idiom mapping.

      # ADR-9 slice 3 — per-run preparation hook. The runner invokes `#prepare(services)` on every loaded
      # plugin once per `Analysis::Runner.run`, after `#init` has run on every plugin and before any
      # `#diagnostics_for_file` call. Plugins use this hook to compute and publish facts other plugins
      # consume:
      #
      #   def prepare(services)
      #     services.fact_store.publish(
      #       plugin_id: manifest.id, name: :model_index, value: model_index
      #     )
      #   end
      #
      # Default no-op so plugins without facts to publish leave `#prepare` unimplemented. Failures isolate as
      # `:plugin_loader runtime-error` diagnostics; a plugin that raises in `#prepare` has its facts
      # considered un-published and downstream consumers see `nil` from `fact_store.read`.
      #
      # Slice 3 calls plugins in registration order. ADR-9 slice 5 introduces topological ordering by
      # `consumes:` so producers always run before consumers.
      def prepare(services) # rubocop:disable Lint/UnusedMethodArgument
        nil
      end

      # ADR-7 § "Slice 5-A" — per-file diagnostic emission hook. Override in plugin subclasses to return an
      # array of `Rigor::Analysis::Diagnostic` rows for the analysed file. The runner stamps each returned
      # diagnostic with `source_family: "plugin.<manifest.id>"` automatically per ADR-7 § "Slice 5-B"; plugin
      # authors should construct diagnostics without setting `source_family` (any value they pass is
      # overwritten).
      #
      # `path` is the analysed file path; `scope` is the entry `Rigor::Scope` after `ScopeIndexer` ran; `root`
      # is the parsed `Prism::Node` root. Plugin authors can traverse `root` themselves or declare rules via
      # the `.node_rule` DSL (ADR-37, shipped). The PHPStan-style `Rule<TNode>` base class mentioned in ADR-2
      # was superseded by the block-based `.node_rule` DSL.
      #
      # Default returns `[]` so plugins that contribute through other channels (e.g. slice-4 narrowing
      # contributions, slice-6 cache producers) do not have to override.
      def diagnostics_for_file(path:, scope:, root:) # rubocop:disable Lint/UnusedMethodArgument
        []
      end

      # #392 — the **template-unit** transform: compile one non-Ruby project file into the Ruby the engine
      # analyses (ADR-16 Tier D, revived; design note § 11.3). The engine globs the manifest's
      # `template_globs:`, reads each match's bytes, and calls this once per match on the PARENT, before any
      # analysis — so the transform runs exactly once per file per run and its result marshals into every
      # fork-pool worker.
      #
      # Returns an `Array<Rigor::Plugin::TemplateUnit>`; an empty array declines the file, which is the
      # right answer for a match the plugin's glob caught but its compiler cannot read. The default returns
      # `[]`, so a plugin that declares no `template_globs:` is never asked and one that does may still
      # decline per file.
      #
      # A raise isolates exactly like `#diagnostics_for_file`: the file contributes no unit and the run
      # continues. The hook is the one place a template-unit plugin runs code — everything downstream is
      # the frozen value object — which is what keeps the engine's analysis of a unit identical to its
      # analysis of a `.rb` file.
      def template_units_for_file(path:, source:) # rubocop:disable Lint/UnusedMethodArgument
        []
      end

      # #1047 — called once at the start of every template-unit COLLECTION PASS over this plugin's claim,
      # before any `#template_units_for_file` of that pass and whether or not the pass ends up calling it
      # (a warm pass may carry every unit and compile none). A plugin whose transform reads state gathered
      # ACROSS its claimed files — rigor-actionpack seeds a partial's locals from the render sites in every
      # view — memoises that state on its instance, and a long-lived owner keeps the instance across
      # passes; this is where such a plugin learns that the memo may now be stale. The collector's
      # per-call order is not a substitute: a warm pass offers only the editor's buffer, so no sequence of
      # paths can tell one pass from the next.
      #
      # The default does nothing. A raise is swallowed: the pass continues, and the plugin's own
      # revalidation simply does not run for it.
      def template_units_pass_started; end

      # ADR-37 slice 1 — runs the plugin's declared {.node_rule}s over one file and returns their
      # diagnostics. The engine owns the single AST walk here so plugin authors never hand-roll a traversal:
      # every node reachable from `root` is offered to each rule whose `node_type` it satisfies
      # (`node.is_a?`), the rule's block is `instance_exec`'d on this plugin instance with
      # `(node, scope, path)`, and the returned diagnostics are concatenated in (node, declaration) order.
      #
      # Returns `[]` immediately when the plugin declares no node rules, so it is a zero-cost no-op for every
      # plugin that does not use the DSL. The runner calls it alongside `#diagnostics_for_file` and stamps
      # `plugin.<id>` provenance on the result; a raise propagates to the runner's per-plugin isolation
      # boundary.
      def node_rule_diagnostics(path:, scope:, root:)
        rules = self.class.node_rules
        return [] if rules.empty? || root.nil?

        # ADR-37 slice 1c — build the per-file context once (the "collect" pass) before the engine-owned
        # validate walk, so a two-pass plugin sees the closed namespace at every node.
        context_block = self.class.node_file_context_block
        file_context = context_block ? instance_exec(root, scope, &context_block) : nil

        diagnostics = []
        Source::NodeWalker.each_with_ancestors(root) do |node, ancestors|
          # One frozen NodeContext per node, shared across the rules that match it (ADR-52 WD1) — built
          # lazily so non-matching nodes (the vast majority) allocate nothing.
          context = nil
          rules.each do |rule|
            next unless node.is_a?(rule[:node_type])

            context ||= NodeContext.new(ancestors)
            diagnostics.concat(Array(instance_exec(node, scope, path, file_context, context, &rule[:block])))
          end
        end
        diagnostics
      end

      # ADR-37 slice 2 — the return type contributed by this plugin's {.dynamic_return} rules for a call, or
      # nil. A rule fires only when `receiver_type`'s class equals or inherits from one of its declared
      # `receivers:` AND is of that entry's kind (#701). First non-nil wins (declaration order). Failures
      # isolate to nil. An {OptimisticReturn} answer is unwrapped to its type here; the engine reads the
      # answer itself through {#dynamic_return_answer}.
      def dynamic_return_type(call_node:, scope:, receiver_type:)
        OptimisticReturn.unwrap(
          dynamic_return_answer(call_node: call_node, scope: scope, receiver_type: receiver_type)
        )
      end

      # Issue #3322 — a rule body's answer to pass back when the type omits a `nil` the value can hold: the
      # engine types the call as `type` but does not let a condition over it fold to a constant
      # ({OptimisticReturn}). `type` nil passes through, so a declining body can wrap unconditionally.
      def optimistic_nil_free(type)
        type.nil? ? nil : OptimisticReturn.new(type: type)
      end

      # {#dynamic_return_type} without the unwrap: the rule body's answer — a type, an {OptimisticReturn}, or
      # nil. `MethodDispatcher::PluginContribution` calls this so the optimistic flag reaches the engine.
      def dynamic_return_answer(call_node:, scope:, receiver_type:)
        rules = self.class.dynamic_returns
        return nil if rules.empty? || receiver_type.nil?

        environment = scope&.environment
        rules.each do |rule|
          next unless dynamic_return_rule_applies?(rule, call_node, receiver_type, environment, scope)

          result = instance_exec(call_node, scope, &rule[:block])
          # A directly built `OptimisticReturn.new(type: nil)` is a decline, like `nil`, so the walk goes on.
          return result if OptimisticReturn.unwrap(result)
        end
        nil
      rescue StandardError
        nil
      end

      # Issue #3597 — whether one of this plugin's {.dynamic_return} rules admits the call by its gate alone: the
      # method name, the file, and the receiver class and kind. No rule body runs, so the answer does not depend on
      # what a body reads off the node. A caller that holds no `Prism::CallNode` for the call (an interface member
      # `call.argument-type-mismatch` asks about) reads true as "this plugin may answer the method", because most
      # bodies decline any other node. A gate that raises admits the call.
      def dynamic_return_admits?(call_node:, scope:, receiver_type:)
        rules = self.class.dynamic_returns
        return false if rules.empty? || receiver_type.nil?

        environment = scope&.environment
        rules.any? { |rule| dynamic_return_rule_applies?(rule, call_node, receiver_type, environment, scope) }
      rescue StandardError
        true
      end

      # ADR-37 slice 2 — the post-return narrowing facts contributed by this plugin's {.narrowing_facts}
      # rules for a call. The engine calls this from `StatementEvaluator`; a rule fires only when
      # `call_node.name` is one of its declared `methods:`. Failures isolate to [].
      def narrowing_facts_for(call_node:, scope:)
        rules = self.class.narrowing_facts_rules
        return [] if rules.empty? || !call_node.respond_to?(:name)

        name = call_node.name
        facts = []
        rules.each do |rule|
          next unless rule[:methods].include?(name)

          result = instance_exec(call_node, scope, &rule[:block])
          facts.concat(Array(result)) if result
        end
        facts
      rescue StandardError
        []
      end

      # ADR-113 WD4 (#1082) — enumerates the members this plugin synthesizes on `class_name`, for the
      # `rigor lens` declaration map. A `dynamic_return` rule answers a TYPE for one call site at a time;
      # nothing on that path can say "`User` has `email`, `name`, …", which is the fact grep can never
      # find on a DSL-generated member. This hook is that per-class enumeration.
      #
      # Returns an `Array` of `{name:, kind:, type:}` Hashes. `name` is the member name as a caller spells
      # it (String); `kind` is a Symbol grouping same-shaped members (`:column_reader`) — the lens
      # collapses a group into one line; `type` is the `Rigor::Type` the plugin commits to for the member
      # itself, or nil where it does not commit to one. It is the member-level answer, not the best a
      # typed call site can do: a plugin that narrows `user.name` to `String` on a written receiver but
      # declines to type the bare `name` read reports `Dynamic[top]` here. A member the plugin claims
      # but deliberately leaves dynamic carries `Rigor::Type::Combinator.untyped` — the explicit
      # `Dynamic[top]` answer, distinct from nil's "no answer".
      #
      # The hook is off the `check` hot path (ADR-52): `rigor lens` invokes it, `check` never does. It may
      # read state `#prepare` built. The default returns `[]` — a plugin that synthesizes no enumerable
      # members has nothing to declare.
      def declared_members(class_name) # rubocop:disable Lint/UnusedMethodArgument
        []
      end

      # Builds a `Rigor::Analysis::Diagnostic` positioned at a Prism `node` for return from
      # `#diagnostics_for_file`. Internalises the 1-based `line` / `start_column + 1` convention every plugin
      # otherwise re-derives by hand, so authors pass the node and the message/severity/rule rather than
      # unpacking `node.location`.
      #
      # `source_family` is intentionally NOT accepted — the runner stamps `plugin.<manifest.id>` on every
      # returned diagnostic (ADR-7 § "Slice 5-B"), so any value set here would be overwritten.
      # Pass `location:` (a Prism location) to point the diagnostic at a sub-location of `node` rather than
      # `node.location` — typically `node.message_loc` so a matcher / method-name diagnostic points at the
      # name, not the receiver-spanning whole call. A `nil` `location:` falls back to `node.location`, so
      # `location: node.message_loc` reproduces the common `message_loc || location` idiom.
      def diagnostic(node, path:, message:, severity: :error, rule: nil, location: nil)
        Analysis::Diagnostic.from_location(
          location || node.location,
          path: path, message: message, severity: severity, rule: rule
        )
      end

      # ADR-60 WD4 — maps a plugin's own violation objects to `Rigor::Analysis::Diagnostic`s through
      # {#diagnostic}, absorbing the `violations.map { |v| diagnostic(node, …) }` block the node-rule plugins
      # otherwise repeat. Each violation duck-types: `#message` (required); optional `#node` (the Prism node
      # to position at — falls back to the `node:` argument, the common "all violations point at the same
      # call" case), `#location` (a sub-location such as `node.message_loc`), `#severity` (defaults
      # `:error`), and `#rule`. Returns an Array suitable for direct return from `#diagnostics_for_file` / a
      # `node_rule` block.
      def diagnostics_for(violations, path:, node: nil)
        Array(violations).map do |violation|
          target = (violation.node if violation.respond_to?(:node)) || node
          diagnostic(
            target,
            path: path,
            message: violation.message,
            severity: (violation.respond_to?(:severity) && violation.severity) || :error,
            rule: (violation.rule if violation.respond_to?(:rule)),
            location: (violation.location if violation.respond_to?(:location))
          )
        end
      end

      # ADR-60 WD4 — reads a cross-plugin fact (ADR-9) published by another plugin's `#prepare` hook,
      # memoised per `(plugin_id, name)` on this instance INCLUDING a nil result. The nil-inclusive memo
      # retires the hand-rolled `@x_resolved` flag the discovery plugins carried to distinguish "fact not
      # published" from "not yet read". `services.fact_store` is the only sanctioned cross-plugin channel; a
      # fact no loaded producer published reads as nil.
      def read_fact(plugin_id:, name:)
        key = [plugin_id.to_s, name.to_sym].freeze
        return @fact_cache[key] if @fact_cache.key?(key)

        @fact_cache[key] = services.fact_store.read(plugin_id: plugin_id.to_s, name: name.to_sym)
      end

      # ADR-60 WD4 — runs a declared {.producer} through {#cache_for} and returns its value, memoised per
      # `(id, params)` INCLUDING nil. A `StandardError` the producer raises (a malformed project file, an I/O
      # failure) is rescued, recorded for {#producer_error}, and yields nil — so one bad project file
      # degrades a plugin to silence rather than aborting the whole run. This is the `*_index_or_nil` shape
      # the discovery plugins hand-rolled, named once.
      def producer_value(id, params: {})
        key = [id.to_sym, params].freeze
        return @producer_value_cache[key] if @producer_value_cache.key?(key)

        @producer_value_cache[key] = cache_for(id, params: params).call
      rescue StandardError => e
        @producer_errors[id.to_sym] = e
        @producer_value_cache[key] = nil
      end

      # ADR-60 WD4 — the `StandardError` a prior {#producer_value} call rescued for `id`, or nil when it
      # succeeded or was never called. Plugins surface it as a run-scoped `load-error` disclosure through
      # {#disclose_once} (#1056) — a failed index is a fact about the run's inputs, not about a file.
      def producer_error(id)
        @producer_errors[id.to_sym]
      end

      # Issue #1051 — records a PROJECT-GLOBAL disclosure: a notice about the run's inputs ("the schema file
      # is not there, so column checks are off") rather than about a line of a file. Registering the same
      # `key` again — on this instance or on any other instance of this plugin in the same run — is a no-op,
      # so the run emits the row exactly once however many workers, files or call sites reached it.
      #
      #     disclose_once(:missing_schema,
      #                   message: "rigor-activerecord: schema file `db/schema.rb` not found; …",
      #                   severity: :info, rule: "load-error")
      #
      # Callable from any hook — `#prepare` (the usual place: the disclosure is a fact about the project,
      # known before a single file is read), `#diagnostics_for_file`, or a `node_rule` block. It returns
      # `nil` and emits NOTHING itself: the engine harvests the table after analysis, de-duplicates it by
      # `(plugin id, key)` across the coordinator and every pool worker, and emits one row per surviving
      # pair at `.rigor.yml:1:1` — the position every other run-level plugin row already uses (plugin load
      # errors, `#prepare` raises, `plugin_trust.read-refused`).
      #
      # That position is the point of the facility. The pre-#1051 idiom was an `@emitted` flag consulted from
      # `#diagnostics_for_file`, which positions the row at whichever file the plugin instance happened to
      # see first — per WORKER under `--workers N`, so the row was duplicated, and after #393 the file it
      # landed on could be a template unit's `.erb` path, reading as a claim about a view. A disclosure has
      # no source position to be right about; `.rigor.yml` is where the user configured the input it is
      # about.
      #
      # `severity:` defaults to `:info`, the grade plugins use for "here is what I recognised"; pass
      # `:warning` for "I could not run". `key` is any object with a stable `#to_s` (a Symbol reads best) and
      # is never shown to the user — it is the de-duplication identity, so it must not interpolate anything
      # that differs between workers.
      def disclose_once(key, message:, severity: :info, rule: "load-error")
        id = key.to_s
        unless run_registration_taken?(id, batch: false)
          @run_disclosures[id] = {
            key: id, message: message.to_s, severity: severity.to_sym, rule: rule.to_s
          }.freeze
        end
        attribute_run_registration(id)
        nil
      end

      # Issue #1060 — the POSITIONED sibling of {#disclose_once}: registers a whole batch of fully built
      # diagnostics under `key`, emitted once per run however many plugin instances (fork-pool workers)
      # register it. Each row keeps its own `path` / `line` / `column` — use this when a project-wide scan
      # produces rows that are right about a position (a view template's line) but no single analysed file
      # owns them, so returning them from `#diagnostics_for_file` would repeat them once per worker.
      #
      #     emit_once(:view_diagnostics, scan_view_files(index))
      #
      # The question that chooses between the two channels is whether the row has a position it could be
      # right about: a notice about the run's inputs has none and goes through {#disclose_once}
      # (`.rigor.yml:1:1`); a row naming a real file and line comes here and keeps it.
      #
      # De-duplication is by `key` alone and the first registration wins: a later batch under the same key
      # is dropped whole, on this instance or on any other instance in the run, never merged row by row.
      # Every worker scans the same project, so a row-wise union could only add a worker's partial or
      # divergent view. `key` shares one namespace per plugin with {#disclose_once} — the two channels are
      # one registration table — but a key keeps the kind it was first registered as: repeating a key on the
      # same channel is a no-op, and reusing it on the OTHER channel (either order) raises `ArgumentError`
      # rather than silently dropping a genuine batch or disclosure.
      #
      # Callable from `#prepare`, `#diagnostics_for_file`, or a `node_rule` block; returns `nil` and emits
      # nothing itself. The engine stamps `source_family: "plugin.<id>"` exactly as it does for a per-file
      # row, so the qualified rule and the position a baseline keys on are the ones `#diagnostics_for_file`
      # would have produced. Each row is copied and frozen on registration so the batch rides the fork
      # payload and the Ractor `:done` message unchanged; a non-{Rigor::Analysis::Diagnostic} element
      # raises `ArgumentError`, which the engine reports as this plugin's `runtime-error`.
      def emit_once(key, diagnostics)
        id = key.to_s
        unless run_registration_taken?(id, batch: true)
          batch = Array(diagnostics).map do |row|
            next row.dup.freeze if row.is_a?(Rigor::Analysis::Diagnostic)

            raise ArgumentError, "emit_once expects Rigor::Analysis::Diagnostic rows, got #{row.class}"
          end
          @run_disclosures[id] = { key: id, diagnostics: batch.freeze }.freeze
        end
        attribute_run_registration(id)
        nil
      end

      # Engine-facing reader for {#disclose_once} and {#emit_once}: this instance's registrations in
      # registration order; a positioned batch is the record carrying `:diagnostics`. Plugin authors never
      # call it — {Rigor::Analysis::Runner} and {Rigor::Analysis::WorkerSession} drain it, and the
      # de-duplication across instances happens there.
      def run_disclosure_records
        @run_disclosures.values
      end

      # #1060 — true when `id` is already registered on the same channel (the repeat is a no-op); raises when
      # it is registered on the other one, because either answer there would drop a genuine registration.
      def run_registration_taken?(id, batch:)
        existing = @run_disclosures[id]
        return false if existing.nil?
        return true if existing.key?(:diagnostics) == batch

        taken = batch ? "a #disclose_once disclosure" : "an #emit_once batch"
        raise ArgumentError, "run-scoped key #{id.inspect} is already registered as #{taken}; use a distinct key"
      end
      private :run_registration_taken?

      # Issue #2020 — hands every call, a repeat of a key already registered included, to the engine's per-file
      # attribution ({Analysis::RunDisclosureCredit}), so an `--incremental` recheck can replay the row for a file
      # it serves from cache. A repeat counts because a discloser memoises the input its notice is about and
      # re-registers the notice from each file's hook. A batch registered empty adds nothing to replay.
      def attribute_run_registration(id)
        record = @run_disclosures[id]
        return if record.nil? || record[:diagnostics]&.empty?

        Analysis::RunDisclosureCredit.attribute(self, record)
      end
      private :attribute_run_registration

      # Boilerplate-reduction helper: the "did you mean …?" suggestion every
      # diagnostic-emitting plugin otherwise hand-rolls. Returns the closest of `candidates` to `name` via
      # `DidYouMean::SpellChecker` (the same engine Ruby's own `NoMethodError` hints use), or `nil` when
      # there is no good match / no candidates — replacing the per-plugin Levenshtein copies. A **class**
      # method so it is callable both from a plugin instance (`Rigor::Plugin::Base.suggest(...)`) and from an
      # `Analyzer` module function that has no instance.
      def self.suggest(name, candidates)
        dictionary = Array(candidates).map(&:to_s)
        return nil if dictionary.empty?

        DidYouMean::SpellChecker.new(dictionary: dictionary).correct(name.to_s).first
      end

      def manifest
        self.class.manifest
      end

      # ADR-25 — absolute RBS signature directories this plugin contributes. Resolves each
      # `manifest.signature_paths` entry (declared relative to the plugin gem root) against that root. The
      # gem root is the directory above `lib/` in the file that defined the plugin class (falling back to
      # that file's directory for a non-conventional layout). Returns `[]` when the manifest declares no
      # `signature_paths:` or the class is anonymous (an anonymous class cannot ship a gem).
      # `Plugin::Loader` validates the resolved dirs exist at load time; `Environment.for_project` merges
      # them into the signature-path set fed to `RbsLoader`.
      def signature_paths
        relative = manifest.signature_paths
        return [] if relative.empty?

        class_name = self.class.name
        return [] if class_name.nil?

        file, = Object.const_source_location(class_name)
        return [] if file.nil?

        before, separator, = file.rpartition("/lib/")
        root = separator.empty? ? File.dirname(file) : before
        relative.map { |rel| File.absolute_path(rel, root) }
      end

      # ADR-28 — the path-scoped method-protocol contracts this plugin contributes. Defaults to the
      # manifest-declared `protocol_contracts:`; the same indirection `#signature_paths` uses, so a plugin
      # MAY override this to fold per-project config into the contract set (e.g. substituting the convention
      # `path_glob` with a user-supplied one) without the manifest having to be config-aware.
      # `Plugin::Registry#protocol_contracts` aggregates the result across loaded plugins.
      def protocol_contracts
        manifest.protocol_contracts
      end

      # ADR-103 WD6 / WD10 (#387) — the plugin's effect contributions. Each defaults to the manifest field
      # and each MAY be overridden to fold in per-project facts, exactly as {#protocol_contracts} may.
      #
      # {#effect_attributions} is the one that needs it: a Rails app's ActiveJob transport is whatever
      # `config.active_job.queue_adapter` names, so rigor-activejob answers `io.db.write` for Solid Queue
      # and `io.network` for Sidekiq by reading the project's own configuration. That read is a plugin-side I/O
      # boundary read and must not happen on a run with effects off — {Registry#effect_contributions} is
      # lazy for exactly that reason, and nothing asks when effects are disabled (`effects: false`).
      def effect_attributions
        manifest.effect_attributions
      end

      def effect_edges
        manifest.effect_edges
      end

      def effect_labels
        manifest.effect_labels
      end

      def effect_entry_points
        manifest.effect_entry_points
      end

      def effect_ancestry
        manifest.effect_ancestry
      end

      # ADR-7 § "Slice 6-A/6-B" — per-plugin {IoBoundary}. Memoised so the boundary's accumulated `FileEntry`
      # rows persist across producer invocations within the same plugin instance and feed cache invalidation
      # via `cache_for`.
      def io_boundary
        @io_boundary ||= services.io_boundary_for(manifest.id)
      end

      # Parses project Ruby source for the project's configured `target_ruby` and returns the program node, or nil
      # when that Ruby rejects the source (issue #4143). Use it instead of `Prism.parse`, which reads another Ruby
      # than the project's when called with no `version:`, and whose raw `errors` hold some the target Ruby does not
      # raise ({Analysis::ParseErrorFilter}). Read the source through {#io_boundary} so a cache producer records it.
      #
      # The answer is the same on any thread and in any phase: the target comes from `services.configuration`, not
      # from the analysis running on the calling thread. A target the loaded Prism does not support parses with
      # Prism's default version, as {Source::ProjectParse.with_target} does; the run reports the configuration.
      # The encoding is the one the source's magic comment names, or UTF-8; the String's own encoding is not read.
      # Bytes invalid in it are a syntax error in code, so they answer nil. In a comment or after `__END__` they are
      # not, as Ruby accepts such a file, so a node does not mean the text is valid in its encoding. A nil source
      # raises `TypeError`, as `Prism.parse` does.
      #
      # @param source — the file's contents
      # @param path — the file's path, which Prism records as `filepath:` (what `__FILE__` reads)
      # @return the `Prism::ProgramNode`, or nil
      def parse_source(source, path: nil)
        configured = services.configuration.target_ruby
        version = Source::ProjectParse.supported?(configured) ? configured : nil
        options = path ? { filepath: path.to_s } : {}
        result = Source::ProjectParse.parse(source, version: version, **options)
        result.value if Analysis::ParseErrorFilter.clean?(result, version || RUBY_VERSION)
      end

      # The boundary {#io_boundary} has built, or nil when this plugin never asked for one, without building it: a
      # plugin that never built one read nothing through it. Engine-internal ({Analysis::RunDisclosureCredit} sends it,
      # being outside the class), so it is private and part of no plugin-facing contract.
      #
      # @api private
      def built_io_boundary = @io_boundary
      private :built_io_boundary

      # ADR-7 § "Slice 6-A" / ADR-60 WD3 — returns a callable that performs a `Cache::Store#fetch_or_validate`
      # round-trip for the named producer (the ADR-45 record-and-validate path). The entry is KEYED on the
      # stable identity inputs — the plugin's `PluginEntry` template (id, version, config_hash) composed with
      # the optional `descriptor:` extras — and stores, beside the value, a DEPENDENCY descriptor recorded
      # AFTER the producer block ran: the {IoBoundary}'s post-compute read history plus the evaluated
      # `watch:` {Cache::Descriptor::GlobEntry} rows. In-block reads are therefore always captured (the
      # structural stale-cache hazard `fetch_or_compute`'s call-time snapshot carried); the next run
      # re-validates the recorded dependencies by re-digest (`Descriptor#fresh?`) and recomputes when any
      # changed. The producer id is auto-prefixed `plugin.<manifest.id>.` per ADR-7 § "Slice 6-C" so plugin
      # caches stay sandboxed from built-in producers.
      #
      # #1558 — whichever way the value arrives, the boundary ends up holding every row of the producer's
      # dependency descriptor. A hit ran no block and read nothing, so the served entry's stored rows are
      # replayed into it ({IoBoundary#replay}); a miss read its inputs itself, and replaying the descriptor it
      # just recorded adds the evaluated `watch:` rows, the only rows the block did not record. The boundary
      # is per plugin and accumulates for the run, so the rows reach the ADR-45 run-result descriptor
      # (`Runner#build_run_dependency_descriptor`) and the descriptor of every producer of this plugin
      # computed after it, whether its block asked this one or it composes a value this one returned
      # earlier. Without the replay a producer recomputed after a served one stored no row for the served
      # value's inputs, and neither did the run: rigor-activerecord's `:model_index`, recomputed after a
      # model edit while `:schema_table` hit, kept its stale columns after `db/schema.rb` changed.
      #
      # When `services.cache_store` is `nil` (e.g. CLI `--no-cache`), the callable bypasses the cache and
      # runs the producer block every time — same semantics as the v0.0.9 cache surface for built-in
      # producers.
      #
      # `descriptor:` (optional) supplies extra `Cache::Descriptor` rows for IDENTITY inputs — gem-version
      # `GemEntry` pins, `ConfigEntry` rows for external state — that compose into the cache KEY via
      # `Cache::Descriptor.compose`; per-slot conflicts raise `Cache::Descriptor::Conflict` to make divergent
      # inputs visible rather than silently shadowing. A key change is a miss, so the invalidation effect of
      # the legacy `glob_descriptor`-as-`descriptor:` idiom is preserved unchanged.
      def cache_for(producer_id, params: {}, descriptor: nil)
        producer = self.class.producers[producer_id.to_sym]
        unless producer
          raise ArgumentError,
                "plugin #{manifest.id.inspect} did not declare producer #{producer_id.inspect}"
        end

        compute = -> { instance_exec(params, &producer[:block]) }
        store = services.cache_store
        return compute unless store

        prefixed_id = "plugin.#{manifest.id}.#{producer_id}"
        begin
          key_descriptor = compose_key_descriptor(descriptor)
        rescue Cache::EngineSource::Unavailable
          # An unidentifiable engine runs the producer uncached rather than keyed without it (issue #1009).
          return compute
        end
        lambda do
          store.fetch_or_validate(
            producer_id: prefixed_id,
            key_descriptor: key_descriptor,
            generation_cap: producer[:generation_cap],
            params: params,
            serialize: pair_serializer(producer[:serialize]),
            deserialize: pair_deserializer(producer[:deserialize]),
            on_hit: ->(dependencies) { io_boundary.replay(dependencies) }
          ) { computed_producer_pair(producer, compute) }
        end
      end

      # Builds a `Cache::Descriptor` covering every file matched by `pattern` (a glob, e.g. `"**/*.rb"`)
      # under any of `roots`. Each matching file contributes a `:digest`-comparator `FileEntry` so the cache
      # invalidates on any content change, any addition (a newly-glob-matched file appears in the
      # descriptor), or any removal (the previously-matched file drops out).
      #
      # ADR-60 WD3 made this **private**: the declared way for a discovery-style producer to cover its glob
      # is `producer watch:` (one {Cache::Descriptor::GlobEntry} per glob in the record-and-validate
      # dependency descriptor), not a hand-built descriptor composed into the cache *key*. The method
      # survives only as the building block for the rare producer that needs `FileEntry` rows directly;
      # plugin code calls `watch:`.
      #
      # @param roots — search roots (relative to the project root, or absolute paths)
      # @param patterns — glob suffixes matched under each root, the root read literally (#1956).
      #   Multiple patterns union into one descriptor (`"**/*.erb", "**/*.html"` etc.).
      def glob_descriptor(roots, *patterns)
        files = collect_glob_files(Array(roots), patterns)
        entries = files.map do |path|
          Cache::Descriptor::FileEntry.new(
            path: path,
            comparator: :digest,
            value: Digest::SHA256.file(path).hexdigest
          )
        end
        Cache::Descriptor.new(files: entries)
      end
      private :glob_descriptor

      private

      # ADR-40 — merge the manifest's declared `config_schema` `default:` values *under* the user-supplied
      # config (user wins), so a plugin reads `config.fetch("key")` and gets the declared default with no
      # `DEFAULT_*` constant. A class declared without a manifest (test doubles) keeps the raw config
      # unchanged.
      def merge_config_defaults(config)
        unless self.class.instance_variable_defined?(:@manifest) && self.class.instance_variable_get(:@manifest)
          return config
        end

        self.class.manifest.config_defaults.merge(config)
      end

      # ADR-37 slice 2 — the class name to match a `dynamic_return` `receivers:` entry against, from a
      # receiver `Type`. Covers the instance (`Nominal[X]`) and class (`Singleton[X]`) shapes; other carriers
      # decline (nil → no match). Which of the two KINDS the name is then matched as is
      # {#dynamic_return_receiver_matches?}'s question — the `Result` / `Maybe` carriers are instances of
      # their class, like `Nominal`.
      def dynamic_return_receiver_class_name(receiver_type)
        case receiver_type
        when Rigor::Type::Nominal, Rigor::Type::Singleton then receiver_type.class_name
        when Rigor::Type::Result then "Dry::Monads::Result"
        when Rigor::Type::Maybe then "Dry::Monads::Maybe"
        end
      end

      # The gate for one `dynamic_return` rule. Method-name gate first — a Symbol-array probe vs the receiver
      # ancestry resolution below (ADR-52 WD1); both are pure predicates, so order only affects cost. A
      # receiver-less rule (ADR-52 WD2) skips the ancestry check entirely and fires on the method name alone.
      # The engine also offers the nameless nodes of #2717 (the `&:sym` BlockArgumentNode, the compound
      # write nodes) to a plugin `build_name_gates` left ungated; only `CallNode` answers `name`, so a
      # name-gated rule declines them (`include?(nil)` is false) rather than raising past the later rules
      # (#2764).
      def dynamic_return_rule_applies?(rule, call_node, receiver_type, environment, scope)
        name = call_node.respond_to?(:name) ? call_node.name : nil
        return false if rule[:methods] && !resolved_dynamic_return_methods(rule).include?(name)

        if rule[:file_methods]
          # The path is read here, not in `dynamic_return_type`, so a spec-double scope without
          # `source_path` only affects `file_methods:` rules (other gate forms never touch it).
          path = scope.respond_to?(:source_path) ? scope.source_path : nil
          return false unless resolved_dynamic_return_file_methods(rule, path).include?(name)
        end

        entries = resolved_dynamic_return_receiver_entries(rule)
        return true if entries.nil?

        dynamic_return_receiver_matches?(entries, receiver_type, environment)
      end

      # Issue #701 — the receiver gate, kind included. An entry written for an instance (`"Widget"`) must not
      # answer for the class object: the block was never given the class-level call to model, and since #653
      # its answer would suppress that call's `call.undefined-method`, hiding a genuine miss on the plugin's
      # say-so. A rule that wants the class object declares `"singleton(Widget)"`, and one that wants both
      # lists both.
      #
      # A nil class name is a carrier with no nominal class (a refinement dimension, an inferred shape); a
      # receiver-gated rule cannot speak about it and declines. A receiver-less rule (ADR-52 WD2) never
      # reaches here.
      def dynamic_return_receiver_matches?(entries, receiver_type, environment)
        class_name = dynamic_return_receiver_class_name(receiver_type)
        return false if class_name.nil?

        singleton = receiver_type.is_a?(Rigor::Type::Singleton)
        entries.any? do |name, singleton_entry|
          singleton_entry == singleton && class_matches_receiver?(class_name, name, environment)
        end
      end

      # ADR-52 slice 4 — the rule's method-name set. A static Array is returned as-is (`#include?` over
      # Symbols); a run-time callable is `instance_exec`'d against this plugin and memoised as a Symbol Set,
      # same lazy/idempotent contract as a callable `receivers:`. The cache key is namespaced so a rule that
      # makes both `methods:` and `receivers:` callable keeps two distinct memo slots.
      def resolved_dynamic_return_methods(rule)
        methods = rule[:methods]
        return methods unless methods.respond_to?(:call)

        (@dynamic_return_runtime_cache ||= {})[[:methods, rule]] ||=
          Array(instance_exec(&methods)).to_set(&:to_sym).freeze
      end

      # ADR-52 slice 5a — the rule's per-file method-name set. The `file_methods:` callable is
      # `instance_exec`'d with the file path and memoised per `(rule, path)` — one resolution per analysed
      # file, the per-file analogue of the run-wide `methods:` memo. A nil path (synthetic call sites with no
      # file context) resolves to the empty set: the gate has nothing to key on, so the rule declines —
      # fail-closed, consistent with the gate's purpose. A raising callable degrades to "declines this
      # dispatch" via `dynamic_return_type`'s surrounding rescue.
      EMPTY_NAME_SET = Set.new.freeze
      private_constant :EMPTY_NAME_SET

      def resolved_dynamic_return_file_methods(rule, path)
        return EMPTY_NAME_SET if path.nil?

        (@dynamic_return_runtime_cache ||= {})[[:file_methods, rule, path]] ||=
          Array(instance_exec(path, &rule[:file_methods])).to_set(&:to_sym).freeze
      end

      # ADR-52 slice 3 — the rule's receiver class-name Array. A static Array is returned as-is; a run-time
      # callable is `instance_exec`'d against this plugin (so it reads the `#prepare`-built indexes) and
      # memoised per rule for the run. Resolution is lazy — first reached during file analysis, always after
      # `#prepare` — and the callable is required to be idempotent, so the memoised set is stable. A callable
      # that raises degrades to "no receivers match" (the rule declines), never a crash, consistent with the
      # surrounding rescue.
      def resolved_dynamic_return_receivers(rule)
        receivers = rule[:receivers]
        return receivers unless receivers.respond_to?(:call)

        # `||= {}` keeps the path correct even when a caller bypassed `initialize` (`allocate` in unit specs
        # that inject a fake index); a self-freezing plugin already has the Hash from `initialize`, so the
        # `||=` is a no-op there (never a FrozenError).
        (@dynamic_return_runtime_cache ||= {})[rule] ||=
          Array(instance_exec(&receivers)).map { |c| c.to_s.dup.freeze }.freeze
      end

      # Issue #701 — the resolved `receivers:` entries as `[class_name, singleton?]` pairs, or nil for a
      # receiver-less rule. Memoised per rule beside the callable resolution above, so the kind is parsed
      # once per run rather than once per dispatch (this sits on the per-dispatch plugin path).
      def resolved_dynamic_return_receiver_entries(rule)
        receivers = resolved_dynamic_return_receivers(rule)
        return nil if receivers.nil?

        (@dynamic_return_runtime_cache ||= {})[[:receiver_entries, rule]] ||=
          receivers.map { |entry| parse_dynamic_return_receiver(entry) }.freeze
      end

      def parse_dynamic_return_receiver(entry)
        match = SINGLETON_RECEIVER_PATTERN.match(entry)
        return [match[1].freeze, true].freeze if match

        [entry, false].freeze
      end

      # True when `class_name` equals or inherits from `constraint`, matched through
      # `Environment#class_ordering` (the mechanism `MacroBlockSelfType` / `additional_initializers` use).
      # Degrades to "no match" on any resolution failure (false-positive-safe).
      def class_matches_receiver?(class_name, constraint, environment)
        return true if class_name == constraint
        return false if environment.nil?

        %i[equal subclass].include?(environment.class_ordering(class_name, constraint))
      rescue StandardError
        false
      end

      def collect_glob_files(roots, patterns)
        matched = roots.flat_map do |root|
          absolute = File.absolute_path(root.to_s)
          next [] unless File.directory?(absolute)

          patterns.flat_map { |pattern| RootedGlob.glob(absolute, pattern) }
        end
        matched.uniq.sort.select { |path| File.file?(path) }
      end

      public

      # ADR-32 WD5 — the `Cache::Descriptor::PluginEntry` template carrying this plugin's id, version, and a
      # SHA-256 digest of its (canonicalised) config hash. Callers outside the plugin (e.g.
      # `Environment.for_project` caching per-file synthesizer output) compose this entry into their own
      # cache descriptor so a config change to the plugin (e.g. flipping `require_magic_comment:`)
      # invalidates the dependent cache.
      def plugin_entry
        # Built fresh on each call rather than memoised so a plugin subclass that freezes itself in
        # `initialize` (e.g. `Rigor::Plugin::RbsInline` per ADR-32) doesn't trip a FrozenError on first read.
        # The construction cost is a single `Data.define`-backed value-object build; the cache key derivation
        # downstream is the expensive step, and it's already memoised inside `Cache::Store`.
        Cache::Descriptor::PluginEntry.new(
          id: manifest.id,
          version: manifest.version,
          config_hash: digest_config(config)
        )
      end

      private

      # ADR-60 WD3 — the cache KEY descriptor: the plugin's PluginEntry template composed with an optional
      # plugin-author-supplied extension carrying IDENTITY inputs (gem-version pins, `ConfigEntry` rows,
      # configuration-file digests). The IoBoundary read history deliberately does NOT enter the key — it is
      # recorded post-compute into the dependency descriptor instead (see {#producer_dependency_descriptor}).
      #
      # Issue #1009 — the engine's source identity rides in the auto-built half. The manifest version is the
      # plugin author's promise, and a checkout editing a bundled plugin (or the engine API a producer computes
      # through) keeps it, so without the identity the next session served the previous build's value into a
      # run the run-result key had correctly re-analysed. The Prism and `target_ruby` a producer parses with are in it
      # for the same reason ({Cache::PluginKeyEntries}, issue #4123).
      def compose_key_descriptor(extra)
        auto_built = Cache::Descriptor.new(plugins: [plugin_entry], configs: parse_key_entries)
        return auto_built if extra.nil?

        Cache::Descriptor.compose(auto_built, extra)
      end

      # {#parse_source} reads the configured `target_ruby` on any thread, so the key names it as well as the target
      # installed on this one (issue #4143). A producer needs no configuration, so services built without one (a
      # plugin's own spec) add no configured target.
      def parse_key_entries
        configuration = services.configuration
        configured = configuration.target_ruby if configuration.respond_to?(:target_ruby)
        Cache::PluginKeyEntries.config_entries(configured)
      end

      # #1558 — the miss half of {#cache_for}. The block's own reads are in the boundary already, so replaying
      # the descriptor it just recorded adds the evaluated `watch:` rows, as a hit's replay of the stored
      # descriptor does; a producer computing around this one then records one row set whichever way this
      # value arrived.
      def computed_producer_pair(producer, compute)
        value = compute.call
        dependencies = producer_dependency_descriptor(producer)
        io_boundary.replay(dependencies)
        [value, dependencies]
      end

      # ADR-60 WD3 — the dependency descriptor stored beside the producer's value, built AFTER the block ran
      # so every in-block `io_boundary` read is captured, plus the evaluated `watch:` glob rows.
      #
      # The boundary snapshot may carry `ConfigEntry` rows (URL fetches, see {IoBoundary#open_url}).
      # `Descriptor#fresh?` refuses any non-file/glob slot, so including them makes the entry permanently
      # stale → the producer recomputes EVERY run. That is deliberate: it is sound (never stale) and
      # URL-reading producers are rare; a remote document has no cheap local re-validation anyway.
      def producer_dependency_descriptor(producer)
        boundary = io_boundary.cache_descriptor
        Cache::Descriptor.new(
          files: boundary.files,
          configs: boundary.configs,
          globs: (watch_glob_entries(producer[:watch]) + boundary.globs).uniq
        )
      end

      # ADR-60 WD3 — evaluates a producer's `watch:` declaration into {Cache::Descriptor::GlobEntry} rows. A
      # Proc is `instance_exec`'d on this plugin instance (so `#init`-built search roots are in scope); the
      # result — like the static form — is an Array of `[roots, pattern, ...]` tuples, one GlobEntry per
      # (root, pattern) pair. Roots are expanded to absolute paths (matching {#glob_descriptor}) so freshness
      # re-validation does not depend on the validating process's working directory.
      def watch_glob_entries(watch)
        return [] if watch.nil?

        tuples = watch.respond_to?(:call) ? instance_exec(&watch) : watch
        Array(tuples).flat_map do |tuple|
          roots, *patterns = Array(tuple)
          Array(roots).flat_map do |root|
            absolute = File.absolute_path(root.to_s)
            patterns.map { |pattern| Cache::Descriptor::GlobEntry.compute(root: absolute, pattern: pattern.to_s) }
          end
        end.uniq
      end

      # ADR-60 WD3 — `fetch_or_validate` stores a `[value, dependency_descriptor]` pair, but the producer's
      # declared `serialize:`/`deserialize:` contract covers the VALUE alone. These wrappers apply the custom
      # callable to the value half and Marshal the descriptor half, so a producer with a non-Marshal-clean
      # value keeps working unchanged. A nil callable returns nil — the store's default whole-pair Marshal
      # round-trip applies.
      def pair_serializer(serialize)
        return nil if serialize.nil?

        lambda do |pair|
          value, dependency_descriptor = pair
          Marshal.dump([serialize.call(value).b, Marshal.dump(dependency_descriptor)]).b
        end
      end

      def pair_deserializer(deserialize)
        return nil if deserialize.nil?

        lambda do |bytes|
          value_bytes, descriptor_bytes = Marshal.load(bytes) # rubocop:disable Security/MarshalLoad
          [deserialize.call(value_bytes), Marshal.load(descriptor_bytes)] # rubocop:disable Security/MarshalLoad
        end
      end

      def digest_config(config)
        canonical = Cache::Descriptor.canonicalize_value(config || {})
        Digest::SHA256.hexdigest(JSON.generate(canonical))
      end
    end
  end
end
