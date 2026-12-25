# frozen_string_literal: true

require "prism"

require_relative "../source/literals"
require_relative "../source/node_children"

module Rigor
  module Inference
    # Whether a class body, or the block a `Data.define` is given, names `new` in a definition of its own. The
    # `Data` / `Struct` constructor fold asks, since a redefined `.new` need not return an instance (#4165).
    #
    # The test is lexical: it reads no receiver and no side, so `def new` under `class << self`, in a
    # `singleton_class.class_eval` block or in a method body all answer alike. A nested `class` / `module` body is
    # another class's, and is not entered.
    module ConstructorRedefinition
      SENDS = %i[send __send__ public_send].freeze
      private_constant :SENDS

      module_function

      def mentions_new?(node)
        return false if node.nil? || node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)
        return true if names_new?(node)

        node.rigor_each_child { |child| return true if mentions_new?(child) }
        false
      end

      def names_new?(node)
        case node
        when Prism::DefNode then node.name == :new
        when Prism::AliasMethodNode then literal(node.new_name) == :new
        when Prism::CallNode then defined_names(node.name, node.arguments&.arguments || []).include?(:new)
        else false
        end
      end

      # The literal method names a definer call of this shape defines, not those it only reads
      # (`alias_method :build, :new` defines `build`).
      def defined_names(definer, arguments)
        case definer
        when :define_method, :define_singleton_method, :alias_method then arguments.first(1).map { |a| literal(a) }
        when :attr, :attr_reader, :attr_accessor, :delegate then arguments.map { |a| literal(a) }
        when :def_delegator, :def_instance_delegator then arguments.drop(1).last(1).map { |a| literal(a) }
        when :def_delegators, :def_instance_delegators then arguments.drop(1).map { |a| literal(a) }
        when *SENDS then arguments.empty? ? [] : defined_names(literal(arguments.first), arguments.drop(1))
        else []
        end
      end

      def literal(node) = Source::Literals.symbol_or_string(node)&.to_sym
    end
  end
end
