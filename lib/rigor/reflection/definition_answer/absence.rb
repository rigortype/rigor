# frozen_string_literal: true

module Rigor
  module Reflection
    module DefinitionAnswer
      # #143 S4 (issue #3564) — {DefinitionAnswer}'s rules for a set with no hit and no definer on the implicit tail:
      # which refusal it is, and whether it is a closed absence, where Ruby calls `method_missing` and a union of
      # receivers may leave the member out ({DefinitionAnswer.union}).
      module Absence
        # The classes whose instances have no singleton class: `extend` and `def x.name` raise on them, so no object
        # extension reaches one, and the taint that says one may does not open their sets.
        UNEXTENDABLE = %w[NilClass TrueClass FalseClass Integer Float Symbol].freeze
        EMPTY = [].freeze
        private_constant :UNEXTENDABLE, :EMPTY

        module_function

        # The refusal of the set `definers` reads on `chain` for `name`. It is a closed absence where nothing may
        # define the name out of the tables' sight: no taint (an object extension cannot reach an instance of an
        # {UNEXTENDABLE} class), no `def` of the name discovery files under no owner, and no external entry that
        # may answer.
        #
        # The chain's own class is read as a project entry whatever it is, and its methods as the tables record
        # them. A class RBS knows (a core class, a gem's, one the project reopens) answers a name its declaration
        # holds without a table recording it: `rbs_site_unavailable`. A class that is neither the project's nor
        # RBS's may answer any name: `external_unknown`. The typed lane meets both, as a receiver's type.
        def no_hit(definers, chain, name, scope)
          set = definers.candidate_set
          unread = unread_root(chain, name, scope)
          return DefinitionAnswer.refusal(unread, set) if unread

          reason = set.tainted.include?(:set_unknown_mark) ? :unsettled_no_definer : :no_definer
          closed = reason == :no_definer && open_taints(set, chain.side, chain.root).empty? &&
                   !definers.unowned_def? && set.externals.empty?
          Answer.new(sites: EMPTY, reason: reason, tainted: set.tainted, closed: closed)
        end

        # Why the chain's own class may answer `name` although no table records it there, or nil.
        def unread_root(chain, name, scope)
          root = chain.root
          if Reflection.rbs_class_known?(root, scope: scope)
            lacks = Scope::ResolutionChain::Relevance.external_lacks_on?(scope, [root], chain.side, name)
            lacks ? nil : :rbs_site_unavailable
          elsif !Reflection.discovered_class?(root, scope: scope)
            :external_unknown
          end
        end

        # Whether only Ruby's own `method_missing` answers on the chain, `BasicObject`'s: no project definer of it,
        # on the chain or on the implicit tail, no external entry but `BasicObject` that may, and nothing that may
        # define it out of the tables' sight (a module an object is extended with, a `def` under no owner).
        def default_missing?(class_name, side, scope, sites)
          definers = Reflection.method_definers(class_name, :method_missing, kind: side, scope: scope, sites: sites)
          set = definers.candidate_set
          set.hits.empty? && open_taints(set, side, class_name).empty? && !definers.unowned_def? &&
            set.externals.all? { |entry, _standing| entry.candidates == ["BasicObject"] } &&
            Reflection.implicit_tail_definers(:method_missing, scope: scope).empty?
        end

        # The set's taints, less the object extension an instance of an {UNEXTENDABLE} class cannot carry.
        def open_taints(set, side, class_name)
          return set.tainted unless side == :instance && UNEXTENDABLE.include?(class_name)

          set.tainted - [:object_extension]
        end

        # A closed absence that holds no taint.
        def closed = Answer.new(sites: EMPTY, reason: :no_definer, tainted: EMPTY, closed: true)

        # `no_definer` for answers that each have none, closed when every one of them is.
        def of(answers)
          Answer.new(sites: EMPTY, reason: :no_definer, tainted: answers.flat_map(&:tainted).uniq.freeze,
                     closed: answers.all?(&:closed))
        end

        private_class_method :unread_root, :open_taints
      end
    end
  end
end
