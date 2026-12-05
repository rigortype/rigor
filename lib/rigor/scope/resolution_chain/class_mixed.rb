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
      # concern itself) or by RBS, or puts it on the class it is mixed into ({.installs}): a name a mixin hook
      # defines on its parameter, a module the hook mixes into it, a name a computed definer spells through a literal
      # array iterator, and every name for a hook or computed definer the walk cannot read. A `method_missing` adds no
      # name (it answers only names nothing defines), and an external entry RBS does not know adds none. So
      # `k = Page; k.prepend(Loud)` declines `greet`, which `Loud` defines, on every chain, and no other name.
      #
      # It is not an order mark ({HOOK_MARK_KINDS}): a reader that does not decline keeps the chain's order. The
      # candidate-set read (the declining {ResolutionChain#settle}) and the class-side typing read ({.open?}) narrow
      # it per name.
      module ClassMixed
        KIND = :class_mixed
        # The dependency key a read files ({ResolutionChain#record_beyond}, {.open?}) and
        # `IncrementalSession#mark_affected` fires when the project's set of marked modules may have moved.
        KEY = "<class-mixed>"

        # What {.installs} answers for one entry.
        Installs = Data.define(:names, :every, :mixins)
        NO_INSTALLS = Installs.new(names: Set.new.freeze, every: false, mixins: [].freeze)
        Reading = Struct.new(:names, :mixins, :every, :literal, :computed, :hooks)
        WILDCARD = "*"
        OPEN_MARKS = [DiscoveryIndex::ENVELOPE_OPEN_NAMES_MARK, DiscoveryIndex::ENVELOPE_OPEN_INSTANCE_NAMES_MARK,
                      DiscoveryIndex::ENVELOPE_OPEN_SINGLETON_NAMES_MARK].freeze
        private_constant :NO_INSTALLS, :Reading, :WILDCARD, :OPEN_MARKS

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
        # method and no mixin of its own: `module Consts; X = 1; end`) through its own entries and RBS. `seen` stops a
        # module read twice (listed twice, or mixed in by a hook of a module the read already holds).
        def module_answers?(scope, flavor, owner, name, edges, seen)
          return false if seen.key?(owner)

          seen[owner] = true
          unless resolver_admits?(scope, flavor, owner)
            return entry_answers?(scope, flavor, owner, name, edges, seen) ||
                   rbs_answers?(scope, [owner], owner, name, edges)
          end

          ResolutionChain.for(scope, owner, :instance, flavor).entries.any? do |entry|
            next rbs_answers?(scope, entry.candidates, entry.raw.to_s, name, edges) if entry.external?

            entry_answers?(scope, flavor, entry.name, name, edges, seen)
          end
        end

        def resolver_admits?(scope, flavor, owner) = ResolutionChain.resolver_for(scope, flavor).project_name?(owner)

        # Whether the project entry `owner` defines `name` on a class that mixes it in: by its own records, by a name
        # its mixin hooks or its computed definers put there ({.installs}), or through a module its hooks mix in.
        def entry_answers?(scope, flavor, owner, name, edges, seen)
          return true if records?(scope, owner, name, edges)

          installs = installs(scope, flavor, owner)
          return true if installs.every || installs.names.include?(name.to_s)

          installs.mixins.any? { |mixin| mixin_answers?(scope, flavor, mixin, name, edges, seen) }
        end

        def mixin_answers?(scope, flavor, mixin, name, edges, seen)
          declared = scope.discovered_parameter_envelopes[mixin]&.key?(DiscoveryIndex::ENVELOPE_MODULE_MARK)
          return module_answers?(scope, flavor, mixin, name, edges, seen) if declared

          rbs_answers?(scope, [mixin], mixin, name, edges)
        end

        # What a project entry puts on a class that mixes it in beyond its own methods
        # (`Inference::ScopeIndexer::MixinInstalls`): the names its mixin hooks and its read computed definers spell,
        # whether it may define every name (a hook or a computed definer the walk could not read, or a rewritten or
        # open surface with nothing read from its hooks or computed definers), and the modules its hooks mix in.
        # Memoised per entry in the flavor's bucket.
        def installs(scope, flavor, owner)
          memo = (ResolutionChain.send(:flavor_bucket, scope.discovery, flavor)[:class_mixed_installs] ||= {})
          memo.fetch(owner) { memo[owner] = read_installs(scope, owner, scope.discovered_parameter_envelopes[owner]) }
        end

        # A module macro (`def self.make(n) = define_method(n) { }`) is a computed definer no install spells, so it
        # opens every name whatever else was read; an open surface opens every name only when nothing was read, as each
        # body call that left one and was not read completely already filed `"*"`.
        def read_installs(scope, owner, bucket)
          read = Reading.new(Set.new, [], false, false, false, Set.new)
          bucket&.each_key { |key| read_install(read, key) if key.is_a?(Array) }
          every = read.every || read.computed || (!bucket.nil? && !read.literal && open_surface?(bucket)) ||
                  unread_hook?(scope, owner, read) || extender_hook?(scope, owner)
          return NO_INSTALLS if bucket.nil? && !every

          Installs.new(names: read.names.freeze, every: every, mixins: read.mixins.freeze)
        end

        # Whether `owner` defines a mixin hook on its singleton that the walk did not read
        # (`Loud.define_singleton_method(:included) { … }`).
        def unread_hook?(scope, owner, read)
          DiscoveryIndex::MIXIN_HOOK_NAMES.any? do |hook|
            next false if read.hooks.include?(hook.to_s)

            !scope.singleton_def_for(owner, hook).nil? || scope.discovered_method?(owner, hook, :singleton)
          end
        end

        # Whether `owner` extends a project module whose instance method is a mixin hook (`extend Installer` where
        # `Installer` defines `included`): that hook then runs on every class `owner` is mixed into, unread.
        def extender_hook?(scope, owner)
          (scope.discovered_extends[owner] || []).any? do |raw|
            extender_candidates(owner, raw.to_s).any? do |candidate|
              DiscoveryIndex::MIXIN_HOOK_NAMES.any? { |hook| !scope.user_def_for(candidate, hook).nil? }
            end
          end
        end

        # The names a raw `extend` argument written in `owner` may denote: each enclosing namespace's, then the top's.
        def extender_candidates(owner, raw)
          segments = owner.split("::")
          raw = raw.delete_prefix("::")
          (0...segments.size).map { |depth| [*segments.first(segments.size - depth), raw].join("::") } << raw
        end

        def read_install(read, key)
          case key.first
          when DiscoveryIndex::ENVELOPE_HOOK_INSTALLS_KIND, DiscoveryIndex::ENVELOPE_LITERAL_DEFINES_KIND
            read.literal = true
            add_name(read, key[1])
          when DiscoveryIndex::ENVELOPE_HOOK_MIXIN_KIND
            read.literal = true
            read.mixins << key[1]
          when DiscoveryIndex::ENVELOPE_COMPUTED_DEFINER_KIND then read.computed = true
          when DiscoveryIndex::ENVELOPE_HOOK_READ_KIND then read.hooks << key[1]
          end
        end

        def add_name(read, name)
          name == WILDCARD ? read.every = true : read.names << name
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

        private_class_method :build, :aliased_via?, :rbs_module?, :module_answers?, :resolver_admits?,
                             :entry_answers?, :mixin_answers?, :installs, :read_installs, :read_install, :unread_hook?,
                             :extender_hook?, :extender_candidates,
                             :add_name, :open_surface?, :records?,
                             :rbs_answers?
      end
    end
  end
end
