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
        DYNAMIC = Inference::IvarWriterCensus::DYNAMIC
        ANY_IVAR = Inference::IvarWriterCensus::ANY_IVAR
        # The chains a class or module may stand on for a receiver of `side`: an instance of an includer, or an
        # extender's class object, for the instance side; a subclass's class object for the singleton side.
        CHAIN_SIDES = { instance: %i[instance singleton].freeze, singleton: %i[singleton].freeze }.freeze
        private_constant :OPAQUE, :REMOVED, :MODULE_MARK, :DYNAMIC, :ANY_IVAR, :CHAIN_SIDES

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
        # external entry that may define the name, a class macro that names it, or an entry that may define names no
        # table reads ({.dynamic_through?}). A module's instance side stands on its includers' instance chains and on
        # its extenders' class objects.
        def descendants(class_name, name, side, scope)
          found = []
          holders(class_name, side, scope).map(&:last).each do |ahead|
            return :site_unrecoverable if dynamic?(scope, ahead)

            ahead.each do |entry|
              reason = standing(entry, name, scope)
              return reason if reason.is_a?(Symbol)

              found << SymbolId.new(owner: entry.name, name: name, side: entry.side) if reason
            end
          end
          found.uniq.freeze
        end

        # The project classes and modules whose chain holds `class_name` on `side`, each as `[owner, entries]`: the
        # entries of that chain ahead of `class_name`'s own.
        def holders(class_name, side, scope)
          scope.discovered_classes.each_key.flat_map do |owner|
            next [] if owner == class_name

            CHAIN_SIDES.fetch(side).filter_map do |chain_side|
              chain = Scope::ResolutionChain.for(scope, owner, chain_side, :methods)
              at = chain.entries.index { |entry| entry.side == side && names?(entry, class_name, scope) }
              at && [owner, chain.entries.first(at)]
            end
          end
        end

        # Whether the instance variable `ivar`, read in an instance `def` of `class_name`, may hold a value whose
        # class the typer does not name: any project method writes it from a value that is no literal (a call
        # included, which the typer types from the static class's `def`: `@cache ||= make`), names it in a literal
        # `instance_variable_set`, or a class whose instances may run the `def` (it, a subclass or includer) writes
        # it itself, or may write any of its instance variables from code the census cannot name. An instance
        # variable of a module's instance is any includer's.
        def ivar_written_below?(class_name, ivar, scope)
          return true if open_includers?(class_name, :instance, scope)

          owners = holders(class_name, :instance, scope).map(&:first)
          scope.discovered_global_write_census.any? do |entry|
            census_writes?(entry, ivar) || (entry[0] == :ivar_set_class && [class_name, *owners].include?(entry[1])) ||
              (owners.include?(entry[1]) && %i[own_write own_write_type].include?(entry[0]) && entry[2] == ivar)
          end
        end

        # Whether a census entry writes `ivar` from a value that is no literal in any class, or names it in a
        # literal `instance_variable_set`.
        def census_writes?(entry, ivar)
          kind, owner, name, value = entry
          (kind == :own_write_type && value == DYNAMIC && [ivar, ANY_IVAR].include?(name)) ||
            (kind == :ivar_set && owner == ivar)
        end

        # Whether the objects that may run the instance side of `class_name` are beyond the tables: it is a project
        # module that is not its own extender (`extend self`, `module_function`, whose module object runs it). A
        # module's instance side runs on whatever includes it, and the tables do not hold every includer: a Rails
        # helper the framework mixes into its views, a concern a test class includes, a module mixed into a gem's
        # class or into `Object`. A class, and a module's singleton side, are not open.
        def open_includers?(class_name, side, scope)
          side == :instance && module?(scope, class_name) && !holds?(scope, class_name, :singleton, class_name)
        end

        def module?(scope, name) = scope.parameter_envelopes_of(name).key?(MODULE_MARK)

        # Whether `owner`'s `chain_side` chain holds the instance side of `name`.
        def holds?(scope, owner, chain_side, name)
          Scope::ResolutionChain.for(scope, owner, chain_side, :methods).entries.any? do |entry|
            entry.side == :instance && names?(entry, name, scope)
          end
        end

        # Whether `entry` is `class_name`'s. The chain holds a class the project does not declare, or declares with
        # no body, as an external entry.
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

        # Whether a project entry of `chain` up to the one at index `stop`, that one included, carries the dynamic
        # mark for its side (`Inference::DefinerCandidates.dynamic?`): a computed `define_method`, `alias_method` or
        # `attr_reader(*names)`, a `class_eval` string or a `send` in its body may define the name there, ahead of
        # the hit or after a `def` the tables hold (`def greet` then `%i[greet].each { define_method(it) { } }`),
        # at a site no table holds.
        def dynamic_through?(chain, stop, scope) = dynamic?(scope, chain.entries.first(stop + 1))

        def dynamic?(scope, entries)
          entries.any? do |entry|
            !entry.external? &&
              Inference::DefinerCandidates.dynamic?(scope.parameter_envelopes_of(entry.name), entry.side)
          end
        end

        # The test `Inference::DefinerCandidates` reads for the `dynamic_surface` taint (`unrecorded_name?`): an
        # entry that removes the name or records it answers for itself. Ahead of the first hit an entry records the
        # name only as a singleton-side copy the walk passes over, so the second test is that one's.
        def macro_named?(scope, entry, name)
          bucket = scope.parameter_envelopes_of(entry.name)
          return false if bucket.key?([REMOVED, name]) || Inference::DefinerCandidates.records?(scope, entry, name)

          bucket[[:instance, name]] == OPAQUE || bucket[[:singleton, name]] == OPAQUE
        end

        private_class_method :census_writes?, :names?, :standing, :dynamic?, :macro_named?, :module?, :holds?
      end
    end
  end
end
