# frozen_string_literal: true

module Rigor
  module Analysis
    module Reachability
      # {Graph}'s name-level constant lookup: lexical nesting innermost first, then the ancestors of the
      # innermost cresting scope, then the top level, as `Reflection.resolve_constant_type` orders it.
      module ConstantLookup
        private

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

          inherited = nesting.empty? ? nil : ancestor_member(as_written, nesting.join("::"), exclude, local, extras)
          return inherited if inherited
          return as_written if declared?(as_written, exclude, local)

          # `Scope::DiscoveryIndex::EMPTY` names a constant INSIDE a class, and reading it is a use of that
          # class — but the leaf is not itself a declaration, so the reference would resolve to nothing and
          # `Scope::DiscoveryIndex` would be reported as unused despite being read all over the engine (it was,
          # on the first run of this report against Rigor's own `lib`). Peel the trailing segment and retry:
          # a reference to a member is a reference to its owner.
          idx = as_written.rindex("::")
          idx ? resolve(as_written[0, idx], nesting, exclude: exclude, local: local, extras: extras) : nil
        end

        # The declaration `owner`'s ancestors hold as `as_written`, the first in {#ancestor_scopes}' order. One
        # held by an ancestor reached only through `extend` is collected into `extras` and passed over (#4075).
        def ancestor_member(as_written, owner, exclude, local, extras)
          ancestor_scopes(owner).each do |ancestor|
            candidate = "#{ancestor}::#{as_written}"
            next unless declared?(candidate, exclude, local)
            return candidate unless extended_only?(owner, ancestor)

            extras&.<<(candidate)
          end
          nil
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
              mixins = extends ? decl.includes : lookup_mixins(decl)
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

        # `decl`'s mixins without its `extend`s, one occurrence each: a module both `include`d and `extend`ed
        # stays an ancestor (#4075).
        def lookup_mixins(decl)
          decl.extends.each_with_object(decl.includes.dup) do |name, mixins|
            index = mixins.index(name)
            mixins.delete_at(index) if index
          end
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
