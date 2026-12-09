# frozen_string_literal: true

require "rbs"
require_relative "inline_rbs_drops/members"

module Rigor
  class Environment
    # Issue #3812 — an inline-RBS declaration of a class with no type parameters, against a generic declaration of the
    # same class that another signature source holds (`class Foo[T]` in `sig/`, `class Foo` in the inline RBS of
    # `lib/foo.rb`). RBS requires every declaration of a generic class to repeat its parameters, so the pair raised
    # `RBS::GenericParameterMismatchError` at definition build and took down the class and every class that names
    # `Foo[...]`. An inline declaration cannot spell the parameters at all — the built-in reader's skeleton of a
    # stood-down file and an rbs-inline `class Foo` both open the class without them — so the inline declaration
    # adopts the parameters of the generic one and the two merge. Nothing is dropped: the inline members keep their
    # own types.
    #
    # Adoption reads the RESOLVED environment, after every quarantine has run, so a parameter list is only ever taken
    # from a declaration that survives the build: a `sig/` file quarantined at resolution, or an inline source dropped
    # whole, gives none. The parameters it copies are the resolved ones, so a bound written relative to the generic
    # declaration's namespace keeps naming the same class. The adopting sources are re-added to the unresolved
    # environment, which is resolved again; the stub pass that follows builds on that environment.
    #
    # Only a parameterless inline declaration adopts. One that declares parameters of its own which disagree with
    # the other source is a genuine conflict, left to the definition-build diagnostic, as is a class whose other
    # declarations already disagree among themselves. A declaration one of whose members names a bare type spelled
    # like an adopted parameter (`#: () -> T` with no class `T`) does not adopt either: the parameter would capture
    # the name, and a misspelled type would read as the parameter instead of failing the build that names it.
    module InlineGenericParams
      module_function

      # @param env — the unresolved environment the build resolved into `resolved`.
      # @param resolved — `env.resolve_type_names`, after the quarantines.
      # @param virtual_rbs — `[[name, content], ...]`, the loader's inline sources.
      # @return `[env, resolved]`, rebuilt when an inline declaration adopted parameters, else the arguments.
      def reconcile(env, resolved, virtual_rbs)
        return [env, resolved] if virtual_rbs.nil? || virtual_rbs.empty? || !env.respond_to?(:unload)

        names = virtual_rbs.to_set { |name, _content| name.to_s }
        changed = signatures(env).filter_map do |buffer, directives, decls|
          next unless names.include?(buffer.name.to_s)

          adopted = adopt(resolved, decls)
          [buffer, directives, adopted] unless same?(adopted, decls)
        end
        return [env, resolved] if changed.empty?

        rebuild(env, changed) || [env, resolved]
      end

      # The environment with each changed source replaced, and its resolution; nil when it does not resolve.
      def rebuild(env, changed)
        rebuilt = env.unload(changed.to_set(&:first))
        changed.each { |buffer, directives, decls| RbsLoader.add_parsed_decls(rebuilt, buffer, directives, decls) }
        [rebuilt, rebuilt.resolve_type_names]
      rescue ::RBS::BaseError, KeyError
        nil
      end

      # `[[buffer, directives, decls], ...]` for every RBS source of `env`: RBS 4's `each_rbs_source`, or RBS 3's
      # `signatures` table, keyed by buffer.
      def signatures(env)
        if env.respond_to?(:each_rbs_source)
          env.each_rbs_source.map { |source| [source.buffer, source.directives, source.declarations] }
        elsif env.respond_to?(:signatures)
          env.signatures.map { |buffer, (directives, decls)| [buffer, directives, decls] }
        else
          []
        end
      end

      # @param resolved — the environment the parameters are read from.
      # @param decls — an inline source's unresolved top-level declarations.
      # @return the declarations, each parameterless class or module that `resolved` declares generically (nested ones
      #   included) replaced by a copy carrying the resolved type parameters. An unchanged declaration is returned as
      #   the same object.
      def adopt(resolved, decls)
        decls.map { |decl| adopt_decl(resolved, decl, ::RBS::Namespace.root) }
      end

      def adopt_decl(resolved, decl, namespace)
        return decl unless declaration?(decl)

        name = decl.name.with_prefix(namespace)
        members = decl.members.map { |member| adopt_decl(resolved, member, name.to_namespace) }
        params = decl.type_params.empty? ? declared_params(resolved, name, decl) : nil
        params = nil if params && captures?(decl, params.to_set(&:name))
        return decl if params.nil? && same?(members, decl.members)

        copy(decl, params || decl.type_params, members)
      end

      def same?(list, original)
        list.each_with_index.all? { |item, index| item.equal?(original[index]) }
      end

      # A copy of `decl` with `type_params` and `members`, through the constructor both supported RBS lines share.
      def copy(decl, type_params, members)
        common = { name: decl.name, type_params: type_params, members: members, annotations: decl.annotations,
                   location: decl.location, comment: decl.comment }
        if decl.is_a?(::RBS::AST::Declarations::Class)
          ::RBS::AST::Declarations::Class.new(**common, super_class: decl.super_class)
        else
          ::RBS::AST::Declarations::Module.new(**common, self_types: decl.self_types)
        end
      end

      # The type parameters the other declarations of `name` agree on, or nil when there are none, when they
      # disagree among themselves, or when `resolved` holds `name` as the other kind (a class against a module).
      # The kind is read off the entry's class, not its primary declaration: RBS 3 validates the parameters to pick
      # that one, and raises the very mismatch this module resolves.
      def declared_params(resolved, name, decl)
        entry = resolved.class_decls[name]
        if entry.nil? || entry.is_a?(::RBS::Environment::ModuleEntry) != decl.is_a?(::RBS::AST::Declarations::Module)
          return nil
        end

        lists = InlineRbsDrops::Members.entry_declarations(entry).filter_map do |other|
          other.type_params if other.respond_to?(:type_params) && !other.type_params.empty?
        end
        first = lists.first
        return nil if first.nil? || lists.any? { |list| list.size != first.size }

        first
      end

      # Whether a member of `decl` (or its superclass) names a bare type spelled like one of `names`.
      def captures?(decl, names)
        types = decl.members.flat_map { |member| member_types(member) }
        types.concat(decl.super_class.args) if decl.is_a?(::RBS::AST::Declarations::Class) && decl.super_class
        types.any? { |type| mentions?(type, names) }
      end

      def member_types(member)
        case member
        when ::RBS::AST::Members::MethodDefinition then member.overloads.map(&:method_type)
        when ::RBS::AST::Members::Include, ::RBS::AST::Members::Extend, ::RBS::AST::Members::Prepend then member.args
        else member.respond_to?(:type) && member.type.respond_to?(:each_type) ? [member.type] : []
        end
      end

      def mentions?(type, names)
        if (type.is_a?(::RBS::Types::ClassInstance) || type.is_a?(::RBS::Types::Alias) ||
           type.is_a?(::RBS::Types::Interface)) && type.name.namespace.empty? && names.include?(type.name.name)
          return true
        end
        return false unless type.respond_to?(:each_type)

        type.each_type.any? { |inner| mentions?(inner, names) }
      end

      def declaration?(decl)
        decl.is_a?(::RBS::AST::Declarations::Class) || decl.is_a?(::RBS::AST::Declarations::Module)
      end
    end
  end
end
