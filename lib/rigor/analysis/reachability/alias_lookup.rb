# frozen_string_literal: true

module Rigor
  module Analysis
    module Reachability
      # How {Graph} reads a constant written through a constant alias, `E = Exporters` (#4071, #4074): the
      # {Scan::ConstantAlias} table, looked up as Ruby looks a constant up, for a `const_get` receiver and for
      # an ordinary written reference alike.
      module AliasLookup
        private

        # A `const_get` on a receiver written through a constant alias (`E = Exporters; E.const_get(k)`) is a
        # `const_get` on what the alias names (#4071): the site is read once per declaration the alias can name,
        # with `within` the declaration written rooted. A leading alias segment is followed as well
        # (`E::Sub.const_get(k)` on `Exporters::Sub`). A receiver no alias names, or one a declaration nearer in
        # the lookup names ({#nearest_alias}), is left alone. An alias whose value the walk cannot resolve keeps
        # the site as written beside the rest, so that reading is never lost.
        def dealiased(use)
          return [use] if use.within.nil? || @aliases.empty?

          targets = alias_targets(use.within, Set.new)
          return [use] if targets.nil?

          known = targets.compact.uniq.map do |fqn|
            use.with(within: use.within.with(as_written: fqn, nesting: [].freeze, rooted: true))
          end
          targets.include?(nil) ? [use, *known] : known
        end

        # The names `ref` spells through an alias, longest aliased head first, with nil for an alias value that
        # does not resolve; nil when no alias is involved. An alias of an alias is followed; a cycle is a value
        # that does not resolve.
        def alias_targets(ref, seen)
          segments = ref.as_written.split("::")
          local = @shadows[ref.path]
          segments.length.downto(1) do |count|
            rest = segments.drop(count)
            head = ref.with(as_written: segments.first(count).join("::"))
            scopes = count == 1 ? nearest_alias(head, rest, local) : qualified_alias(head, rest, local)
            next if scopes.nil?

            return scopes.flat_map do |scope|
              next [nil] if scope.nil? || !seen.add?(scope)

              @aliases.fetch(scope).flat_map do |write|
                alias_value(write.target, seen).map { |fqn| fqn && [fqn, *rest].join("::") }
              end
            end
          end
          nil
        end

        # The aliases `head` names, looked up as Ruby looks a constant up: each enclosing scope innermost first
        # ({#written_scopes}), then the innermost scope's ancestors, then the top level. A declaration met first
        # (of `head`, or of the whole written path under that scope) is the answer instead, and nil is returned.
        # A nil among the aliases is a declaration read beside them ({#ancestor_holders}).
        #
        # A holder reached only through `extend` (#4075) is never the answer on its own: Ruby's lookup does not
        # search it, but a `class << self` body does, so it is read beside the top level's answer.
        def nearest_alias(head, rest, local)
          scopes = written_scopes(head)
          scopes.each_with_index do |scope, index|
            if index == scopes.length - 1
              held, beside = ancestor_holders(head, rest, local)
              # Only declarations: the receiver is read as written.
              return only_declarations(held + beside) unless held.empty?
              return only_declarations(top_holder(scope, rest, local) + beside) unless beside.empty?
            end
            return nil if declared?(scope, nil, local) || declared_under?(scope, rest, local)
            return [scope] if @aliases.key?(scope)
          end
          nil
        end

        # The aliases a multi-segment `head` (`A::B`) names. Ruby resolves `A` first, by the whole lookup, and
        # reads `B` from what it names, so the alias is looked up under each declaration `A` resolves to as a
        # whole. A resolution holding a declaration of `B` (or of the whole written path), or holding nothing,
        # is read beside the aliases as nil. A head whose first segment names no declaration names no alias.
        def qualified_alias(head, rest, local)
          first, *tail = head.as_written.split("::")
          owners = resolutions(head.with(as_written: first)).select do |fqn|
            fqn == first || fqn.end_with?("::#{first}")
          end
          holders = owners.map do |owner|
            scope = [owner, *tail].join("::")
            scope if @aliases.key?(scope) && !declared?(scope, nil, local) && !declared_under?(scope, rest, local)
          end
          only_declarations(holders)
        end

        def only_declarations(holders) = holders.compact.empty? ? nil : holders.uniq

        # What the top level holds for `scope`: nil for a declaration, its alias, or nothing.
        def top_holder(scope, rest, local)
          if declared?(scope, nil, local) || declared_under?(scope, rest, local) then [nil]
          elsif @aliases.key?(scope) then [scope]
          else []
          end
        end

        def declared_under?(scope, rest, local) = rest.any? && declared?([scope, *rest].join("::"), nil, local)

        # Every ancestor of the innermost scope that holds `head`: its alias, or nil for a declaration. The walk
        # lists `include`s in written order where Ruby searches the latest first, and cannot tell which ancestor
        # Ruby meets first, so every holder is read: a dead constant kept reachable is the cheaper mistake.
        # Returned as `[held, beside]`, `beside` the holders reached only through `extend` (#4075).
        def ancestor_holders(head, rest, local)
          return [[], []] if head.rooted || head.nesting.empty?

          owner = head.nesting.join("::")
          held = []
          beside = []
          ancestor_scopes(owner).each do |ancestor|
            scope = "#{ancestor}::#{head.as_written}"
            holder = if declared?(scope, nil, local) || declared_under?(scope, rest, local) then [nil]
                     elsif @aliases.key?(scope) then [scope]
                     end
            (extended_only?(owner, ancestor) ? beside : held).concat(holder) if holder
          end
          [held.uniq, beside.uniq]
        end

        # What an alias's value names: an alias it is written through, else the declaration it resolves to as a
        # whole, else nil. A value resolved only by peeling (`Exporters::Missing` read as `Exporters`) is unknown.
        def alias_value(target, seen)
          aliased = alias_targets(target, seen)
          return aliased if aliased

          written = target.as_written
          whole = resolutions(target).select { |resolved| resolved == written || resolved.end_with?("::#{written}") }
          whole.empty? ? [nil] : whole
        end

        # {Scan::ConstantAlias} rows by the alias's fully-qualified name. A row written under an owner
        # (`App::E = Exporters`) is keyed under the owner's whole resolution, and dropped when it has none.
        def alias_index(writes)
          writes.each_with_object({}) do |write, out|
            fqn = write.owner ? owned_alias(write) : write.fqn
            (out[fqn] ||= []) << write if fqn
          end
        end

        def owned_alias(write)
          owner = resolve_ref(write.owner)
          written = write.owner.as_written
          "#{owner}::#{write.fqn}" if owner == written || owner&.end_with?("::#{written}")
        end

        # Every declaration a written reference can name (#4074): through a constant alias of its head when one
        # is nearer in the lookup than any declaration ({#alias_targets}, the table a `const_get`
        # receiver is read through), and otherwise as written, with each reading of {#resolutions}. An alias
        # whose value does not resolve keeps the as-written reading beside the rest. Otherwise only the
        # as-written readings that hold an alias are kept: `M::E::Csv` peeled to `M` reads `M`, where `M::E`
        # is written.
        def reference_targets(ref) = (@reference_targets ||= {}.compare_by_identity)[ref] ||= read_targets(ref)

        def read_targets(ref)
          aliased = aliased_reference?(ref) ? alias_targets(ref, Set.new) : nil
          written = resolutions(ref)
          return written unless aliased

          written = written.select { |fqn| alias_owner?(fqn) } unless aliased.include?(nil)
          local = @shadows[ref.path]
          (written + aliased.compact.filter_map { |fqn| resolve(fqn, [].freeze, rooted: true, local: local) }).uniq
        end

        def alias_owner?(fqn) = @aliases.each_key.any? { |name| name.start_with?("#{fqn}::") }
      end
    end
  end
end
