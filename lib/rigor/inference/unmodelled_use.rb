# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "../source/node_children"
require_relative "../source/reflective_call"
require_relative "alias_mutation_floor"
require_relative "mutation_rejoin"
require_relative "set_mutation"
require_relative "unknown_store_widening"

module Rigor
  module Inference
    # ADR-135 S3 (issues #3541, #3578 and #3558) — a local that holds a content fact and is used by code the engine
    # did not model takes the mutable-value floor ({UnknownStoreWidening.mutable_value_floor}, ADR-135 WD6):
    #
    # - **an argument hand-off that is not a proven borrow** ({.argument_floor}): the local is passed bare, as a
    #   positional argument, a keyword's value (`k: a`, `a:`), a splat (`*a`, `**a`) or a block-pass (`&a`), to a
    #   call, a `super` or a `yield`. Two hand-offs are borrows and floor nothing here:
    #   - one the callee census owns: the call resolves to project definitions, or is one of the sinks the census
    #     reads as writing every argument ({StatementEvaluator#hand_off_census_owned?}). The census floors what the
    #     definitions write, and a callee that only keeps its argument is ADR-135 S5's;
    #   - an argument of a method Ruby's own signatures declare on a value class ({VALUE_CLASSES}: the four
    #     containers and the immutable scalars) that the project does not redefine and that does not keep its
    #     argument ({KEEPERS}): `a.concat(b)`, `h.merge(o)`, `names.include?(a)`.
    #
    #   Everything else escapes: a call on an untyped receiver, `X.new(a)`, an implicit-self call nothing answers,
    #   a call on a typed receiver the census does not follow, a method only a signature answers (`puts a`,
    #   `JSON.generate(a)`: a signature says what a method returns, not what it does to its argument), and an
    #   argument a core container keeps (`out << a`). A probe (`dump_type(a)`, `assert_type(t, a)`) is no use.
    #   A local proven frozen ({FrozenLocal}, WD11) keeps what the proof covers: a frozen String everything, a
    #   frozen container its arity and keys, with each slot floored ({UnknownStoreWidening.frozen_container_floor}).
    #   A tuple or hash shape handed on as a splat (`*a`, `**h`) is copied by the call, so it floors the same way.
    #   A refinement the statement itself puts on the local (an assertion signature's
    #   `value is non-empty-string`, the literal `expect(x).to eq("a")` narrows `x` to) is what a call established on
    #   return, and is kept, unless the statement writes the local, reads it ahead of the hand-off or hands it on in
    #   a block;
    # - **a receiver call nothing models** ({.receiver_floor}): the receiver is a local, the call is written plainly,
    #   through a literal `send` / `public_send` / `__send__` (`a.send(:frob!)`), or as an attribute write
    #   (`a.zz += 1`, `a.zz ||= 1`, `a.zz, b = 1, 2`), and the selector is
    #   - one its core class does not answer (`h.frob!` with no signature, which `method_missing`, a gem outside the
    #     analysed paths or a definer the engine did not read may answer);
    #   - one the project defines where a call on the core class finds it, which voids what the mutator and reader
    #     tables say about the core method ({.project_definer?} lists exactly which definers are seen): a `def`, an
    #     `alias` / `alias_method`, an `attr_*` or a literal `define_method` on the class or on a core ancestor of it
    #     (`class Array; def first = (self << "s"; self[0]); end`, `module Kernel; def frozen?`,
    #     `Array.define_method(:max) { … }`), a `def` in a named project module prepended or included into the
    #     class, a refinement that reaches it, or a signature outside Ruby's own that declares it: a project,
    #     plugin, gem or collection signature says what the method returns, not what it does to its receiver.
    #     Rigor's core overlay (`data/core_overlay/`, the methods of a Ruby no rbs release declares yet) is read
    #     as core is. The definer is
    #     read by owner, never by name alone: a `def first` on an unrelated class voids nothing;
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
    # statement or types as a value, so what the evaluator runs from the scope that call leaves reads the floor
    # (the body of a conditional whose condition holds the call). {.after_statement}
    # then reads every call the statement holds, where no post-call effect runs: an operand the evaluator types as a
    # pure value (`puts(a.frob!)`, `[a.frob!]`, `puts(c ? a.frob! : 1)`), and the body of a block or lambda, whose
    # scope ends with it (a captured local floors after the statement that holds the closure, ADR-135 WD6).
    #
    # Two things it floors that it need not, both a loss of precision only. A local the statement itself rebinds
    # after the call (`a = [a.frob!.size, 2]`) floors, because the pass reads the frame after the statement. A
    # frozen receiver floors too, a String under `# frozen_string_literal: true` included: the frozen proof
    # ({FrozenLocal}, WD11) is read at an argument hand-off only.
    #
    # Not covered: a later operand of the same statement, which still reads the fact from before the call
    # (`puts(a.frob!, a.last.bytesize)`, `[o.keep(a), a.last.bytesize]`), since the evaluator types the operands of
    # a call from one scope and the floor lands after the statement (#3683: it needs the scope threaded through
    # operand typing); a method put on the core class by a string `class_eval` or by a `Module.new { def … }` given
    # to `prepend` or `include` (#3654); a `Binding` kept in an instance variable or returned and used by another
    # method, a frame write that rebinds a local to a value of another class, and a use in a loop or block body read
    # before it on a later iteration. An argument that is not the bare local (`o.keep([a])`, `o.keep(a.first)`,
    # `o.keep(k: { v: a })`) and a local stored or returned are the remaining positions of ADR-135 S4a, and so is a
    # local a resolved callee keeps without writing (S5).
    module UnmodelledUse
      STRING_EVALS = %i[instance_eval class_eval module_eval].to_set.freeze
      FRAME_NAME_CALLS = %i[local_variable_get local_variable_set].to_set.freeze
      ANSWERED = :answered
      UNANSWERED = :unanswered
      DEFINED = :defined
      # What a `Binding` answers without running code against the frame. `local_variable_get` and
      # `local_variable_set` are read by their name argument instead.
      BINDING_READERS = %i[
        local_variable_get local_variable_set local_variable_defined? local_variables receiver source_location
      ].to_set.freeze
      # The calls that put a method on the receiver alone, or hand out the class that holds such methods.
      PER_OBJECT_DEFINERS = %i[extend define_singleton_method singleton_class].to_set.freeze
      NAME_LITERALS = [Prism::SymbolNode, Prism::StringNode].freeze
      CLOSURES = Set[Prism::BlockNode, Prism::LambdaNode].freeze
      # The nodes whose statement list the evaluator runs, statement by statement, in the place of the node.
      FLOW_NODES = Set[
        Prism::IfNode, Prism::UnlessNode, Prism::ElseNode, Prism::CaseNode, Prism::CaseMatchNode, Prism::WhenNode,
        Prism::InNode, Prism::WhileNode, Prism::UntilNode, Prism::ForNode, Prism::BeginNode, Prism::RescueNode,
        Prism::EnsureNode
      ].freeze
      # A call on the receiver spelled as a write: `a.zz += 1`, `a.zz ||= 1`, `a.zz &&= 1`, `a.zz, b = 1, 2`.
      ATTRIBUTE_WRITES = Set[
        Prism::CallOperatorWriteNode, Prism::CallOrWriteNode, Prism::CallAndWriteNode, Prism::CallTargetNode
      ].freeze
      # `def a.m` and `class << a`, which also open a frame of their own.
      PER_OBJECT_DEFINITIONS = Set[Prism::DefNode, Prism::SingletonClassNode].freeze
      NO_ARGUMENTS = [].freeze
      # The nodes that hand arguments to other code: a call, and a `super` or `yield` with an argument list.
      HAND_OFFS = Set[Prism::CallNode, Prism::SuperNode, Prism::YieldNode].freeze
      private_constant :STRING_EVALS, :FRAME_NAME_CALLS, :ANSWERED, :UNANSWERED, :DEFINED, :BINDING_READERS,
                       :PER_OBJECT_DEFINERS, :NAME_LITERALS, :CLOSURES, :FLOW_NODES, :ATTRIBUTE_WRITES,
                       :PER_OBJECT_DEFINITIONS, :NO_ARGUMENTS, :HAND_OFFS

      module_function

      # `scope` after `call_node`, with the receiver local, the argument locals and every local of the frame floored
      # where the call is an unmodelled use of them. `evaluator` is the one running the call: its callee census
      # says which hand-offs it owns. `before` is the scope the call was entered with.
      def floor(call_node, scope, evaluator, before)
        scope = argument_floor(call_node, scope, 0, evaluator, before, call_node)
        frame_floor(call_node, receiver_floor(call_node.receiver, sent_selector(call_node), scope, 0))
      end

      # `scope` after the statement `node`, with each local floored that a call anywhere in it uses unmodelled.
      # `evaluator` is the one that ran the statement and `before` the scope it ran from.
      #
      # Nothing floors in a frame no local of which holds a content fact, so such a statement is not walked: the
      # walk runs once per statement the evaluator runs.
      def after_statement(node, scope, evaluator, before)
        content_local?(scope) ? sweep(node, scope, 0, true, evaluator, before, node) : scope
      end

      # Whether a local of the frame holds a literal shape. No early exit: a `return` out of the block allocates.
      def content_local?(scope)
        found = false
        scope.locals.each_value { |type| found ||= AliasMutationFloor.literal_shape?(type) }
        found
      end

      # `nesting` counts the blocks and lambdas between the statement and `node`. `flowing` is true while `node` is
      # the statement itself or a branch, loop or `begin` the evaluator runs in its place: the statement list of
      # such a node is not entered, because the evaluator runs it statement by statement on the scope that flows on
      # and asks {.after_statement} of each. Under anything else (a call's operand, a literal's element, an
      # interpolation, a write's value, a closure's body) the evaluator may type the node as a value and drop what
      # its branches did to the scope, so every statement list there is entered. A `def` body has a frame of its
      # own and is not entered. A class or module body in a closure is: a read there names its own locals, which
      # the depth test in {.receiver_floor} keeps out of this frame. `statement` is the node the walk started from,
      # which {.argument_floor} reads for a write of a handed-on local.
      def sweep(node, scope, nesting, flowing, evaluator, before, statement)
        klass = node.class
        if HAND_OFFS.include?(klass)
          scope = argument_floor(node, scope, nesting, evaluator, before, statement)
          if klass == Prism::CallNode
            scope = frame_floor(node, receiver_floor(node.receiver, sent_selector(node), scope, nesting))
          end
        elsif ATTRIBUTE_WRITES.include?(klass)
          scope = attribute_write_floor(node, scope, nesting)
        elsif PER_OBJECT_DEFINITIONS.include?(klass)
          return per_object_definition_floor(node, scope, nesting)
        end

        nesting += 1 if CLOSURES.include?(klass)
        flowing &&= FLOW_NODES.include?(klass)
        node.rigor_each_child do |child|
          unless flowing && child.instance_of?(Prism::StatementsNode)
            scope = sweep(child, scope, nesting, flowing, evaluator, before, statement)
          end
        end
        scope
      end

      # Whether `node` hands arguments to other code: a call, a `super` or a `yield`.
      def hand_off_node?(node) = HAND_OFFS.include?(node.class)

      # Whether the evaluator runs the statement lists of `node` statement by statement.
      def flow_node?(node) = FLOW_NODES.include?(node.class)

      # `a.zz += 1`, `a.zz ||= 1` and `a.zz &&= 1` call `zz` and `zz=` on the local, and a multiple-assignment target
      # `a.zz, b = 1, 2` calls `zz=`.
      def attribute_write_floor(node, scope, nesting)
        return receiver_floor(node.receiver, node.name, scope, nesting) if node.instance_of?(Prism::CallTargetNode)

        scope = receiver_floor(node.receiver, node.read_name, scope, nesting)
        receiver_floor(node.receiver, node.write_name, scope, nesting)
      end

      # `def a.m` and `class << a`: a method on the object the local `a` holds alone.
      def per_object_definition_floor(node, scope, nesting)
        target = node.is_a?(Prism::DefNode) ? node.receiver : node.expression
        floor_read(target, scope, nesting)
      end

      # `scope` with the local `receiver` reads floored, when nothing models a call of `selector` for the class the
      # local holds ({.unmodelled_receiver_call?}).
      def receiver_floor(receiver, selector, scope, nesting)
        return scope unless receiver.is_a?(Prism::LocalVariableReadNode) && receiver.depth >= nesting

        name = receiver.name
        type = scope.local(name)
        return scope if type.nil? || !AliasMutationFloor.literal_shape?(type)
        return scope unless unmodelled_receiver_call?(type, selector, scope)

        floor_local(scope, name, type)
      end

      # The method `call_node` calls on its receiver: the literal name a `send`, `public_send` or `__send__` is
      # given (`a.send(:grow!)` is `a.grow!`, read by {Source::ReflectiveCall}), else the call's own name.
      def sent_selector(call_node)
        Source::ReflectiveCall.called_name(call_node) || call_node.name
      end

      # Whether a call of `selector` on a value of `type` is one nothing models.
      #
      # For a union the two reasons read differently. A selector the project or a library signature defines on one
      # carrier member's class floors, since that member may be the receiver. A selector a carrier member's class
      # does not answer, and nothing the engine read defines there, floors only when no carrier member answers it:
      # the member that does not is not the receiver where the call returns (`y.bytesize if y.is_a?(String)` in a
      # block is read here on the union the frame holds). The cost is a `method_missing` on one member's class
      # beside a member that answers, which keeps the fact.
      def unmodelled_receiver_call?(type, selector, scope)
        return true if PER_OBJECT_DEFINERS.include?(selector)

        loader = scope.environment.rbs_loader
        return false if loader.nil?
        return member_verdict(type, selector, scope, loader) != ANSWERED unless type.is_a?(Type::Union)

        answered = false
        unanswered = false
        type.members.each do |member|
          verdict = member_verdict(member, selector, scope, loader)
          return true if verdict == DEFINED

          answered ||= verdict == ANSWERED
          unanswered ||= verdict == UNANSWERED
        end
        unanswered && !answered
      end

      # What the core class of one carrier says of `selector`: {DEFINED} when a signature outside Ruby's own or a
      # definer {.project_definer?} sees puts one there, whether or not core declares the name; {UNANSWERED} when
      # nothing declares or defines it; else {ANSWERED}. Nil for a type that is no carrier.
      def member_verdict(type, selector, scope, loader)
        class_name = carrier_class(type)
        return nil if class_name.nil?
        if loader.instance_method(class_name: class_name, method_name: selector).nil?
          return project_definer?(scope, class_name, selector) ? DEFINED : UNANSWERED
        end
        return DEFINED if loader.instance_method_declared_outside_core?(class_name, selector)

        project_definer?(scope, class_name, selector) ? DEFINED : ANSWERED
      end

      # Whether a call of `selector` on an instance of the core class `class_name` runs Ruby's own method.
      def core_method?(class_name, selector, scope)
        loader = scope.environment&.rbs_loader
        return false if loader.nil? || loader.instance_method(class_name: class_name, method_name: selector).nil?

        !loader.instance_method_declared_outside_core?(class_name, selector) &&
          !project_definer?(scope, class_name, selector)
      end

      # Whether nothing declares or defines `selector` on the core class `class_name`.
      def unknown_method?(class_name, selector, scope)
        loader = scope.environment&.rbs_loader
        return false if loader.nil? || loader.instance_method(class_name: class_name, method_name: selector)

        !project_definer?(scope, class_name, selector)
      end

      # Whether the project defines `selector` where a call on an instance of the core class `class_name` finds it:
      #
      # - in a refinement that reaches the class, wherever a `using` is in effect and a refine body the walk could
      #   not read included ({InEffectRefinements.refining_modules});
      # - by a `def` on the class or on a project module prepended or included into it
      #   ({Scope#user_def_through_ancestors});
      # - by a `def`, an `alias` or `alias_method`, an `attr_*` or a literal `define_method` on the class or on a
      #   core ancestor of it (`module Kernel; def frozen?`, `Array.define_method(:max) { … }`), which that walk
      #   passes over.
      #
      # For the last two the name is asked first: nearly every call names a method the project defines nowhere,
      # and the walks allocate.
      def project_definer?(scope, class_name, selector)
        return true unless InEffectRefinements.refining_modules(scope, class_name, selector).nil?
        return false unless scope.project_method_name?(selector)
        return true unless scope.user_def_through_ancestors(class_name, selector).first.nil?

        defined = false
        scope.environment.rbs_loader.instance_ancestor_names(class_name).each do |owner|
          defined ||= scope.discovered_method?(owner, selector, :instance) || !scope.user_def_for(owner, selector).nil?
        end
        defined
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
        return true if frame_call?(name, arguments) || sent_frame_call?(call_node, arguments)
        return true if !BINDING_READERS.include?(name) && binding_value?(call_node.receiver, scope)

        binding_argument?(arguments, scope)
      end

      # A call that runs a string against the frame, or reads or writes a local whose name is computed.
      def frame_call?(name, arguments)
        return true if name == :eval
        return false if arguments.empty?

        STRING_EVALS.include?(name) || (FRAME_NAME_CALLS.include?(name) && literal_name(arguments.first).nil?)
      end

      # A frame call reached through a reflective spelling with a literal name ({Source::ReflectiveCall}). Its own
      # name argument is not read, so a `local_variable_get` there counts as computed.
      def sent_frame_call?(call_node, arguments)
        sent = Source::ReflectiveCall.called_name(call_node)
        return false if sent.nil? || sent == call_node.name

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
        rebind_floored(scope, name, type, UnknownStoreWidening.mutable_value_floor(type))
      end

      def rebind_floored(scope, name, type, floored)
        return scope if floored == type

        MutationRejoin.rebind(scope, :with_mutated_local, name, floored, pre_state: type, kind: :local)
      end
    end
  end
end

require_relative "unmodelled_use/argument_hand_off"
