# frozen_string_literal: true

require "prism"

require_relative "../../type"
require_relative "../remover_holder_scan"

module Rigor
  module Inference
    module RemoverNarrowing
      # Issue #4185 — a block that only asks whether one of its parameters is `nil`, and what a `reject` with one
      # answers.
      module NilTest
        module_function

        # `[arity, position]` of the tested parameter, or `nil` for any other block: `&:nil?`, `{ |x| x.nil? }`,
        # `{ _1.nil? }`, `{ it.nil? }`, and `{ |k, v| v.nil? }` of two. `x&.nil?` is no such test, since it answers
        # `nil` for `nil`.
        def position(block)
          if block.is_a?(Prism::BlockArgumentNode)
            symbol = block.expression
            return symbol.is_a?(Prism::SymbolNode) && symbol.unescaped == "nil?" ? [1, 0] : nil
          end
          names = parameters(block)
          return nil if names.nil?

          position = names.index(subject(block))
          position && [names.size, position]
        end

        def parameters(block)
          return nil unless block.is_a?(Prism::BlockNode)

          case block.parameters
          when Prism::ItParametersNode then [:it]
          when Prism::NumberedParametersNode then (1..block.parameters.maximum).map { |index| :"_#{index}" }
          when Prism::BlockParametersNode then RemoverNarrowing.parameter_names(block.parameters)
          end
        end

        # The name of the block's own variable its one statement calls `nil?` on.
        def subject(block)
          body = block.body
          return nil unless body.is_a?(Prism::StatementsNode) && body.body.size == 1

          test = RemoverHolderScan.unparenthesised(body.body.first)
          return nil unless test.is_a?(Prism::CallNode) && test.name == :nil? && !test.safe_navigation?

          tested = RemoverHolderScan.unparenthesised(test.receiver)
          return :it if tested.is_a?(Prism::ItLocalVariableReadNode)

          tested.name if tested.is_a?(Prism::LocalVariableReadNode) && tested.depth.zero?
        end

        # Whether `block` is no such test, or runs Ruby's own `NilClass#nil?`.
        def core?(block, scope)
          position(block).nil? || !UnmodelledUse.project_definer?(scope, "NilClass", :nil?)
        end

        # `result`, what the dispatch answers for a `reject` on `receiver`, without the `nil`s its block takes out;
        # `result` itself when the block is no `nil?` test or the call may not run Ruby's own methods.
        def reject_result(result, receiver, block, scope)
          arity, position = position(block)
          return result if arity.nil? || !core_reject?(receiver, scope) || !core?(block, scope)

          members = RemoverNarrowing.members_of(result)
          kept = members.map { |member| without_nil(member, arity, position) }
          kept == members ? result : Type::Combinator.union(*kept)
        end

        def without_nil(member, arity, position)
          return member unless member.is_a?(Type::Nominal) && CARRIERS.include?(member.class_name)
          return member unless member.type_args.size == arity

          args = member.type_args.dup
          args[position] = Narrowing.narrow_non_nil(args[position])
          return member unless RemoverNarrowing.usable?(args[position])

          Type::Combinator.nominal_of(member.class_name, type_args: args)
        end

        def core_reject?(receiver, scope)
          RemoverNarrowing.members_of(receiver).all? do |member|
            class_name = RemoverNarrowing.carrier_name(member)
            # `Set`'s signature is the standard library's, which the core test counts as a redefinition.
            case class_name
            when "Array", "Hash" then UnmodelledUse.core_method?(class_name, :reject, scope)
            when "Set" then !UnmodelledUse.project_definer?(scope, class_name, :reject)
            else false
            end
          end
        end
      end
    end
  end
end
