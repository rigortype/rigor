# frozen_string_literal: true

require "prism"

require_relative "../../source/constant_path"

module Rigor
  module Analysis
    module Reachability
      module Scan
        # #4071 — the {Walker}'s reading of constant aliases, as {ConstantAlias} rows: every write that gives a
        # constant another constant's value. `E = Exporters`, `E ||= Exporters`, `App::E = Exporters`,
        # `self::E = Exporters`, each name of `E = F = Exporters`, and each positional pair of
        # `E, F = Exporters, Unrelated`. A multiple assignment with a splat on either side, or with a different
        # number of names and values, pairs nothing and records nothing.
        module AliasSites
          private

          WRITES = [Prism::ConstantWriteNode, Prism::ConstantOrWriteNode, Prism::ConstantPathWriteNode,
                    Prism::ConstantPathOrWriteNode].freeze
          private_constant :WRITES

          def record_alias(node, nesting)
            return record_multi_alias(node, nesting) if node.is_a?(Prism::MultiWriteNode)

            add_alias(node, alias_rvalue(node.value), nesting)
          end

          # The value under a chain of writes: `Exporters` in `E = F = Exporters`.
          def alias_rvalue(value)
            value = value.value while WRITES.any? { |write| value.is_a?(write) }
            value
          end

          def record_multi_alias(node, nesting)
            values = node.value
            return unless values.is_a?(Prism::ArrayNode) && node.rest.nil?
            return unless values.elements.length == node.lefts.length &&
                          values.elements.none?(Prism::SplatNode)

            node.lefts.zip(values.elements).each { |target, value| add_alias(target, alias_rvalue(value), nesting) }
          end

          def add_alias(target, value, nesting)
            return unless constant_path?(value) && Source::ConstantPath.qualified_name_or_nil(value)

            fqn, owner = alias_name(target, nesting)
            return if fqn.nil?

            @aliases << ConstantAlias.new(fqn: fqn, owner: owner, target: receiver_reference(value, nesting))
          end

          # `[fqn, owner]` for the constant a write names ({ConstantAlias}), or nil when the walk cannot name it.
          def alias_name(target, nesting)
            case target
            when Prism::ConstantWriteNode, Prism::ConstantOrWriteNode, Prism::ConstantTargetNode
              [(nesting + [target.name.to_s]).join("::"), nil]
            when Prism::ConstantPathWriteNode, Prism::ConstantPathOrWriteNode
              path_alias_name(target.target, nesting)
            when Prism::ConstantPathTargetNode then path_alias_name(target, nesting)
            end
          end

          # `::E` is top-level, `self::E` is under `self` where the walk can name it, and `App::E` is under
          # whatever `App` resolves to.
          def path_alias_name(path, nesting)
            name = path.name.to_s
            parent = path.parent
            return [name, nil] if parent.nil?

            if parent.is_a?(Prism::SelfNode)
              owner = self_target(path, nesting)
              return owner && ["#{owner.as_written}::#{name}", nil]
            end
            return nil unless constant_path?(parent) && Source::ConstantPath.qualified_name_or_nil(parent)

            [name, receiver_reference(parent, nesting)]
          end
        end
      end
    end
  end
end
