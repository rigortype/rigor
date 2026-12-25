# frozen_string_literal: true

require_relative "../environment/member_consistency"
require_relative "../reflection"
require_relative "../scope"

module Rigor
  module Inference
    # Issue #4239 — how two class or module names stand to each other, where "apart" is a proof and not the absence
    # of an edge. `Environment#class_ordering` answers `:disjoint` whenever neither name is in the other's RBS
    # chain, which is also what it answers for `Random` and `Random::Base` (RBS omits the superclass), for a class
    # the project's `sig/` declares without the superclass its source gives it, and for two names of one object
    # (`Errno::EAGAIN`, `Errno::EWOULDBLOCK`). A reader that turns "apart" into a `bot` edge or a report asks here.
    #
    # One grade, five answers:
    #
    # - `:equal`: the same name.
    # - `:subclass` / `:superclass`: a positive edge, read from the project's own declared ancestry (its classes
    #   and modules on the chain, and the first candidate the environment knows of each ancestor the project does
    #   not declare) joined with RBS, never past a class whose RBS ancestry Ruby contradicts
    #   (`RbsProof::UNRELIABLE_ANCESTRY`). A module takes part: `Integer` is below `Comparable`.
    # - `:disjoint`: only by {Environment::MemberConsistency::RbsProof#unrelated_classes?}, so only two classes
    #   Ruby core or the stdlib declare, neither at or below the other in RBS, that cannot be one object.
    # - `:unknown`: everything else, which includes a project or gem class against anything it is not proven below
    #   or above, every module against anything it has no edge with, and a chain the walk cut short.
    #
    # Internal: nothing here is on `Scope` or `Reflection`, whose surfaces are pinned.
    module ClassRelation
      UNRELIABLE_ANCESTRY = Environment::MemberConsistency::RbsProof::UNRELIABLE_ANCESTRY
      private_constant :UNRELIABLE_ANCESTRY

      module_function

      # @param lhs — a class or module name.
      # @param rhs — the name it is compared with.
      # @param scope — whose discovery tables give the project's ancestry and whose environment gives RBS's.
      # @return `:equal`, `:subclass` (`lhs` is below `rhs`), `:superclass`, `:disjoint` or `:unknown`.
      def ordering(lhs, rhs, scope:)
        lhs = lhs.to_s.delete_prefix("::")
        rhs = rhs.to_s.delete_prefix("::")
        return :equal if lhs == rhs

        below = at_or_below?(lhs, rhs, scope: scope)
        above = at_or_below?(rhs, lhs, scope: scope)
        # Two sources pointing opposite ways prove neither.
        return :unknown if below && above
        return :subclass if below
        return :superclass if above

        proven_apart?(lhs, rhs, scope.environment) ? :disjoint : :unknown
      end

      # True when every instance of `name` is an instance of `other`: some name on `name`'s declared chain is at or
      # below `other` in RBS. False says only that no edge was found.
      def at_or_below?(name, other, scope:)
        ancestors = declared_ancestor_names(name, scope)
        return false if ancestors.nil?

        environment = scope.environment
        ancestors.any? { |ancestor| rbs_at_or_below?(ancestor, other, environment) }
      end

      # `name` and the ancestors the project gives it: the project classes and modules on its chain, and the first
      # candidate the environment knows of each ancestor the project does not declare (`< StandardError`,
      # `include Enumerable`). Nil when the chain was cut, so nothing rests on part of it.
      def declared_ancestor_names(name, scope)
        return [name] unless scope.known_user_class?(name)

        external = scope.external_ancestor_name_candidates(name).map do |candidates|
          candidates.find { |candidate| Reflection.class_known?(candidate, scope: scope) }
        end
        chain = Scope::ResolutionChain.for(scope, name, :instance, :methods)
        return nil if chain.truncated?

        ([name] + chain.entries.reject(&:external?).map(&:name) + external.compact).uniq
      end

      # True when the environment's class ordering puts `name` at or below `other`, past no class whose RBS ancestry
      # Ruby contradicts.
      def rbs_at_or_below?(name, other, environment)
        case environment.class_ordering(name, other)
        when :equal then true
        when :subclass
          UNRELIABLE_ANCESTRY.none? do |unreliable|
            unreliable != other && %i[equal subclass].include?(environment.class_ordering(name, unreliable))
          end
        else false
        end
      end

      def proven_apart?(lhs, rhs, environment)
        loader = environment.rbs_loader
        return false if loader.nil?

        Environment::MemberConsistency::RbsProof.new(loader).unrelated_classes?(lhs, rhs)
      end

      private_class_method :declared_ancestor_names, :rbs_at_or_below?, :proven_apart?
    end
  end
end
