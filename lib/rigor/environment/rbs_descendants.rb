# frozen_string_literal: true

module Rigor
  class Environment
    # ADR-140 WD1 (#3790, slice S1) — the classes an RBS environment declares below a class. The interface row of
    # `Inference::MethodDispatcher::ParamOverlap` proves an argument lacks a member only when no declared
    # descendant of its class carries it; {RbsLoader#descendants_within} memoises {.children} and asks {.within}.
    # Pure: reads only the environment it is given.
    module RbsDescendants
      module_function

      # @param env [RBS::Environment]
      # @param entry_reader [#entry_declarations] reads an entry's AST declarations ({RbsLoader.entry_declarations})
      # @return [Hash{String => Array<String>}] each declared class's direct subclasses, `::`-stripped. A class
      #   whose declarations name no superclass is recorded under `Object`; `BasicObject` and a self edge are not.
      def children(env, entry_reader)
        found = Hash.new { |hash, key| hash[key] = [] }
        env.class_decls.each do |type_name, entry|
          name = type_name.to_s.delete_prefix("::")
          next if name == "BasicObject"

          decls = entry_reader.entry_declarations(entry).grep(::RBS::AST::Declarations::Class)
          next if decls.empty?

          parent = superclass_name(decls)
          found[parent] << name unless parent == name
        end
        found.transform_values(&:freeze).freeze
      end

      # @return [Array<String>, nil] the transitive descendants of `class_name` in `children`, or nil as soon as
      #   more than `limit` are found.
      def within(children, class_name, limit)
        result = []
        queue = [class_name]
        until queue.empty?
          (children[queue.shift] || []).each do |child|
            next if result.include?(child)

            result << child
            return nil if result.size > limit

            queue << child
          end
        end
        result.freeze
      end

      def superclass_name(decls)
        declared = decls.find(&:super_class)
        declared ? declared.super_class.name.to_s.delete_prefix("::") : "Object"
      end
      private_class_method :superclass_name
    end
  end
end
