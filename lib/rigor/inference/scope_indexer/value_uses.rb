# frozen_string_literal: true

require "prism"

require_relative "../../scope/discovery_index"
require_relative "../../source/reflective_call"

module Rigor
  module Inference
    module ScopeIndexer
      # Issue #3762 — the value-use half of the same-definer discharge's inert test (the other half is
      # {InertModules}). {.record_value_uses} files, in the {Scope::DiscoveryIndex::ENVELOPE_VALUE_USES} bucket, the
      # name every constant is written as wherever the program uses it as a value: anywhere but a mixin argument (the
      # `send` spellings included), its own `module` or `class` header, the prefix of a `::` path, or the receiver of
      # `.new` (a module has no `new`). The target of every constant write counts, so a rebind does, and so does the
      # literal name of a `const_get`, `const_set` or `remove_const` call. Every trailing part of a written path is
      # filed too (`Object::L` files `L`); nothing is resolved, and the reader asks every trailing part of a module's
      # name. The walk also files {Scope::DiscoveryIndex::ENVELOPE_MIXIN_REDEFINED} when the project defines or
      # aliases a mixin method anywhere but a plain class's instance side. `ScopeIndexer.build_methods_and_def_nodes`
      # calls {.record_value_uses} once per file.
      module ValueUses
        module_function

        CONSTANTS = [Prism::ConstantReadNode, Prism::ConstantPathNode].freeze
        LOOKUPS = %i[const_get const_set remove_const].freeze
        RECEIVER_LOOKUPS = %i[constantize safe_constantize].freeze
        # The mixin internals a redefinition of reaches every mixin, beside `ScopeIndexer`'s `MIXIN_KINDS`.
        MIXIN_INTERNALS = %i[append_features prepend_features extend_object].freeze
        META_CLASSES = %i[Module Class].freeze
        private_constant :CONSTANTS, :LOOKUPS, :RECEIVER_LOOKUPS, :MIXIN_INTERNALS, :META_CLASSES

        # Files the value-use mark of every constant `root` uses as a value, once per name in the file.
        def record_value_uses(root, tables)
          visit(root, tables, {})
        end

        # `owner` is what a receiverless `def` here defines on: `:class` in a `class` body other than `Module`'s or
        # `Class`'s (or a subclass of either), and `:other` anywhere else (a module, a singleton class, `Module` or
        # `Class`, a block, the top level).
        def visit(node, tables, seen, owner = :other)
          case node
          when Prism::ConstantReadNode then mark(node.name, tables, seen)
          when Prism::ConstantPathNode, Prism::ConstantPathTargetNode then visit_path(node, tables, seen, owner)
          when Prism::ConstantWriteNode, Prism::ConstantOrWriteNode, Prism::ConstantAndWriteNode,
               Prism::ConstantOperatorWriteNode, Prism::ConstantTargetNode
            mark(node.name, tables, seen)
            node.rigor_each_child { |child| visit(child, tables, seen, owner) }
          when Prism::ModuleNode, Prism::ClassNode, Prism::SingletonClassNode then visit_body(node, tables, seen, owner)
          when Prism::CallNode then visit_call(node, tables, seen, owner)
          when Prism::DefNode, Prism::AliasMethodNode then visit_definer(node, tables, seen, owner)
          else node.rigor_each_child { |child| visit(child, tables, seen, owner) }
          end
        end

        def visit_body(node, tables, seen, owner)
          header = node.is_a?(Prism::SingletonClassNode) ? nil : node.constant_path
          inner = node.is_a?(Prism::ClassNode) && !meta_class?(node) ? :class : :other
          body = node.body
          node.rigor_each_child do |child|
            visit(child, tables, seen, child.equal?(body) ? inner : owner) unless child.equal?(header)
          end
        end

        def meta_class?(node)
          [node.constant_path, node.superclass].any? { |path| META_CLASSES.include?(constant_name(path)) }
        end

        def constant_name(node)
          case node
          when Prism::ConstantReadNode then node.name
          when Prism::ConstantPathNode then node.parent.nil? ? node.name : nil
          end
        end

        # Issue #3762 — a `def` or `alias` of a mixin method (`prepend`, `append_features`, …) anywhere but a plain
        # class's instance side may run project code inside a mixin: `def self.prepend`, `class Class; def prepend`.
        def visit_definer(node, tables, seen, owner)
          if node.is_a?(Prism::DefNode)
            redefined(tables) if mixin_method?(node.name) && (!node.receiver.nil? || owner != :class)
          elsif mixin_method?(literal_name(node.new_name))
            redefined(tables)
          end
          node.rigor_each_child { |child| visit(child, tables, seen, owner) }
        end

        def redefined(tables)
          file_use(tables, Scope::DiscoveryIndex::ENVELOPE_MIXIN_REDEFINED)
        end

        def literal_name(node)
          return nil unless node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)

          text = node.unescaped
          text.valid_encoding? ? text.to_sym : nil
        end

        # A path is a value use as a whole; its parent is a prefix, walked only when it is not a constant (`x::L`).
        def visit_path(node, tables, seen, owner)
          written = written_path(node)
          mark(written, tables, seen) if written
          parent = node.parent
          visit(parent, tables, seen, owner) unless parent.nil? || CONSTANTS.any? { |kind| parent.is_a?(kind) }
        end

        def visit_call(node, tables, seen, owner)
          invocation = Source::ReflectiveCall.invocation(node)
          name = lookup_name(node, invocation)
          mark(name, tables, seen) if name
          redefined(tables) if mixin_definer?(node, invocation)
          kind, = ScopeIndexer.mixin_call_view(node)
          receiver = constant_new?(node) ? node.receiver : nil
          node.rigor_each_child do |child|
            next if child.equal?(receiver)
            next visit_mixin_arguments(child, tables, seen, owner) if kind && child.is_a?(Prism::ArgumentsNode)

            visit(child, tables, seen, owner)
          end
        end

        # The literal name a `const_get` / `const_set` / `remove_const` call passes (directly, or through a reflective
        # spelling: `send(:const_set, :L, x)`), or a `constantize` receiver spells.
        def lookup_name(node, invocation)
          return literal_text(node.receiver) if RECEIVER_LOOKUPS.include?(node.name)

          if invocation
            return nil unless LOOKUPS.include?(invocation.method_name)

            literal_text(Source::ReflectiveCall.argument_nodes(invocation)&.first)
          elsif LOOKUPS.include?(node.name)
            literal_text(node.arguments&.arguments&.first)
          end
        end

        # A `define_method` / `define_singleton_method` / `alias_method` whose literal name is a mixin method, on any
        # receiver, directly or through a reflective spelling.
        def mixin_definer?(node, invocation)
          if invocation
            return false unless DEFINER_NAME_CALLS.include?(invocation.method_name)

            arguments = Source::ReflectiveCall.argument_nodes(invocation)
          else
            return false unless DEFINER_NAME_CALLS.include?(node.name)

            arguments = node.arguments&.arguments
          end
          !arguments.nil? && mixin_method?(literal_name(arguments.first))
        end

        def mixin_method?(name) = MIXIN_KINDS.include?(name) || MIXIN_INTERNALS.include?(name)

        def literal_text(node)
          node.unescaped if node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)
        end

        # A mixin's constant arguments are no value use; any other argument is walked.
        def visit_mixin_arguments(arguments, tables, seen, owner)
          arguments.arguments.each do |argument|
            visit(argument, tables, seen, owner) unless CONSTANTS.any? { |kind| argument.is_a?(kind) }
          end
        end

        def constant_new?(node)
          node.name == :new && CONSTANTS.any? { |kind| node.receiver.is_a?(kind) }
        end

        # The whole path, the last name of one whose base is dynamic or missing (`x::L`, `Foo::::L`), or nil when the
        # syntax error took the last name (`Foo::.run`).
        def written_path(node)
          node.full_name
        rescue *Source::PrismNodeClasses::CONSTANT_PATH_ERRORS
          node.name
        end

        # Files `name` and every trailing part of it (`Object::L` files `L` too), once per name in the file.
        def mark(name, tables, seen)
          return if seen.key?(name)

          seen[name] = true
          return file_use(tables, name) if name.is_a?(Symbol)

          written = name.delete_prefix("::")
          # A literal no declared module can carry (`const_get("\xFF")`) names nothing to file.
          return unless written.valid_encoding?
          return file_use(tables, written.to_sym) unless written.include?("::")

          segments = written.split("::")
          segments.each_index { |start| file_use(tables, segments.drop(start).join("::").to_sym) }
        end

        def file_use(tables, name)
          ScopeIndexer.record_surface_mark(tables, Scope::DiscoveryIndex::ENVELOPE_VALUE_USES, name)
        end

        private_class_method :visit, :visit_body, :meta_class?, :constant_name, :visit_definer, :redefined,
                             :literal_name, :visit_path, :visit_call, :mixin_definer?, :visit_mixin_arguments,
                             :constant_new?, :written_path, :lookup_name, :mixin_method?, :literal_text, :mark,
                             :file_use
      end
    end
  end
end
