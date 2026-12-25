# frozen_string_literal: true

require "prism"
require "yaml"

module Rigor
  class Environment
    # Issue #4310 — the classes upstream RBS declares as skeletons (`data/builtins/skeleton_classes.yml`). rbs 4.3.0
    # declares `Gem::Package` and its Tar readers with a constructor each and nothing else, so judging a call
    # against that method table reports `reader.each` and `Gem::Package.build` as undefined.
    #
    # For a listed class the loaded RBS declares, what it declares keeps its declared answer and what it leaves out is
    # unknown: the call answers `Dynamic[top]` (`MethodDispatcher::SkeletonSurface`) and no rule judges it
    # (`Analysis::CheckRules::ReceiverPredicates#skeleton_receiver?`). A listed class the loaded RBS does not declare
    # (rbs 3.10 and 4.2) is unaffected.
    module SkeletonClasses
      # Both spellings of each listed name, so {.include?} allocates nothing.
      NAMES = YAML.safe_load_file(File.expand_path("../../../data/builtins/skeleton_classes.yml", __dir__))
                  .flat_map { |name| [name.freeze, "::#{name}".freeze] }
                  .to_set
                  .freeze
      private_constant :NAMES

      def self.include?(class_name) = NAMES.include?(class_name.to_s)

      # Whether `method_definition`, found by looking a call on `class_name` up in RBS, is one the call cannot reach:
      # a private method a listed class only inherits, on a receiver other than `self`. `Gem::Package.open` finds
      # `Kernel#open` that way, which is no declaration of `Gem::Package.open`. An implicit-receiver or `self.` call
      # (`raise`, `format`) reaches it and keeps it.
      def self.unreachable_inherited?(method_definition, class_name, call_node)
        return false unless include?(class_name)
        return false unless method_definition.private?
        return false if method_definition.defined_in.to_s.delete_prefix("::") == class_name.to_s.delete_prefix("::")

        receiver = call_node&.receiver
        call_node.nil? || !(receiver.nil? || receiver.is_a?(Prism::SelfNode))
      end
    end
  end
end
