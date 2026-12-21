# frozen_string_literal: true

require_relative "scan"

module Rigor
  module Analysis
    module Reachability
      # ADR-102 WD4 — how {Graph} reads a `constantize` / `const_get` site: a literal name becomes a reference
      # looked up where Ruby looks it up, and an interpolated one on a known receiver is anchored there.
      module DynamicLookup
        private

        # A literal-argument `"Foo::Bar".constantize` names its constant exactly, so it is a REFERENCE, not an
        # unknown. Keeping this distinct from {Graph#tainted} is what stops the tier being a blanket namespace
        # poison — Rigor knows the argument's shape, and a type-free indexer does not.
        #
        # A literal `const_get` on a known receiver is looked up where Ruby looks it up (#1761): the receiver,
        # then its ancestors unless the call passes `inherit = false`, then the top level unless it does. A
        # receiver holding the name is the answer — resolving it anywhere else too would make a dead same-named
        # constant reachable; past the receiver see {#literal_targets}. A receiver that does not resolve as a
        # whole is unknown — `Outer::Missing` peeled to `Outer` may alias anything, and `const_get` never
        # searches `Outer` — so it falls back to the top level as an unknown receiver does.
        #
        # The reference carries the referring file's role (WD8): a spec's `const_get("Foo")` keeps `Foo`
        # test-reachable, as its written `Foo` would, rather than making it live in production.
        def literal_dynamic_references(dynamic_uses)
          dynamic_uses.flat_map do |use|
            next [] if use.name.nil?

            name = use.name.delete_prefix("::")
            targets = if use.anywhere then anywhere_targets(name)
                      elsif use.within then literal_targets(use, name)
                      else [nil]
                      end
            targets.map do |target|
              Scan::Reference.new(as_written: target || name, nesting: [].freeze, from: nil,
                                  role: use.role, path: use.path, line: use.line,
                                  rooted: !target.nil? || use.name.start_with?("::"))
            end
          end
        end

        # The declarations a literal `name` can name when looked up from `use.within`, a member's owner peeled
        # as {#resolve} peels it; nil stands for the top level. The receiver declaring it is the answer. Past
        # the receiver the walk only approximates Ruby: an ancestor named as written may resolve elsewhere
        # (`class Api::Thing < Base` inherits `::Base`, not `Api::Base`), so every scope an ancestor could be
        # that declares the name is kept, and the top level with them. Keeping a dead constant reachable is
        # the cheaper mistake than listing a live one. A receiver that does not resolve is the top level; with
        # `inherit = false` a resolved receiver that does not declare the name is nothing (Ruby raises
        # `NameError` there).
        #
        # A receiver read beside a declaration found only through `extend` (#4075) is looked up at each reading.
        def literal_targets(use, name)
          receivers = resolutions(use.within).select { |resolved| use.whole?(resolved) }
          return [nil] if receivers.empty?

          receivers.flat_map { |receiver| literal_targets_at(use, receiver, name) }.uniq
        end

        def literal_targets_at(use, receiver, name)
          local = @shadows[use.path]
          runtime = use.receiver_open ? runtime_targets(receiver, name, use.inherit, local) : []
          own = declared_member(receiver, name, local)
          return [own, *runtime].uniq if own
          return runtime unless use.inherit
          return (anywhere_targets(name) + runtime).uniq if unknown_ancestry?(receiver)

          (plausible_ancestors(receiver).filter_map { |scope| declared_member(scope, name, local) } + runtime)
            .uniq + [nil]
        end

        # Every declaration a literal `name` can name from a receiver the walk cannot bound (#1946): each one a
        # scope's `name` (or a declared prefix of it) could be, and the top level.
        def anywhere_targets(name)
          segments = name.split("::")
          found = segments.length.downto(1).flat_map do |count|
            suffix = segments.first(count).join("::")
            by_last_segment.fetch(segments[count - 1], []).select do |fqn|
              fqn == suffix || fqn.end_with?("::#{suffix}")
            end
          end
          found.uniq + [nil]
        end

        def by_last_segment
          @by_last_segment ||= @by_fqn.keys.group_by { |fqn| fqn.split("::").last }
        end

        # The declarations a descendant of `receiver` holding `name` adds (#1878): a `self` standing for the
        # enclosing declaration is whichever subclass, includer, prepender or extender the method runs on, and
        # Ruby looks the name up there first. Each descendant is searched with its own ancestors unless the call
        # passes `inherit = false`. The descendants are over-approximated as {#plausible_ancestors} is.
        #
        # A module some unknown receiver includes or extends (`k.include(Mix)`, an `include` in an `included do`
        # block) has descendants the walk cannot list, so the name may be any declaration's (#1946). A class
        # with an ancestor the walk cannot name (`K.include(mods.first)`) may be a descendant of any module, so
        # it is searched too.
        def runtime_targets(receiver, name, inherit, local)
          return anywhere_targets(name) if open_descendants?(receiver)

          (descendants_of(receiver) | unknown_ancestry_classes).flat_map do |descendant|
            scopes = inherit ? [descendant, *plausible_ancestors(descendant)] : [descendant]
            scopes.filter_map { |scope| declared_member(scope, name, local) }
          end.uniq
        end

        def descendants_of(fqn)
          @plausible_descendants ||= (@by_fqn.keys | ancestry.edges.keys)
                                     .each_with_object(Hash.new { |h, k| h[k] = [] }) do |declared, out|
            plausible_ancestors(declared).each { |ancestor| out[ancestor] << declared }
          end
          @plausible_descendants.fetch(fqn, [])
        end

        def open_descendants?(fqn)
          ancestry.open.include?(fqn) || ancestry.open.any? { |mod| plausible_ancestors(mod).include?(fqn) }
        end

        # Whether `fqn` or one of its ancestors has an ancestor the walk cannot name, which may declare anything.
        def unknown_ancestry?(fqn)
          ([fqn] + plausible_ancestors(fqn)).any? { |scope| ancestry.unknown.include?(scope) }
        end

        def unknown_ancestry_classes
          @unknown_ancestry_classes ||= ancestry.unknown.flat_map { |fqn| [fqn, *descendants_of(fqn)] }.uniq
        end

        # The {Scan::Ancestry} edges read (#1946): `edges` maps a class to the modules and superclass it gains
        # outside its declaration; `open` holds the modules an unknown receiver gains, and `unknown` the classes
        # that gain an ancestor the walk cannot name. A target is every scope its written name could be, declared
        # or not (a gem class reopened as `class Foo::X` declares `Foo::X` alone); an ancestor, every scope that
        # declares it.
        AncestryIndex = Data.define(:edges, :open, :unknown)
        private_constant :AncestryIndex

        def ancestry
          @ancestry ||= begin
            edges = Hash.new { |h, k| h[k] = [] }
            open = Set.new
            unknown = Set.new
            @ancestries.each do |edge|
              targets = edge.target && written_scopes(edge.target)
              ancestors = edge.ancestor && written_scopes(edge.ancestor).select { |fqn| @by_fqn.key?(fqn) }
              if targets.nil? then open.merge(ancestors)
              elsif ancestors.nil? then unknown.merge(targets)
              else targets.each { |target| edges[target].concat(ancestors - [target]) }
              end
            end
            AncestryIndex.new(edges: edges, open: open, unknown: unknown)
          end
        end

        # Every scope a written reference could name: rooted, itself; otherwise its name under each enclosing scope.
        def written_scopes(ref)
          name = ref.as_written.delete_prefix("::")
          return [name] if ref.rooted

          ref.nesting.length.downto(0).map { |i| (ref.nesting.first(i) + [name]).join("::") }
        end

        # `scope::name`, or the longest declared prefix of it, when one is declared.
        def declared_member(scope, name, local)
          segments = name.split("::")
          segments.length.downto(1) do |count|
            candidate = "#{scope}::#{segments.first(count).join('::')}"
            return candidate if declared?(candidate, nil, local)
          end
          nil
        end

        # Every declaration an ancestor of `fqn` could be: each as-written superclass or mixin resolved at
        # every enclosing scope that declares it, not only the innermost, and transitively.
        def plausible_ancestors(fqn)
          (@plausible_ancestors ||= {})[fqn] ||= plausible_ancestor_walk(fqn)
        end

        def plausible_ancestor_walk(fqn)
          seen = Set[fqn]
          queue = [fqn]
          out = []
          until queue.empty?
            current = queue.shift
            resolved = @by_fqn.fetch(current, []).flat_map do |decl|
              (decl.includes + [decl.superclass]).compact.flat_map { |raw| plausible_resolutions(current, raw) }
            end
            (resolved + ancestry.edges.fetch(current, [])).each do |ancestor|
              next if seen.include?(ancestor)

              seen << ancestor
              out << ancestor
              queue << ancestor
            end
          end
          out.freeze
        end

        def plausible_resolutions(subclass_fqn, raw)
          segments = subclass_fqn.split("::")
          (segments.length - 1).downto(0).filter_map do |i|
            candidate = (segments[0, i] + [raw]).join("::")
            candidate if candidate != subclass_fqn && @by_fqn.key?(candidate)
          end
        end

        # The namespaces a `const_get` on `anchors` searches before the top level: the receiver, then, with the
        # default `inherit = true`, every scope its superclass chain and mixins could be (#1761) — a taint is
        # safe to over-reach. A runtime `self` ({Scan::DynamicUse#receiver_open}) may be any descendant of the
        # receiver, each searched with its own ancestors, as {#runtime_targets} reads a literal (#4067).
        def receiver_scopes(use, anchors)
          anchors = anchors.flat_map { |anchor| [anchor, *descendants_of(anchor)] } if use.receiver_open
          return anchors.uniq unless use.inherit

          anchors.flat_map { |anchor| [anchor, *plausible_ancestors(anchor)] }.uniq
        end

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
            scopes = nearest_alias(ref.with(as_written: segments.first(count).join("::")), rest, local)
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

        # An interpolated site on a known receiver, with the receiver resolved into absolute `prefix`es. An empty
        # prefix is a computed name with no literal head, which reaches anything beneath each scope (#4067).
        def anchored(use)
          return [use] if use.within.nil? || use.prefix.nil?

          readings = resolutions(use.within)
          anchors = readings.empty? ? use.anchors { nil } : readings.flat_map { |resolved| use.anchors { resolved } }
          receiver_scopes(use, anchors).map do |scope|
            use.with(prefix: use.prefix.empty? ? scope : "#{scope}::#{use.prefix}", within: nil)
          end
        end
      end

      # ADR-102 — the cross-file half: resolves every as-written reference to a declaration, then marks from the
      # root set. Pure data; no engine coupling, so `rigor check`'s diagnostic stream is untouched by
      # construction rather than by a gate (WD1).
      #
      # Resolution mirrors `Reflection.resolve_constant_type`'s candidate order — lexical nesting innermost
      # first, then the ancestors of the innermost cresting scope, then the bare name — because a reference
      # index that resolved names differently from the engine would report on a graph the analyzer does not
      # believe in. The two walks are separate implementations (this one is name-level and needs no types), so
      # `spec/rigor/analysis/reachability/graph_spec.rb` pins them to the same answers on shared fixtures.
      class Graph
        include DynamicLookup

        Candidate = Data.define(:fqn, :path, :line)

        # `test_only` is its own list, not a flag on `candidates`: a candidate is by definition unreachable, so
        # a flag there could never be true. "Reachable, but only from test code" is a SEPARATE and more
        # actionable answer — dead production code with a live test — which is exactly what ADR-102 WD8 requires
        # be reported as its own category rather than folded into a bucket boundary.
        Report = Data.define(:declared, :reachable, :candidates, :undecidable, :test_only, :namespaces,
                             :roots, :edges)

        # A candidate demoted out of `candidates` because something can reach it by a mechanism this reading
        # cannot follow (ADR-102 WD4). Carries the reason so the reader can judge it rather than take the
        # bucket on trust.
        Undecidable = Data.define(:fqn, :path, :line, :reason)

        # @param root_fqns — declarations that are entry points regardless of who references
        #   them (the config-declared entry-point globs, plus the roots plugins publish: {PluginRoots}, #349).
        # @param foreign — predicate answering "is this FQN owned by something outside the project?" —
        #   a reopened gem or stdlib class must never be a candidate (WD6). Defaults to "nothing is foreign".
        # @param dynamic_uses — sites where a constant is reached by name at runtime.
        #   A literal-argument site contributes a real reference; a dynamic one taints a namespace (WD4).
        # @param shadows — declarations made in files outside the analysed paths. They are never nodes, but a
        #   reference written in the SAME file resolves to them first, as Ruby would (#1732, see {#resolve_ref}).
        # @param ancestries — {Scan::Ancestry} edges written outside a declaration, read only by the dynamic
        #   lookup (#1946).
        # @param aliases — {Scan::ConstantAlias} writes, read only to anchor a `const_get` receiver (#4071).
        def initialize(declarations:, references:, root_fqns: [], dynamic_uses: [], # rubocop:disable Metrics/ParameterLists
                       shadows: [], ancestries: [], aliases: [], foreign: ->(_fqn) { false })
          @declarations = declarations
          @ancestries = ancestries
          @root_fqns = root_fqns.to_set
          @foreign = foreign
          @by_fqn = declarations.group_by(&:fqn)
          @shadows = shadows.group_by(&:path).transform_values { |decls| decls.to_set(&:fqn) }
          @shadows.default = Set.new.freeze
          @owned = @by_fqn.keys.reject { |fqn| @foreign.call(fqn) }.to_set
          @ancestors = {}
          @lookup_ancestors = {}
          @aliases = alias_index(aliases)
          dynamic_uses = dynamic_uses.flat_map { |use| dealiased(use) }
          @references = references + literal_dynamic_references(dynamic_uses)
          # `Foo.const_get("V#{k}")` bounds its reach by `Foo`, a reference like any other (#1734).
          @dynamic_uses = dynamic_uses.flat_map { |use| anchored(use) }
        end

        def report
          edges = resolved_edges
          production = walk(edges, seeds: production_seeds, roles: %i[production task config])
          reachable = walk(edges, seeds: production_seeds | test_seeds, roles: %i[production task config test])
          unreached = @owned - reachable
          # A namespace is excused by a member PRODUCTION reaches. One whose members only tests reach is dead
          # production code like them, so it joins them under test-only rather than vanishing from every
          # bucket (#1732).
          namespaces = namespace_only(unreached, production)
          test_only = (reachable - production) | namespace_only(unreached - namespaces, reachable)
          unreached -= namespaces | test_only
          # A namespace a test names (`Ns::CONST`) while production reaches a declaration under it is live in
          # production for the same reason an unreached one is not dead (#1732).
          live_namespaces = namespace_only(test_only, production)
          test_only -= live_namespaces
          # The data-file demotion applies to BOTH buckets it can speak to (#370). See {#tainted}.
          undecidable = tainted(unreached).merge(tainted(test_only))
          undecidable = spread_undecidable(edges, undecidable, unreached | test_only,
                                           through: namespaces | live_namespaces)
          build_report(edges:, reachable:, unreached:, namespaces:, test_only:, undecidable:)
        end

        private

        def build_report(edges:, reachable:, unreached:, namespaces:, test_only:, undecidable:)
          demoted = undecidable.keys.to_set
          # A test-only namespace counts as reachable, like the members it is listed with.
          Report.new(declared: @owned.size, reachable: (reachable | test_only).size,
                     candidates: rows(unreached - demoted),
                     undecidable: undecidable.map { |fqn, reason| undecidable_row(fqn, reason) }.freeze,
                     test_only: rows(test_only - demoted),
                     namespaces: namespaces.size, roots: production_seeds.size, edges: edges.size)
        end

        # `{fqn => reason}` for every declaration in `fqns` a dynamic site could still be naming. A site with a
        # literal prefix taints that namespace and everything under it; a site with no prefix at all cannot be
        # bounded, so it taints nothing rather than everything — poisoning the whole project would empty the
        # report and teach the reader that the tier means nothing.
        #
        # Asked of the unreached AND of the test-only set (#370). The tier contract says a name appearing in a
        # data file "MUST demote to this tier"; the implementation had asked only about the unreached, so a
        # declaration a spec references AND `config/recurring.yml` names kept its data-file evidence discarded
        # and landed under "live test, dead production path". That heading is an assertion about production,
        # and a scheduler entry is evidence against it — the reported case runs every three minutes.
        #
        # Both buckets ask a different question of the same ambiguity ("is this dead?" against "is the
        # production path dead?"), and the answer for both is that this reading cannot settle it. The reason
        # string is what tells the two apart for a reader, so it names the evidence rather than the bucket.
        def tainted(fqns)
          sites = @dynamic_uses.select { |use| use.name.nil? && use.prefix }

          return {} if sites.empty?

          fqns.each_with_object({}) do |fqn, out|
            use = sites.find { |site| site.taints?(fqn) }
            out[fqn] = use.site.nil? ? use.reason : "#{use.reason} (#{use.site})" if use
          end
        end

        # Whatever an undecidable declaration reaches is undecidable too (#1720 review). `class Sub < Base` with
        # `Sub` reachable through `"Sub#{x}".constantize` left `Base` a DEFINITE candidate, and acting on that row
        # deletes the base of a class that may well be live. Only declarations that would otherwise be
        # reported — unreached or test-only — are moved; the reason names the declaration they hang from.
        #
        # The spread passes `through` a declaration hidden as a namespace without listing it: a service hidden
        # only because something names a constant nested in it (`Svc::Error`) still carries the undecidable
        # evidence on to what its body names. Stopping there left the next service down under "reachable only
        # from tests" (#1732).
        def spread_undecidable(edges, undecidable, reportable, through:)
          return undecidable if undecidable.empty?

          out = Hash.new { |h, k| h[k] = [] }
          edges.each { |from, to, _role| out[from] << to }
          result = undecidable.dup
          passed = Set.new
          queue = undecidable.keys
          until queue.empty?
            from = queue.shift
            out[from].each do |target|
              next if result.key?(target) || passed.include?(target)

              if reportable.include?(target)
                result[target] = "reachable from #{from}, which cannot be decided"
              elsif through.include?(target)
                passed << target
              else
                next
              end
              queue << target
            end
          end
          result
        end

        def undecidable_row(fqn, reason)
          site = @by_fqn.fetch(fqn).first
          Undecidable.new(fqn: fqn, path: site.path, line: site.line, reason: reason)
        end

        # `module A; end` wrapping a live `A::B` is not dead code, but nothing ever references `A` by itself:
        # a reference to `A::B::Leaf` records the leaf only, never the intermediate segments. Reporting these
        # buried the real rows — 12 of 18 candidates on Rigor's own `lib`, and 22 of 140 in the #345 probe,
        # were pure namespaces.
        #
        # The test is deliberately "some REACHABLE declaration lives under it", not "some declaration lives
        # under it": a namespace whose entire contents are dead is itself a genuine finding, and its children
        # appear alongside it rather than being explained away.
        def namespace_only(unreached, reachable)
          unreached.select do |fqn|
            prefix = "#{fqn}::"
            reachable.any? { |other| other.start_with?(prefix) }
          end.to_set
        end

        # Seeds that make a declaration live in PRODUCTION: named entry points, plus anything referenced at
        # file level by a non-test file (file-level code runs on load, so its target is live).
        def production_seeds
          @production_seeds ||= (@root_fqns & @owned) | seeds_from { |ref| source(ref).nil? && ref.role != :test }
        end

        # Seeds that make a declaration live only through TEST code. Kept separate from production seeds
        # rather than folded in: a spec's file-level `Foo.new` would otherwise promote `Foo` to a root and
        # erase the very distinction WD8 exists to report.
        def test_seeds
          @test_seeds ||= seeds_from { |ref| source(ref).nil? && ref.role == :test }
        end

        # The node an edge leaves: the owned declaration whose code holds the reference, with a declaration-header
        # reference (`class Sub < Base`) credited to `Sub` (#1720). Only an owned declaration from `paths:` is a
        # node, though. A class an initializer, `config/application.rb` or a spec helper declares, or a reopened
        # gem class (WD6), is outside the declaration set, so the walk can never start from it and an edge
        # leaving it would silently drop the evidence. Falling back to the enclosing nesting (#1724) did not help
        # either: `module MyApp; class Application` and a spec's `module Outer; class Fake < OBase` fall back to a
        # module that is never reached itself, or is not a node at all (#1732).
        #
        # Such a reference counts as file-level code of its file instead, in that file's role: a spec helper's
        # reference keeps its target test-reachable, an initializer's keeps it live in production. A class header
        # and a class body's own statements run when the file loads; a method body is read the same way because
        # whether it runs is not decidable from a declaration this report does not own, and the other reading
        # would report live code as dead. What the reference NAMES is still resolved against its own file's
        # declarations first (see {#resolve_ref}).
        def source(ref)
          @owned.include?(ref.from) ? ref.from : nil
        end

        def seeds_from
          set = Set.new
          @references.each do |ref|
            next unless yield(ref)

            reference_targets(ref).each { |target| set << target if @owned.include?(target) }
          end
          set
        end

        # `[from_fqn_or_nil, to_fqn, role]` for every reference that resolves to an owned declaration.
        def resolved_edges
          @resolved_edges ||= @references.flat_map do |ref|
            from = source(ref)
            reference_targets(ref).filter_map do |target|
              # A declaration referencing itself is not evidence of use.
              [from, target, ref.role] if @owned.include?(target) && from != target
            end
          end
        end

        # Every declaration a written reference can name (#4074): through a constant alias of its head when one
        # is nearer in the lookup than any declaration ({DynamicLookup#alias_targets}, the table a `const_get`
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
          (written + aliased.compact.filter_map { |fqn| resolve(fqn, [].freeze, rooted: true) }).uniq
        end

        def alias_owner?(fqn) = @aliases.each_key.any? { |name| name.start_with?("#{fqn}::") }

        # Whether a segment of `ref` is the last segment of some alias, which {DynamicLookup#alias_targets}
        # needs before it can name one. Most references name none, and skip the lookup.
        def aliased_reference?(ref)
          return false if @aliases.empty?

          @alias_names ||= @aliases.keys.to_set { |fqn| fqn.split("::").last }
          ref.as_written.split("::").any? { |segment| @alias_names.include?(segment) }
        end

        # A declaration-header reference never names the declaration it belongs to: `module Api; class User <
        # User; end; end` reads `User` before `Api::User` exists, so Ruby answers `::User`. Every other reference
        # resolves as written, and one that lands on its own declaration is dropped as a self-reference.
        #
        # A class its own file declares outside `paths:` shadows a same-named owned one, as Ruby's lookup does:
        # `LegacyThing` inside a migration's local `class LegacyThing < ActiveRecord::Base` stub names the stub,
        # not the app's model. The answer is then not an owned node and the reference is dropped. Only the
        # referring file's own declarations count: a spec support file's stub is loaded with the specs, never
        # with production, so letting it shadow other files could hide a production reference (#1732).
        #
        # A declaration found only through an `extend`ed module (#4075) is not Ruby's answer, so the lookup goes
        # on past it; it is collected into `extras` and answered only when nothing else is.
        def resolve_ref(ref, extras = nil)
          local = @shadows[ref.path]
          found = []
          target = resolve(ref.as_written, ref.nesting, rooted: ref.rooted, local: local, extras: found)
          if target && target == ref.from && header?(ref)
            found.clear
            target = resolve(ref.as_written, ref.nesting, rooted: ref.rooted, exclude: target, local: local,
                                                                                extras: found)
          end
          extras&.concat(found)
          target || found.first
        end

        # Every declaration `ref` resolves to: {#resolve_ref}'s answer and the `extend`-only declarations read
        # beside it, so a `class << self` body's lookup, which does search them, is not lost (#4075).
        def resolutions(ref)
          extras = []
          [resolve_ref(ref, extras), *extras].compact.uniq
        end

        # Only a header reference is credited to something other than the scope it is written in (see
        # {Scan::Reference}).
        def header?(ref)
          ref.from != (ref.nesting.empty? ? nil : ref.nesting.join("::"))
        end

        # Mark-and-sweep, not reference counting: an edge only propagates if its SOURCE is itself reachable, so
        # a cluster of mutually-referencing dead classes stays dead (ADR-102 WD2).
        #
        # Run twice with different edge roles admitted (WD8). The production pass admits everything except
        # test-sourced edges; the full pass admits all of them. The difference is exactly "reachable, but only
        # from test code" — dead production code with a live test, which is a finding rather than a bucket edge.
        def walk(edges, seeds:, roles:)
          admitted = roles.to_set
          out = Hash.new { |h, k| h[k] = [] }
          edges.each { |from, to, role| out[from] << to if admitted.include?(role) }

          seen = seeds.dup
          queue = seeds.to_a
          until queue.empty?
            out[queue.shift].each do |target|
              next if seen.include?(target)

              seen << target
              queue << target
            end
          end
          seen
        end

        def rows(fqns)
          fqns.sort.map do |fqn|
            site = @by_fqn.fetch(fqn).first
            Candidate.new(fqn: fqn, path: site.path, line: site.line)
          end.freeze
        end

        # Ruby's constant lookup at name granularity: `Module.nesting` innermost first, then the ancestors of
        # the innermost cresting scope (#354), then the bare name. When `rooted: true`, lexical nesting and
        # ancestors are skipped, answering the top-level declaration directly (#625).
        # `exclude` names a declaration the answer must not be (see {#resolve_ref}). A declaration an ancestor
        # reached only through `extend` holds is skipped, and collected into `extras` (#4075).
        def resolve(as_written, nesting, rooted: false, exclude: nil, local: nil, extras: nil)
          if rooted
            return as_written if declared?(as_written, exclude, local)

            idx = as_written.rindex("::")
            return idx ? resolve(as_written[0, idx], nesting, rooted: true, exclude: exclude, local: local) : nil
          end

          walker = nesting.dup
          until walker.empty?
            candidate = (walker + [as_written]).join("::")
            return candidate if declared?(candidate, exclude, local)

            walker.pop
          end

          unless nesting.empty?
            owner = nesting.join("::")
            ancestor_scopes(owner).each do |ancestor|
              candidate = "#{ancestor}::#{as_written}"
              next unless declared?(candidate, exclude, local)
              return candidate unless extended_only?(owner, ancestor)

              extras&.<<(candidate)
            end
          end

          return as_written if declared?(as_written, exclude, local)

          # `Scope::DiscoveryIndex::EMPTY` names a constant INSIDE a class, and reading it is a use of that
          # class — but the leaf is not itself a declaration, so the reference would resolve to nothing and
          # `Scope::DiscoveryIndex` would be reported as unused despite being read all over the engine (it was,
          # on the first run of this report against Rigor's own `lib`). Peel the trailing segment and retry:
          # a reference to a member is a reference to its owner.
          idx = as_written.rindex("::")
          idx ? resolve(as_written[0, idx], nesting, exclude: exclude, local: local, extras: extras) : nil
        end

        def declared?(fqn, exclude, local)
          fqn != exclude && (@by_fqn.key?(fqn) || local&.include?(fqn))
        end

        # Breadth-first over superclass + included modules, mixins first, terminating on a cycle. As-written
        # ancestor names resolve against the subclass's own nesting; a name naming no declaration is dropped.
        def ancestor_scopes(fqn) = @ancestors[fqn] ||= ancestor_walk(fqn, extends: true)

        # Whether `ancestor` is one of `fqn`'s {#ancestor_scopes} only through an `extend` (#4075): Ruby's
        # constant lookup searches the ancestors of the cref, and an extended module is an ancestor of its
        # singleton class only.
        def extended_only?(fqn, ancestor)
          !(@lookup_ancestors[fqn] ||= ancestor_walk(fqn, extends: false).to_set).include?(ancestor)
        end

        def ancestor_walk(fqn, extends:)
          seen = Set[fqn]
          queue = [fqn]
          out = []
          until queue.empty?
            current = queue.shift
            @by_fqn.fetch(current, []).each do |decl|
              mixins = extends ? decl.includes : decl.includes - decl.extends
              (mixins + [decl.superclass]).compact.each do |raw|
                resolved = resolve_ancestor(current, raw)
                next if resolved.nil? || seen.include?(resolved)

                seen << resolved
                out << resolved
                queue << resolved
              end
            end
          end
          out.freeze
        end

        def resolve_ancestor(subclass_fqn, raw)
          segments = subclass_fqn.split("::")
          (segments.length - 1).downto(0) do |i|
            candidate = (segments[0, i] + [raw]).join("::")
            # `class Api::User < User` cannot inherit from itself; the name was read before it existed.
            return candidate if candidate != subclass_fqn && @by_fqn.key?(candidate)
          end
          nil
        end
      end
    end
  end
end
