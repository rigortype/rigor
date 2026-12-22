# frozen_string_literal: true

require "prism"

require_relative "../plugin/macro/heredoc_template"
require_relative "../plugin/macro/trait_registry"
require_relative "../source/literals"
require_relative "../source/node_children"
require_relative "synthetic_method"
require_relative "synthetic_method_index"
require_relative "synthetic_method_scanner/project_members"
require_relative "../source/project_parse"

module Rigor
  module Inference
    # ADR-16 slice 2b pre-pass — scans the project's source paths for class-level DSL calls that match any registered
    # plugin's `Plugin::Macro::HeredocTemplate` entry, instantiates the corresponding {SyntheticMethod} records, and
    # returns a frozen {SyntheticMethodIndex} the dispatcher consults below the RBS tier (per WD13 — user-authored RBS
    # overrides substrate synthesis).
    #
    # Two-phase walk:
    #
    # 1. **Hierarchy collection.** Visit every `class X < Y` decl
    #    in the project source set and record the parent chain in
    #    a lexical inheritance map. Cross-file ordering does not
    #    matter — every class in `paths:` is observed before
    #    matching starts.
    # 2. **Match + emit.** Re-walk each class body looking for
    #    `Prism::CallNode` whose name matches a template's
    #    `method_name` and whose argument at
    #    `symbol_arg_position` is a literal Symbol. The enclosing
    #    class must equal or inherit (lexically OR through the
    #    RBS env) from the template's `receiver_constraint`.
    #
    # Per WD4 the pre-pass mechanism is "scan all files once at startup, populate the index before per-file inference."
    # Slice 2b ships this strategy; future iterations may revisit to lazy emit (per WD4 alternatives) if the warm-cache
    # profile justifies it.
    #
    # Per WD13 floor — {#resolve_emit_return_type} resolves `returns_from_arg` (ADR-18) from `fact_store`
    # when present and otherwise records `Macro::HeredocTemplate::Emit#returns` strings (or `"untyped"`)
    # through {SyntheticMethod#return_type} verbatim. {MethodDispatcher::SyntheticMethodDispatch} promotes
    # Tier B (`origin_module`) via `RbsDispatch` and Tier C (`return_type`) via
    # `environment.nominal_for_name` to `Nominal[...]` when known in RBS, falling back to `Dynamic[Top]` for
    # `"untyped"` / `"void"` / `nil` or unknown/parameterized names.
    module SyntheticMethodScanner # rubocop:disable Metrics/ModuleLength
      module_function

      # @param paths — absolute paths to the project
      #   source files to scan.
      # @param environment — used for
      #   inheritance resolution against RBS-known classes
      #   (ActiveRecord::Base, Dry::Struct, etc.) that aren't
      #   declared in project source.
      # @param fact_store —
      #   the per-run cross-plugin fact store. ADR-18 lookups
      #   (`Plugin::Macro::HeredocTemplate::Emit#returns_from_arg`)
      #   consult this at scan time to resolve per-call-site
      #   return types from published facts; without it, those
      #   emit rows fall back to their static `returns:` (or
      #   `"untyped"` → `Dynamic[Top]`).
      # @param buffer —
      #   editor-mode buffer binding. When set, reads for the
      #   logical path resolve to the buffer's physical path so
      #   the pre-pass sees the in-flight bytes instead of the
      #   on-disk copy.
      def scan(plugin_registry:, paths:, environment: nil, fact_store: nil, buffer: nil)
        templates = collect_templates(plugin_registry)
        registries = collect_trait_registries(plugin_registry)
        nested_templates = collect_nested_class_templates(plugin_registry)
        return SyntheticMethodIndex::EMPTY if templates.empty? && registries.empty? && nested_templates.empty?
        # Tier B alone cannot emit without an environment: every trait entry funnels through
        # `module_instance_method_names`, which answers `[]` for a nil environment. The production pre-pass always
        # passes one (#476), so this gate guards the direct callers that pass none (a spec, a probe): a
        # registry-only scan would otherwise pay a whole-project parse to build a provably empty index. It mirrors
        # that nil guard and goes with it.
        return SyntheticMethodIndex::EMPTY if environment.nil? && templates.empty? && nested_templates.empty?

        sources = read_sources(paths, buffer: buffer)
        # With only trait registries contributing, a project that never writes a registry's method name (no
        # `devise` anywhere) cannot produce an entry: a call node named `devise` needs the text `devise` in its
        # file. Skip the parse (the dominant cost) then, and the environment build it would have asked for.
        return SyntheticMethodIndex::EMPTY if templates.empty? && nested_templates.empty? &&
                                              none_mention_registry_method?(sources, registries)

        asts = parse_sources(sources)
        entries, class_names = collect_all_entries(asts, templates, registries, nested_templates, environment,
                                                   fact_store)
        SyntheticMethodIndex.new(entries: decline_project_declared(entries, asts), class_names: class_names)
      end

      # The match + emit walk over every parsed file: `[entries, class_names]`.
      def collect_all_entries(asts, templates, registries, nested_templates, environment, fact_store)
        hierarchy = build_hierarchy(asts)
        concern_index = build_concern_index(asts)
        entries = []
        class_names = []
        asts.each do |path, ast|
          walk_class_bodies(ast) do |class_name, call_node|
            collect_entries(entries, templates, class_name, call_node, hierarchy, environment, path, fact_store)
            collect_trait_entries(entries, registries, class_name, call_node, hierarchy, environment, path)
            collect_concern_re_targeted_entries(
              entries, call_node, class_name, concern_index,
              templates, registries, hierarchy, environment, path, fact_store
            )
          end
          collect_nested_class_entries(entries, class_names, nested_templates, ast, path) unless nested_templates.empty?
        end
        [entries, class_names]
      end

      # PR #2286 review S1 — a Tier B entry whose name the class itself declares, or a project module it includes
      # or prepends declares, is dropped: Ruby answers that call from the project's member, ahead of the module
      # the registry included ({ProjectMembers}). Tier C entries (no `origin_module`) are left as they were.
      def decline_project_declared(entries, asts)
        return entries unless entries.any? { |entry| entry.provenance[:origin_module] }

        members = ProjectMembers.new(asts)
        entries.reject do |entry|
          entry.provenance[:origin_module] && members.declares?(entry.class_name, entry.method_name)
        end
      end

      # Aggregates `(plugin_id, template)` pairs across every plugin's `manifest.heredoc_templates` in registration
      # order. Empty when no plugin contributes Tier C entries.
      def collect_templates(plugin_registry)
        return [] if plugin_registry.nil? || plugin_registry.empty?

        plugin_registry.plugins.flat_map do |plugin|
          plugin.manifest.heredoc_templates.map do |template|
            [plugin.manifest.id, template]
          end
        end
      end

      # ADR-16 Tier B (slice 3b). Aggregates `(plugin_id, registry)` pairs across every plugin's
      # `manifest.trait_registries` in registration order. Empty when no plugin contributes Tier B entries.
      def collect_trait_registries(plugin_registry)
        return [] if plugin_registry.nil? || plugin_registry.empty?

        plugin_registry.plugins.flat_map do |plugin|
          plugin.manifest.trait_registries.map do |registry|
            [plugin.manifest.id, registry]
          end
        end
      end

      # ADR-36 — aggregates `(plugin_id, template)` pairs across every plugin's `manifest.nested_class_templates`. Empty
      # when no plugin contributes the nested-class emission tier.
      def collect_nested_class_templates(plugin_registry)
        return [] if plugin_registry.nil? || plugin_registry.empty?

        plugin_registry.plugins.flat_map do |plugin|
          plugin.manifest.nested_class_templates.map do |template|
            [plugin.manifest.id, template]
          end
        end
      end

      # ADR-36 nested-class emission. For each class that `extend`s a template's `receiver_constraint` and carries a
      # `<block_method> do ... end` block, mint one synthetic subclass per `<variant_method> <Const>, <Type>` row:
      #
      #   class Shape
      #     extend Mangrove::Enum
      #     variants do
      #       variant Circle, Float
      #     end
      #   end
      #
      # yields synthetic class `Shape::Circle` + instance method `Shape::Circle#inner -> Float`. The variant subclass
      # name is recorded in `class_names` so `Environment#class_known?` resolves the constant (and `.new` dispatches
      # through `meta_new`); `#inner`'s return type is the literal constant type argument (non-constant inner shapes
      # degrade to `Dynamic[Top]` per the slice-A floor).
      def collect_nested_class_entries(entries, class_names, nested_templates, ast, path)
        return if ast.nil?

        walk_classes(ast) do |class_name, class_node|
          body = class_body_statements(class_node)
          next if body.empty?

          nested_templates.each do |(plugin_id, template)|
            next unless body_extends?(body, template.receiver_constraint)

            each_variant_call(body, template) do |variant_const, inner_node|
              emit_variant(entries, class_names, class_name, variant_const, inner_node, template, plugin_id, path)
            end
          end
        end
      end

      # Walks every class declaration, yielding its fully-qualified name and the `Prism::ClassNode`. Mirrors
      # `walk_class_bodies`' scope-stack bookkeeping but hands back the class node itself.
      def walk_classes(node, scope_stack = [], &)
        return unless node.respond_to?(:compact_child_nodes)

        case node
        when Prism::ClassNode
          name = class_name_from(node, scope_stack)
          yield name, node if name
          new_stack = scope_stack + [node]
          node.body&.rigor_each_child { |child| walk_classes(child, new_stack, &) }
        when Prism::ModuleNode
          new_stack = scope_stack + [node]
          node.body&.rigor_each_child { |child| walk_classes(child, new_stack, &) }
        else
          node.rigor_each_child { |child| walk_classes(child, scope_stack, &) }
        end
      end

      def class_body_statements(class_node)
        body = class_node.body
        body.respond_to?(:body) ? body.body.compact : []
      end

      # True when the class body carries `extend <constraint>` (receiverless `extend` call with the constraint constant
      # as its first argument).
      def body_extends?(body, constraint)
        body.any? do |stmt|
          stmt.is_a?(Prism::CallNode) && stmt.receiver.nil? && stmt.name == :extend &&
            const_name_string(first_arg(stmt)) == constraint
        end
      end

      # Yields `(variant_const_name, inner_type_node)` for every `<variant_method> <Const>, <Type>` call inside the
      # template's `<block_method> do ... end` block(s).
      def each_variant_call(body, template, &)
        body.each do |stmt|
          next unless variants_block_call?(stmt, template)

          block_body_statements(stmt.block).each { |call| yield_variant(call, template, &) }
        end
      end

      def variants_block_call?(stmt, template)
        stmt.is_a?(Prism::CallNode) && stmt.receiver.nil? &&
          stmt.name == template.block_method && stmt.block.is_a?(Prism::BlockNode)
      end

      def yield_variant(call, template)
        return unless call.is_a?(Prism::CallNode) && call.receiver.nil? && call.name == template.variant_method

        args = call.arguments&.arguments || []
        variant_const = const_name_string(args[template.symbol_arg_position])
        return if variant_const.nil?

        yield variant_const, args[template.inner_arg_position]
      end

      def block_body_statements(block_node)
        body = block_node.body
        body.respond_to?(:body) ? body.body.compact : []
      end

      def emit_variant(entries, class_names, enclosing, variant_const, inner_node, template, plugin_id, path) # rubocop:disable Metrics/ParameterLists
        variant_class = "#{enclosing}::#{variant_const}"
        class_names << variant_class
        inner_type = const_name_string(inner_node) || "untyped"

        entries << SyntheticMethod.new(
          class_name: variant_class,
          method_name: template.inner_reader,
          return_type: inner_type,
          kind: SyntheticMethod::INSTANCE,
          provenance: {
            plugin_id: plugin_id,
            tier: "nested_class",
            enclosing: enclosing,
            variant: variant_const,
            source_path: path
          }
        )
      end

      def first_arg(call_node)
        call_node.arguments&.arguments&.first
      end

      # `path => source text` (nil when the file cannot be read), reading an editor buffer's in-flight bytes
      # for the logical path it is bound to.
      def read_sources(paths, buffer: nil)
        paths.to_h do |path|
          physical = buffer ? buffer.resolve(path) : path
          [path, File.read(physical)]
        rescue StandardError
          [path, nil]
        end
      end

      def parse_sources(sources)
        sources.to_h do |path, source|
          [path, source.nil? ? nil : Source::ProjectParse.parse(source, filepath: path).value]
        rescue StandardError
          [path, nil]
        end
      end

      def none_mention_registry_method?(sources, registries)
        names = registries.map { |(_plugin_id, registry)| registry.method_name.to_s }
        sources.each_value.none? do |source|
          !source.nil? && names.any? { |name| source.include?(name) }
        end
      end

      # ADR-16 slice 4 — Concern re-targeting index.
      #
      # Walks every top-level / nested `module M` decl looking for the ActiveSupport::Concern shape:
      #
      #     module M
      #       extend ActiveSupport::Concern
      #       included do
      #         # deferred DSL calls — fire on the *includer*, not on M
      #         devise :database_authenticatable
      #         has_one_attached :avatar
      #       end
      #     end
      #
      # The returned Hash maps `module_name => [deferred_call_node, ...]`. When a class body later contains `include M`,
      # the substrate replays each deferred call against the including class.
      #
      # Slice 4 scope (floor):
      # - constant-path `include M` only (not `include some_var`).
      # - one-hop: nested concerns (M's `included do; include N; end`)
      #   are NOT transitively replayed; deferred. Concrete demand
      #   is the trigger for adding the second hop.
      # - `class_methods do ... end` blocks are NOT yet handled —
      #   singleton-level emission is out of scope per the slice-3
      #   floor framing.
      #
      # Issue #3005 — the `included do` blocks of every body of a module some body extends with Concern are read: a
      # reopening that does not repeat the `extend` runs its block on a module that is already a concern (loaded
      # first, its `included do` raises, so no running program has the includer without the calls). A module no
      # body extends with Concern contributes nothing.
      CONCERN_NAME = "ActiveSupport::Concern"

      def build_concern_index(asts)
        bodies = Hash.new { |hash, name| hash[name] = [] }
        asts.each_value do |ast|
          next if ast.nil?

          walk_module_decls(ast, []) do |module_name, body|
            bodies[module_name] << body unless module_name.nil? || body.nil?
          end
        end
        index = {}
        bodies.each do |module_name, list|
          next unless list.any? { |body| concern_module_body?(body) }

          deferred_calls = list.flat_map { |body| collect_included_do_calls(body) }
          index[module_name] = deferred_calls.freeze if deferred_calls.any?
        end
        index.freeze
      end

      def walk_module_decls(node, scope_stack, &)
        return unless node.respond_to?(:compact_child_nodes)

        case node
        when Prism::ModuleNode
          name = class_name_from(node, scope_stack)
          yield name, node.body
          new_stack = scope_stack + [node]
          node.body&.rigor_each_child { |child| walk_module_decls(child, new_stack, &) }
        when Prism::ClassNode
          new_stack = scope_stack + [node]
          node.body&.rigor_each_child { |child| walk_module_decls(child, new_stack, &) }
        else
          node.rigor_each_child { |child| walk_module_decls(child, scope_stack, &) }
        end
      end

      # Recognises a module body that begins with (or contains at top level) an `extend ActiveSupport::Concern`
      # statement. Issue #3005 — `self.extend` and a receiverless or `self.` `send` / `public_send` /
      # `__send__(:extend, …)` are the same call.
      def concern_module_body?(body)
        return false unless body.respond_to?(:body)

        body.body.any? do |stmt|
          args = concern_extend_arguments(stmt)
          args&.any? { |arg| const_name_string(arg) == CONCERN_NAME }
        end
      end

      CONCERN_SEND_CALLS = %i[send public_send __send__].freeze
      private_constant :CONCERN_SEND_CALLS

      # The modules an `extend` statement on the module's own `self` names, or nil for any other statement.
      def concern_extend_arguments(stmt)
        return nil unless stmt.is_a?(Prism::CallNode)
        return nil unless stmt.receiver.nil? || stmt.receiver.is_a?(Prism::SelfNode)

        args = stmt.arguments&.arguments || []
        return args if stmt.name == :extend
        return nil unless CONCERN_SEND_CALLS.include?(stmt.name)

        name = args.first
        sent = name.unescaped if name.is_a?(Prism::SymbolNode) || name.is_a?(Prism::StringNode)
        sent == "extend" ? args.drop(1) : nil
      end

      def collect_included_do_calls(body)
        body.body.flat_map do |stmt|
          included_do = stmt.is_a?(Prism::CallNode) && stmt.receiver.nil? && stmt.name == :included
          next [] unless included_do && stmt.block.is_a?(Prism::BlockNode)

          block_body = stmt.block.body
          next [] unless block_body.respond_to?(:body)

          block_body.body.select { |inner| inner.is_a?(Prism::CallNode) && inner.receiver.nil? }
        end
      end

      # Slice 4 hook. When the current class body contains `include M` and M is a Concern with deferred DSL calls,
      # replay each deferred call against the including class. Acts as a re-targeting walker — no new manifest entries
      # needed; downstream `collect_entries` / `collect_trait_entries` fire just as if the calls had been written
      # directly in X's body.
      def collect_concern_re_targeted_entries(entries, call_node, class_name, concern_index, # rubocop:disable Metrics/ParameterLists
                                              templates, registries, hierarchy, environment, path, fact_store = nil)
        return unless call_node.name == :include && call_node.receiver.nil?
        return if concern_index.empty?

        args = call_node.arguments&.arguments || []
        args.each do |arg|
          name = const_name_string(arg)
          deferred = name && concern_index[name]
          next unless deferred

          deferred.each do |inner_call|
            collect_entries(entries, templates, class_name, inner_call, hierarchy, environment, path, fact_store)
            collect_trait_entries(entries, registries, class_name, inner_call, hierarchy, environment, path)
          end
        end
      end

      # Builds a lexical inheritance map `class_name => parent_class_name` by walking every top-level / nested `class X
      # < Y` decl across the AST set.
      def build_hierarchy(asts)
        hierarchy = {}
        asts.each_value do |ast|
          next if ast.nil?

          walk_class_decls(ast, []) do |class_name, parent_name|
            hierarchy[class_name] = parent_name if parent_name && !hierarchy.key?(class_name)
          end
        end
        hierarchy.freeze
      end

      def walk_class_decls(node, scope_stack, &)
        return unless node.respond_to?(:compact_child_nodes)

        if node.is_a?(Prism::ClassNode)
          name = class_name_from(node, scope_stack)
          parent = parent_name_from(node, scope_stack)
          yield name, parent if name
          new_stack = scope_stack + [node]
          node.body&.rigor_each_child { |child| walk_class_decls(child, new_stack, &) }
        elsif node.is_a?(Prism::ModuleNode)
          new_stack = scope_stack + [node]
          node.body&.rigor_each_child { |child| walk_class_decls(child, new_stack, &) }
        else
          node.rigor_each_child { |child| walk_class_decls(child, scope_stack, &) }
        end
      end

      # Yields `(class_name, call_node)` for every Prism::CallNode at class-body top level (singleton-context calls).
      # Nested method bodies, blocks, and conditionals are skipped — the Tier C call shapes the substrate targets all
      # live at the class body's top level.
      def walk_class_bodies(node, scope_stack = [], &)
        return unless node.respond_to?(:compact_child_nodes)

        if node.is_a?(Prism::ClassNode)
          name = class_name_from(node, scope_stack)
          new_stack = scope_stack + [node]
          if name && node.body.respond_to?(:body)
            node.body.body.each do |stmt|
              yield name, stmt if stmt.is_a?(Prism::CallNode) && stmt.receiver.nil?
            end
          end
          node.body&.rigor_each_child { |child| walk_class_bodies(child, new_stack, &) }
        elsif node.is_a?(Prism::ModuleNode)
          new_stack = scope_stack + [node]
          node.body&.rigor_each_child { |child| walk_class_bodies(child, new_stack, &) }
        else
          node.rigor_each_child { |child| walk_class_bodies(child, scope_stack, &) }
        end
      end

      def class_name_from(class_node, scope_stack)
        local = const_name_string(class_node.constant_path)
        return nil unless local

        prefix = scope_stack.filter_map do |ancestor|
          case ancestor
          when Prism::ClassNode, Prism::ModuleNode
            const_name_string(ancestor.constant_path)
          end
        end.join("::")
        prefix.empty? ? local : "#{prefix}::#{local}"
      end

      def parent_name_from(class_node, _scope_stack)
        return nil if class_node.superclass.nil?

        const_name_string(class_node.superclass)
      end

      def const_name_string(node)
        case node
        when Prism::ConstantReadNode then node.name.to_s
        when Prism::ConstantPathNode then constant_path_string(node)
        end
      end

      def constant_path_string(node)
        parent = node.parent
        name = node.name.to_s
        return name if parent.nil?

        parent_str = const_name_string(parent)
        parent_str ? "#{parent_str}::#{name}" : name
      end

      def collect_entries(entries, templates, class_name, call_node, hierarchy, environment, path, fact_store = nil) # rubocop:disable Metrics/ParameterLists
        templates.each do |(plugin_id, template)|
          next unless call_node.name == template.method_name
          next unless class_inherits_from?(class_name, template.receiver_constraint, hierarchy, environment)

          symbol_arg = literal_symbol_arg(call_node, template.symbol_arg_position)
          next if symbol_arg.nil?

          emit_entries_for(entries, class_name, symbol_arg, template, plugin_id, path, call_node, fact_store)
        end
      end

      # ADR-16 Tier B (slice 3b). For each matching call like `<X>.<method_name>(:trait_a, :trait_b)` where X inherits
      # from the registry's receiver_constraint: collect every registered trait symbol's module (silently skipping
      # unknown traits per design decision (2)) plus the always_included modules, then per-method-explode each module's
      # RBS instance methods into the index.
      #
      # Per slice 3 floor (per user agreement): the synthesised methods adopt `return_type: "untyped"` (Dynamic[T] at
      # dispatch). Precision promotion — looking up the module's actual RBS return type — is reserved for the ceiling
      # slice.
      def collect_trait_entries(entries, registries, class_name, call_node, hierarchy, environment, path)
        registries.each do |(plugin_id, registry)|
          next unless call_node.name == registry.method_name
          next unless class_inherits_from?(class_name, registry.receiver_constraint, hierarchy, environment)

          modules = resolve_trait_modules(registry, call_node)
          next if modules.empty?

          emit_trait_module_entries(entries, class_name, modules, registry, plugin_id, path, call_node, environment)
        end
      end

      # Resolves the set of modules to include from a Tier B call site:
      #
      # - `always_included` modules (unconditional);
      # - one module per literal Symbol argument the call carries
      #   (resolved through `registry.modules_by_symbol`; unknown
      #   symbols silently skipped per design decision (2)).
      #
      # Returns the module names: the `always_included` ones first, then those for the symbol arguments in order.
      def resolve_trait_modules(registry, call_node)
        modules = registry.always_included.dup
        positional_symbols(call_node, registry).each do |symbol|
          module_name = registry.module_for(symbol)
          modules << module_name if module_name
        end
        modules
      end

      def positional_symbols(call_node, registry)
        args_node = call_node.arguments
        return [] if args_node.nil?

        if registry.symbol_arg_position == Rigor::Plugin::Macro::TraitRegistry::REST_POSITION
          args_node.arguments.filter_map { |arg| literal_symbol_value(arg) }
        else
          symbol_arg = literal_symbol_arg(call_node, registry.symbol_arg_position)
          symbol_arg ? [symbol_arg] : []
        end
      end

      def literal_symbol_value(node)
        Source::Literals.symbol_or_string(node)
      end

      def emit_trait_module_entries(entries, class_name, modules, registry, plugin_id, path, call_node, environment) # rubocop:disable Metrics/ParameterLists
        modules.each do |module_name|
          method_names = module_instance_method_names(module_name, environment)
          method_names.each do |method_name|
            entries << build_trait_synthetic_method(
              class_name: class_name, method_name: method_name, module_name: module_name,
              registry: registry, plugin_id: plugin_id, path: path, call_node: call_node
            )
          end
        end
      end

      # Returns the Symbol method-name list defined on `module_name`'s RBS instance definition. Empty Array when the
      # module is not in the RBS env (silent skip — the synthetic emit produces nothing rather than fabricating method
      # names).
      #
      # RBS builds a module's instance definition over its self types, or over `Object` when it declares none:
      # `Kernel#puts`, `Object#hash`, the pretty-printer's mixin — and, for `module Devise::Models::X :
      # ActiveRecord::Base`, every `ActiveRecord::Base` method (`save`, `update`) — appear in its method table
      # beside its own members. They are not what including the module adds, and synthesising them would answer
      # the class's own or inherited methods from the module's view of them. A method is kept only when its
      # defining owner is the module itself or one of the module's own ancestors (its `include` / `prepend`
      # chain, which `definition.ancestors` lists without the self types or `Object`).
      #
      # A non-public method is skipped: the tier answers a call by name, and a private module method answered
      # for `user.secret` would silence the call Ruby rejects. A definition that carries no owner (the specs'
      # stubs) keeps every name.
      def module_instance_method_names(module_name, environment)
        return [] if environment.nil?

        loader = environment.rbs_loader
        return [] if loader.nil?

        definition = loader.instance_definition(module_name)
        return [] if definition.nil?

        own_ancestors = nil
        definition.methods.filter_map do |name, method|
          next name unless method.respond_to?(:defined_in)
          next unless method.public?

          own_ancestors ||= definition.ancestors.ancestors.to_set { |ancestor| ancestor.name.to_s }
          name if own_ancestors.include?(method.defined_in.to_s)
        end
      rescue StandardError
        []
      end

      def build_trait_synthetic_method(class_name:, method_name:, module_name:, registry:, plugin_id:, path:,
                                       call_node:)
        SyntheticMethod.new(
          class_name: class_name,
          method_name: method_name,
          return_type: "untyped",
          kind: SyntheticMethod::INSTANCE,
          provenance: {
            plugin_id: plugin_id,
            origin_module: module_name,
            trait_method: registry.method_name.to_s,
            template_constraint: registry.receiver_constraint,
            source_path: path,
            source_line: call_node.location.start_line
          }
        )
      end

      def emit_entries_for(entries, class_name, symbol_arg, template, plugin_id, path, call_node, fact_store = nil) # rubocop:disable Metrics/ParameterLists
        template.emit.each do |row|
          entries << build_synthetic_method(
            class_name: class_name, name_arg: symbol_arg, row: row,
            template: template, plugin_id: plugin_id, path: path, call_node: call_node,
            kind: SyntheticMethod::INSTANCE, fact_store: fact_store
          )
        end
        template.class_level_emit.each do |row|
          entries << build_synthetic_method(
            class_name: class_name, name_arg: symbol_arg, row: row,
            template: template, plugin_id: plugin_id, path: path, call_node: call_node,
            kind: SyntheticMethod::SINGLETON, fact_store: fact_store
          )
        end
      end

      # rubocop:disable Metrics/ParameterLists
      def build_synthetic_method(class_name:, name_arg:, row:, template:, plugin_id:, path:, call_node:, kind:,
                                 fact_store: nil)
        # rubocop:enable Metrics/ParameterLists
        SyntheticMethod.new(
          class_name: class_name,
          method_name: interpolate(row.name, name_arg).to_sym,
          return_type: resolve_emit_return_type(row, call_node, fact_store),
          kind: kind,
          provenance: {
            plugin_id: plugin_id,
            template_method: template.method_name.to_s,
            template_constraint: template.receiver_constraint,
            source_path: path,
            source_line: call_node.location.start_line
          }
        )
      end

      # ADR-18 three-tier fallback for the synthetic method's `return_type` string:
      #
      # 1. When `row.returns_from_arg` is present AND the
      #    call-site argument at the declared position is a
      #    resolvable constant reference AND the fact_store
      #    has a matching value, use that as the return type.
      # 2. Else if `row.returns` is a non-empty String, use it
      #    (the slice-6b static path).
      # 3. Else use `"untyped"` so the dispatcher's
      #    `promote_via_return_type` sentinel chain yields
      #    `Dynamic[Top]`.
      def resolve_emit_return_type(row, call_node, fact_store)
        resolved = resolve_returns_from_arg(row.returns_from_arg, call_node, fact_store)
        return resolved if resolved
        return row.returns if row.returns

        "untyped"
      end

      def resolve_returns_from_arg(returns_from_arg, call_node, fact_store)
        return nil if returns_from_arg.nil?

        source_rep = argument_source_representation(call_node, returns_from_arg.position)
        return nil if source_rep.nil?
        return nil if fact_store.nil?

        fact = fact_store.read(plugin_id: returns_from_arg.plugin_id, name: returns_from_arg.fact)
        return nil unless fact.is_a?(Hash)

        fact[source_rep]
      end

      # Extracts the source-text qualified-constant representation of the call's positional argument (e.g.,
      # `"Types::String"`). Returns nil for non-constant shapes (literals, method chains, blocks, …). The floor
      # intentionally accepts only ConstantReadNode / ConstantPathNode per ADR-18; chained-call argument resolution
      # stays deferred.
      def argument_source_representation(call_node, position)
        args = call_node.arguments&.arguments
        return nil if args.nil? || position >= args.size

        node = args[position]
        case node
        when Prism::ConstantReadNode then node.name.to_s
        when Prism::ConstantPathNode then qualified_constant_name(node)
        end
      end

      def qualified_constant_name(node)
        case node
        when Prism::ConstantReadNode then node.name.to_s
        when Prism::ConstantPathNode
          parent_name = node.parent.nil? ? nil : qualified_constant_name(node.parent)
          return nil if !node.parent.nil? && parent_name.nil?

          parent_name.nil? ? node.name.to_s : "#{parent_name}::#{node.name}"
        end
      end

      def interpolate(template_name, name_arg)
        template_name.gsub(Rigor::Plugin::Macro::HeredocTemplate::NAME_PLACEHOLDER, name_arg.to_s)
      end

      def class_inherits_from?(class_name, constraint, hierarchy, environment)
        return true if class_name == constraint

        # Walk the project-side lexical chain.
        current = class_name
        visited = Set.new
        while (parent = hierarchy[current]) && !visited.include?(parent)
          return true if parent == constraint

          visited << parent
          current = parent
        end

        # Fall back to the env's RBS-aware ordering for the case where the chain terminates at an RBS-known class
        # (ActiveRecord::Base, Dry::Struct, Sinatra::Base, …).
        return false if environment.nil?

        candidates = [class_name] + visited.to_a + [current]
        candidates.uniq.any? { |name| rbs_subtype?(name, constraint, environment) }
      end

      def rbs_subtype?(class_name, constraint, environment)
        ordering = environment.class_ordering(class_name, constraint)
        %i[equal subclass].include?(ordering)
      rescue StandardError
        false
      end

      def literal_symbol_arg(call_node, index)
        Source::Literals.symbol_arg(call_node, index)
      end
    end
  end
end
