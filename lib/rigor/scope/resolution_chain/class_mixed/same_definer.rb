# frozen_string_literal: true

module Rigor
  class Scope
    class ResolutionChain
      # Issue #3762 — the same-definer discharge of {ClassMixed}'s mark, kept beside the per-name reads it builds on.
      module ClassMixed
        MODULE = "Module"
        private_constant :MODULE

        module_function

        # Issue #3762 — the same-definer discharge. `definer` is the candidate-set read's first candidate
        # ({Inference::DefinerResolution::Hit}). The mark is discharged for `name` when that candidate is an
        # instance-side entry `D` and `D` is the only entry over every listed module's closure that records the name
        # ({.answerers}), and every closure is inert: nothing in it, and nothing that holds one of its modules as a
        # value, can change at run time which names it defines ({.inert?}). The tables cannot read such a change, so
        # the discharge refuses wherever one may happen. Wherever Ruby puts such a closure, the only answerer it adds
        # is `D`, and the read already answers `D`: an `include` skips a module already in the ancestry, and a
        # `prepend` of one (`include D; …; k.prepend(D)`) puts a second `D` ahead, which answers as the first did. A
        # second answerer declines: Ruby skips a module already in the superclass chain, which can put the other one
        # ahead of `D`. The side test keeps a module's own singleton method (`def self.greet` beside an instance
        # `greet`) from being read as the `D` a prepend to its singleton class puts ahead.
        def same_definer?(scope, chain, mark, name, definer)
          return false if definer.nil? || definer.side != :instance

          name = name.to_sym
          answerers(scope, chain.flavor, mark, name) == [definer.owner]
        end

        # The entries over every listed module's closure that record `name` ({.records?}), in closure order, or
        # `:every` when the closure is not inert: an entry may put every name on the class ({.every_name?}), an entry
        # fails {.inert?}, an external entry is not a module the project declares, or the chain is cut. Memoised per
        # mark and name in the flavor's bucket as a carrying cache: a hit files what the miss filed.
        def answerers(scope, flavor, mark, name)
          memo = (ResolutionChain.send(:flavor_bucket, scope.discovery, flavor)[:class_mixed_answerers] ||= {})
          Analysis::CarryingCache.fetch(memo, [mark, name], "class-mixed answerers") do
            edges = [[:defines, name.to_s]]
            seen = {}
            found = []
            every = module_hooked?(scope, flavor, edges) ||
                    mark.listed.any? { |owner| collect_answerers(scope, flavor, owner, name, edges, seen, found) }
            Relevance.replay(scope, edges.uniq) if Analysis::DependencyRecorder.active?
            every ? :every : found.uniq.freeze
          end
        end

        # Collects the answering entries of `owner`'s closure into `found`; true when the closure is not inert. A
        # module the resolver does not admit (no method and no mixin of its own) has no chain and records nothing.
        def collect_answerers(scope, flavor, owner, name, edges, seen, found)
          return false if seen.key?(owner)

          seen[owner] = true
          unless resolver_admits?(scope, flavor, owner)
            return !inert?(scope, owner) if declared_module?(scope, owner)

            return core_answers?(scope, [owner], name, edges, found)
          end

          chain = ResolutionChain.for(scope, owner, :instance, flavor)
          chain.truncated? || chain.entries.any? do |entry|
            next true unless entry.external? || inert?(scope, entry.name)
            next project_answers_every?(scope, flavor, entry, name, edges, found) unless entry.external?

            declared = entry.candidates.select { |each| declared_module?(scope, each) }
            next core_answers?(scope, entry.candidates, name, edges, found) if declared.empty?

            declared.any? { |each| collect_answerers(scope, flavor, each, name, edges, seen, found) }
          end
        end

        # Issue #3762 — whether the project may run its own code on every mixin: it defines a mixin hook on `Module`'s
        # instance side (`class Module; def prepend_features(base)`), may put any name there ({.every_name?}), or mixes
        # a module into `Module`. Such a hook runs inside any closure's mixin, so the discharge refuses project-wide.
        def module_hooked?(scope, flavor, edges)
          DiscoveryIndex::MIXIN_HOOK_NAMES.any? { |hook| records?(scope, MODULE, hook, edges) } ||
            every_name?(scope, flavor, MODULE) ||
            scope.includes_of(MODULE).any? ||
            scope.parameter_envelopes_of(DiscoveryIndex::ENVELOPE_VALUE_USES).key?(DiscoveryIndex::ENVELOPE_MIXIN_REDEFINED)
        end

        def project_answers_every?(scope, flavor, entry, name, edges, found)
          return true if every_name?(scope, flavor, entry.name)

          found << entry.name if records?(scope, entry.name, name, edges)
          false
        end

        # Issue #3762 — an external entry (or a listed module the project does not declare) read through RBS: true, so
        # not inert, unless every candidate RBS knows is a core or stdlib module (`RbsLoader#core_or_stdlib_class?`)
        # and no trailing part of any candidate is used as a value. A gem or project signature may be incomplete, and
        # a core one is the module Ruby ships. A core module that declares `name` is an answerer (`Comparable#clamp`);
        # one that does not adds no name (`include ::ERB::Util`). Files the same `external:` edge {.rbs_answers?} does.
        def core_answers?(scope, candidates, name, edges, found)
          edges << [:external, candidates.first.split("::").last]
          known = candidates.select { |candidate| Rigor::Reflection.rbs_class_known?(candidate, scope: scope) }
          loader = scope.environment&.rbs_loader
          return true if known.empty? || loader.nil?
          return true unless known.all? { |each| loader.core_or_stdlib_class?(each) && !value_used?(scope, each) }

          known.each do |candidate|
            found << candidate unless Rigor::Reflection.instance_method_definition(candidate, name, scope: scope).nil?
          end
          false
        rescue StandardError
          true
        end

        # Issue #3762 — whether the module `owner` is inert: the project declares it with `module`, no declaration of it
        # carries {DiscoveryIndex::ENVELOPE_NOT_INERT_MARK}, and no trailing part of its name is in the
        # {DiscoveryIndex::ENVELOPE_VALUE_USES} bucket (`Inference::ScopeIndexer::InertModules`). Read through
        # {Scope#parameter_envelopes_of}, which files the `mark:` edge a mark moving in another file fires.
        def inert?(scope, owner)
          bucket = scope.parameter_envelopes_of(owner)
          bucket.key?(DiscoveryIndex::ENVELOPE_MODULE_MARK) && !bucket.key?(DiscoveryIndex::ENVELOPE_NOT_INERT_MARK) &&
            !value_used?(scope, owner)
        end

        def value_used?(scope, owner)
          uses = scope.parameter_envelopes_of(DiscoveryIndex::ENVELOPE_VALUE_USES)
          segments = owner.split("::")
          segments.each_index.any? { |start| uses.key?(segments.drop(start).join("::").to_sym) }
        end

        private_class_method :answerers, :collect_answerers, :module_hooked?, :project_answers_every?, :core_answers?,
                             :inert?, :value_used?
      end
    end
  end
end
