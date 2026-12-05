# frozen_string_literal: true

module Rigor
  class Scope
    class ResolutionChain
      # Issue #3581 — the `:class_mixed` mark every chain carries while some `include` or `prepend` outside a hook mixes
      # a module into a class or module no table names (`Inference::ScopeIndexer::ClassMixinMarks`): a receiver that
      # is no constant and no lexical `self` (`k = Page; k.prepend(Loud)`), or a constant a write may bind to another
      # class (`K = Page; K.prepend(Loud)`). The call may have put the module ahead of any chain's own definers, so the
      # mark lists each such module: one the project declares with `module`, or one RBS declares as a module
      # (`Enumerable`). A marked name that is neither (a class, a library constant RBS does not know) is not listed: a
      # class cannot be mixed in, and nothing names what an unknown library module defines.
      #
      # The mark is discharged for a name by {.compute} (which {Relevance.compute} hands it), not by the listed-mark
      # rule: a name stands unless a listed module, or an entry of its own instance chain, defines it by a project
      # record (a `def`, an existence row, a recorded visibility; a concern's `class_methods` block is recorded on the
      # concern itself) or by RBS. A hook, a `method_missing` or a dynamic surface in that closure acts on the class
      # the module is mixed into, which a reader of another chain does not see either way, so it widens nothing; an
      # external entry RBS does not know adds no name. So `k = Page; k.prepend(Loud)` declines `greet`, which `Loud`
      # defines, on every chain, and no other name.
      #
      # It is not an order mark ({HOOK_MARK_KINDS}): a reader that does not decline keeps the chain's order. The
      # candidate-set read (the declining {ResolutionChain#settle}) and the class-side typing read ({.open?}) narrow
      # it per name.
      module ClassMixed
        KIND = :class_mixed
        # The dependency key a read files ({ResolutionChain#record_beyond}, {.open?}) and
        # `IncrementalSession#mark_affected` fires when the project's set of marked modules may have moved.
        KEY = "<class-mixed>"

        module_function

        # A linearisation (`Builder#lin_for`'s `[entries, starts, classes, forks, marks, retro_ok]`) with the {.mark}
        # among its marks.
        def marked(lin, scope, bucket)
          mixed = mark(scope, bucket)
          return lin if mixed.nil?

          lin.dup.tap { |copy| copy[4] = (copy[4] | [mixed]).freeze }
        end

        # The {Mark}, one per discovery index and flavor, or nil when nothing is listed.
        def mark(scope, bucket) = bucket.fetch(:class_mixed) { bucket[:class_mixed] = build(scope) }

        # Whether the `:class_mixed` mark on `chain` is not discharged for `name`: a reader that walks the chain itself
        # rather than settling it (the class-side typing read, `CallLadder::ProjectSingleton`) asks this. It files the
        # {KEY}, whichever way it answers.
        def open?(scope, chain, name)
          if Analysis::DependencyRecorder.active?
            Analysis::DependencyRecorder.file_chain_once(chain, :class_mixed, scope.discovery) do
              Analysis::DependencyRecorder.read_name(:mark, KEY)
            end
          end
          mark = chain.class_mixed_mark
          !mark.nil? && !Relevance.discharged?(scope, chain, mark, name)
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
        # method and no mixin of its own: `module Consts; X = 1; end`) through its own records and RBS. `seen` stops a
        # module listed twice from being read twice.
        def module_answers?(scope, flavor, owner, name, edges, seen)
          return false if seen.key?(owner)

          seen[owner] = true
          return closure_answers?(scope, flavor, owner, name, edges) if resolver_admits?(scope, flavor, owner)

          records?(scope, owner, name, edges) || rbs_answers?(scope, [owner], owner, name, edges)
        end

        def resolver_admits?(scope, flavor, owner) = ResolutionChain.resolver_for(scope, flavor).project_name?(owner)

        def closure_answers?(scope, flavor, owner, name, edges)
          ResolutionChain.for(scope, owner, :instance, flavor).entries.any? do |entry|
            next rbs_answers?(scope, entry.candidates, entry.raw.to_s, name, edges) if entry.external?

            records?(scope, entry.name, name, edges)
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
          envelopes = scope.discovered_parameter_envelopes
          listed = []
          envelopes.each do |owner, entries|
            next unless entries.key?(DiscoveryIndex::ENVELOPE_CLASS_MIXED_MARK) || aliased_via?(envelopes, entries)
            next unless entries.key?(DiscoveryIndex::ENVELOPE_MODULE_MARK) || rbs_module?(scope, owner)

            listed << owner
          end
          listed.empty? ? nil : Mark.new(node: nil, kind: KIND, listed: listed.sort!.freeze, multi_file: false)
        end

        # Whether a constant receiver that mixed the module in is a constant a write may bind to another class
        # (`K = Page`, {DiscoveryIndex::ENVELOPE_CONSTANT_ALIAS_MARK}).
        def aliased_via?(envelopes, entries)
          return false unless entries.key?(DiscoveryIndex::ENVELOPE_CLASS_MIXED_VIA_MARK)

          entries.each_key.any? do |key|
            key.is_a?(Array) && key.first == DiscoveryIndex::ENVELOPE_CLASS_MIXED_VIA_KIND &&
              envelopes[key[1]]&.key?(DiscoveryIndex::ENVELOPE_CONSTANT_ALIAS_MARK)
          end
        end

        def rbs_module?(scope, owner)
          scope.environment&.rbs_module?(owner) || false
        rescue StandardError
          false
        end

        private_class_method :build, :aliased_via?, :rbs_module?, :module_answers?, :closure_answers?,
                             :resolver_admits?, :records?, :rbs_answers?
      end
    end
  end
end
