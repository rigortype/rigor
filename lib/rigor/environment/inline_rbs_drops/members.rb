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

        ATTRIBUTE_MEMBERS = [::RBS::AST::Members::AttrReader, ::RBS::AST::Members::AttrWriter,
                             ::RBS::AST::Members::AttrAccessor].freeze

        # Whether the environment declares the same member as the dropped source does, on any declaration of the class.
        def declares_member?(env, full, entry, member)
          entry_declarations(entry).any? do |decl|
            decl.members.any? { |candidate| same_member?(env, full, candidate, member) }
          end
        end

        def same_member?(env, full, candidate, member)
          case member
          when ::RBS::AST::Members::Include, ::RBS::AST::Members::Extend, ::RBS::AST::Members::Prepend
            candidate.instance_of?(member.class) &&
              resolved_name(env, full, candidate.name) == resolved_name(env, full, member.name)
          when ::RBS::AST::Members::InstanceVariable
            (candidate.instance_of?(member.class) && candidate.name == member.name) ||
              attr_ivar(candidate) == member.name
          else
            candidate.instance_of?(member.class) && candidate.name == member.name
          end
        end

        # The instance variable an attr_* member declares: RBS names `@name` unless the member says otherwise. A member
        # whose ivar name is `false` declares none.
        def attr_ivar(candidate)
          return nil unless ATTRIBUTE_MEMBERS.any? { |klass| candidate.is_a?(klass) }
          return nil if candidate.ivar_name == false

          candidate.ivar_name || :"@#{candidate.name}"
        end

        # A type name as the class `full` sees it. A relative name resolves to the innermost enclosing namespace that
        # declares it; an absolute one is already the name. The dropped source's names are relative as parsed, the built
        # environment's are absolute, so both sides resolve before they are compared.
        def resolved_name(env, full, name)
          return name.to_s.delete_prefix("::") if name.absolute?

          parts = full.split("::")
          parts.size.downto(0) do |size|
            candidate = [*parts.first(size), name.to_s].join("::")
            return candidate if env.class_decls.key?(::RBS::TypeName.parse("::#{candidate}"))
          end
          name.to_s
        end

        # The representative declaration of a `class_decls` entry, across the supported RBS range (`rbs >= 3.0, < 5.0`):
        # RBS 4 exposes `primary_decl` (the AST declaration). RBS 3's `primary` validates every declaration's type
        # parameters first and raises on a disagreement (#3858), so its choice is repeated without that: the first
        # declaration naming a superclass, else the first. The same split as RbsLoader#primary_decl_for, which this
        # module cannot call.
        def primary_decl(entry)
          return entry.primary_decl if entry.respond_to?(:primary_decl)

          decls = entry_declarations(entry)
          decls.find { |decl| decl.respond_to?(:super_class) && decl.super_class } || decls.first
        end

        # Every AST declaration behind a `class_decls` entry: RBS 4's `each_decl`, or RBS 3's `decls`, an array of
        # wrappers whose `decl` is the AST declaration. The same split as RbsLoader#entry_declarations.
        def entry_declarations(entry)
          return entry.each_decl.to_a if entry.respond_to?(:each_decl)

          entry.decls.map { |decl| decl.respond_to?(:decl) ? decl.decl : decl }
        end

        def qualify(prefix, name)
          [prefix, name.delete_prefix("::")].reject(&:empty?).join("::")
        end
      end
    end
  end
end
