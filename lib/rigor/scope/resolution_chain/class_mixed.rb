# frozen_string_literal: true

module Rigor
  class Scope
    class ResolutionChain
      # Issue #3581 — the `:class_mixed` mark every chain carries while some `include` or `prepend` outside a hook mixes
      # a module into a class or module no table names (`Inference::ScopeIndexer::ClassMixinMarks`): a receiver that
      # is no constant and no lexical `self` (`k = Page; k.prepend(Loud)`), or a constant a write binds
      # (`K = Page; K.prepend(Loud)`). The call may have put the module ahead of any chain's own definers, so the mark
      # lists each such module: one the project declares with `module`, or one RBS declares as a module (`Enumerable`).
      # A marked name that is neither (a class, a library constant RBS does not know) is not listed: a class cannot be
      # mixed in, and nothing names what an unknown library module defines.
      #
      # The mark is discharged for a name by {.compute} (which {Relevance.compute} hands it), not by the listed-mark
      # rule: a name stands unless a listed module, or an entry of its own instance chain (a concern's `ClassMethods`
      # too), defines it, by a project record (a `def`, an existence row, a recorded visibility) or by RBS. A hook, a
      # `method_missing` or a dynamic surface in that closure acts on the class the module is mixed into, which a
      # reader of another chain does not see either way, so it widens nothing; an external entry RBS does not know adds
      # no name. So `k = Page; k.prepend(Loud)` declines `greet`, which `Loud` defines, on every chain, and no other
      # name.
      #
      # It is not an order mark ({HOOK_MARK_KINDS}): a reader that does not decline keeps the chain's order. The
      # candidate-set read (the declining {ResolutionChain#settle}) and the class-side typing read ({.open?}) narrow
      # it per name.
      module ClassMixed
        KIND = :class_mixed
        # The dependency key a read files ({ResolutionChain#record_beyond}, {.open?}) and
        # `IncrementalSession#mark_affected` fires when the project's set of marked modules may have moved.
        KEY = "<class-mixed>"
        # One listing per discovery index and flavor: the {Mark} (nil when nothing is listed) and the last segments of
        # the constant receivers whose binding the listing read, each filed as a `constant:` edge.
        Listing = Data.define(:mark, :segments)

        module_function

        # A linearisation (`Builder#lin_for`'s `[entries, starts, classes, forks, marks, retro_ok]`) with the {.mark}
        # among its marks.
        def marked(lin, scope, bucket)
          mixed = listing(scope, bucket).mark
          return lin if mixed.nil?

          lin.dup.tap { |copy| copy[4] = (copy[4] | [mixed]).freeze }
        end

        def listing(scope, bucket) = bucket.fetch(:class_mixed) { bucket[:class_mixed] = build(scope) }

        # Whether the `:class_mixed` mark on `chain` is not discharged for `name`: a reader that walks the chain itself
        # rather than settling it (the class-side typing read, `CallLadder::ProjectSingleton`) asks this. It files the
        # listing's edges ({.file_edges}), whichever way it answers.
        def open?(scope, chain, name)
          if Analysis::DependencyRecorder.active?
            Analysis::DependencyRecorder.file_chain_once(chain, :class_mixed, scope.discovery) { file_edges(scope) }
          end
          mark = chain.class_mixed_mark
          !mark.nil? && !Relevance.discharged?(scope, chain, mark, name)
        end

        # The edges any read of the listing files: {KEY}, and `constant:<segment>` of every constant receiver it read.
        def file_edges(scope)
          Analysis::DependencyRecorder.read_name(:mark, KEY)
          segments = listing(scope, ResolutionChain.send(:flavor_bucket, scope.discovery, :methods)).segments
          segments.each { |segment| Analysis::DependencyRecorder.read_name(:constant, segment) }
        end

        # `[verdict, edges]` for {Relevance}: the verdict is true (discharged) when no listed module's closure defines
        # `name`. The edges are those {Relevance.replay} files: `defines:<name>`, which fires when any module starts
        # or stops defining it (a listed module's first `def` included), and per tested project entry its class edge
        # and the negative method edge `Owner#name`, per tested external the negative class edge on its last segment.
        def compute(scope, flavor, mark, name)
          edges = [[:defines, name.to_s]]
          seen = {}
          answered = mark.listed.any? { |owner| module_answers?(scope, flavor, owner, name, edges, seen) }
          [!answered, edges.uniq.freeze]
        end

        # A module the chain resolver admits is read through its instance chain; one it does not (a module with no
        # method of its own, #2930's shape) through its own records, RBS, and its recorded mixins, each read the same
        # way, so a method one of them gains is seen. `seen` stops a cycle.
        def module_answers?(scope, flavor, owner, name, edges, seen)
          return false if seen.key?(owner) || seen.size > LIMIT

          seen[owner] = true
          owners = [owner]
          owners << "#{owner}::ClassMethods" if scope.discovered_parameter_envelopes[owner]&.key?(CONCERN_KEY)
          resolver = ResolutionChain.resolver_for(scope, flavor)
          owners.any? do |each|
            next closure_answers?(scope, flavor, each, name, edges, seen) if resolver.project_name?(each)

            records?(scope, each, name, edges) || rbs_answers?(scope, [each], each, name, edges) ||
              mixins_answer?(scope, flavor, each, name, edges, seen)
          end
        end

        def closure_answers?(scope, flavor, owner, name, edges, seen)
          ResolutionChain.for(scope, owner, :instance, flavor).entries.any? do |entry|
            next records?(scope, entry.name, name, edges) unless entry.external?

            declared = entry.declared_name(scope)
            next module_answers?(scope, flavor, declared, name, edges, seen) if declared

            rbs_answers?(scope, entry.candidates, entry.raw.to_s, name, edges)
          end
        end

        def mixins_answer?(scope, flavor, owner, name, edges, seen)
          discovery = scope.discovery
          resolver = ResolutionChain.resolver_for(scope, flavor)
          raws = (discovery.discovered_includes[owner] || EMPTY_NAMES) +
                 (discovery.discovered_prepends[owner] || EMPTY_NAMES)
          raws.any? do |raw|
            resolved = resolver.resolve_declared(owner, raw)
            next module_answers?(scope, flavor, resolved, name, edges, seen) if resolved

            rbs_answers?(scope, resolver.candidates(owner, raw), raw.to_s, name, edges)
          end
        end

        def records?(scope, owner, name, edges)
          edges << [:class, owner] << [:method, "#{owner}##{name}"]
          !scope.user_def_for(owner, name).nil? || !scope.singleton_def_for(owner, name).nil? ||
            scope.discovered_method?(owner, name, :instance) || scope.discovered_method?(owner, name, :singleton) ||
            !scope.discovered_method_visibility(owner, name).nil?
        end

        # Whether RBS declares `name` on a module or class of `candidates` it knows; one it does not know adds no name.
        def rbs_answers?(scope, candidates, raw, name, edges)
          edges << [:external, raw.split("::").last]
          candidates.any? do |candidate|
            Rigor::Reflection.rbs_class_known?(candidate, scope: scope) &&
              !Rigor::Reflection.instance_method_definition(candidate, name, scope: scope).nil?
          end
        rescue StandardError
          false
        end

        def build(scope)
          listed = []
          segments = []
          scope.discovered_parameter_envelopes.each do |owner, entries|
            next unless entries.key?(DiscoveryIndex::ENVELOPE_CLASS_MIXED_MARK) || aliased_via?(scope, entries,
                                                                                                segments)
            next unless entries.key?(DiscoveryIndex::ENVELOPE_MODULE_MARK) || rbs_module?(scope, owner)

            listed << owner
          end
          mark = listed.empty? ? nil : Mark.new(node: nil, kind: KIND, listed: listed.sort!.freeze, multi_file: false)
          Listing.new(mark: mark, segments: segments.uniq.freeze)
        end

        # Whether a constant receiver that mixed the module in is a constant some write binds (`K = Page`; such a
        # write is a class source too, so the declaration tables cannot tell it from `class K`). Each receiver read
        # adds its last segment to `segments`.
        def aliased_via?(scope, entries, segments)
          return false unless entries.key?(DiscoveryIndex::ENVELOPE_CLASS_MIXED_VIA_MARK)

          aliased = false
          entries.each_key do |key|
            next unless key.is_a?(Array) && key.first == DiscoveryIndex::ENVELOPE_CLASS_MIXED_VIA_KIND

            via = key[1]
            segments << via.split("::").last
            aliased ||= bound?(scope, via)
          end
          aliased
        end

        def bound?(scope, via)
          scope.bound_constant_names(via).any? { |bound| bound == via || bound.end_with?("::#{via}") }
        end

        def rbs_module?(scope, owner)
          scope.environment&.rbs_module?(owner) || false
        rescue StandardError
          false
        end

        private_class_method :build, :aliased_via?, :bound?, :rbs_module?, :module_answers?, :closure_answers?,
                             :mixins_answer?, :records?, :rbs_answers?
      end
    end
  end
end
