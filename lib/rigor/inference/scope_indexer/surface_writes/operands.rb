# frozen_string_literal: true

require "prism"

require_relative "../../../scope/surface_write"
require_relative "../../../source/constant_path"
require_relative "../../../source/symbol_name"

module Rigor
  module Inference
    module ScopeIndexer
      module SurfaceWrites
        # What {SurfaceWrites::Walk} makes of a verb's operands (ADR-137 WD2): the target a receiver bounds and the
        # payload the arguments carry; a local's bound is {Locals}'. Bounds come only from the file's syntax: the
        # lexical `self`, the write sets of locals, freshness, the hook protocol and the syntactic kind of an argument.
        # Every other answer is `Top` or `Every`.
        module Operands
          FRESH = [:fresh, nil].freeze
          # Calls whose block runs with the caller's `self` (ADR-137 WD2): plain closures over core iteration. Copied
          # from the census (`tool/surface_write_census.rb`), which the parity spec holds this classifier to.
          CLOSURE_CALLS = Set[:each, :each_with_index, :each_with_object, :map, :flat_map, :collect, :select, :reject,
                              :filter, :times, :tap, :then, :yield_self, :loop, :each_key, :each_value, :each_pair,
                              :upto, :downto, :step, :reverse_each, :each_slice, :each_cons, :inject, :reduce, :find,
                              :detect, :any?, :all?, :none?, :group_by, :partition, :sort_by, :min_by, :max_by, :zip,
                              :synchronize, :fetch, :catch, :lambda, :proc].freeze
          CLASS_FACTORIES = %w[Class Module].freeze
          # The argument kinds that cannot be a module by their syntax (WD6): `String#prepend`, `Array#include`'s
          # namesakes.
          NOT_A_MODULE = [Prism::StringNode, Prism::InterpolatedStringNode, Prism::SymbolNode, Prism::IntegerNode,
                          Prism::FloatNode, Prism::ArrayNode, Prism::HashNode, Prism::RangeNode,
                          Prism::RegularExpressionNode, Prism::InterpolatedRegularExpressionNode, Prism::NilNode,
                          Prism::TrueNode, Prism::FalseNode, Prism::KeywordHashNode, Prism::InterpolatedSymbolNode,
                          Prism::XStringNode, Prism::InterpolatedXStringNode, Prism::RationalNode,
                          Prism::ImaginaryNode, Prism::LambdaNode, Prism::SourceFileNode].freeze

          private

          def wrap(tag, target) = target == TOP ? TOP : [tag, target]
          def inst_or_top?(target) = (target in [:top] | [:inst, *])
          # A singleton method's `self`: the receiver itself, a constant read as it or a subclass.
          def singleton_self(target) = (target in [:const, *]) ? [:sub, target] : target

          # `[target, side]` of the frame's `self`.
          def lexical_self
            current = frame
            [current.self_target, current.self_side]
          end

          # `[target, side]` of a verb's receiver: nil (a splat hides it), `:implicit` or `self`, or a node.
          def receiver_of(self_node)
            return [TOP, :instance] if self_node.nil?
            return lexical_self if self_node.equal?(:implicit)

            receiver(self_node)
          end

          # `[target, side]` of a receiver whose singleton a verb writes: `self` at the top level is `main`, an instance
          # of Object, not Object itself.
          def singleton_receiver_of(self_node)
            return [[:inst, OBJECT], :instance] if top_level_self?(self_node)

            receiver_of(self_node)
          end

          def top_level_self?(self_node)
            return false unless self_node.equal?(:implicit) || self_node.is_a?(Prism::SelfNode)

            @frames.rfind { |each| each.kind != :closure }.kind == :program
          end

          # `[target, side]` a receiver expression bounds.
          def receiver(node)
            case node
            when Prism::SelfNode then lexical_self
            when Prism::ConstantReadNode, Prism::ConstantPathNode then [constant_target(node), :instance]
            when Prism::ParenthesesNode
              body = node.body
              body.is_a?(Prism::StatementsNode) && body.body.size == 1 ? receiver(body.body.first) : [TOP, :instance]
            when Prism::LocalVariableReadNode then [local_target(node), :instance]
            when Prism::CallNode then call_receiver(node)
            else [TOP, :instance]
            end
          end

          def constant_target(node)
            candidates = constant_candidates(node)
            candidates ? [:const, candidates] : TOP
          end

          def constant_candidates(node)
            candidates = ScopeIndexer.constant_receiver_candidates(node, frame.ctx.prefix)
            candidates unless candidates.empty?
          end

          def call_receiver(node)
            return [TOP, :instance] unless node.is_a?(Prism::CallNode)

            receiver_node = node.receiver
            case node.name
            when :singleton_class
              return [TOP, :instance] if node.arguments

              return [singleton_receiver_of(receiver_node || :implicit).first, :singleton]
            when :class
              self_target = frame.self_target
              implicit = receiver_node.nil? || receiver_node.is_a?(Prism::SelfNode)
              return [[:sub, self_target[1]], :instance] if implicit && (self_target in [:inst, *])
            end
            return [factory_target(node), :instance] if factory?(node)
            if node.name == :new && constant?(receiver_node)
              return [wrap(:inst, constant_target(receiver_node)), :instance]
            end

            [TOP, :instance]
          end

          def constant?(node) = node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode)

          def constant_name(node) = Source::ConstantPath.qualified_name(node)&.delete_prefix("::")

          # `Class.new(S)`, `Module.new`, `Struct.new(…)`, `Data.define(…)`: a class or module made at the site.
          def factory?(node)
            return false unless node.is_a?(Prism::CallNode) && constant?(node.receiver)

            name = constant_name(node.receiver)
            (node.name == :new && %w[Class Module Struct].include?(name)) || (node.name == :define && name == "Data")
          end

          def factory_target(node)
            return FRESH unless node.is_a?(Prism::CallNode)
            return FRESH unless node.name == :new && constant_name(node.receiver) == "Class"

            superclass = node.arguments&.arguments
            return FRESH unless superclass&.size == 1

            target = receiver(superclass.first).first
            target == TOP ? FRESH : [:fresh, target]
          end

          # `[:closure, [[candidates]…]]`, one list per module argument: a constant, `self` naming a class body, or a
          # local whose write set is all constants. Anything else is `Every`.
          def closure_payload(arguments)
            return EVERY if arguments.nil?

            lists = arguments.map { |argument| module_candidates(argument) }
            lists.all? ? [:closure, lists] : EVERY
          end

          def module_candidates(argument)
            target = case argument
                     when Prism::ConstantReadNode, Prism::ConstantPathNode then constant_target(argument)
                     when Prism::SelfNode then frame.self_target
                     when Prism::LocalVariableReadNode then local_target(argument)
                     end
            case target
            in [:const, candidates] then candidates
            else nil
            end
          end

          # WD6: an argument that cannot be a module by its syntax, or `X.new` on a constant other than `Module` or
          # `Class` under a receiver no bound reaches (`list.prepend(Item.new)`; `include Builder.new(:x)` with
          # `class Builder < Module` is a real idiom, and nearly always receiverless).
          def not_a_module?(argument, target)
            return true if NOT_A_MODULE.any? { |kind| argument.is_a?(kind) }

            target == TOP && argument.is_a?(Prism::CallNode) && argument.name == :new && constant?(argument.receiver) &&
              !CLASS_FACTORIES.include?(constant_name(argument.receiver))
          end

          def names_payload(verb, arguments)
            return EVERY if arguments.nil?

            arguments = arguments.first(1) if Verbs::FIRST_NAME_ONLY.include?(verb)
            names = literal_names(arguments)
            return EVERY unless names

            names = names.flat_map { |name| [name, :"#{name}="] } if Verbs::ATTRIBUTE_WRITERS.include?(verb)
            [:names, names.uniq]
          end

          def literal_names(arguments)
            names = arguments.map do |argument|
              case argument
              when Prism::SymbolNode, Prism::StringNode then Source::SymbolName.of(argument.unescaped)
              end
            end
            names.all? ? names : nil
          end

          def names_of(nodes)
            names = literal_names(nodes)
            names ? [:names, names.uniq] : EVERY
          end

          # A visibility call's names: a literal, a `def` argument, or a nested definer call with literal names.
          def visibility_payload(arguments)
            return EVERY if arguments.nil?

            names = arguments.map { |argument| visibility_names(argument) }
            names.all? ? [:names, names.flatten.uniq] : EVERY
          end

          def visibility_names(argument)
            case argument
            when Prism::SymbolNode, Prism::StringNode then literal_names([argument])
            when Prism::DefNode then [argument.name]
            when Prism::CallNode
              return nil unless Verbs::NAMING_CALLS.include?(argument.name) && argument.arguments

              payload = names_payload(argument.name, argument.arguments.arguments)
              payload[1] if payload in [:names, *]
            end
          end
        end
      end
    end
  end
end
