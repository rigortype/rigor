# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "../source/node_children"
require_relative "alias_mutation_floor"
require_relative "mutation_rejoin"
require_relative "set_mutation"
require_relative "unknown_store_widening"

module Rigor
  module Inference
    # ADR-135 S3, the receiver-call and frame-access part (issues #3541 and #3578) — a local that holds a content
    # fact and is used by code the engine did not model takes the mutable-value floor
    # ({UnknownStoreWidening.mutable_value_floor}, ADR-135 WD6):
    #
    # - **a receiver call nothing models** ({.receiver_floor}): the receiver is a local, and the selector is
    #   - one its core class does not answer (`h.frob!` with no signature, which `method_missing`, a gem outside the
    #     analysed paths or a definer the engine did not read may answer);
    #   - one the project defines on the receiver's ancestry, which voids what the mutator and reader tables say
    #     about the core method: a reopen (`class Array; def first = (self << "s"; self[0]); end`), a module
    #     prepended or included into the class, a refinement of it, or a signature outside Ruby's own that declares
    #     it. The definer is read by owner, never by name alone: a `def first` on an unrelated class voids nothing;
    #   - one that defines on the object alone (`extend`, `define_singleton_method`, `singleton_class`), after which
    #     any call on it may run code no table describes. `def a.m` and `class << a` are the same use spelled
    #     without a call;
    # - **frame access** ({.frame_floor}): a string `eval` (`eval`, and `instance_eval` / `class_eval` /
    #   `module_eval` given arguments), a `local_variable_get` / `local_variable_set` whose name is computed, or a
    #   `Binding` handed to other code as a receiver or an argument (`ERB#result(binding)`). The code reached names
    #   no local at the call, so every local of the frame floors.
    #
    # Only a binding that holds a literal shape or an empty-witness refinement floors
    # ({AliasMutationFloor.literal_shape?}), as {OpaqueMutation} floors: a nominal (`Array[String]`) is a claim no
    # store is read to falsify. `binding.local_variable_get(:a)` with a literal name floors nothing here: the alias
    # seams follow it to `a`.
    #
    # The floor is applied twice. {.floor} runs with the other post-call effects of a call the evaluator runs as a
    # statement or types as a value, so a later operand of the same statement reads the floor. {.after_statement}
    # then reads every call the statement holds, where no post-call effect runs: an operand the evaluator types as a
    # pure value (`puts(a.frob!)`, `[a.frob!]`), and the body of a block or lambda, whose scope ends with it (a
    # captured local floors after the statement that holds the closure, ADR-135 WD6).
    #
    # Not covered: a `Binding` kept in an instance variable or returned and used by another method, a frame write
    # that rebinds a local to a value of another class, a use in a loop or block body read before it on a later
    # iteration, and the argument hand-off (ADR-135 S3, #3558).
    module UnmodelledUse
      STRING_EVALS = %i[instance_eval class_eval module_eval].to_set.freeze
      FRAME_NAME_CALLS = %i[local_variable_get local_variable_set].to_set.freeze
      SEND_NAMES = %i[send public_send __send__].to_set.freeze
      # What a `Binding` answers without running code against the frame. `local_variable_get` and
      # `local_variable_set` are read by their name argument instead.
      BINDING_READERS = %i[
        local_variable_get local_variable_set local_variable_defined? local_variables receiver source_location
      ].to_set.freeze
      # The calls that put a method on the receiver alone, or hand out the class that holds such methods.
      PER_OBJECT_DEFINERS = %i[extend define_singleton_method singleton_class].to_set.freeze
      NAME_LITERALS = [Prism::SymbolNode, Prism::StringNode].freeze
      CLOSURES = Set[Prism::BlockNode, Prism::LambdaNode].freeze
      # A body with locals of its own: nothing in it names a local of the statement's frame.
      FRAMES = Set[Prism::ClassNode, Prism::ModuleNode].freeze
      # The nodes whose statement list is an operand, typed as a value where it holds no write.
      VALUE_SEQUENCES = Set[Prism::ParenthesesNode, Prism::EmbeddedStatementsNode].freeze
      # `def a.m` and `class << a`, which also open a frame of their own.
      PER_OBJECT_DEFINITIONS = Set[Prism::DefNode, Prism::SingletonClassNode].freeze
      NO_ARGUMENTS = [].freeze
      WILDCARD = "*"
      private_constant :STRING_EVALS, :FRAME_NAME_CALLS, :SEND_NAMES, :BINDING_READERS, :PER_OBJECT_DEFINERS,
                       :NAME_LITERALS, :CLOSURES, :FRAMES, :VALUE_SEQUENCES, :PER_OBJECT_DEFINITIONS, :NO_ARGUMENTS,
                       :WILDCARD

      module_function

      # `scope` after `call_node`, with the receiver local and every local of the frame floored where the call is an
      # unmodelled use of them.
      def floor(call_node, scope)
        frame_floor(call_node, receiver_floor(call_node, scope, 0))
      end

      # `scope` after the statement `node`, with each local floored that a call anywhere in it uses unmodelled.
      # `nesting` counts the blocks and lambdas between the statement and `node`. The statement list of a branch,
      # loop or `begin` outside any closure is not entered: the evaluator runs it statement by statement on the scope
      # that flows on, and asks this of each. A closure's body is entered, since its scope ends with it, and so is a
      # `(…)` or an interpolation, which the evaluator may type as a value. A `def`, class or module body has a frame
      # of its own.
      #
      # Nothing floors in a frame no local of which holds a content fact, so such a statement is not walked: the
      # walk runs once per statement the evaluator runs.
      def after_statement(node, scope)
        content_local?(scope) ? sweep(node, scope, 0) : scope
      end

      # Whether a local of the frame holds a literal shape. No early exit: a `return` out of the block allocates.
      def content_local?(scope)
        found = false
        scope.locals.each_value { |type| found ||= AliasMutationFloor.literal_shape?(type) }
        found
      end

      def sweep(node, scope, nesting)
        klass = node.class
        if klass == Prism::CallNode
          scope = frame_floor(node, receiver_floor(node, scope, nesting))
        elsif PER_OBJECT_DEFINITIONS.include?(klass)
          return per_object_definition_floor(node, scope, nesting)
        elsif FRAMES.include?(klass)
          return scope
        end

        nesting += 1 if CLOSURES.include?(klass)
        entered = nesting.positive? || VALUE_SEQUENCES.include?(klass)
        node.rigor_each_child do |child|
          scope = sweep(child, scope, nesting) if entered || !child.instance_of?(Prism::StatementsNode)
        end
        scope
      end

      # `def a.m` and `class << a`: a method on the object the local `a` holds alone.
      def per_object_definition_floor(node, scope, nesting)
        target = node.is_a?(Prism::DefNode) ? node.receiver : node.expression
        floor_read(target, scope, nesting)
      end

      # `scope` with the local `call_node` is called on floored, when nothing models the call for the class the
      # local holds ({.unmodelled_receiver_call?}).
      def receiver_floor(call_node, scope, nesting)
        receiver = call_node.receiver
        return scope unless receiver.is_a?(Prism::LocalVariableReadNode) && receiver.depth >= nesting

        name = receiver.name
        type = scope.local(name)
        return scope if type.nil? || !AliasMutationFloor.literal_shape?(type)
        return scope unless unmodelled_receiver_call?(type, call_node.name, scope)

        floor_local(scope, name, type)
      end

      # Whether a call of `selector` on a value of `type` is one nothing models, for any carrier `type` can be.
      def unmodelled_receiver_call?(type, selector, scope)
        return true if PER_OBJECT_DEFINERS.include?(selector)
        if type.is_a?(Type::Union)
          return type.members.any? { |member| unmodelled_receiver_call?(member, selector, scope) }
        end

        class_name = carrier_class(type)
        return false if class_name.nil?

        loader = scope.environment.rbs_loader
        return false if loader.nil?

        return true if loader.instance_method(class_name: class_name, method_name: selector).nil?
        return true if loader.instance_method_declared_outside_core_stdlib?(class_name, selector)

        project_definer?(scope, class_name, selector)
      end

      # Whether the project defines `selector` where a call on an instance of the core class `class_name` finds it:
      # on the class or a module on its ancestry, or in a refinement of the class (wherever a `using` is in effect).
      # The name is asked first: nearly every call names a method the project defines nowhere, and the ancestry
      # walk allocates.
      def project_definer?(scope, class_name, selector)
        refined = scope.discovered_refinements[class_name]
        return true if !refined.nil? && refined.key?(WILDCARD)
        return false unless scope.project_method_name?(selector)
        return true unless scope.user_def_through_ancestors(class_name, selector).first.nil?

        !refined.nil? && refined.key?(selector)
      end

      # The core class a content carrier is an instance of, or nil for a type that carries no content fact.
      def carrier_class(type)
        return "Set" if SetMutation.constant?(type)

        UnknownStoreWidening.carrier_class(type)
      end

      # `scope` with every local floored, when `call_node` reaches the frame's locals without naming one.
      def frame_floor(call_node, scope)
        named = written_local(call_node)
        return floor_named(scope, named) if named
        return scope unless frame_access?(call_node, scope)

        scope.locals.reduce(scope) do |acc, (name, type)|
          AliasMutationFloor.literal_shape?(type) ? floor_local(acc, name, type) : acc
        end
      end

      # The local a `local_variable_set` with a literal name rebinds, or nil: that one local floors, since the value
      # written is not read here.
      def written_local(call_node)
        return nil unless call_node.name == :local_variable_set

        arguments = call_node.arguments&.arguments
        arguments && literal_name(arguments.first)
      end

      def floor_named(scope, name)
        type = scope.local(name)
        type.nil? || !AliasMutationFloor.literal_shape?(type) ? scope : floor_local(scope, name, type)
      end

      def frame_access?(call_node, scope)
        name = call_node.name
        arguments = call_node.arguments&.arguments || NO_ARGUMENTS
        return true if frame_call?(name, arguments) || sent_frame_call?(name, arguments)
        return true if !BINDING_READERS.include?(name) && binding_value?(call_node.receiver, scope)

        binding_argument?(arguments, scope)
      end

      # A call that runs a string against the frame, or reads or writes a local whose name is computed.
      def frame_call?(name, arguments)
        return true if name == :eval
        return false if arguments.empty?

        STRING_EVALS.include?(name) || (FRAME_NAME_CALLS.include?(name) && literal_name(arguments.first).nil?)
      end

      # A frame call reached through a literal `send`. Its own name argument is not read, so a `local_variable_get`
      # there counts as computed.
      def sent_frame_call?(name, arguments)
        return false unless SEND_NAMES.include?(name)

        sent = literal_name(arguments.first)
        sent == :eval || FRAME_NAME_CALLS.include?(sent) || (STRING_EVALS.include?(sent) && arguments.size > 1)
      end

      def binding_argument?(arguments, scope)
        arguments.any? do |argument|
          if argument.is_a?(Prism::KeywordHashNode)
            argument.elements.any? { |pair| pair.is_a?(Prism::AssocNode) && binding_value?(pair.value, scope) }
          else
            binding_value?(argument, scope)
          end
        end
      end

      # A value that is the frame's `Binding`, or may be: a `binding` call (`Proc#binding` reaches the frame the
      # proc closes over), or a local bound to a `Binding`.
      def binding_value?(node, scope)
        case node
        when Prism::CallNode then node.name == :binding && node.arguments.nil?
        when Prism::LocalVariableReadNode
          type = scope.local(node.name)
          type.is_a?(Type::Nominal) && type.class_name == "Binding"
        else false
        end
      end

      def literal_name(node)
        return nil unless NAME_LITERALS.include?(node.class) && node.unescaped.valid_encoding?

        node.unescaped.to_sym
      end

      # `scope` with the local `node` reads floored; `scope` for any other node, or a local of a closure between
      # the statement and the read.
      def floor_read(node, scope, nesting)
        return scope unless node.is_a?(Prism::LocalVariableReadNode) && node.depth >= nesting

        floor_named(scope, node.name)
      end

      def floor_local(scope, name, type)
        floored = UnknownStoreWidening.mutable_value_floor(type)
        return scope if floored == type

        MutationRejoin.rebind(scope, :with_mutated_local, name, floored, pre_state: type, kind: :local)
      end
    end
  end
end
