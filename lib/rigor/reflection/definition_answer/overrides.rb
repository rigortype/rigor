# frozen_string_literal: true

module Rigor
  module Reflection
    module DefinitionAnswer
      # #143 S4 (issue #3564) — the definers that stand ahead of a candidate set's own: a class macro that names the
      # method on an entry ahead of the first hit, and, for a receiver or a `self` whose class is only its static
      # class, the definers a project subclass, includer or extender puts ahead of that class. Falsifier F-11 found
      # both on Redmine: `alias_attribute :name, :lastname` in `Group` ahead of `Principal#name`,
      # `IssueQuery#build_from_params` over `Query#build_from_params` for a receiver typed `Query`, and
      # `AnonymousUser#logged?` over `User#logged?` for a self call in `User`.
      module Overrides
        OPAQUE = Source::ParameterEnvelope::OPAQUE
        REMOVED = Scope::DiscoveryIndex::ENVELOPE_REMOVED_KIND
        MODULE_MARK = Scope::DiscoveryIndex::ENVELOPE_MODULE_MARK
        # The chains a class or module may stand on for a receiver of `side`: an instance of an includer, or an
        # extender's class object, for the instance side; a subclass's class object for the singleton side.
        CHAIN_SIDES = { instance: %i[instance singleton].freeze, singleton: %i[singleton].freeze }.freeze
        private_constant :OPAQUE, :REMOVED, :MODULE_MARK, :CHAIN_SIDES

        module_function

        # Whether a project entry of `chain` ahead of index `stop` names the method in a call no table reads as a
        # definer (a class macro with a literal name: `delegate :name`, `alias_attribute :name, :other`): it files
        # an opaque envelope for the name and no `def` or existence row, and Ruby may call what it defines.
        def macro_ahead?(chain, stop, name, scope)
          chain.entries.first(stop).any? do |entry|
            !entry.external? && macro_named?(scope, entry, name)
          end
        end

        # The definers a project class or module whose chain holds `class_name` on `side` puts ahead of it for
        # `name`, as {SymbolId}s, or the refusal reason where one of them may answer from outside the tables: an
        # external entry that may define the name, or a class macro that names it. A module's instance side stands
        # on its includers' instance chains and on its extenders' class objects.
        def descendants(class_name, name, side, scope)
          found = []
          scope.discovered_classes.each_key do |owner|
            next if owner == class_name

            CHAIN_SIDES.fetch(side).each do |chain_side|
              chain = Scope::ResolutionChain.for(scope, owner, chain_side, :methods)
              ahead_of(chain, class_name, side, scope).each do |entry|
                reason = standing(entry, name, scope)
                return reason if reason.is_a?(Symbol)

                found << SymbolId.new(owner: entry.name, name: name, side: entry.side) if reason
              end
            end
          end
          found.uniq.freeze
        end

        # Whether a value read through `name` on a receiver of `class_name` may come from a definer the static class
        # does not name: a subclass, includer or extender defines `name` ahead of it, one may out of the tables'
        # sight, or the module's includers are beyond the tables. A typed receiver read from such a call carries the
        # static class's return type, which the override need not share (`make.label` where a subclass's `make`
        # builds another class).
        def overridable?(class_name, name, side, scope)
          return true if open_includers?(class_name, side, scope)

          found = descendants(class_name, name, side, scope)
          found.is_a?(Symbol) || !found.empty?
        end

        # Whether a project class whose instances may run a `def` of `class_name` writes the instance variable
        # `ivar` itself (`SubBox#initialize` writing `@item = Other.new` under `Box#show`'s `@item.label`), or may
        # write any of its instance variables from code the census cannot name.
        def ivar_written_below?(class_name, ivar, scope)
          return true if open_includers?(class_name, :instance, scope)

          owners = scope.discovered_classes.keys.select do |owner|
            owner != class_name && holds?(scope, owner, :instance, class_name)
          end
          return false if owners.empty?

          scope.discovered_global_write_census.any? do |entry|
            owners.include?(entry[1]) &&
              ((%i[own_write own_write_type].include?(entry[0]) && entry[2] == ivar) || entry[0] == :ivar_set_class)
          end
        end

        # Whether the objects that may run the instance side of the project module `class_name` are beyond the
        # tables: the module, or a project module that holds it, is mixed into no project class's instances the
        # tables name (a Rails helper the framework mixes into its views) and is not its own extender (`extend self`,
        # `module_function`), whose module object runs it. Any class may then stand ahead of it.
        #
        # An extender's class object does not close the set: the tables read an `include` written in a class
        # macro's body (`def acts_as_customizable = include(InstanceMethods)`) as the macro module's own, which
        # puts the included module on its extenders' class objects, while Ruby mixes it into their instances.
        # F-11 found two wrong single locations on Redmine there. A class, and a module's singleton side, are not
        # open.
        def open_includers?(class_name, side, scope)
          return false unless side == :instance && module?(scope, class_name)

          owners = scope.discovered_classes.keys
          containers = owners.select do |owner|
            owner == class_name || (module?(scope, owner) && holds?(scope, owner, :instance, class_name))
          end
          classes = owners.reject { |owner| module?(scope, owner) }
          containers.any? do |container|
            classes.none? { |owner| holds?(scope, owner, :instance, container) } &&
              !holds?(scope, container, :singleton, container)
          end
        end

        def module?(scope, name) = scope.parameter_envelopes_of(name).key?(MODULE_MARK)

        # Whether `owner`'s `chain_side` chain holds the instance side of `name`.
        def holds?(scope, owner, chain_side, name)
          Scope::ResolutionChain.for(scope, owner, chain_side, :methods).entries.any? do |entry|
            entry.side == :instance && names?(entry, name, scope)
          end
        end

        # The entries of `chain` ahead of `class_name`'s own on `side`, none where the chain does not hold it. The
        # chain holds a class the project does not declare, or declares with no body, as an external entry.
        def ahead_of(chain, class_name, side, scope)
          at = chain.entries.index { |entry| entry.side == side && names?(entry, class_name, scope) }
          at ? chain.entries.first(at) : []
        end

        def names?(entry, class_name, scope)
          return entry.name == class_name unless entry.external?

          entry.candidates.include?(class_name) || entry.declared_name(scope) == class_name
        end

        # What an entry ahead of the class says of `name`: true where it records it, nil where it does not, or the
        # refusal reason where it may define it out of the tables' sight.
        def standing(entry, name, scope)
          if entry.external?
            relevance = Scope::ResolutionChain::Relevance
            return nil if relevance.external_lacks_on?(scope, entry.candidates, entry.side, name)

            known = entry.candidates.any? { |candidate| Reflection.rbs_class_known?(candidate, scope: scope) }
            return known ? :rbs_site_unavailable : :external_unknown
          end
          return true if Inference::DefinerCandidates.records?(scope, entry, name)

          :site_unrecoverable if macro_named?(scope, entry, name)
        end

        # The test `Inference::DefinerCandidates` reads for the `dynamic_surface` taint (`unrecorded_name?`): an
        # entry that removes the name or records it answers for itself. Ahead of the first hit an entry records the
        # name only as a singleton-side copy the walk passes over, so the second test is that one's.
        def macro_named?(scope, entry, name)
          bucket = scope.parameter_envelopes_of(entry.name)
          return false if bucket.key?([REMOVED, name]) || Inference::DefinerCandidates.records?(scope, entry, name)

          bucket[[:instance, name]] == OPAQUE || bucket[[:singleton, name]] == OPAQUE
        end

        private_class_method :ahead_of, :names?, :standing, :macro_named?, :module?, :holds?
      end
    end
  end
end
