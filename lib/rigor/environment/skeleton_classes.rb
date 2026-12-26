# frozen_string_literal: true

require "prism"
require "rbs"
require "yaml"

module Rigor
  class Environment
    # Issue #4310 — the classes upstream RBS declares as skeletons (`data/builtins/skeleton_classes.yml`). rbs 4.3.0
    # declares `Gem::Package` and its Tar readers with a constructor each and nothing else, so judging a call
    # against that method table reports `reader.each` and `Gem::Package.build` as undefined.
    #
    # For a listed class the loaded RBS declares, and for a class whose RBS superclass chain holds one, what RBS
    # declares keeps its declared answer and what it leaves out is unknown: the call answers `Dynamic[top]` and no
    # rule judges it (`Analysis::CheckRules::ReceiverPredicates#skeleton_receiver?` / `#skeleton_ancestor?`). A
    # listed class the loaded RBS does not declare (rbs 3.10 and 4.2) is unaffected.
    module SkeletonClasses
      # Both spellings of each listed name, so {.include?} allocates nothing.
      NAMES = Array(YAML.safe_load_file(File.join(__dir__, "../../../data/builtins/skeleton_classes.yml")))
              .flat_map { |name| [name.freeze, "::#{name}".freeze] }
              .to_set
              .freeze
      private_constant :NAMES

      def self.include?(class_name) = NAMES.include?(class_name.to_s)

      # Whether `class_name` is a listed class the loaded RBS declares, or inherits from one. It walks the class's
      # RBS ancestors, so ask it after the cheaper tests.
      def self.family?(class_name, loader)
        !loader.nil? && loader.skeleton_family?(class_name)
      end

      # Whether `method_definition`, found by looking a call on `class_name` up in RBS, is no answer for the call:
      # a private method a class of the family only inherits. On a receiver other than `self` the call cannot reach
      # it (`Gem::Package.open` finds `Kernel#open`). On an implicit or `self` receiver it can, but the class may
      # define the name itself (`Gem::Package::TarReader::Entry.open`), so a `Kernel` signature is kept only where
      # it has a `bot` overload (`raise`, `exit`, `abort`), which narrowing reads.
      def self.unreachable_inherited?(method_definition, class_name, call_node, loader)
        return false unless method_definition.private?

        receiver = call_node&.receiver
        implicit = receiver.nil? || receiver.is_a?(Prism::SelfNode)
        return false if implicit && !shadowable_kernel?(method_definition)

        family?(class_name, loader)
      end

      def self.shadowable_kernel?(method_definition)
        owner = method_definition.defined_in
        return false unless owner && owner.name == :Kernel

        method_definition.method_types.none? { |type| type.type.return_type.is_a?(RBS::Types::Bases::Bottom) }
      end
      private_class_method :shadowable_kernel?

      # {RbsLoader}'s side of {.family?}. Memoised per name, so the answer a call site asks again and again walks
      # the class's ancestors once.
      module Ancestry
        def skeleton_family?(class_name)
          memo = (@state[:skeleton_family] ||= {})
          memo.fetch(class_name) do
            memo[class_name] = ancestor_names_for(class_name).any? { |name| SkeletonClasses.include?(name) }
          end
        end
      end
    end
  end
end
