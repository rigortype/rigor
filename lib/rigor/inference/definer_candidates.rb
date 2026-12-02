# frozen_string_literal: true

module Rigor
  module Inference
    # ADR-119, amendment 2026-12-02 (A1, A3) — the candidate set of a method name on a chain, as a value. It is
    # built for {DefinerResolution.candidate_set}, the only caller, which supplies the verdict of its own `:site`
    # read (`declined`); nothing here decides `known`.
    #
    # The set is wider than the one {DefinerResolution.resolve} collapses. `resolve` walks from the first entry that
    # answers to the next while the first is possible, and declines where the chain does not stand. A reader that
    # lists needs the entries a decline hides:
    #
    # - where the chain's order is not a fact for the name (an order mark the name does not discharge, or a fork
    #   the read did not settle), every project entry that records the name is a hit;
    # - an entry that also removes the name (`[ENVELOPE_REMOVED_KIND, name]`: a literal `undef`, `remove_method` or
    #   `undef_method`) is asked past, so the next definer joins;
    # - where a mark says the set of mixins is unknown, or an entry defines a mixin hook, the project modules off
    #   the chain that record the name are reported beside the hits, and so are the modules some method body
    #   passes to `extend`.
    #
    # It reads the chain, its marks and the envelope entries, and parses nothing. A `def` that discovery files
    # under no owner (in a `class_eval` or an `included do` block) is not in the set: only a reader that holds the
    # declaring files can name its site (`Reflection.method_definers`).
    module DefinerCandidates
      # One candidate definer on a chain: the `answer` to the question asked, the `owner` entry's name, the `index`
      # of that entry on the chain and its `side` (`:instance` or `:singleton`).
      Hit = Data.define(:answer, :owner, :index, :side)

      # - `hits` — the project entries on the chain that record the name, in chain order.
      # - `unnamed` — the project modules off the chain whose instance side records the name, listed only under
      #   `:set_unknown_mark` or `:hook_on_chain`. Sorted.
      # - `extended` — the project modules carrying the object-extended mark whose instance side records the name
      #   and that are not already a hit. Sorted.
      # - `externals` — `[entry, standing]` for each external entry that may answer ahead of the last hit (anywhere
      #   among the mixins where the order is open). `standing` is `:declares` (RBS knows the entry and declares the
      #   name on it), `:project_declared` (RBS does not know it and the project declares a body-less module or
      #   class of that name, `Entry#declared_name`) or `:unknown`. An entry RBS knows whose declaration lacks the
      #   name is not listed.
      # - `implicit_tail` — whether the walk ran off the chain's end and the implicit `Object` tail may answer.
      # - `known` — whether `DefinerResolution.resolve(…, question: :site)` answers `Known` for the same arguments.
      # - `tainted` — the facts that make `known` insufficient for a reader that edits, in this order:
      #   `:set_unknown_mark`, `:hook_on_chain`, `:removal`, `:object_extension`.
      # - `declined` — why the `:site` read is not `Known`, the first cause in `resolve`'s own order: `:stray_copy`,
      #   `:chain_truncated`, `:external`, `:implicit_object`, `:unsettled_marks`, `:fork`, `:singleton_hook`,
      #   `:possible` (several candidates stand), `:absent` (the read answers `ABSENT`); nil when it is `Known`.
      # - `incomplete` — why the set itself may miss a definer on the chain that no table names: `:stray_copy`,
      #   `:chain_truncated` or `:singleton_hook`, tested against this set's own last hit; nil otherwise. A reader
      #   that lists refuses on it.
      Candidates = Data.define(:hits, :unnamed, :extended, :externals, :implicit_tail, :known, :tainted, :declined,
                               :incomplete) do
        # The names of every project candidate: the hits' owners, then the unnamed and the object-extended modules.
        def owners = (hits.map(&:owner) + unnamed + extended).uniq
      end

      TAINTS = %i[set_unknown_mark hook_on_chain removal object_extension].freeze
      # The causes after which {Scope::ResolutionChain#settle} has stood, so a fork is not in doubt.
      SETTLED_CAUSES = [nil, :possible, :absent, :singleton_hook].freeze
      EMPTY = [].freeze
      private_constant :SETTLED_CAUSES, :EMPTY

      # The walk's working state for one `(chain, name)`.
      Walk = Struct.new(:hits, :stray, :ran_off)
      private_constant :Walk

      module_function

      # Whether a project `entry` records `method_name` on its own side: a `def` the def table holds, or a row of
      # the existence table (an `attr_*`, an alias, a literal `define_method`). A bare `private :foo` is not a
      # definer. It is the `:site` question's predicate.
      def records?(scope, entry, method_name)
        if entry.side == :singleton
          scope.singleton_def_for(entry.name,
                                  method_name) || scope.discovered_method?(entry.name, method_name, :singleton)
        else
          scope.user_def_for(entry.name, method_name) || scope.discovered_method?(entry.name, method_name, :instance)
        end
      end

      # `declined` is the `:site` read's verdict on the same arguments, `implicit` answers whether the implicit
      # tail may define the name, and the block answers whether a hit is a possible definer.
      def build(scope, chain, method_name, from, declined, implicit, &)
        name = method_name.to_sym
        open = order_open?(scope, chain, name, declined)
        walk = walk(scope, chain, name, from, open, &)
        hits = walk.hits
        set_unknown = chain.unnamed_mixin? || !chain.unnamed_prepend_nodes.empty?
        hooked = hook_on_chain?(scope, chain)
        unnamed = set_unknown || hooked ? off_chain_modules(scope, chain, name) : EMPTY
        extended = object_extended(scope, name, hits)
        taints = [set_unknown, hooked, removal?(scope, chain, name, from, hits), !extended.empty?]
        Candidates.new(hits: hits.freeze, unnamed: unnamed, extended: extended,
                       externals: externals(scope, chain, name, from, hits, open),
                       implicit_tail: walk.ran_off && implicit.call, known: declined.nil?,
                       tainted: TAINTS.select.with_index { |_taint, index| taints[index] }.freeze,
                       declined: declined, incomplete: incomplete(scope, chain, name, from, walk, open, declined))
      end

      # Whether the chain's order is not a fact for the name: an order mark the name does not discharge, or a fork
      # the read did not settle. A cause that precedes the settling (`:external`, a cut, a stray copy) leaves a fork
      # unsettled.
      def order_open?(scope, chain, name, declined)
        return true if chain.forks.positive? && !SETTLED_CAUSES.include?(declined)

        chain.order_marks.any? { |mark| !Scope::ResolutionChain::Relevance.discharged?(scope, chain, mark, name) }
      end

      # The hits from `from`: every recording entry where the order is open, else the first and, while the last one
      # found is possible or removes the name, the next. On the singleton side a class entry answering through a
      # copy the extends fold made is skipped (the module that wrote the `def` answers at its own position), and a
      # stray copy is kept and flagged.
      def walk(scope, chain, name, from, open)
        walk = Walk.new([], false, true)
        entries = chain.entries
        (from...entries.size).each do |index|
          entry = entries[index]
          next if entry.external? || !records?(scope, entry, name)

          hit = Hit.new(entry.name, entry.name, index, entry.side)
          kind = chain.side == :singleton ? SingletonHookDecline.copy_kind(scope, chain, name, hit) : nil
          next if kind == :copy

          walk.stray ||= kind == :stray
          walk.hits << hit
          next if open || yield(hit) || removes?(scope, entry.name, name)

          walk.ran_off = false
          break
        end
        walk
      end

      def removes?(scope, owner, name)
        scope.parameter_envelopes_of(owner).key?([Scope::DiscoveryIndex::ENVELOPE_REMOVED_KIND, name])
      end

      # A removal on any project entry from `from` through the last hit: an entry that removes the name without
      # recording it (`undef greet` in a subclass) hides the hit behind it all the same.
      def removal?(scope, chain, name, from, hits)
        return false if hits.empty?

        (from..hits.last.index).any? do |index|
          entry = chain.entries[index]
          !entry.external? && removes?(scope, entry.name, name)
        end
      end

      # Whether an entry of the chain defines a mixin hook: a `hook_def` or `hook_extend_open` envelope entry, or a
      # singleton method named in {Scope::ResolutionChain::Relevance::HOOKS}. A module the chain holds as external
      # that the project declares is read under its declared name. An `:extend_hook` mark says the same of a module
      # the chain's class extends.
      def hook_on_chain?(scope, chain)
        return true if chain.extend_hook_marked?

        chain.entries.any? do |entry|
          owner = entry.external? ? entry.declared_name(scope) : entry.name
          owner && defines_hook?(scope, owner)
        end
      end

      def defines_hook?(scope, owner)
        kinds = [Scope::DiscoveryIndex::ENVELOPE_HOOK_DEF_KIND, Scope::DiscoveryIndex::ENVELOPE_HOOK_EXTEND_OPEN_KIND]
        return true if scope.parameter_envelopes_of(owner).any? do |key, _value|
          key.is_a?(Array) && kinds.include?(key.first)
        end

        Scope::ResolutionChain::Relevance::HOOKS.any? do |hook|
          scope.singleton_def_for(owner, hook) || scope.discovered_method?(owner, hook, :singleton)
        end
      end

      # The project modules that are no instance-side entry of the chain and whose instance side records the name.
      # The answer reads every module's tables, so a recording files the name edge `defines:<name>`.
      def off_chain_modules(scope, chain, name)
        on_chain = chain.entries.filter_map { |entry| entry.name if entry.side == :instance }
        recording_modules(scope, name) { |owner, _bucket| !on_chain.include?(owner) }
      end

      # The modules some method body passes to `extend` (or prepends to an object's singleton class) whose
      # instance side records the name and that are not an instance-side hit already.
      def object_extended(scope, name, hits)
        Analysis::DependencyRecorder.read_name(:mark, "*") if Analysis::DependencyRecorder.active?
        owners = hits.filter_map { |hit| hit.owner if hit.side == :instance }
        recording_modules(scope, name) do |owner, bucket|
          bucket.key?(Scope::DiscoveryIndex::ENVELOPE_OBJECT_EXTENDED_MARK) && !owners.include?(owner)
        end
      end

      # The names carrying the module mark whose instance side records `name` and that the block accepts, sorted.
      def recording_modules(scope, name)
        Analysis::DependencyRecorder.read_name(:defines, name.to_s) if Analysis::DependencyRecorder.active?
        discovery = scope.discovery
        found = discovery.discovered_parameter_envelopes.filter_map do |owner, bucket|
          next unless bucket.key?(Scope::DiscoveryIndex::ENVELOPE_MODULE_MARK) && yield(owner, bucket)

          owner if instance_recorded?(discovery, owner, name)
        end
        found.sort.freeze
      end

      def instance_recorded?(discovery, owner, name)
        return true if discovery.discovered_def_nodes[owner]&.key?(name)

        recorded = discovery.discovered_methods[owner]&.[](name)
        [:instance, Scope::DiscoveryIndex::METHOD_KIND_BOTH].include?(recorded)
      end

      # Each external entry that may answer: ahead of the last hit (every entry when nothing closes the walk), and,
      # where the order is open, any mixin behind it too. A superclass-edge entry behind the last hit stays behind.
      def externals(scope, chain, name, from, hits, open)
        stop = hits.empty? ? chain.entries.size : hits.last.index
        found = []
        (from...chain.entries.size).each do |index|
          entry = chain.entries[index]
          next unless entry.external? && (index < stop || (open && !entry.superclass_edge))

          standing = external_standing(scope, entry, name)
          found << [entry, standing].freeze if standing
        end
        found.freeze
      end

      # Nil for an entry RBS knows whose declaration lacks the name on the side the entry stands for.
      def external_standing(scope, entry, name)
        return nil if Scope::ResolutionChain::Relevance.external_lacks_on?(scope, entry.candidates, entry.side, name)
        return :declares if rbs_known?(scope, entry)

        entry.declared_name(scope) ? :project_declared : :unknown
      end

      def rbs_known?(scope, entry)
        entry.candidates.any? { |candidate| Rigor::Reflection.rbs_class_known?(candidate, scope: scope) }
      rescue StandardError
        false
      end

      # Why the set may miss a definer on the chain. The `:site` read's own cause stands; past it, the tests are
      # asked again of this set's last hit, which can lie behind the read's.
      def incomplete(scope, chain, name, from, walk, open, declined)
        return :stray_copy if walk.stray || declined == :stray_copy
        return :chain_truncated if declined == :chain_truncated || (chain.truncated? && (walk.ran_off || open))
        return nil unless chain.side == :singleton

        last = walk.ran_off ? nil : walk.hits.last
        if declined == :singleton_hook || SingletonHookDecline.decline?(scope, chain, name, from,
                                                                        [last])
          :singleton_hook
        end
      end

      private_class_method :order_open?, :walk, :removes?, :removal?, :hook_on_chain?, :defines_hook?,
                           :off_chain_modules, :object_extended, :recording_modules, :instance_recorded?, :externals,
                           :external_standing, :rbs_known?, :incomplete
    end
  end
end
