# frozen_string_literal: true

module Rigor
  module Plugin
    class RbsInline < Base
      module Readers
        class BuiltinReader
          # ADR-141 WD3 guards 1 and 6 — what `RBS::InlineParser` does not know about where a member stands, read off the
          # Prism tree the parser walked.
          #
          # The upstream visitor has no singleton-class visitor, so every node inside `class << self` reaches it as if it
          # stood in the enclosing class body, and it reads no visibility call at all. This index answers both, keyed by
          # node identity, so the converter can look up the very `Prism::DefNode` / `Prism::CallNode` an upstream member
          # carries:
          #
          # - {#context}: `nil` for a node directly in a `class` / `module` body (through `if`, `begin` and blocks, as
          #   upstream reads them), `:self` inside a `class << self` that stands directly in that body, `:other` inside
          #   `class << obj` or a singleton class nested in another.
          # - {#visibility}: the visibility of a `def` (`:public`, `:private`, `:protected`), and for an `attr_*` call
          #   the visibility of each name's reader and writer. A `private` / `public` / `protected` section, `private
          #   def`, `private :name` (also `"name"`), `private attr_reader :a`, and `private_class_method :name` /
          #   `private_class_method def self.x` are read. Each scope — a class or module body, a `class << self` body, a
          #   block — starts public, as Ruby's does.
          # - {#module_function?}: a receiverless `def` that a bare `module_function` section, `module_function :name`
          #   or `module_function def` turned into a module function. A `public` / `private` / `protected` section ends
          #   a `module_function` one, as in Ruby.
          # - {#unresolved}: the line and spelling of each visibility call whose arguments name members this index
          #   cannot resolve (`private *NAMES`, `private(name_list)`), for the converter's notice.
          class ScopeIndex
            VISIBILITIES = %i[public private protected].freeze
            ATTRIBUTE_CALLS = %i[attr_reader attr_writer attr_accessor].freeze

            # Per-scope state while walking one body.
            Scope = Struct.new(:section, :module_function, :module_body, :defs, :singleton_defs, :attrs)
            private_constant :Scope

            attr_reader :unresolved

            def initialize(program)
              @context = {}.compare_by_identity
              @visibility = {}.compare_by_identity
              @attribute_visibility = {}.compare_by_identity
              @module_function = {}.compare_by_identity
              @unresolved = []
              walk(program, nil, new_scope(module_body: false))
            end

            def context(node)
              @context[node]
            end

            def visibility(def_node)
              @visibility.fetch(def_node, :public)
            end

            # `[reader_visibility, writer_visibility]` for `name` declared by the `attr_*` call `call_node`.
            def attribute_visibility(call_node, name)
              @attribute_visibility.dig(call_node, name) || %i[public public]
            end

            def module_function?(def_node)
              @module_function.fetch(def_node, false)
            end

            private

            def new_scope(module_body:)
              Scope.new(:public, false, module_body, [], [], [])
            end

            def walk(node, context, scope)
              case node
              when ::Prism::ClassNode, ::Prism::ModuleNode
                @context[node] = context
                walk(node.body, nil, new_scope(module_body: node.is_a?(::Prism::ModuleNode))) if node.body
              when ::Prism::SingletonClassNode
                inner = context.nil? && node.expression.is_a?(::Prism::SelfNode) ? :self : :other
                walk(node.body, inner, new_scope(module_body: false)) if node.body
              when ::Prism::DefNode
                record_def(node, context, scope)
              when ::Prism::ConstantWriteNode, ::Prism::ConstantPathWriteNode
                # Upstream reads a constant's annotation and does not visit its value, so neither does this index.
                @context[node] = context
              when ::Prism::BlockNode
                walk(node.body, context, new_scope(module_body: false)) if node.body
              when ::Prism::CallNode
                walk_call(node, context, scope)
              else
                node&.compact_child_nodes&.each { |child| walk(child, context, scope) }
              end
            end

            def record_def(node, context, scope)
              @context[node] = context
              scope.singleton_defs << node if node.receiver.is_a?(::Prism::SelfNode)
              return unless node.receiver.nil?

              @visibility[node] = scope.section
              @module_function[node] = true if scope.module_function
              scope.defs << node
            end

            def walk_call(node, context, scope)
              @context[node] = context
              return walk_children(node, context, scope) unless node.receiver.nil?

              case node.name
              when *VISIBILITIES then visibility_call(node, context, scope)
              when :module_function then module_function_call(node, context, scope)
              when :private_class_method then private_class_method_call(node, context, scope)
              when *ATTRIBUTE_CALLS then record_attribute(node, scope)
              else walk_children(node, context, scope)
              end
            end

            def walk_children(node, context, scope)
              node.compact_child_nodes.each { |child| walk(child, context, scope) }
            end

            def call_arguments(node)
              node.arguments&.arguments || []
            end

            def record_attribute(node, scope)
              names = call_arguments(node).grep(::Prism::SymbolNode).map { |symbol| symbol.unescaped.to_sym }
              @attribute_visibility[node] = names.to_h { |name| [name, [scope.section, scope.section]] }
              scope.attrs << node
            end

            def visibility_call(node, context, scope)
              arguments = call_arguments(node)
              if arguments.empty? && node.block.nil?
                scope.section = node.name
                scope.module_function = false
                return
              end

              arguments.each { |argument| apply_visibility(node, argument, context, scope) }
            end

            def apply_visibility(call, argument, context, scope)
              case argument
              when ::Prism::SymbolNode, ::Prism::StringNode
                name_visibility(scope, argument.unescaped.to_sym, call.name)
              when ::Prism::DefNode
                record_def(argument, context, scope)
                @visibility[argument] = call.name if argument.receiver.nil?
              when ::Prism::CallNode
                walk(argument, context, scope)
                attribute_call_visibility(argument, call.name) if ATTRIBUTE_CALLS.include?(argument.name)
              else
                @unresolved << [call.location.start_line, "#{call.name} #{argument.slice}"]
              end
            end

            # `private :name` — the most recent `def name` or `attr_*` name before the call, in this scope.
            def name_visibility(scope, name, visibility)
              writer = name.end_with?("=") ? name.to_s.delete_suffix("=").to_sym : nil
              definition = scope.defs.rfind { |def_node| def_node.name == name }
              @visibility[definition] = visibility if definition
              attribute = scope.attrs.rfind { |call| @attribute_visibility[call]&.key?(writer || name) }
              return unless attribute

              slots = @attribute_visibility[attribute][writer || name].dup
              slots[writer ? 1 : 0] = visibility
              @attribute_visibility[attribute][writer || name] = slots
            end

            def attribute_call_visibility(call, visibility)
              @attribute_visibility[call]&.each_key { |name| @attribute_visibility[call][name] = [visibility, visibility] }
            end

            def module_function_call(node, context, scope)
              arguments = call_arguments(node)
              if arguments.empty?
                scope.module_function = true if scope.module_body
                return
              end

              arguments.each do |argument|
                case argument
                when ::Prism::SymbolNode, ::Prism::StringNode
                  name = argument.unescaped.to_sym
                  definition = scope.defs.rfind { |def_node| def_node.name == name }
                  @module_function[definition] = true if definition
                when ::Prism::DefNode
                  record_def(argument, context, scope)
                  @module_function[argument] = true if argument.receiver.nil?
                else
                  @unresolved << [node.location.start_line, "module_function #{argument.slice}"]
                end
              end
            end

            def private_class_method_call(node, context, scope)
              call_arguments(node).each do |argument|
                case argument
                when ::Prism::DefNode
                  record_def(argument, context, scope)
                  @visibility[argument] = :private
                when ::Prism::SymbolNode, ::Prism::StringNode
                  # The singleton `def self.name` this names, in this body.
                  name = argument.unescaped.to_sym
                  definition = scope.singleton_defs.rfind { |def_node| def_node.name == name }
                  @visibility[definition] = :private if definition
                else
                  @unresolved << [node.location.start_line, "private_class_method #{argument.slice}"]
                end
              end
            end
          end
        end
      end
    end
  end
end
