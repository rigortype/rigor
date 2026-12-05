# frozen_string_literal: true

require_relative "object_extensions"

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
    #   passes to `extend`, with the modules those include or prepend.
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
      # - `extended` — the project modules that carry the object-extended mark, or that such a module includes or
      #   prepends, whose instance side records the name and that are not already an instance-side hit. Sorted.
      # - `externals` — `[entry, standing]` for each external entry that may answer ahead of the last hit (anywhere
      #   among the mixins where the order is open). `standing` is `:declares` (RBS knows the entry and declares the
      #   name on it), `:project_declared` (RBS does not know it and the project declares a body-less module or
      #   class of that name, `Entry#declared_name`) or `:unknown`. An entry RBS knows whose declaration lacks the
      #   name is not listed.
      # - `implicit_tail` — whether the walk ran off the chain's end and the implicit `Object` tail may answer.
      # - `known` — whether `DefinerResolution.resolve(…, question: :site)` answers `Known` for the same arguments.
      # - `tainted` — the facts that make `known` insufficient for a reader that edits, in this order:
      #   `:set_unknown_mark`, `:hook_on_chain`, `:removal`, `:object_extension`, `:dynamic_surface`.
      # - `declined` — why the `:site` read is not `Known`, the first cause in `resolve`'s own order: `:stray_copy`,
      #   `:chain_truncated`, `:external`, `:implicit_object`, `:unsettled_marks`, `:fork`, `:singleton_hook`,
      #   `:possible` (several candidates stand), `:absent` (the read answers `ABSENT`); nil when it is `Known`.
      # - `incomplete` — why the set itself may miss a definer on the chain that no table names: `:stray_copy`,
      #   `:chain_truncated` or `:singleton_hook`, tested against this set's own last hit; nil otherwise. A reader
      #   that lists refuses on it.
      Candidates = Data.define(:hits, :unnamed, :extended, :externals, :implicit_tail, :known, :tainted, :declined,
                               :incomplete)

      TAINTS = %i[set_unknown_mark hook_on_chain removal object_extension dynamic_surface].freeze
      EMPTY = [].freeze
      private_constant :EMPTY

      # The walk's working state for one `(chain, name)`.
      Walk = Struct.new(:hits, :stray, :ran_off)
      private_constant :Walk

      module_function

      # Whether a project `entry` records `method_name` on its own side: a `def` the def table holds, or a row of
      # the existence table (an `attr_*`, an alias, a literal `define_method`). A bare `private :foo` is not a
      # definer. It is the `:site` question's predicate.
      def records?(scope, entry, method_name)
        owner = entry.name
        if entry.side == :singleton
          scope.singleton_def_for(owner, method_name) || scope.discovered_method?(owner, method_name, :singleton)
        else
          scope.user_def_for(owner, method_name) || scope.discovered_method?(owner, method_name, :instance)
        end
      end

      # `declined` is the `:site` read's verdict on the same arguments and `open` whether the chain's order is not
      # a fact for the name (both are {DefinerResolution}'s to decide: they read `settle`'s inputs). `implicit`
      # answers whether the implicit tail may define the name, and the block whether a hit is a possible definer.
      def build(scope, chain, method_name, declined, open, implicit, &)
        name = method_name.to_sym
        walk = walk(scope, chain, name, open, &)
        hits = walk.hits
        open_set = [chain.unnamed_mixin?, hook_on_chain?(scope, chain)]
        unnamed = open_set.any? ? off_chain_modules(scope, chain, name) : EMPTY
        extended, opaque = object_extended(scope, name, hits)
        taints = open_set + surface_taints(scope, chain, name, walk, opaque || !extended.empty?)
        Candidates.new(hits: hits.freeze, unnamed: unnamed, extended: extended,
                       externals: externals(scope, chain, name, hits, open),
                       implicit_tail: walk.ran_off && implicit.call, known: declined.nil?,
                       tainted: TAINTS.select.with_index { |_taint, index| taints[index] }.freeze,
                       declined: declined, incomplete: incomplete(scope, chain, name, walk, open))
      end

      # `[:removal, :object_extension, :dynamic_surface]`, each true or false.
      #
      # The removal is read on the project entries from the chain's head through the last hit (the chain's end
      # when the walk ran off it): an entry in that span that removes the name without recording it (`undef greet`
      # in a subclass) changes what Ruby finds; one behind the last hit does not. So is a name an entry of that
      # span files an opaque envelope for and does not record ({.unrecorded_name?}).
      #
      # The dynamic surface is read on every entry, wherever it sits: a body that rewrites its method table under
      # no literal name can define the entry's own mixin hook (`class_eval "def self.inherited(k) = k.prepend(M)"`),
      # which places a module ahead of any hit.
      def surface_taints(scope, chain, name, walk, object_extension)
        reach = walk.ran_off ? chain.entries.size - 1 : walk.hits.last.index
        near = (0..reach).filter_map do |index|
          entry = chain.entries[index]
          [scope.parameter_envelopes_of(entry.name), entry] unless entry.external?
        end
        dynamic = near.any? { |bucket, entry| unrecorded_name?(scope, bucket, entry, name) } ||
                  dynamic_chain?(scope, chain) || foreign_dynamic?(scope)
        [near.any? { |bucket, _entry| removes?(bucket, name) }, object_extension, dynamic]
      end

      # Whether the entry's body names the method in a call the tables cannot read as a definer: a class macro
      # with a literal name (`delegate :greet`, `mk :greet`) files an opaque envelope for the name on both sides
      # and no `def` or existence row. An entry that records the name answers for itself.
      # Every macro spelling probed files the name on both sides; the two keys are read because either alone
      # would say the same.
      def unrecorded_name?(scope, bucket, entry, name)
        opaque = Source::ParameterEnvelope::OPAQUE
        return false if removes?(bucket, name) || records?(scope, entry, name)

        bucket[[:instance, name]] == opaque || bucket[[:singleton, name]] == opaque
      end

      # Whether an entry of the chain has a dynamic surface ({.dynamic?}); an external entry the project declares
      # is read under its declared name (a class whose body is one `class_eval` records nothing else). For an
      # instance-side read the class object's own chain is read too: a class macro of a superclass or of an
      # extended module that removes or defines under no literal name (`strip!`) leaves its mark there.
      def dynamic_chain?(scope, chain)
        chains = [chain, Scope::ResolutionChain.for(scope, chain.root, :singleton, :methods)]
        chains.any? do |each|
          each.entries.any? do |entry|
            owner = entry.external? ? entry.declared_name(scope) : entry.name
            owner && dynamic?(scope.parameter_envelopes_of(owner), entry.side)
          end
        end
      end

      # Whether the dynamic mark sits on a name that is no project class or module: a constant bound to a class
      # (`K = C; K.remove_method(:greet)`) or to an object (`X.extend(M)` at the top level). No table says which
      # class such a constant stands for, so it taints every read.
      def foreign_dynamic?(scope)
        scope.discovered_parameter_envelopes.any? do |owner, bucket|
          bucket.key?(Scope::DiscoveryIndex::ENVELOPE_DYNAMIC_MARK) && foreign_owner?(scope, owner)
        end
      end

      # A bucket owner that is a constant the project writes (the constant census holds it, exactly or under a
      # `*::` wildcard) and no class or module it declares: `K = C`, `X = C.new`. A gem's constant the project
      # only calls (`Paperclip::Attachment.send(…)`) and the synthetic owners (a `class_methods do` block's module,
      # an anonymous class) are not written, and stand for themselves. The wildcard arm follows
      # `Entry#constant_written?`; no fixture produces a wildcard for a marked owner, so it is untested.
      def foreign_owner?(scope, owner)
        return false if scope.discovered_classes.key?(owner)

        scope.bound_constant_names(owner).any? { |written| written == owner || written.start_with?("*::") }
      end

      # The hits: every recording entry where the order is open, else the first and, while the last one
      # found is possible or removes the name, the next. The walk has run off the chain when no hit is certain (none
      # at all, or each possible or removing the name): Ruby may then find nothing on the chain. On the singleton side
      # a class entry answering through a copy the extends fold made is skipped (the module that wrote the `def`
      # answers at its own position), and a stray copy is kept and flagged.
      def walk(scope, chain, name, open)
        walk = Walk.new([], false, true)
        entries = chain.entries
        entries.each_with_index do |entry, index|
          next if entry.external? || !records?(scope, entry, name)

          hit = Hit.new(entry.name, entry.name, index, entry.side)
          kind = chain.side == :singleton ? SingletonHookDecline.copy_kind(scope, chain, name, hit) : nil
          next if kind == :copy

          walk.stray ||= kind == :stray
          walk.hits << hit
          next if yield(hit) || removes?(scope.parameter_envelopes_of(entry.name), name)

          walk.ran_off = false
          break unless open
        end
        walk
      end

      def removes?(bucket, name) = bucket.key?([Scope::DiscoveryIndex::ENVELOPE_REMOVED_KIND, name])

      # Whether the class body rewrites its method table in a way no table names: the dynamic mark (`class_eval`, a
      # computed `define_method` or `alias_method`, `send`, a removal whose name is not a literal or whose receiver
      # is the constant, written anywhere in the project) or an open-names mark for the entry's side
      # (`attr_reader(*NAMES)`, `%i[a b].each { define_method(it) }`). Such an entry may define or remove any name.
      def dynamic?(bucket, side)
        index = Scope::DiscoveryIndex
        return true if bucket.key?(index::ENVELOPE_DYNAMIC_MARK) || bucket.key?(index::ENVELOPE_OPEN_NAMES_MARK)

        sided = side == :singleton ? :ENVELOPE_OPEN_SINGLETON_NAMES_MARK : :ENVELOPE_OPEN_INSTANCE_NAMES_MARK
        bucket.key?(index.const_get(sided))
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

      # The three signs overlap: on every spelling probed (`def self.included`, `class << self; def included`,
      # `define_singleton_method(:included)`, a singleton `alias`), a `hook_def` entry or a singleton `def` comes
      # with the existence row, and only `hook_extend_open` and the existence row decide a verdict alone. All are
      # kept, since a hook missed is a taint missed.
      def defines_hook?(scope, owner)
        index = Scope::DiscoveryIndex
        kinds = [index::ENVELOPE_HOOK_DEF_KIND, index::ENVELOPE_HOOK_EXTEND_OPEN_KIND]
        bucket = scope.parameter_envelopes_of(owner)
        return true if bucket.any? { |key, _value| key.is_a?(Array) && kinds.include?(key.first) }

        Scope::ResolutionChain::Relevance::HOOKS.any? do |hook|
          bucket.key?([index::ENVELOPE_OBJECT_SINGLETON_KIND, hook]) ||
            scope.singleton_def_for(owner, hook) || scope.discovered_method?(owner, hook, :singleton)
        end
      end

      # The project modules that are no instance-side entry of the chain and whose instance side records the name.
      # The answer reads every module's tables, so a recording files the name edge `defines:<name>`.
      def off_chain_modules(scope, chain, name)
        on_chain = chain.entries.filter_map { |entry| entry.name if entry.side == :instance }
        recording_modules(scope, name) { |owner| !on_chain.include?(owner) }
      end

      # `[modules, opaque]`: the modules an object may carry ahead of its class, because some method body passes
      # the module to `extend` (or prepends it to an object's singleton class), or because such a module includes
      # or prepends it, whose instance side records the name and that are not an instance-side hit already; and
      # whether an extended object may answer from outside those modules' tables: a marked module's own chain is
      # cut, holds an entry outside the project that may answer the name, or holds an entry with a dynamic surface
      # or a mixin hook (`def self.extended(o) = wire(o)`), or a constant that is no class answers the name on its
      # singleton ({.foreign_singleton?}).
      #
      # Issue #3567 — a marked name the constant census binds, or one of its namespaces, may be any module (`L = Loud;
      # obj.extend(L)`), and so may an argument that names no constant (`obj.extend(Loud.dup)`): the extension is
      # opaque for every name ({ObjectExtensions.undeclared?}). A constant path the project neither declares nor writes
      # is a library's module, which adds nothing the project defines; one RBS knows is read through its chain.
      def object_extended(scope, name, hits)
        Analysis::DependencyRecorder.read_name(:mark, "*") if Analysis::DependencyRecorder.active?
        reached = {}
        opaque = foreign_singleton?(scope, name)
        marked = object_extended_buckets(scope)
        marked.each_key do |owner|
          opaque ||= ObjectExtensions.undeclared?(scope, owner)
          chain = Scope::ResolutionChain.for(scope, owner, :instance, :methods)
          chain.entries.each { |entry| reached[entry.name] = true unless entry.external? }
          opaque ||= opaque_chain?(scope, chain, name)
        end
        owners = hits.filter_map { |hit| hit.owner if hit.side == :instance }
        [recording_modules(scope, name) { |owner| reached.key?(owner) && !owners.include?(owner) }, opaque]
      end

      # Issue #3567 — whether some object extension may be any module ({.object_extended}): the one test both the
      # candidate set and the references ledger's open includer set (`References::ReverseAncestry`) read.
      def extension_of_any_module?(scope)
        marked = object_extended_buckets(scope)
        marked.each_key.any? { |owner| ObjectExtensions.undeclared?(scope, owner) }
      end

      def object_extended_buckets(scope)
        scope.discovered_parameter_envelopes.select do |_owner, bucket|
          bucket.key?(Scope::DiscoveryIndex::ENVELOPE_OBJECT_EXTENDED_MARK)
        end
      end

      # Whether an object-extended module's chain may answer the name from outside its modules' tables.
      def opaque_chain?(scope, chain, name)
        return true if chain.truncated?

        chain.entries.any? do |entry|
          next !external_standing(scope, entry, name).nil? if entry.external?

          dynamic?(scope.parameter_envelopes_of(entry.name), :instance) || defines_hook?(scope, entry.name)
        end
      end

      # Whether a constant that is no project class or module has a singleton method of the name: an object
      # extended at the top level or in a class body (`X = C.new; X.extend(L)`, where the extends fold copies
      # `L`'s methods onto `X`), or `class << X; def greet`. Either leaves an existence row. The object's class is
      # in no table, so it taints the name for every class.
      def foreign_singleton?(scope, name)
        scope.discovered_parameter_envelopes.any? do |owner, _bucket|
          foreign_owner?(scope, owner) && scope.discovered_method?(owner, name, :singleton)
        end
      end

      # The names carrying the module mark whose instance side records `name` and that the block accepts, sorted.
      def recording_modules(scope, name)
        Analysis::DependencyRecorder.read_name(:defines, name.to_s) if Analysis::DependencyRecorder.active?
        found = scope.discovered_parameter_envelopes.filter_map do |owner, bucket|
          next unless bucket.key?(Scope::DiscoveryIndex::ENVELOPE_MODULE_MARK) && yield(owner)

          owner if scope.user_def_for(owner, name) || scope.discovered_method?(owner, name, :instance)
        end
        found.sort.freeze
      end

      # Each external entry that may answer: ahead of the last hit (every entry when nothing closes the walk), and,
      # where the order is open, any mixin behind it too. A superclass-edge entry behind the last hit stays behind.
      def externals(scope, chain, name, hits, open)
        stop = hits.empty? ? chain.entries.size : hits.last.index
        found = []
        chain.entries.each_with_index do |entry, index|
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

      # The rescue mirrors `SingletonHookDecline`'s read of the same loader: an RBS environment that fails to build
      # reads as "RBS does not know it", which leaves the entry `:project_declared` or `:unknown`, never dropped.
      def rbs_known?(scope, entry)
        entry.candidates.any? { |candidate| Rigor::Reflection.rbs_class_known?(candidate, scope: scope) }
      rescue StandardError
        false
      end

      # Why the set may miss a definer on the chain: the `:site` read's three tests, asked of this set's own walk
      # and last hit, which reach at least as far as the read's.
      def incomplete(scope, chain, name, walk, open)
        return :stray_copy if walk.stray
        return :chain_truncated if chain.truncated? && (walk.ran_off || open)
        return nil unless chain.side == :singleton

        last = walk.ran_off ? nil : walk.hits.last
        SingletonHookDecline.decline?(scope, chain, name, 0, [last]) ? :singleton_hook : nil
      end

      private_class_method :walk, :removes?, :dynamic?, :surface_taints, :unrecorded_name?, :dynamic_chain?,
                           :foreign_dynamic?, :foreign_owner?, :foreign_singleton?, :opaque_chain?,
                           :hook_on_chain?, :defines_hook?, :off_chain_modules, :object_extended,
                           :object_extended_buckets, :recording_modules,
                           :externals, :external_standing, :rbs_known?, :incomplete
    end
  end
end
