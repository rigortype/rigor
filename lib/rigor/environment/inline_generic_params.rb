# frozen_string_literal: true

require "rbs"
require_relative "inline_rbs_drops/members"

module Rigor
  class Environment
    # Issue #3812 — an inline-RBS declaration of a class with no type parameters, against a generic declaration of the
    # same class that another signature source already holds (`class Foo[T]` in `sig/`, `class Foo` in the inline
    # RBS of `lib/foo.rb`). RBS requires every declaration of a generic class to repeat its parameters, so the pair
    # raised `RBS::GenericParameterMismatchError` at definition build and took down the class and every class that
    # names `Foo[...]`. An inline declaration cannot spell the parameters at all — the built-in reader's skeleton of
    # a stood-down file and an rbs-inline `class Foo` both open the class without them — so the inline declaration
    # adopts the parameters of the generic one and the two merge. Nothing is dropped: the inline members keep their
    # own types, and a member's bare `T` still names a constant, as RBS parsed it before the parameters were added.
    #
    # Only a parameterless inline declaration adopts. One that declares parameters of its own which disagree with
    # the other source is a genuine conflict, left to the definition-build diagnostic, as is a class whose other
    # declarations already disagree among themselves.
    module InlineGenericParams
      module_function

      # @param env — the environment the inline source is about to join; the other sources' declarations are read
      #   from it.
      # @param decls — the inline source's parsed top-level declarations.
      # @return the declarations, each parameterless class or module that `env` declares generically (nested ones
      #   included) replaced by a copy carrying `env`'s type parameters.
      def adopt(env, decls)
        decls.map { |decl| adopt_decl(env, decl, ::RBS::Namespace.root) }
      end

      def adopt_decl(env, decl, namespace)
        return decl unless declaration?(decl)

        name = decl.name.with_prefix(namespace)
        decl.members.map! { |member| adopt_decl(env, member, name.to_namespace) }
        params = decl.type_params.empty? && declared_params(env, name, decl)
        params && decl.respond_to?(:update) ? decl.update(type_params: params) : decl
      end

      # The type parameters the other declarations of `name` agree on, or nil when there are none, when they
      # disagree among themselves, or when `env` holds `name` as the other kind (a class against a module).
      def declared_params(env, name, decl)
        entry = env.class_decls[name]
        return nil if entry.nil? || !InlineRbsDrops::Members.primary_decl(entry).instance_of?(decl.class)

        lists = InlineRbsDrops::Members.entry_declarations(entry).filter_map do |other|
          other.type_params if other.respond_to?(:type_params) && !other.type_params.empty?
        end
        first = lists.first
        return nil if first.nil? || lists.any? { |list| list.size != first.size }

        first
      end

      def declaration?(decl)
        decl.is_a?(::RBS::AST::Declarations::Class) || decl.is_a?(::RBS::AST::Declarations::Module)
      end
    end
  end
end
