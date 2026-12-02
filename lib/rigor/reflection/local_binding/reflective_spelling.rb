# frozen_string_literal: true

require "prism"

module Rigor
  module Reflection
    class LocalBinding
      # Issue #3565 — what one node spells that can reach a local by a name the source does not write at the local:
      # nothing, or how far the reach goes. It reads the node alone; `super` and `define_method` need the scope around
      # them and are the walker's.
      #
      # The reach is one of
      # - `:scope`: the scope the node stands in and every scope around it up to the nearest `def`, `class` or
      #   `module` body (a call's caller-side binding);
      # - `:program`: the program scope's locals, whatever scope the node stands in (`TOPLEVEL_BINDING`, and `ERB`,
      #   whose `result` evaluates in `TOPLEVEL_BINDING` by default);
      # - `:file`: every local of the file (a frame reader that is handed other frames' bindings, and an alias of a
      #   reflective method, which may be called from any scope).
      module ReflectiveSpelling
        # Methods that read or write a local by name, or run code that does, in their caller's frame.
        CALLS = %i[
          binding local_variables local_variable_get local_variable_set local_variable_defined? eval
        ].freeze

        # Methods that run a string of code in the caller's binding. As a call they count only with an argument: the
        # block form reads no local by name.
        CODE_EVALUATORS = %i[instance_eval class_eval module_eval].freeze

        # A literal symbol or string of one of these names is a handle on the method, wherever it stands: what
        # `send`, `method`, `instance_method`, `&:binding` and `alias_method` take.
        NAMES = Ractor.make_shareable((CALLS + CODE_EVALUATORS).map(&:to_s))

        # Calls, and literals naming them, that hand a frame's binding to code outside the frame.
        FRAME_READERS = %i[set_trace_func binding_of_caller of_caller].freeze
        FRAME_READER_NAMES = Ractor.make_shareable(FRAME_READERS.map(&:to_s))

        # Constants that hand a frame's binding to code outside the frame (`TracePoint#binding`,
        # `RubyVM::DebugInspector`).
        FRAME_READER_CONSTANTS = %i[TracePoint DebugInspector].freeze

        module_function

        # @return `[reach, [start_offset, end_offset]]` or nil.
        def of(node)
          case node
          when Prism::CallNode then call(node)
          when Prism::SymbolNode, Prism::StringNode then literal(node)
          when Prism::ConstantReadNode, Prism::ConstantPathNode then constant(node)
          when Prism::AliasMethodNode then method_alias(node)
          end
        end

        # True when a method of this name runs in its caller's frame: a `super` inside a `def` of that name reaches
        # the def's locals.
        def method_name?(name) = NAMES.include?(name.to_s)

        def call(node)
          name = node.name
          site = range(node.message_loc || node.location)
          return [:file, site] if FRAME_READERS.include?(name) || aliases_reflective?(node)
          return [:scope, site] if CALLS.include?(name)

          [:scope, site] if CODE_EVALUATORS.include?(name) && !node.arguments.nil?
        end

        def aliases_reflective?(node)
          return false unless node.name == :alias_method

          (node.arguments&.arguments || []).any? { |argument| literal_name?(argument) }
        end

        def literal(node)
          value = node.unescaped
          return [:file, range(node.location)] if FRAME_READER_NAMES.include?(value)

          [:scope, range(node.location)] if NAMES.include?(value)
        end

        def literal_name?(node)
          (node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)) && NAMES.include?(node.unescaped)
        end

        def constant(node)
          name = node.name
          return [:file, range(node.location)] if FRAME_READER_CONSTANTS.include?(name)
          return nil unless %i[TOPLEVEL_BINDING ERB].include?(name)
          return nil if node.is_a?(Prism::ConstantPathNode) && !object_or_root?(node.parent)

          [:program, range(node.location)]
        end

        def object_or_root?(parent)
          case parent
          when nil then true
          when Prism::ConstantReadNode then parent.name == :Object
          when Prism::ConstantPathNode then parent.name == :Object && parent.parent.nil?
          else false
          end
        end

        # `alias mine eval`: `mine` may then be called from any scope.
        def method_alias(node)
          [:file, range(node.location)] if literal_name?(node.old_name)
        end

        def range(location) = [location.start_offset, location.end_offset]
      end
    end
  end
end
