# frozen_string_literal: true

require "prism"

module Rigor
  module Source
    # The Prism node classes only one Prism major defines, for the tables that name every node class
    # (`Inference::ControlFlowEdges`, `References::ShapeWalk::Tables`, `ExpressionTyper`'s dispatch). Prism 2.0
    # replaced 1.x's `MissingNode` with `ErrorRecoveryNode`, which wraps the unexpected node of a syntax-invalid tree,
    # and added `NoBlockParameterNode` for Ruby 4.1's `&nil` parameter. A table lists each and keeps those the loaded
    # Prism defines ({.loaded}), so it stays total over both majors the gemspec admits.
    module PrismNodeClasses
      MAJOR_ONLY = %i[MissingNode ErrorRecoveryNode NoBlockParameterNode].freeze

      # What `ConstantPathNode#full_name` raises for a path it cannot spell: a dynamic base (`expr::Bar`), and a path a
      # syntax error left incomplete (`Foo::::Bar`), whose error class Prism 2.0 renamed with the node class.
      CONSTANT_PATH_ERRORS = %i[
        DynamicPartsInConstantPathError MissingNodesInConstantPathError ErrorRecoveryNodesInConstantPathError
      ].select { |name| Prism::ConstantPathNode.const_defined?(name, false) }
       .map { |name| Prism::ConstantPathNode.const_get(name, false) }.freeze

      module_function

      # `names` (node class names) without the {MAJOR_ONLY} ones the loaded Prism does not define, frozen.
      def loaded(names)
        names.select { |name| !MAJOR_ONLY.include?(name) || Prism.const_defined?(name, false) }.freeze
      end

      # A dispatch table `{ node class => value }` over the {.loaded} subset of `names`, frozen.
      def table(names, value) = loaded(names).to_h { |name| [Prism.const_get(name), value] }.freeze
    end
  end
end
