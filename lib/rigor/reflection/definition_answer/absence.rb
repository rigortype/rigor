# frozen_string_literal: true

module Rigor
  module Reflection
    module DefinitionAnswer
      # #143 S4 (issue #3564) — {DefinitionAnswer}'s refusal for a set with no hit and no definer on the implicit
      # tail.
      module Absence
        module_function

        # The refusal of the set `definers` reads on `chain` for `name`: `unsettled_no_definer` under the
        # `set_unknown_mark` taint, else `no_definer`. No absence is answered with what Ruby calls instead (a
        # `method_missing`): a subclass's, an includer's or a gem's may stand where the tables hold none.
        #
        # The chain's own class is read as a project entry whatever it is, and its methods as the tables record
        # them. A class RBS knows (a core class, a gem's, one the project reopens) answers a name its declaration
        # holds without a table recording it: `rbs_site_unavailable`. A class that is neither the project's nor
        # RBS's may answer any name: `external_unknown`. The typed lane meets both, as a receiver's type.
        def no_hit(definers, chain, name, scope)
          set = definers.candidate_set
          unread = unread_root(chain, name, scope)
          return DefinitionAnswer.refusal(unread, set) if unread

          DefinitionAnswer.refusal(set.tainted.include?(:set_unknown_mark) ? :unsettled_no_definer : :no_definer, set)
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

        private_class_method :unread_root
      end
    end
  end
end
