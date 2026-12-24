# frozen_string_literal: true

require "prism"

require_relative "../type"
require_relative "narrowing"
require_relative "operand_effects"

module Rigor
  module Inference
    # Issue #4207 — the `nil` a `case` / `when` without an `else` answers when no clause matched, over a subject of
    # which only an untyped part is left there. Rigor cannot tell whether a value reaches that path, so the `nil` stays
    # in the type (`x || d`, `x.nil?` and `rigor sig-gen` read it) and is withheld as diagnostic fuel, through the mark
    # an `Array#pop` answer takes (`Scope#with_popped_element_mark`, issue #3517). Normative statement:
    # `docs/internal-spec/inference-engine.md` § "Declaration-sourced provenance mark (ADR-58)", the
    # `:popped_element` bullet.
    #
    # An `if` / `elsif` chain with no `else` whose every predicate tests one variable (`if x == :a … elsif x == :b …`)
    # is the same `case` spelled out ({.mark_chain}). A lone `if` is not: it says that the rest is not handled.
    #
    # A `nil` a clause itself answers or assigns is the program's own, and so is one a listed member of the subject
    # reaches (`String | untyped` past `when Integer`): neither is marked.
    module UnmatchedCase
      # The calls that test a variable's value or class, as a `when` clause does.
      TESTS = %i[== eql? equal? === is_a? kind_of? instance_of? nil?].freeze
      private_constant :TESTS

      # The name the mark of a `case`'s own value sits under until the write that binds the value takes it. No Ruby
      # local is spelled so.
      VALUE = :"case value"

      # The name of the mark that tells an `elsif` that every predicate before it in the chain tests the variable its
      # own does ({.enter_elsif}).
      CHAIN = :"elsif chain"
      private_constant :CHAIN

      module_function

      # `joined`, the scope after `node`, with the mark on each local whose only `nil` is the unmatched path's, and on
      # {VALUE} when that holds of the value `node` answers. `branch_results` is each clause's `[type, scope]`,
      # `falsey_scope` the scope past the last clause.
      def mark(node, subject_type, branch_results, falsey_scope, joined)
        joined = take(joined)
        return joined unless gradual_miss?(node, subject_type, falsey_scope)

        live = branch_results.reject { |type, _| type.is_a?(Type::Bot) }
        return joined if live.empty?

        names = joined.locals.filter_map { |name, type| name if nil_bearing?(type) && assigned?(name, live) }
        names << VALUE if node.conditions.zip(branch_results).all? { |clause, result| own_nil_free?(clause, *result) }
        names.reduce(joined) { |scope, name| scope.with_popped_element_mark(name) }
      end

      # `joined`, the scope after the `if` or `elsif` `node`, marked as {.mark} marks a `case`'s. The chain is read from
      # its last `elsif` outwards: a name is marked where this arm binds it nil-free and the rest of the chain marked
      # it.
      # `entry` is the scope `node` was entered with. The last `elsif` has no arm after it, so its `else_scope` is the
      # scope past every test, where the variable is to be untyped.
      def mark_chain(node, entry, (then_type, then_scope), else_scope, joined)
        joined = take(joined)
        return joined unless chain_link?(node, entry)
        return joined unless node.subsequent || tested_type(node, else_scope).is_a?(Type::Dynamic)

        arm = [[then_type, then_scope]]
        names = joined.locals.filter_map { |name, type| name if nil_bearing?(type) && assigned?(name, arm) }
        names << VALUE unless nil_bearing?(then_type)
        names.select! { |name| chain_marked?(name, else_scope, entry) } if node.subsequent
        names.reduce(joined) { |scope, name| scope.with_popped_element_mark(name) }
      end

      # Whether the rest of the chain marked `name`, rather than left the mark it held before the chain.
      def chain_marked?(name, else_scope, entry)
        else_scope.declaration_sourced?(:popped_element, name) &&
          (name == VALUE || !entry.declaration_sourced?(:popped_element, name))
      end

      # `falsey_scope`, the scope the `elsif` or `else` of `node` is entered with, telling an `elsif` whether the chain
      # up to it tests one variable.
      def enter_elsif(node, entry, falsey_scope)
        cleared = drop(falsey_scope, CHAIN)
        node.subsequent && chain_link?(node, entry) ? cleared.with_popped_element_mark(CHAIN) : cleared
      end

      # Whether `value`, whose evaluation left `scope`, is a `case` {.mark} marked the value of.
      def marked_value?(value, scope)
        scope.declaration_sourced?(:popped_element, VALUE) && case_value?(value)
      end

      # `scope` without the mark on {VALUE}.
      def take(scope) = drop(scope, VALUE)

      def drop(scope, name)
        scope.declaration_sourced?(:popped_element, name) ? scope.without_local_declaration_marks(name) : scope
      end

      # Whether only an untyped part of the subject is left past the last clause. A subject no guard narrows (a call)
      # is judged by its own type.
      def gradual_miss?(node, subject_type, falsey_scope)
        return false unless node.is_a?(Prism::CaseNode) && node.predicate && node.else_clause.nil?

        (Narrowing.case_subject_type(node.predicate, falsey_scope) || subject_type).is_a?(Type::Dynamic)
      end

      # Whether a clause answers no `nil` but a nested `case`'s unmatched one.
      def own_nil_free?(clause, type, scope)
        !nil_bearing?(type) || marked_value?(clause.statements&.body&.last, scope)
      end

      # Whether `node`, entered with `entry`, is the last `elsif` of a chain with no `else`, or is followed by an
      # `elsif` that tests the variable it tests, and every predicate before it tests that variable.
      def chain_link?(node, entry)
        following = node.subsequent
        inner = node.if_keyword_loc&.slice == "elsif"
        return false if inner && !entry.declaration_sourced?(:popped_element, CHAIN)
        return inner if following.nil?

        following.is_a?(Prism::IfNode) && same_variable?(tested_variable(node), tested_variable(following))
      end

      def tested_type(node, scope)
        read = tested_variable(node)
        read && (Narrowing.case_subject_type(read, scope) || scope.type_of(read))
      end

      # The variable `node`'s predicate tests, or nil when it writes that variable: the tests before the write saw
      # another value.
      def tested_variable(node)
        read = tested(node.predicate)
        read unless read && OperandEffects.written_variables(node.predicate).map(&:to_sym).include?(read.name)
      end

      # The variable read `predicate` tests (`x == :a`, `:a == x`, `x.is_a?(C)`, `C === x`, or an `||` of such tests of
      # one variable), or nil.
      def tested(predicate)
        predicate = Narrowing.unwrap_case_subject(predicate)
        case predicate
        when Prism::OrNode
          left = tested(predicate.left)
          left if same_variable?(left, tested(predicate.right))
        when Prism::CallNode
          return nil unless TESTS.include?(predicate.name)

          [predicate.receiver, *predicate.arguments&.arguments].find { |operand| variable_read?(operand) }
        end
      end

      def variable_read?(node)
        node.is_a?(Prism::LocalVariableReadNode) || node.is_a?(Prism::InstanceVariableReadNode)
      end

      def same_variable?(left, right)
        !left.nil? && !right.nil? && left.type == right.type && left.name == right.name
      end

      def assigned?(name, live)
        live.all? do |_, scope|
          type = scope.local(name)
          type && !nil_bearing?(type)
        end
      end

      def nil_bearing?(type)
        members = type.is_a?(Type::Union) ? type.members : [type]
        members.any? do |member|
          case member
          when Type::Constant then member.value.nil?
          when Type::Nominal then member.class_name == "NilClass"
          else false
          end
        end
      end

      def case_value?(value)
        value = value.body.body.first while value.is_a?(Prism::ParenthesesNode) &&
                                            value.body.is_a?(Prism::StatementsNode) && value.body.body.size == 1
        value.is_a?(Prism::CaseNode) || (value.is_a?(Prism::IfNode) && value.subsequent.is_a?(Prism::IfNode))
      end

      private_class_method :drop, :gradual_miss?, :own_nil_free?, :assigned?, :chain_link?, :chain_marked?,
                           :tested_variable, :tested_type, :tested, :variable_read?, :same_variable?, :nil_bearing?,
                           :case_value?
    end
  end
end
