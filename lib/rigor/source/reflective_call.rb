# frozen_string_literal: true

require "prism"
require_relative "symbol_name"

module Rigor
  module Source
    # ADR-132 — one syntax-only reading of the spellings that reach a method by name: `send` / `__send__` /
    # `public_send` (nested too), a `method(:m)` handle that is then called (`.call`, `.()`, `[]`, `===`), an
    # `instance_method(:m)` handle that is bound and called (`bind_call`, `.bind(o).call`), and the block-pass forms
    # `&:m` and `&r.method(:m)`.
    #
    # The view reads only the node's own subtree (WD2): it resolves no receiver, types nothing, and does not decide
    # that `send` is `Kernel#send`. A name no literal fixes is `method_name: nil` ("not known", never "no call"), and
    # each consumer writes its own conservatism at its call site: `inv.method_name == :x` (must) or
    # `may_name?(inv, :x)` (may). Every node-valued field is a node of the analysed tree; the view mints, copies and
    # stores none.
    #
    # The sender, reader, invoker and binder sets are private (WD2.7), so a consumer cannot keep its own extraction
    # over them; the selector roles a consumer checks after unwrapping are {Spellings} (WD4).
    module ReflectiveCall
      # One reflective invocation of one method (WD1).
      #
      # - `node` — the tree's own node: the outer `send` / `.call` / `bind_call` `CallNode`, or the
      #   `BlockArgumentNode` of a block-pass. The only thing a consumer keys on or reports at.
      # - `method_name` — the Symbol a literal spells (through {SymbolName.of}), or nil when no literal fixes it.
      # - `name_node` — the operand that spells the name, or nil when none does (a splat hides it, a handle reader
      #   has no argument).
      # - `argument_offset` — an Integer index into `node.arguments.arguments` where the target's arguments start;
      #   `:yielded_after_self` (`&:m`: the first yielded value is `self`); `:yielded` (`&r.method(:m)`: every
      #   yielded value is an argument); or nil when a splat or `...` hides where they start.
      # - `block_node` — the block the target receives (`node.block` of a call), or nil.
      # - `self_node` — the node that becomes `self`, `:implicit`, `:yielded` (`&:m`), or nil when a splat hides it.
      # - `owner_node` — for an `instance_method` chain, the module whose instance side lookup starts at (a node, or
      #   `:implicit`); nil otherwise.
      # - `via` — the governing spelling: the innermost sender (`:send`, `:__send__`, `:public_send`), the handle
      #   reader (`:method`, `:public_method`, `:singleton_method`, `:instance_method`, `:public_instance_method`), or
      #   `:symbol_block` for `&:m`.
      # - `public_only` — true when Ruby raises unless the target is public.
      #
      # No member shares a name with a `Prism::CallNode` reader (WD2.4), so an Invocation handed where a call is
      # expected fails instead of half-corresponding.
      Invocation = Data.define(:node, :method_name, :name_node, :argument_offset, :block_node, :self_node,
                               :owner_node, :via, :public_only)

      SENDERS = Set[:send, :__send__, :public_send].freeze
      PUBLIC_SENDERS = Set[:public_send].freeze
      BOUND_READERS = Set[:method, :public_method, :singleton_method].freeze
      UNBOUND_READERS = Set[:instance_method, :public_instance_method].freeze
      PUBLIC_READERS = Set[:public_method, :public_instance_method].freeze
      # `Method#call` / `#[]` / `#===`; `.()` parses as `call`. `Method` has no `yield`.
      INVOKERS = Set[:call, :[], :===].freeze
      BINDERS = Set[:bind, :bind_call].freeze
      # `o.enum_for(:m)` calls `m` for each step.
      ENUMERATOR_MAKERS = Set[:enum_for, :to_enum].freeze
      # Every name `invocation` may answer for on the node itself: one frozen-Set lookup decides that a node is not
      # reflective.
      ENTRY_NAMES = (SENDERS | INVOKERS | Set[:bind_call]).freeze
      SPLATS = [Prism::SplatNode, Prism::ForwardingArgumentsNode].freeze
      NO_ARGUMENTS = [].freeze
      private_constant :SENDERS, :PUBLIC_SENDERS, :BOUND_READERS, :UNBOUND_READERS, :PUBLIC_READERS, :INVOKERS,
                       :BINDERS, :ENUMERATOR_MAKERS, :ENTRY_NAMES, :SPLATS, :NO_ARGUMENTS

      module_function

      # The Invocation a `send`-family call or a handle chain spells, or nil for any other node.
      def invocation(node)
        return nil unless node.is_a?(Prism::CallNode) && ENTRY_NAMES.include?(node.name)

        if SENDERS.include?(node.name)
          sender_invocation(node)
        else
          handle_invocation(node)
        end
      end

      # The Invocation `call_node`'s block-pass spells (`&:m`, `&r.method(:m)`), or nil.
      def block_pass(call_node)
        block = call_node.block if call_node.is_a?(Prism::CallNode)
        return nil unless block.is_a?(Prism::BlockArgumentNode)

        expression = block.expression
        if expression.is_a?(Prism::SymbolNode)
          return Invocation.new(node: block, method_name: SymbolName.of(expression.unescaped), name_node: expression,
                                argument_offset: :yielded_after_self, block_node: nil, self_node: :yielded,
                                owner_node: nil, via: :symbol_block, public_only: true)
        end
        return nil unless bound_reader?(expression)

        name_node = reader_name_node(expression)
        Invocation.new(node: block, method_name: literal_name(name_node), name_node: name_node,
                       argument_offset: :yielded, block_node: nil, self_node: expression.receiver || :implicit,
                       owner_node: nil, via: expression.name, public_only: PUBLIC_READERS.include?(expression.name))
      end

      # Whether `node` takes a method object by name: `r.method(:m)`, `public_method`, `singleton_method`.
      def method_handle?(node) = bound_reader?(node)

      # The name a {.method_handle?} node spells as a literal, or nil when no literal fixes it.
      def handle_name(node) = literal_name(reader_name_node(node))

      # The name `node` calls, without allocating: a `CallNode`'s own name, or the literal target its reflective
      # spelling names, or nil when no literal fixes it; for a `BlockArgumentNode`, the `&:m` or `&r.method(:m)`
      # name. Nil for any other node.
      def called_name(node)
        case node
        when Prism::CallNode then call_name(node)
        when Prism::BlockArgumentNode then block_argument_name(node.expression)
        end
      end

      # The name the first argument of a `send`-family call spells as a literal Symbol or String (`o.send(:r=, v)`
      # is `:r=`), or nil for any other node. Unlike {.called_name} it does not follow a sender that literal names
      # in turn (`o.send(:send, :r=, v)` is `:send`): the caller weighs the value the named method receives, which
      # is the call's own second argument only here.
      def sent_literal_name(node)
        return nil unless node.is_a?(Prism::CallNode) && SENDERS.include?(node.name)

        literal_name(node.arguments&.arguments&.first)
      end

      # Whether `node` calls a method that may reach a variable, a constant or a method by a name no literal of the
      # call has to show: a sender, a handle reader, an evaluator of a String, or a role that takes the name of what it
      # enumerates, reads, writes, defines or removes. For a consumer that reads names off the syntax and gives up on
      # such a call.
      def reaches_by_name?(node) = node.is_a?(Prism::CallNode) && NAME_REACHERS.include?(node.name)

      # The tree's own argument nodes the target receives, or nil when `argument_offset` is not an Integer.
      def argument_nodes(inv)
        offset = inv.argument_offset
        return nil unless offset.is_a?(Integer)

        (inv.node.arguments&.arguments || NO_ARGUMENTS).drop(offset)
      end

      # False only when the subtree proves that the target cannot be `name`: a literal that spells another name, or
      # an interpolated name whose literal fragments rule `name` out (and could not spell a sender that would
      # forward to `name` instead).
      def may_name?(inv, name)
        return inv.method_name == name if inv.method_name

        name_node = inv.name_node
        case name_node
        when Prism::SymbolNode, Prism::StringNode
          name_node.unescaped.b == name.name.b
        when Prism::InterpolatedStringNode, Prism::InterpolatedSymbolNode
          pattern = fragment_pattern(name_node)
          pattern.match?(name.name.b) || (forwarding_possible?(inv) && SENDERS.any? { pattern.match?(it.name.b) })
        else
          true
        end
      end

      class << self
        private

        def sender_invocation(node)
          arguments = node.arguments&.arguments || NO_ARGUMENTS
          return nil if arguments.empty?

          unwrap(node, arguments, 0, node.name, node.receiver || :implicit, nil)
        end

        # `r.method(:m).call(a)`, `r.method(:m)[a]`, `r.method(:m) === a`, `M.instance_method(:m).bind_call(o, a)`,
        # `M.instance_method(:m).bind(o).call(a)`.
        def handle_invocation(node)
          receiver = node.receiver
          return nil unless receiver.is_a?(Prism::CallNode)
          return bind_call_invocation(node, receiver) if node.name == :bind_call
          return bind_then_call_invocation(node, receiver) if receiver.name == :bind
          return nil unless bound_reader?(receiver)

          reader_unwrap(node, receiver, arguments_of(node), 0, receiver.receiver || :implicit)
        end

        # `M.instance_method(:m).bind_call(o, a)`: the first argument is `self`; a splat hides it and the offset.
        def bind_call_invocation(node, reader)
          return nil unless unbound_reader?(reader)

          arguments = arguments_of(node)
          return nil if arguments.empty?

          self_node = splat?(arguments.first) ? nil : arguments.first
          reader_unwrap(node, reader, arguments, self_node ? 1 : nil, self_node)
        end

        # `M.instance_method(:m).bind(o).call(a)`.
        def bind_then_call_invocation(node, binder)
          reader = binder.receiver
          bound = arguments_of(binder)
          return nil unless unbound_reader?(reader) && bound.size == 1

          self_node = splat?(bound.first) ? nil : bound.first
          reader_unwrap(node, reader, arguments_of(node), 0, self_node)
        end

        def arguments_of(call) = call.arguments&.arguments || NO_ARGUMENTS

        def reader_unwrap(node, reader, arguments, offset, self_node)
          name_node = reader_name_node(reader)
          name = literal_name(name_node)
          owner = reader.receiver || :implicit if UNBOUND_READERS.include?(reader.name)
          base = Invocation.new(node: node, method_name: name, name_node: name_node, argument_offset: offset,
                                block_node: node.block, self_node: self_node, owner_node: owner, via: reader.name,
                                public_only: PUBLIC_READERS.include?(reader.name))
          return base unless name && SENDERS.include?(name) && offset

          # `r.method(:send).call(:m, a)`: the handle names a sender, which the call's own arguments then unwrap.
          return base if arguments.size <= offset

          unwrap(node, arguments, offset, name, self_node, owner)
        end

        # Reads the name at `arguments[index]` of a call whose governing sender is `via`, unwrapping a literal that
        # names a sender again (`o.send(:public_send, :m)`): the innermost sender governs.
        def unwrap(node, arguments, index, via, self_node, owner)
          name_node = arguments[index]
          return splat_invocation(node, via, self_node, owner) if splat?(name_node)

          name = literal_name(name_node)
          if name && SENDERS.include?(name) && arguments.size > index + 1
            return unwrap(node, arguments, index + 1, name, self_node, owner)
          end

          Invocation.new(node: node, method_name: name, name_node: name_node, argument_offset: index + 1,
                         block_node: node.block, self_node: self_node, owner_node: owner, via: via,
                         public_only: PUBLIC_SENDERS.include?(via))
        end

        def splat_invocation(node, via, self_node, owner)
          Invocation.new(node: node, method_name: nil, name_node: nil, argument_offset: nil, block_node: node.block,
                         self_node: self_node, owner_node: owner, via: via, public_only: PUBLIC_SENDERS.include?(via))
        end

        def call_name(node)
          name = node.name
          if SENDERS.include?(name)
            arguments = node.arguments&.arguments
            return name if arguments.nil? || arguments.empty?

            return sent_name(arguments, 0)
          end
          return name unless INVOKERS.include?(name) || name == :bind_call

          inv = invocation(node)
          inv ? inv.method_name : name
        end

        def sent_name(arguments, index)
          name = literal_name(arguments[index])
          return name unless name && SENDERS.include?(name) && arguments.size > index + 1

          sent_name(arguments, index + 1)
        end

        def block_argument_name(expression)
          return SymbolName.of(expression.unescaped) if expression.is_a?(Prism::SymbolNode)

          literal_name(reader_name_node(expression)) if bound_reader?(expression)
        end

        def literal_name(node)
          SymbolName.of(node.unescaped) if node.is_a?(Prism::SymbolNode) || node.is_a?(Prism::StringNode)
        end

        def reader_name_node(reader)
          first = reader.arguments&.arguments&.first
          first unless splat?(first)
        end

        def bound_reader?(node)
          node.is_a?(Prism::CallNode) && BOUND_READERS.include?(node.name) && reader_arguments?(node)
        end

        def unbound_reader?(node)
          node.is_a?(Prism::CallNode) && UNBOUND_READERS.include?(node.name) && reader_arguments?(node)
        end

        # A handle reader takes exactly one name, and a block makes it some other method.
        def reader_arguments?(node)
          arguments = node.arguments&.arguments
          !arguments.nil? && arguments.size == 1 && node.block.nil?
        end

        def splat?(node) = SPLATS.any? { node.is_a?(it) }

        # Whether the call has an argument after the name, which a computed name spelling a sender would forward to.
        def forwarding_possible?(inv)
          offset = inv.argument_offset
          return true unless offset.is_a?(Integer)

          (inv.node.arguments&.arguments || NO_ARGUMENTS).size > offset
        end

        # The interpolated name as an anchored pattern over bytes: each literal fragment is itself, anything else any
        # text. Built and matched on binary Strings, so a fragment with invalid bytes (`"\xff#{x}"`) is compared as
        # bytes instead of raising.
        def fragment_pattern(node)
          source = node.parts.map do |part|
            part.is_a?(Prism::StringNode) ? Regexp.escape(part.unescaped.b) : ".*"
          end
          Regexp.new(["\\A", *source, "\\z"].map(&:b).join, Regexp::MULTILINE)
        end
      end

      # WD4 — the selector roles a consumer checks after unwrapping, declared once. Each is a frozen Symbol Set; a
      # consumer that wants a narrower set writes it as an expression over these with its reason beside it
      # (`MatchRebinding::SelfCalls` keeps `{eval}` because only `eval` shares the caller's `$~` frame).
      #
      # Each member is a method core Ruby 4.0.5 defines (witnessed by the spelling spec), and each role collects the
      # spellings today's engine recognises for it, so the union of a site's private list and these roles is the
      # arithmetic ADR-132 S1 writes down.
      module Spellings
        # Blocks run with `self` rebound to an object's singleton (`instance_*`) or to a module (`class_*`,
        # `module_*`).
        INSTANCE_EVALUATORS = Set[:instance_eval, :instance_exec].freeze
        MODULE_EVALUATORS = Set[:class_eval, :class_exec, :module_eval, :module_exec].freeze
        BLOCK_EVALUATORS = (INSTANCE_EVALUATORS | MODULE_EVALUATORS).freeze
        # Run a String of code: `eval` in the caller's binding, the `*_eval` forms with `self` rebound.
        STRING_EVALUATORS = Set[:eval, :instance_eval, :class_eval, :module_eval].freeze
        # Read or write the caller's locals by name, or capture the binding that does.
        FRAME_ACCESSORS = Set[:binding, :local_variables, :local_variable_get, :local_variable_set,
                              :local_variable_defined?].freeze
        # Define a method under the name of their first argument: on the receiver module's instance side
        # (`DEFINERS`), on the receiver's singleton (`SINGLETON_DEFINERS`), or as a copy of another (`ALIASERS`).
        DEFINERS = Set[:define_method].freeze
        SINGLETON_DEFINERS = Set[:define_singleton_method].freeze
        ALIASERS = Set[:alias_method].freeze
        REMOVERS = Set[:remove_method, :undef_method].freeze
        ATTRIBUTE_DEFINERS = Set[:attr, :attr_reader, :attr_writer, :attr_accessor].freeze
        ATTRIBUTE_WRITERS = Set[:attr_writer, :attr_accessor].freeze
        IVAR_READERS = Set[:instance_variable_get].freeze
        IVAR_WRITERS = Set[:instance_variable_set].freeze
        IVAR_REMOVERS = Set[:remove_instance_variable].freeze
        # `class_variable_set` only: no site reads `class_variable_get` today, so it has no role yet.
        CVAR_WRITERS = Set[:class_variable_set].freeze
        CONST_READERS = Set[:const_get].freeze
        CONST_WRITERS = Set[:const_set].freeze
        CONST_REMOVERS = Set[:remove_const].freeze
        # The default visibility for later `def`s, or the named methods' visibility.
        VISIBILITY_SETTERS = Set[:private, :public, :protected, :module_function].freeze
        CLASS_VISIBILITY_SETTERS = Set[:private_class_method, :public_class_method].freeze
        CONST_VISIBILITY_SETTERS = Set[:private_constant, :public_constant].freeze
        MIXERS = Set[:include, :prepend, :extend].freeze
        # Ask whether an object answers a name, without calling it.
        NAME_QUERIES = Set[:respond_to?].freeze

        # Every role above, by name, for the spelling spec's witness and for a consumer that lists them.
        ROLES = constants.reject { it == :ROLES }.to_h { [it, const_get(it)] }.freeze
      end

      NAME_REACHERS = (SENDERS | BOUND_READERS | UNBOUND_READERS | ENUMERATOR_MAKERS | Spellings::STRING_EVALUATORS |
                       Spellings::FRAME_ACCESSORS | Spellings::IVAR_READERS | Spellings::IVAR_WRITERS |
                       Spellings::CONST_WRITERS | Spellings::CONST_REMOVERS | Spellings::SINGLETON_DEFINERS).freeze
      private_constant :NAME_REACHERS
    end
  end
end
