# frozen_string_literal: true

require "rbs"
require_relative "../typing_state"

module Rigor
  class Environment
    # Issue #4162 — which type aliases expand to a type at all. `type spin[T] = spin[T]?` never reaches a
    # constructor: each expansion yields another `spin` under a `?`, so a walk that expands until it meets one does
    # not end. `type json = nil | Array[json]` does: its recursion sits inside `Array`, where a walk may stop.
    #
    # An alias is productive when expanding it, and every alias the expansion leaves in HEAD position, ends. Head
    # position is what an optional, a union, an intersection and an alias's own body keep; a type argument of a class
    # or an interface, a tuple, a record and a proc leave it. An argument of an alias is in head position exactly when
    # the alias's body puts that parameter there, so `id[a]` exposes `a` for `type id[T] = T`, and `box[a]` does not
    # for `type box[T] = Array[T]`.
    #
    # The question is asked of names, never of applied arguments, so `type g[T] = g[Array[T]]?`, whose arguments never
    # repeat, is answered like any other. Each declaration is walked once per instance.
    class AliasProductivity
      # An alias whose expansion never ends, or whose expansion reaches such an alias in head position.
      ENDLESS = :endless
      private_constant :ENDLESS

      TypingState.memo_field(self, :@answers,
                             reason: "keyed on the alias name; the answer is a function of the name and the " \
                                     "environment's alias declarations, which do not change")

      # @param env — the RBS environment, for its alias table (`TypeName => entry` with a `decl`).
      def initialize(env)
        @env = env
        # `TypeName => ENDLESS`, or the parameter names the alias's body puts in head position.
        @answers = {}
      end

      # @param name — the absolute name of an alias. A name nothing declares is a leaf no walk expands, so it is
      #   productive.
      def productive?(name)
        head_params(name, Set.new) != ENDLESS
      end

      private

      def declaration(name) = @env.type_alias_decls[name]&.decl

      # `open` holds the aliases the current question is walking: reaching one again in head position is the cycle. It
      # is not kept with the answers, so a walk that a stack overflow cut short leaves none of them answered.
      def head_params(name, open)
        known = @answers[name]
        return known if known
        return ENDLESS if open.include?(name)

        declared = declaration(name)
        return [] if declared.nil?

        open << name
        params = []
        @answers[name] = heads_end?(declared.type, params, open) ? params : ENDLESS
      end

      # False when `type` puts an endless alias in head position. Otherwise collects into `params` the type variables
      # it puts there.
      def heads_end?(type, params, open)
        case type
        when ::RBS::Types::Variable
          params << type.name unless params.include?(type.name)
          true
        when ::RBS::Types::Optional then heads_end?(type.type, params, open)
        when ::RBS::Types::Union, ::RBS::Types::Intersection
          type.types.all? { |member| heads_end?(member, params, open) }
        when ::RBS::Types::Alias then alias_heads_end?(type, params, open)
        else true
        end
      end

      def alias_heads_end?(type, params, open)
        name = type.name.absolute? ? type.name : type.name.absolute!
        # The loader expands no application with the wrong number of arguments, so it is a leaf.
        formals = declaration(name)&.type_params
        return true unless formals&.size == type.args.size

        exposed = head_params(name, open)
        return false if exposed == ENDLESS
        return true if exposed.empty?

        formals.zip(type.args).all? do |formal, argument|
          !exposed.include?(formal.name) || heads_end?(argument, params, open)
        end
      end
    end
  end
end
