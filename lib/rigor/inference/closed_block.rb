# frozen_string_literal: true

require "prism"

require_relative "../effects/catalog"
require_relative "../source/node_walker"
require_relative "../type"
require_relative "callee_write_census"
require_relative "content_join"
require_relative "mutation_widening"
require_relative "project_method_ownership"
require_relative "set_mutation"
require_relative "string_mutation"

module Rigor
  module Inference
    # Issue #4226 — whether a block is closed over its memo: nothing in it can put the collection it iterates, or
    # anything holding that collection, into the memo, or mutate anything but the memo. {BlockParameterOrigin} leaves
    # the receiver's literals alone only then.
    #
    # The block, nested blocks included, is closed when it holds only reads of its own parameters and of locals first
    # written inside it, literals, constant reads, `if` / `unless` / `&&` / `||` / `next`, and two kinds of call:
    #
    # - a mutator on the memo itself whose arguments are values that cannot be the receiver;
    # - a call on a value of a core class which the effect catalogue says reads its receiver and touches nothing.
    #
    # Everything else (a call on `self`, any other variable, `yield`, a `Dynamic` receiver, the memo read through or
    # passed on) leaves it open. A list of what is allowed, so a form nobody thought of widens.
    class ClosedBlock
      IMMUTABLE_CLASSES = %w[Integer Float Symbol NilClass TrueClass FalseClass Rational Complex].freeze
      VALUE_CLASSES = (IMMUTABLE_CLASSES + %w[String Array Hash Set Range]).freeze
      CONTAINER_CLASSES = %w[Array Hash Set Range].freeze
      # Mutators that answer their receiver, so a chain on the memo stays on it (`acc << a << b`).
      SELF_RETURNING = %i[<< push append concat unshift prepend insert add merge! update].freeze
      MEMO_MUTATORS = (MutationWidening::SHAPE_MUTATORS | SetMutation::MUTATORS | ContentJoin::CONTENT_ADDERS |
        StringMutation::MUTATORS).freeze
      LITERAL_NODES = [Prism::IntegerNode, Prism::FloatNode, Prism::RationalNode, Prism::ImaginaryNode,
                       Prism::SymbolNode, Prism::StringNode, Prism::NilNode, Prism::TrueNode, Prism::FalseNode,
                       Prism::ConstantReadNode].freeze
      # Nodes that only build a value from their children.
      COMPOUND_NODES = [Prism::ArrayNode, Prism::HashNode, Prism::KeywordHashNode, Prism::AssocNode,
                        Prism::RangeNode, Prism::InterpolatedStringNode].freeze
      private_constant :IMMUTABLE_CLASSES, :VALUE_CLASSES, :CONTAINER_CLASSES, :SELF_RETURNING, :MEMO_MUTATORS,
                       :LITERAL_NODES, :COMPOUND_NODES

      def self.self_returning?(name) = SELF_RETURNING.include?(name)

      # Whether `type` is a value of a class nothing mutates.
      def self.immutable_value?(type)
        case type
        when Type::Union then type.members.all? { |member| immutable_value?(member) }
        when Type::Constant then IMMUTABLE_CLASSES.include?(type.value.class.name)
        when Type::Nominal then IMMUTABLE_CLASSES.include?(type.class_name)
        when Type::IntegerRange, Type::FloatRange then true
        else false
        end
      end

      # @param block [Prism::BlockNode] the memo's block
      # @param memo [Symbol] the memo parameter
      # @param memo_class [String] the class of the memo's initial value
      # @param forbidden [Array<String>] the receiver's classes, which no value stored in the memo may hold
      # @param scope [Scope] the block's entry scope
      def initialize(block:, memo:, memo_class:, forbidden:, scope:)
        @block = block
        @memo = memo
        @memo_class = memo_class
        @forbidden = forbidden
        @scope = scope
        blocks = Source::NodeWalker.each(block).grep(Prism::BlockNode)
        @declared = blocks.flat_map(&:locals)
        @parameters = blocks.flat_map { |each| parameter_names(each.parameters) }
      end

      def closed? = !default_values? && !owned?(@memo_class, MEMO_MUTATORS) && node?(@block.body, true)

      private

      # A parameter default runs code this does not read.
      def default_values?
        Source::NodeWalker.each(@block).any? do |node|
          node.is_a?(Prism::OptionalParameterNode) || node.is_a?(Prism::OptionalKeywordParameterNode)
        end
      end

      def parameter_names(parameters) = DeepErasure.parameter_names(parameters)

      # Whether `node` is closed. `memo_ok` says its value is dropped or is the block's answer, where the memo may
      # appear; a value put anywhere else may not be the memo.
      def node?(node, memo_ok)
        case node
        when nil then true
        when Prism::StatementsNode then node.body.all? { |child| node?(child, memo_ok) }
        when Prism::ParenthesesNode then node?(node.body, memo_ok)
        when Prism::ElseNode then node?(node.statements, memo_ok)
        when Prism::IfNode then branch?(node, node.subsequent, memo_ok)
        when Prism::UnlessNode then branch?(node, node.else_clause, memo_ok)
        when Prism::AndNode, Prism::OrNode then node?(node.left, memo_ok) && node?(node.right, memo_ok)
        when Prism::NextNode then (node.arguments&.arguments || []).all? { |child| node?(child, true) }
        when Prism::CallNode then call?(node, memo_ok)
        when Prism::LocalVariableReadNode then node.name == @memo ? memo_ok : @declared.include?(node.name)
        else value_node?(node)
        end
      end

      def branch?(node, other, memo_ok)
        node?(node.predicate, false) && node?(node.statements, memo_ok) && node?(other, memo_ok)
      end

      def value_node?(node)
        case node
        when *LITERAL_NODES, Prism::ItLocalVariableReadNode then true
        when Prism::ConstantPathNode then node.parent.nil? || node?(node.parent, false)
        when *COMPOUND_NODES then node.compact_child_nodes.all? { |child| node?(child, false) }
        when Prism::EmbeddedStatementsNode then node?(node.statements, false) && value?(node.statements)
        when Prism::LocalVariableWriteNode then write?(node)
        else false
        end
      end

      # A local first written inside the block, whose type later reads of it see.
      def write?(node)
        name = node.name
        return false unless @declared.include?(name) && !@parameters.include?(name) && node?(node.value, false)

        type = @scope.type_of(node.value)
        previous = @scope.local(name)
        @scope = @scope.with_local(name, previous ? Type::Combinator.union(previous, type) : type)
        true
      end

      def call?(node, memo_ok)
        return false if node.receiver.nil? || node.block.is_a?(Prism::BlockArgumentNode)
        return false unless node.block.nil? || node?(node.block.body, true)

        arguments = node.arguments&.arguments || []
        return memo_ok && memo_mutator?(node, arguments) if on_memo?(node.receiver)

        pure_call?(node, arguments)
      end

      # Whether `node` answers the memo: the memo's read, or a self-returning mutator on it.
      def on_memo?(node)
        case node
        when Prism::LocalVariableReadNode then node.name == @memo
        when Prism::CallNode then SELF_RETURNING.include?(node.name) && !node.receiver.nil? && on_memo?(node.receiver)
        else false
        end
      end

      def memo_mutator?(node, arguments)
        MEMO_MUTATORS.include?(node.name) && node?(node.receiver, true) &&
          arguments.all? { |argument| argument?(argument, @forbidden) }
      end

      def pure_call?(node, arguments)
        name = node.name
        return false unless node?(node.receiver, false) && !CalleeWriteCensus::OPAQUE.include?(name)
        return false unless arguments.all? { |argument| argument?(argument, []) }

        type = @scope.type_of(node.receiver)
        value_type?(type, []) && classes(type).all? { |klass| reads_only?(klass, name) }
      end

      def argument?(node, forbidden)
        return node.elements.all? { |assoc| argument?(assoc, forbidden) } if node.is_a?(Prism::KeywordHashNode)
        if node.is_a?(Prism::AssocNode)
          return argument?(node.key, forbidden) && argument?(node.value, forbidden)
        end

        node?(node, false) && value_type?(@scope.type_of(node), forbidden)
      end

      def value?(statements) = value_type?(@scope.type_of(statements), [])

      def reads_only?(klass, name)
        entry = Effects::Catalog.default.lookup(klass, name.to_s)
        !entry.nil? && entry.labels.empty? && !entry.mutates_receiver? && !owned?(klass, [name]) && !refined?(name)
      end

      def owned?(klass, names)
        names.any? { |name| ProjectMethodOwnership.defines?(klass, name, :instance, @scope) }
      end

      def refined?(name)
        @scope.discovered_refinements.any? do |_refined, methods|
          methods.key?(name) || methods.key?(Scope::DiscoveryIndex::REFINEMENT_WILDCARD)
        end
      end

      # Whether `type` is made of core values only, at every depth, none of a class in `forbidden`. `Dynamic`, a
      # module, `Object` and a project class all answer false.
      def value_type?(type, forbidden)
        case type
        when Type::Union then type.members.all? { |member| value_type?(member, forbidden) }
        when Type::Difference, Type::Refined then value_type?(type.base, forbidden)
        when Type::Constant then value_class?(type.value.class.name, forbidden)
        when Type::IntegerRange then value_class?("Integer", forbidden)
        when Type::FloatRange then value_class?("Float", forbidden)
        when Type::Tuple then value_class?("Array", forbidden) && type.elements.all? { |e| value_type?(e, forbidden) }
        when Type::HashShape then shape_type?(type, forbidden)
        when Type::Nominal then nominal_type?(type, forbidden)
        else false
        end
      end

      def shape_type?(type, forbidden)
        value_class?("Hash", forbidden) && type.pairs.all? do |key, value|
          value_class?(key.class.name, forbidden) && value_type?(value, forbidden)
        end
      end

      # A container with no type argument says nothing about what it holds.
      def nominal_type?(type, forbidden)
        return false unless value_class?(type.class_name, forbidden)
        return false if type.type_args.empty? && CONTAINER_CLASSES.include?(type.class_name)

        type.type_args.all? { |argument| value_type?(argument, forbidden) }
      end

      def value_class?(name, forbidden) = VALUE_CLASSES.include?(name) && !forbidden.include?(name)

      def classes(type)
        case type
        when Type::Union then type.members.flat_map { |member| classes(member) }
        when Type::Difference, Type::Refined then classes(type.base)
        else ProjectMethodOwnership.targets(type)&.map(&:first) || []
        end
      end
    end
  end
end
