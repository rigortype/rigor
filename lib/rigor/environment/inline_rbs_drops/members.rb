# frozen_string_literal: true

require "rbs"

module Rigor
  class Environment
    module InlineRbsDrops
      # Issue #3811 — the names a dropped source's declarations introduce, read off its members rather than off how they
      # are spelled: a `def`, an `attr_*` and an `alias` each name a method, and a `self?.` member names both sides.
      module Members
        module_function

        # Every class, module, constant, alias, interface and global name a source declares, qualified by its namespace.
        def declared_names(nodes, prefix = "")
          nodes.flat_map do |node|
            key = declared_key(node, prefix)
            next [] unless key

            [key, *declared_names(nested_declarations(node), key)]
          end
        end

        def declared_key(node, prefix)
          case node
          when ::RBS::AST::Declarations::Class, ::RBS::AST::Declarations::Module
            qualify(prefix, node.name.to_s)
          when ::RBS::AST::Declarations::Constant, ::RBS::AST::Declarations::TypeAlias,
               ::RBS::AST::Declarations::Interface
            qualify(prefix, node.name.name.to_s)
          when ::RBS::AST::Declarations::Global
            node.name.to_s
          end
        end

        # The class and module declarations and constants a class or module body nests.
        def nested_declarations(node)
          return [] unless node.is_a?(::RBS::AST::Declarations::Class) || node.is_a?(::RBS::AST::Declarations::Module)

          node.members.select do |member|
            [::RBS::AST::Declarations::Class, ::RBS::AST::Declarations::Module, ::RBS::AST::Declarations::Constant]
              .any? { |klass| member.is_a?(klass) }
          end
        end

        # The method names a class body declares, per side. A `self?.` member (or `module_function`) names both sides.
        def declared_methods(members)
          members.each_with_object({ instance: [], singleton: [] }) do |member, acc|
            names = method_member_names(member)
            next if names.empty?

            method_sides(member).each { |side| acc[side].concat(names) }
          end
        end

        def method_member_names(member)
          case member
          when ::RBS::AST::Members::MethodDefinition, ::RBS::AST::Members::AttrReader
            [member.name]
          when ::RBS::AST::Members::AttrWriter
            [:"#{member.name}="]
          when ::RBS::AST::Members::AttrAccessor
            [member.name, :"#{member.name}="]
          when ::RBS::AST::Members::Alias
            [member.new_name]
          else
            []
          end
        end

        def method_sides(member)
          case member.kind
          when :instance then %i[instance]
          when :singleton then %i[singleton]
          else %i[instance singleton]
          end
        end

        def qualify(prefix, name)
          [prefix, name.delete_prefix("::")].reject(&:empty?).join("::")
        end
      end
    end
  end
end
