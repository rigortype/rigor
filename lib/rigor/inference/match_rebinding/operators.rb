# frozen_string_literal: true

require "prism"

require_relative "../../source/node_children"
require_relative "../../type"
require_relative "../project_method_ownership"
require_relative "frame"
require_relative "operands"

module Rigor
  module Inference
    module MatchRebinding
      # Whether `a === b`, `a =~ b` or `a !~ b` provably leaves the caller's `$~` alone (issues #4085, #4130). Each
      # is its receiver's method, so the receiver's flow type decides, and a String or Symbol `=~` (and the `!~` that
      # runs it) matches its argument, so there the argument must pass too. Stricter than "not known to be a Regexp"
      # ({Operands.known_regexp_operand?}): an untyped operand, `Dynamic[top]` and `Object` prove nothing.
      #
      # The proof covers only the match globals that cannot be nil. A wrong keep of a `$1` bound to `nil` would report
      # correct code as always falsey, so past a statement holding one of these calls ({.past_statement}) and past a
      # `when`, {.forget_nilable} forgets those whatever the operands are.
      module Operators
        NAMES = Set[:===, :=~, :!~].freeze
        # The operators a String or Symbol receiver runs a match for, and the literals that are one.
        MATCHES = Set[:=~, :!~].freeze
        STRING_LITERALS = Set[Prism::StringNode, Prism::SymbolNode].freeze
        STRING_CLASSES = %w[String Symbol].freeze
        # Classes whose `===` calls a Proc or a Method, which may run a match in the caller's frame: a lambda written
        # there, or `/re/.method(:===)`.
        CALLABLE_CLASSES = %w[Proc Method].freeze
        # The operands trusted among code that may change them.
        BARE_OPERANDS = Set[
          Prism::LocalVariableReadNode, Prism::InstanceVariableReadNode, Prism::GlobalVariableReadNode,
          Prism::ClassVariableReadNode, Prism::ConstantReadNode, Prism::ConstantPathNode
        ].freeze
        private_constant :MATCHES, :STRING_LITERALS, :STRING_CLASSES, :CALLABLE_CLASSES, :BARE_OPERANDS

        module_function

        # `scope` past the statement `node`: every match global forgotten when it `rebinds` them, and else, when it
        # holds a call of one of {NAMES}, those that may be nil.
        def past_statement(node, scope, rebinds)
          return scope.forget_match_globals if rebinds

          scope.match_globals_bound? && named_in?(node) ? forget_nilable(scope) : scope
        end

        # `scope` with each match global whose type may be nil forgotten, and each other one as it was.
        def forget_nilable(scope)
          return scope unless scope.match_globals_bound?

          forgotten = scope.forget_match_globals
          scope.globals.reduce(forgotten) do |acc, (name, type)|
            next acc if forgotten.globals.key?(name) || !Narrowing.narrow_nil(type).is_a?(Type::Bot)

            acc.with_global(name, type)
          end
        end

        # True when `node` is, or holds, a call of one of {NAMES}.
        def named_in?(node)
          return true if node.is_a?(Prism::CallNode) && NAMES.include?(node.name)

          found = false
          node.rigor_each_child { |child| found ||= named_in?(child) }
          found
        end

        # True when `call_node`, a call of one of {NAMES}, keeps the caller's match globals. `rebinding` is the
        # argument list the call is one of, when it stands among an implicit-self call's arguments.
        def keep?(call_node, scope, rebinding)
          receiver = call_node.receiver
          return false if receiver.nil?

          operator = call_node.name
          string_receiver = -> { keep_argument?(call_node, scope, rebinding) } if MATCHES.include?(operator)
          keep_operand?(receiver, call_node, scope, rebinding, operator, string_receiver)
        end

        # The one argument of a String or Symbol `=~`. The receiver runs before it, so unless the receiver is bare or
        # a literal, it counts among what may change the argument.
        def keep_argument?(call_node, scope, rebinding)
          arguments = call_node.arguments&.arguments
          return false unless arguments&.size == 1

          receiver = call_node.receiver
          rebinding ||= receiver unless BARE_OPERANDS.include?(receiver.class) || Operands.keep_literal?(receiver)
          keep_operand?(arguments.first, call_node, scope, rebinding, :argument, nil)
        end

        # True when `node`, an operand of `call_node`, is a literal, or writes no variable, has a flow type that proves
        # it ({.never_rebinding?}) and still holds where the call runs ({.rebound?}). An operand that writes is typed
        # as before the write (`(v = /x/; v) =~ s`). Among `rebinding` code only a bare
        # variable or constant is trusted: it may change what `a[0]` or `a.last` reads without writing `a`.
        # `operator` is the call's name for its receiver and `:argument` for the argument of a String's `=~`;
        # `string_receiver` answers for a String or Symbol receiver of `=~` and `!~`.
        def keep_operand?(node, call_node, scope, rebinding, operator, string_receiver)
          if Operands.keep_literal?(node)
            return string_receiver.nil? || !STRING_LITERALS.include?(node.class) || string_receiver.call
          end
          return false if rebinding && !BARE_OPERANDS.include?(node.class)
          return false unless Frame.written_names(node).empty?

          never_rebinding?(Operands.node_type(node, scope), scope, operator, string_receiver) &&
            !rebound?(node, call_node, scope, rebinding)
        end

        # True when no value of `type` can rebind the caller's `$~` in that role: a value or shape that is not a
        # Regexp, a class object, or an instance of a class {.never_rebinding_class?} accepts. A union needs every
        # member. An argument is sent `arg =~ string` unless it is a Regexp or a String, which raises.
        def never_rebinding?(type, scope, operator, string_receiver)
          case type
          when Type::Constant then never_rebinding_value?(type.value, string_receiver)
          when Type::Singleton, Type::Tuple, Type::HashShape, Type::IntegerRange, Type::FloatRange then true
          when Type::Nominal then never_rebinding_class?(type.class_name, scope, operator, string_receiver)
          when Type::DataInstance, Type::StructInstance then never_rebinding_struct?(type.class_name, scope, operator)
          when Type::Union
            type.members.all? { |member| never_rebinding?(member, scope, operator, string_receiver) }
          when Type::Difference, Type::Refined then never_rebinding?(type.base, scope, operator, string_receiver)
          else false
          end
        end

        def never_rebinding_value?(value, string_receiver)
          return false if value.is_a?(Regexp)
          return true if string_receiver.nil? || !(value.is_a?(String) || value.is_a?(Symbol))

          string_receiver.call
        end

        # A `Struct` or `Data` instance is never a Regexp, takes Object's `===`, and has no `=~`, unless its class has
        # one of its own, which must then be written in Ruby. An anonymous one has no name to have written any under.
        def never_rebinding_struct?(class_name, scope, operator)
          return true if operator == :argument
          return false if scope.nil?

          names = operator == :!~ ? %i[=~ !~] : [operator]
          names.all? { |name| !scope.discovered_method?(class_name, name, :instance) } ||
            names.any? { |name| ruby_method?(class_name, name, scope) }
        end

        # True when the environment knows a class (not a module, which a Regexp subclass may include) and orders it
        # apart from Regexp, Proc and Method, or, for a class it does not know, the project writes the operator in
        # Ruby ({.ruby_method?}). Any other unknown class proves nothing, and as an argument none does, since it may
        # be a Regexp subclass, which `String#=~` matches without calling its `=~`. A `!~` the project defines answers
        # for itself, and keeps only if written in Ruby (`alias !~ match` runs in this frame); Kernel's runs the
        # receiver's `=~`.
        def never_rebinding_class?(class_name, scope, operator, string_receiver)
          environment = scope&.environment
          return false if environment.nil?
          if operator == :!~ && ProjectMethodOwnership.defines?(class_name, :!~, :instance, scope)
            return ruby_method?(class_name, :!~, scope)
          end

          method = operator == :!~ ? :=~ : operator
          case environment.class_ordering(class_name, "Regexp")
          when :disjoint then never_rebinding_disjoint?(class_name, scope, method, string_receiver)
          when :unknown then method != :argument && ruby_method?(class_name, method, scope)
          else false
          end
        end

        # `String` and `Symbol` themselves run the match their argument asks for. A subclass keeps only with an `=~`
        # written in Ruby, since one it aliases to a C method (`alias =~ match`) is not seen.
        def never_rebinding_disjoint?(class_name, scope, method, string_receiver)
          environment = scope.environment
          return false unless class_of?(class_name, "BasicObject", environment)
          return false if CALLABLE_CLASSES.any? { |name| class_of?(class_name, name, environment) }
          return true if string_receiver.nil?
          return true if STRING_CLASSES.none? { |name| class_of?(class_name, name, environment) }

          ruby_method?(class_name, method, scope) || (STRING_CLASSES.include?(class_name) && string_receiver.call)
        end

        def class_of?(class_name, ancestor, environment)
          Operands::REGEXP_CLASS_ORDERINGS.include?(environment.class_ordering(class_name, ancestor))
        end

        # A project `def ===` or `def =~` matches in a frame of its own. One written on Object or Kernel does not
        # count: a Regexp's own overrides it.
        def ruby_method?(class_name, name, scope)
          node, owner = scope.user_def_through_ancestors(class_name, name)
          return false if node.nil? || Operands::REGEXP_ANCESTORS.include?(owner)

          # A class that redefines an inherited one without a `def` (`alias =~ match`) runs that instead.
          owner == class_name || !scope.discovered_method?(class_name, name, :instance)
        end

        # True when a variable `node` reads may hold another value than `scope` types: `rebinding`, the arguments the
        # call is one of or the receiver that runs first, writes it, or a loop around the call does
        # ({Frame#loop_rebinds?}). Where no body stamped a frame the loops are unknown, so it may.
        def rebound?(node, call_node, scope, rebinding)
          names = variable_names(node, Set.new)
          return false if names.empty?
          return true if rebinding && names.intersect?(Frame.written_names(rebinding))

          frame = scope&.match_frame
          frame.nil? || frame.loop_rebinds?(call_node, names)
        end

        def variable_names(node, names)
          case node
          when Prism::LocalVariableReadNode, Prism::InstanceVariableReadNode, Prism::GlobalVariableReadNode,
               Prism::ClassVariableReadNode
            names << node.name
          end
          node.rigor_each_child { |child| variable_names(child, names) }
          names
        end

        private_class_method :named_in?, :keep_argument?, :keep_operand?, :never_rebinding?, :never_rebinding_value?,
                             :never_rebinding_struct?, :never_rebinding_class?, :never_rebinding_disjoint?,
                             :class_of?, :ruby_method?, :rebound?, :variable_names
      end
    end
  end
end
