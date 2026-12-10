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
      # concern itself) or by RBS. An entry that may put names on the class it is mixed into beyond its own methods
      # answers every name ({.every_name?}): one with any mixin hook, a module macro or a body call, or a rewritten or
      # open surface (a computed definer or a string eval of its body leaves the `<dynamic>` mark). An
      # external entry is read through the project module it names, if the project declares one, and otherwise
      # through RBS; one RBS does not know either answers every name. A `method_missing` adds no name (it answers only
      # names nothing defines). So `k = Page; k.prepend(Loud)` declines `greet`, which `Loud` defines, on every chain,
      # and no other name while `Loud` has none of those spots.
      #
      # Issue #3762 — a candidate-set read whose first definer is the one entry the listed closures record the name on
      # stands as well ({.same_definer?}).
      #
      # It is not an order mark ({HOOK_MARK_KINDS}): a reader that does not decline keeps the chain's order. The
      # candidate-set read (the declining {ResolutionChain#settle}) and the class-side typing read ({.open?}) narrow
      # it per name.
      module ClassMixed
        KIND = :class_mixed
        # The dependency key a read files ({ResolutionChain#record_beyond}, {.open?}) and
        # `IncrementalSession#mark_affected` fires when the project's set of marked modules may have moved.
        KEY = "<class-mixed>"

        OPEN_MARKS = [DiscoveryIndex::ENVELOPE_OPEN_NAMES_MARK, DiscoveryIndex::ENVELOPE_OPEN_INSTANCE_NAMES_MARK,
                      DiscoveryIndex::ENVELOPE_OPEN_SINGLETON_NAMES_MARK].freeze
        # The entry kinds that say a module may put names on a class that mixes it in beyond its own methods: a module
        # macro, a class-body call or a hook-block body call.
        EVERY_KINDS = [DiscoveryIndex::ENVELOPE_COMPUTED_DEFINER_KIND, DiscoveryIndex::ENVELOPE_BODY_CALL_KIND,
                       DiscoveryIndex::ENVELOPE_HOOK_BODY_CALL_KIND].freeze
        # An `extend ActiveSupport::Concern` module's own DSL statements: a `class_methods` block files
        # its `def`s on `Owner::ClassMethods`, and an `included` / `prepended` block is kept for the includer, so the
        # statement puts no name on the includer by itself.
        CONCERN_DSL_CALLS = %i[class_methods included prepended].freeze
        # The calls in a concern's `included` / `prepended` block that may put a name on the includer ahead of its own
        # `def`s. Any other call there (a callback, a validation, an association or `scope` macro) is read as the
        # engine reads it in a known includer's body: as defining no instance method the includer's own `def` loses to.
        CONCERN_HOOK_DEFINERS = %i[
          define_method alias_method alias_attribute attr_reader attr_writer attr_accessor delegate delegate_missing_to
          class_eval module_eval class_exec module_exec instance_eval instance_exec send public_send __send__ include
          prepend extend define_singleton_method method_missing
        ].to_set.freeze
        CONCERN_KEY = [DiscoveryIndex::ENVELOPE_HOOK_EXTEND_KIND, "ClassMethods", :const_get].freeze
        private_constant :OPEN_MARKS, :EVERY_KINDS, :CONCERN_DSL_CALLS, :CONCERN_HOOK_DEFINERS, :CONCERN_KEY

        module_function

        # A linearisation (`Builder#lin_for`'s `[entries, starts, classes, forks, marks, retro_ok]`) of `root`'s
        # `side` with the {.mark} among its marks: on an instance chain, with the modules mixed into the singleton
        # class of a `root` object alone ({DiscoveryIndex.class_mixed_on_mark}) listed too.
        def marked(lin, scope, bucket, root, side)
          mixed = side == :instance ? rooted_mark(scope, bucket, root) : mark(scope)
          return lin if mixed.nil?

          lin.dup.tap { |copy| copy[4] = (copy[4] | [mixed]).freeze }
        end

        # The {Mark}, one per discovery index, or nil when nothing is listed.
        def mark(scope) = view(scope).first

        # The {.mark} with the modules mixed into a `root` object's singleton class listed beside it.
        def rooted_mark(scope, bucket, root)
          extra = view(scope).last[root]
          return mark(scope) if extra.nil?

          memo = (bucket[:class_mixed_rooted] ||= {})
          memo.fetch(root) do
            listed = ((mark(scope)&.listed || []) | extra).sort.freeze
            memo[root] = Mark.new(node: nil, kind: KIND, listed: listed, multi_file: false)
          end
        end

        # Issue #3831 — `[mark, on]`: the {.build} and {.build_on} of one discovery index, held per index for the run.
        # Both scan the whole envelope table, and a chain reads them on every build. In a flavor bucket they were
        # rebuilt for every chain an audit recomputation builds (it reads a fresh bucket), about four million scans on
        # `rigor check lib`, which doubled the memo-audit job.
        #
        # A hit outside a recomputation is checked against a fresh {.build} and {.build_on} under `RIGOR_MEMO_AUDIT=1`
        # (ADR-129 G2). A recomputation reads the stored pair rather than bypassing it, unlike the other memos: the pair
        # is a function of the frozen index and the run's RBS environment alone, keyed on the index, so the value a
        # recomputation reads is the one every checked hit re-derives. It neither stores nor checks one there.
        def view(scope)
          table = TypingState.current.weak_key_map(VIEW)
          discovery = scope.discovery
          stored = table[discovery]
          if stored.nil?
            return compute_view(scope) if Inference::MemoAudit.enabled? && Inference::MemoAudit.suspended?

            return table[discovery] = Inference::MemoAudit.key_audit("class-mixed view") { compute_view(scope) }
          end

          # In a recomputation `check` answers `stored` unchecked.
          Inference::MemoAudit.check("class-mixed view", stored, :discovery) { compute_view(scope) }
        end

        def compute_view(scope) = [build(scope), build_on(scope)].freeze

        # ADR-129 WD1 — a run-scoped Memo keyed on the discovery index ({.view}).
        VIEW = TypingState.memo(
          :class_mixed_view,
          run_scoped: true, audit: "class-mixed view",
          reason: "a WeakKeyMap keyed on the discovery index; the pair reads only its envelope table and the " \
                  "run's RBS environment"
        )
        private_constant :VIEW

        # `root => modules` for each listed module a `root` object's singleton class mixes in.
        def build_on(scope)
          on = Hash.new { |hash, key| hash[key] = [] }
          scope.discovered_parameter_envelopes.each do |owner, entries|
            next unless entries.key?(DiscoveryIndex::ENVELOPE_CLASS_MIXED_ON_MARK)
            next unless entries.key?(DiscoveryIndex::ENVELOPE_MODULE_MARK) || rbs_module?(scope, owner)

            entries.each_key do |key|
              next unless key.is_a?(Symbol) && key.start_with?(DiscoveryIndex::ENVELOPE_CLASS_MIXED_ON_PREFIX)

              on[key.to_s.delete_prefix(DiscoveryIndex::ENVELOPE_CLASS_MIXED_ON_PREFIX).delete_suffix(">")] << owner
            end
          end
          on.to_h { |root, owners| [root, owners.uniq.freeze] }.freeze
        end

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
        # method and no mixin of its own: `module Consts; X = 1; end`) through its own entries and RBS. `seen` stops a
        # module read twice (listed twice, or reached again as an external entry the project declares).
        def module_answers?(scope, flavor, owner, name, edges, seen)
          return false if seen.key?(owner)

          seen[owner] = true
          unless resolver_admits?(scope, flavor, owner)
            return entry_answers?(scope, flavor, owner, name, edges) ||
                   rbs_answers?(scope, [owner], owner, name, edges)
          end

          ResolutionChain.for(scope, owner, :instance, flavor).entries.any? do |entry|
            next entry_answers?(scope, flavor, entry.name, name, edges) unless entry.external?

            declared = entry.candidates.select { |each| declared_module?(scope, each) }
            next rbs_answers?(scope, entry.candidates, entry.raw.to_s, name, edges, unknown: true) if declared.empty?

            declared.any? { |each| module_answers?(scope, flavor, each, name, edges, seen) }
          end
        end

        def resolver_admits?(scope, flavor, owner) = ResolutionChain.resolver_for(scope, flavor).project_name?(owner)

        # Whether the project entry `owner` defines `name` on a class that mixes it in: by its own records, or because
        # it may put every name there ({.every_name?}).
        def entry_answers?(scope, flavor, owner, name, edges)
          records?(scope, owner, name, edges) || every_name?(scope, flavor, owner)
        end

        def declared_module?(scope, name)
          scope.discovered_parameter_envelopes[name]&.key?(DiscoveryIndex::ENVELOPE_MODULE_MARK) || false
        end

        # Whether a project entry may put every name on a class that mixes it in: a module macro or a body call
        # ({EVERY_KINDS}); a rewritten or open surface, which a computed definer or a string eval of its body leaves;
        # or a mixin hook ({DiscoveryIndex::MIXIN_HOOK_NAMES}) on its singleton, however it is defined (`def
        # self.included`, `def Loud.included`, `define_singleton_method(:included) { … }`, a `def` in a
        # `singleton_class.class_eval` block, or the instance `included` of a module it extends), as the singleton
        # tables answer it or, for a hook defined from outside the module's body, as its own bucket's `[:singleton,
        # hook]` or object-singleton entry records it. Memoised per entry in the flavor's bucket.
        def every_name?(scope, flavor, owner)
          memo = ResolutionChain.class_mixed_every_memo(scope, flavor)
          memo.fetch(owner) { memo[owner] = read_every(scope, owner, scope.discovered_parameter_envelopes[owner]) }
        end

        def read_every(scope, owner, bucket)
          hooked = concern_hook_calls(scope, bucket)
          return true if bucket&.each_key&.any? { |key| every_kind?(key, hooked) }
          return true if !bucket.nil? && open_surface?(bucket)

          DiscoveryIndex::MIXIN_HOOK_NAMES.any? do |hook|
            scope.discovered_method?(owner, hook, :singleton) ||
              (!bucket.nil? && (bucket.key?([:singleton, hook]) ||
                                bucket.key?([DiscoveryIndex::ENVELOPE_OBJECT_SINGLETON_KIND, hook])))
          end
        end

        # For a module that runs `extend ActiveSupport::Concern` (and a project that does not define the
        # concern DSL itself), the names its `included` / `prepended` blocks call; nil for any other module. The walk
        # files such a call as a body call of the module too, so {.every_kind?} reads those as the block's.
        def concern_hook_calls(scope, bucket)
          return nil unless bucket&.key?(CONCERN_KEY) && !project_concern_dsl?(scope)

          bucket.each_key.filter_map do |key|
            key[2] if key.is_a?(Array) && key.first == DiscoveryIndex::ENVELOPE_HOOK_BODY_CALL_KIND
          end.to_set
        end

        # Whether the project defines an `ActiveSupport::Concern` DSL method itself, which may then do anything.
        def project_concern_dsl?(scope)
          CONCERN_DSL_CALLS.any? do |name|
            scope.discovered_method?("ActiveSupport::Concern", name, :instance) ||
              !scope.user_def_for("ActiveSupport::Concern", name).nil?
          end
        end

        # Whether the entry `key` may put every name on an includer; `hooked` is {.concern_hook_calls}.
        def every_kind?(key, hooked)
          return false unless key.is_a?(Array) && EVERY_KINDS.include?(key.first)
          return true if hooked.nil?

          name = key.first == DiscoveryIndex::ENVELOPE_HOOK_BODY_CALL_KIND ? key[2] : key[1]
          case key.first
          when DiscoveryIndex::ENVELOPE_HOOK_BODY_CALL_KIND then CONCERN_HOOK_DEFINERS.include?(name)
          when DiscoveryIndex::ENVELOPE_BODY_CALL_KIND
            !CONCERN_DSL_CALLS.include?(name) && (!hooked.include?(name) || CONCERN_HOOK_DEFINERS.include?(name))
          else true
          end
        end

        def open_surface?(bucket)
          DiscoveryIndex.rewritten_surface?(bucket) || OPEN_MARKS.any? { |mark| bucket.key?(mark) }
        end

        def records?(scope, owner, name, edges)
          edges << [:class, owner] << [:method, "#{owner}##{name}"]
          !scope.user_def_for(owner, name).nil? || !scope.singleton_def_for(owner, name).nil? ||
            scope.discovered_method?(owner, name, :instance) || scope.discovered_method?(owner, name, :singleton) ||
            !scope.discovered_method_visibility(owner, name).nil?
        end

        # Whether RBS declares `name` on a module or class of `candidates` it knows. When it knows none of them (or the
        # read raises), `unknown`: true for an entry of a listed module's chain, which may define any name.
        def rbs_answers?(scope, candidates, raw, name, edges, unknown: false)
          edges << [:external, raw.split("::").last]
          known = candidates.select { |candidate| Rigor::Reflection.rbs_class_known?(candidate, scope: scope) }
          return unknown if known.empty?

          known.any? { |candidate| !Rigor::Reflection.instance_method_definition(candidate, name, scope: scope).nil? }
        rescue StandardError
          unknown
        end

        # The listed modules, beside those a listed or otherwise reached module's hooks mix in ({ClassMixedHooks},
        # #3761).
        def build(scope)
          envelopes = scope.discovered_parameter_envelopes
          seeds = []
          envelopes.each do |owner, entries|
            next unless entries.key?(DiscoveryIndex::ENVELOPE_CLASS_MIXED_MARK) || aliased_via?(envelopes, entries) ||
                        aliased_on?(envelopes, entries)

            seeds << owner
          end
          listable = ->(owner) { listable?(scope, envelopes, owner) }
          listed = seeds.select(&listable) | ClassMixedHooks.listed(envelopes, seeds, listable)
          listed.empty? ? nil : Mark.new(node: nil, kind: KIND, listed: listed.sort!.freeze, multi_file: false)
        end

        def listable?(scope, envelopes, owner)
          envelopes[owner]&.key?(DiscoveryIndex::ENVELOPE_MODULE_MARK) || rbs_module?(scope, owner)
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

        # Whether a module mixed into the singleton class of a `C` object names a `C` a constant write may bind to
        # another class (`K = Page; x = K.new`): its spelling then names no chain, so the module is listed on all.
        def aliased_on?(envelopes, entries)
          return false unless entries.key?(DiscoveryIndex::ENVELOPE_CLASS_MIXED_ON_MARK)

          prefix = DiscoveryIndex::ENVELOPE_CLASS_MIXED_ON_PREFIX
          entries.each_key.any? do |key|
            next false unless key.is_a?(Symbol) && key.start_with?(prefix)

            envelopes[key.to_s.delete_prefix(prefix).delete_suffix(">")]&.key?(DiscoveryIndex::ENVELOPE_CONSTANT_ALIAS_MARK)
          end
        end

        def rbs_module?(scope, owner)
          scope.environment&.rbs_module?(owner) || false
        rescue StandardError
          false
        end

        private_class_method :build, :listable?, :build_on, :rooted_mark, :aliased_via?, :aliased_on?, :rbs_module?,
                             :module_answers?, :resolver_admits?, :entry_answers?, :declared_module?, :every_name?,
                             :read_every, :every_kind?, :concern_hook_calls, :project_concern_dsl?, :open_surface?,
                             :records?, :rbs_answers?
      end
    end
  end
end

require_relative "class_mixed/same_definer"
