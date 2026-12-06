# frozen_string_literal: true

module Rigor
  class Scope
    class ResolutionChain
      # Issue #3761 — the modules a mixin hook's call on its own parameter mixes in, listed on the `:class_mixed` mark
      # only when the hook may run on a class no table names (`Inference::ScopeIndexer::ClassMixinMarks`).
      #
      # A module is reached when it is listed already ({ClassMixed}'s own reasons), when an `extend` on a receiver no
      # table names takes it ({DiscoveryIndex::ENVELOPE_CLASS_REACHED_MARK}, or `:"<class-reached-via:K>"` with `K` a
      # constant a write may bind to another class), when a hook of it is called by name, or when a reached module's
      # hook mixes it into its own parameter (`<hook-mixes:M>`, `<hook-extends:M>`). A reached module's
      # `<hook-mixes:M>` lists `M` when `M` is a module the project or RBS declares. One
      # {DiscoveryIndex::ENVELOPE_CLASS_REACHED_ANY_MARK} reaches every module.
      #
      # A module carrying a hook mark carries {DiscoveryIndex::ENVELOPE_HOOK_TARGETS_MARK} too, and one carrying a
      # `<class-reached-via:K>` mark {DiscoveryIndex::ENVELOPE_CLASS_REACHED_VIA_MARK}, so the reader scans the entries
      # of those buckets alone.
      #
      # A module whose constant escapes (`Inference::ScopeIndexer::HookEscapes`, `:"<escaped:M>"` in the
      # {DiscoveryIndex::ENVELOPE_HOOK_REACH_BUCKET} bucket, keyed on the name's last segment) is reached too: its
      # value may run a hook anywhere. So is a module an inert mixin puts on a constant some write binds, or on a
      # reached or listed module.
      #
      # So `class Holder; extend T; end` alone reaches nothing, and `T.extend_object`'s `base.prepend(Loud)` lists
      # nothing; while `k = Page; k.extend(T)` reaches `T`, and `T.extended`'s `base.prepend(Loud)` lists `Loud`.
      module ClassMixedHooks
        module_function

        # The modules to list beside `listed`, the owners {ClassMixed} lists for its own reasons. `seeds` are the
        # owners those reasons reach. `listable` answers whether an owner may be listed. Only a module carrying
        # {DiscoveryIndex::ENVELOPE_HOOK_TARGETS_MARK} (a host) has a hook mark to read, so a project with none pays
        # one scan of the envelope table.
        #
        # Reach runs over last segments, the key the walk's marks carry: from the modules reached at the start, an
        # inert mixin `<inert:M@R>` reaches `M` when `R` is reached (S2: `module Z; extend T; end` with `k.prepend(Z)`),
        # and a reached host's hook marks reach their targets.
        def listed(envelopes, seeds, listable)
          hosts = envelopes.select { |_owner, entries| entries.key?(DiscoveryIndex::ENVELOPE_HOOK_TARGETS_MARK) }
          return [] if hosts.empty?

          bucket = envelopes[DiscoveryIndex::ENVELOPE_HOOK_REACH_BUCKET] || {}
          by_last = hosts.keys.group_by { |owner| last_segment(owner) }
          # Every host is reached, so an inert edge reaches nothing more that lists anything.
          if bucket.key?(DiscoveryIndex::ENVELOPE_CLASS_REACHED_ANY_MARK)
            return spread(by_last.transform_values { true }, {}, hosts, by_last, listable)
          end

          inert, fixed = inert_edges(bucket)
          reached = initially_reached(envelopes, bucket, inert, fixed, seeds, by_last)
          spread(reached, inert, hosts, by_last, listable)
        end

        # Spreads `reached` to its closure and answers the hook targets a reached host lists.
        def spread(reached, inert, hosts, by_last, listable)
          queue = reached.keys
          extra = []
          reach = lambda do |name|
            next if reached.key?(name)

            reached[name] = true
            queue << name
          end
          until queue.empty?
            name = queue.shift
            inert[name]&.each(&reach)
            by_last[name]&.each { |host| reach_targets(hosts[host], extra, listable, reach) }
          end
          extra.uniq
        end

        def reach_targets(entries, extra, listable, reach)
          entries.each_key do |key|
            target, mixes = hook_target(key)
            next if target.nil?

            extra << target if mixes && listable.call(target)
            reach.call(last_segment(target))
          end
        end

        # The inert mixins of the {DiscoveryIndex::ENVELOPE_HOOK_REACH_BUCKET} bucket as `{receiver => [module]}`. Only
        # these keys are parsed: the reader runs once per scope, and the bucket holds an escaped or written mark for
        # most constants of a project, so those are looked up by name instead.
        #
        # Answers `[inert, fixed]`: `fixed` holds the mixins onto the class whose body writes them
        # (`:"<inert:class:M@R>"`), which only a write of `R` makes reach `M`; a class's escape spreads nothing.
        def inert_edges(bucket)
          index = DiscoveryIndex
          inert = {}
          fixed = {}
          bucket.each_key do |key|
            next unless key.is_a?(Symbol) && key.start_with?(index::ENVELOPE_INERT_PREFIX)

            prefix, edges = if key.start_with?(index::ENVELOPE_INERT_CLASS_PREFIX)
                              [index::ENVELOPE_INERT_CLASS_PREFIX, fixed]
                            else
                              [index::ENVELOPE_INERT_PREFIX, inert]
                            end
            name, receiver = key.to_s.delete_prefix(prefix).delete_suffix(">").split("@", 2)
            (edges[receiver] ||= []) << name
          end
          [inert, fixed]
        end

        # `{last segment => true}` for what is reached at the start: each seed, each owner reached directly, each host
        # or inert receiver whose constant escapes, and each module an inert mixin puts on a written constant (S1:
        # `K = pick; K.extend(T)`), or anywhere when a `const_set` writes a computed name. An escaped name that is
        # neither a host nor an inert receiver reaches nothing, so it is not looked up.
        def initially_reached(envelopes, bucket, inert, fixed, seeds, by_last)
          reached = {}
          seeds.each { |owner| reached[last_segment(owner)] = true }
          (by_last.keys | inert.keys).each do |name|
            reached[name] = true if bucket.key?(DiscoveryIndex.escaped_mark(name))
          end
          written_any = bucket.key?(DiscoveryIndex::ENVELOPE_WRITTEN_ANY_MARK)
          [inert, fixed].each do |edges|
            edges.each do |receiver, names|
              next unless written_any || bucket.key?(DiscoveryIndex.written_mark(receiver))

              names.each { |name| reached[name] = true }
            end
          end
          envelopes.each do |owner, entries|
            reached[last_segment(owner)] = true if directly_reached?(envelopes, entries)
          end
          reached
        end

        def last_segment(name) = name.split("::").last

        def directly_reached?(envelopes, entries)
          index = DiscoveryIndex
          return true if entries.key?(index::ENVELOPE_CLASS_REACHED_MARK)
          return false unless entries.key?(index::ENVELOPE_CLASS_REACHED_VIA_MARK)

          prefix = index::ENVELOPE_CLASS_REACHED_VIA_PREFIX
          entries.each_key do |key|
            next unless key.is_a?(Symbol) && key.start_with?(prefix)
            if envelopes[key.to_s.delete_prefix(prefix).delete_suffix(">")]&.key?(index::ENVELOPE_CONSTANT_ALIAS_MARK)
              return true
            end
          end
          false
        end

        # `[module, mixes]` for a `<hook-mixes:M>` (`mixes` true) or `<hook-extends:M>` key, else nil.
        def hook_target(key)
          return nil unless key.is_a?(Symbol)

          mixes = DiscoveryIndex::ENVELOPE_HOOK_MIXES_PREFIX
          extends = DiscoveryIndex::ENVELOPE_HOOK_EXTENDS_PREFIX
          return [key.to_s.delete_prefix(mixes).delete_suffix(">"), true] if key.start_with?(mixes)

          [key.to_s.delete_prefix(extends).delete_suffix(">"), false] if key.start_with?(extends)
        end

        private_class_method :initially_reached, :directly_reached?, :hook_target, :last_segment, :spread,
                             :reach_targets, :inert_edges
      end
    end
  end
end
