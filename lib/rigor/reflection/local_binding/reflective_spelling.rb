# frozen_string_literal: true

require "prism"

require_relative "../../source/reflective_call"

module Rigor
  module Reflection
    class LocalBinding
      # Issue #3565 — what one node spells that can reach a local by a name the source does not write at the local:
      # nothing, or how far the reach goes. It reads the node alone; a `def` named after a reflective method is the
      # walker's.
      #
      # The reach is one of
      # - `:scope`: the scope the node stands in and every scope around it up to the nearest `def`, `class` or
      #   `module` body. A direct call (`binding`, `eval(…)`) reads its caller's frame, which is that scope.
      # - `:program`: the program scope's locals, whatever scope the node stands in (`TOPLEVEL_BINDING`, and `ERB`,
      #   whose `result` evaluates in `TOPLEVEL_BINDING` by default).
      # - `:file`: every local of the file. A literal symbol or string naming a reflective method is a handle on it
      #   (`method(:eval)`, `instance_method(:eval)`, `alias`, `define_method(:eval, &body)`), and a handle runs in
      #   whatever frame calls it; a frame reader is handed other frames' bindings; `binding` on a receiver is the
      #   binding of the frame a proc was made in.
      module ReflectiveSpelling
        # Methods that read or write a local by name, or run code that does, in their caller's frame: the seam's
        # frame accessors, and `eval`, the one string evaluator with no block form.
        CALLS = (Source::ReflectiveCall::Spellings::FRAME_ACCESSORS |
                 (Source::ReflectiveCall::Spellings::STRING_EVALUATORS -
                  Source::ReflectiveCall::Spellings::BLOCK_EVALUATORS)).to_a.freeze

        # Methods that run a string of code in the caller's binding and also have a block form. As a call they count
        # only with an argument: the block form reads no local by name.
        CODE_EVALUATORS = (Source::ReflectiveCall::Spellings::STRING_EVALUATORS &
                           Source::ReflectiveCall::Spellings::BLOCK_EVALUATORS).to_a.freeze

        # The nine names: a literal of one, anywhere, is a handle on the method.
        NAMES = Ractor.make_shareable((CALLS + CODE_EVALUATORS).map(&:to_s))

        # Calls that hand a frame's binding to code outside the frame.
        FRAME_READERS = %i[set_trace_func add_trace_func binding_of_caller of_caller].freeze

        # Constants that hand a frame's binding to code outside the frame (`TracePoint#binding`,
        # `RubyVM::DebugInspector`).
        FRAME_READER_CONSTANTS = %i[TracePoint DebugInspector].freeze

        # Constants that reach the program scope's locals.
        PROGRAM_CONSTANTS = %i[TOPLEVEL_BINDING ERB].freeze

        # What a literal can name with the whole file as its reach, and with the program scope as its reach: the
        # method names above, and the constants by name (`const_get(:TracePoint)`).
        FILE_NAMES = Ractor.make_shareable(NAMES + (FRAME_READERS + FRAME_READER_CONSTANTS).map(&:to_s))
        PROGRAM_NAMES = Ractor.make_shareable(PROGRAM_CONSTANTS.map(&:to_s))

        module_function

        # @return `[reach, [start_offset, end_offset]]` or nil.
        def of(node)
          case node
          when Prism::CallNode then call(node)
          when Prism::SymbolNode, Prism::StringNode then named(node.unescaped, node)
          when Prism::InterpolatedStringNode then adjacent(node)
          when Prism::ConstantReadNode, Prism::ConstantPathNode then constant(node)
          end
        end

        # True when a method of this name runs in its caller's frame: inside a `def` of that name, `super` and
        # `method(__method__).super_method` are the inherited method reading the def's locals.
        def method_name?(name) = NAMES.include?(name.to_s)

        def call(node)
          name = node.name
          site = range(node.message_loc || node.location)
          return [:file, site] if FRAME_READERS.include?(name) || foreign_binding?(node)
          return [:scope, site] if CALLS.include?(name)

          [:scope, site] if CODE_EVALUATORS.include?(name) && !node.arguments.nil?
        end

        # `blk.binding`, `make.binding`: `Proc#binding` is the binding of the frame the proc was made in, which may be
        # any frame of the file. A bare `binding` (or `self.binding`) is the caller's own frame.
        def foreign_binding?(node)
          receiver = node.receiver
          node.name == :binding && !receiver.nil? && !receiver.is_a?(Prism::SelfNode)
        end

        def named(value, node)
          return [:file, range(node.location)] if FILE_NAMES.include?(value)

          [:program, range(node.location)] if PROGRAM_NAMES.include?(value)
        end

        # Adjacent literals (`"ev" "al"`) are one string: they are joined before the name is looked up. A part that
        # is not a plain string literal leaves the value unknown.
        def adjacent(node)
          parts = node.parts
          return nil unless parts.all?(Prism::StringNode)

          named(parts.map(&:unescaped).join, node)
        end

        def constant(node)
          name = node.name
          return [:file, range(node.location)] if FRAME_READER_CONSTANTS.include?(name)
          return nil unless PROGRAM_CONSTANTS.include?(name)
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

        def range(location) = [location.start_offset, location.end_offset]
      end
    end
  end
end
