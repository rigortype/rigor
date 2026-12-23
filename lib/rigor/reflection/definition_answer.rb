# frozen_string_literal: true

require_relative "../reflection"
require_relative "definition_sites"

module Rigor
  module Reflection
    # #143 S3 (issue #3563) — what `textDocument/definition` answers for a method or a constant: every site the
    # tables and the declaring files stand behind, or the one reason there is no answer. It is the answer table of
    # `docs/internal-spec/language-server.md` § "Definition", over {Reflection.method_definers} (the candidates) and
    # {DefinitionSites} (their sites), and it types nothing.
    #
    # An answer is all of a candidate set or none of it: a candidate with no recoverable site refuses the whole
    # answer, and nothing here takes the first of anything.
    #
    # Not loaded with `Reflection`, as {DefinitionSites} is not.
    module DefinitionAnswer
      # `sites` are {DefinitionSites::Site}s in presentation order when `reason` is nil, and empty otherwise.
      # `reason` is one of the internal spec's refusal reasons. `tainted` lists the taints of the candidate sets the
      # answer was read from (`Inference::DefinerCandidates::TAINTS`); `closed` is true when every one of them is
      # `closed?`. Both are for a census: the answer does not depend on either.
      Answer = Data.define(:sites, :reason, :tainted, :closed) do
        def refused? = !reason.nil?
      end

      # The reasons this module can refuse with.
      REASONS = %i[chain_truncated stray_copy singleton_hook refined external_unknown unsettled_no_definer no_definer
                   site_unrecoverable target_moved rbs_site_unavailable].freeze

      SITE_STATUS_REASONS = { moved: :target_moved, unrecoverable: :site_unrecoverable,
                              member_reader: :site_unrecoverable, absent: :site_unrecoverable }.freeze
      # Header mechanisms in presentation order: a `class` header with a superclass clause leads.
      HEADER_ORDER = { superclass_header: 0 }.freeze
      IMPLICIT_TAIL = Ractor.make_shareable(%w[Object Kernel BasicObject].product([:instance]))
      EMPTY = [].freeze
      private_constant :SITE_STATUS_REASONS, :HEADER_ORDER, :IMPLICIT_TAIL, :EMPTY

      module_function

      # The sites of the method `name` for a receiver whose static class is `class_name`, on each of `sides`
      # (`:instance`, `:singleton`).
      #
      # Several sides are a union: the receiver may be either (a `def` of a module that extends itself, or that
      # `module_function` covers). A side with no definer contributes nothing; a side that refuses for any other
      # reason refuses the answer; `no_definer` when no side has one. A name with no definer is never answered with
      # the `method_missing` Ruby may call instead: a subclass's, an includer's or a gem's may stand there.
      #
      # @param refined — called with a class or module name and the side it is read on, answers whether a
      #   refinement of the method into it is in effect at the call (or one that cannot be read is). It is asked
      #   for every entry of the receiver's chain and for the implicit tail.
      def for_method(class_name, name, sides, scope:, sites:, refined: nil)
        answers = sides.map { |side| side_answer(class_name.to_s, name.to_sym, side, scope, sites, refined) }
        standing = answers.reject { |answer| answer.reason == :no_definer }
        return refusal(:no_definer) if standing.empty?

        refusal = standing.find(&:refused?)
        return refusal if refusal

        Answer.new(sites: ordered(standing.flat_map(&:sites)), reason: nil,
                   tainted: standing.flat_map(&:tainted).uniq.freeze, closed: standing.all?(&:closed))
      end

      # #143 S4 — the answer for a receiver that may be any of several classes (a union type), from each member's
      # answer: every site of every member. A member that refuses refuses the union, a `no_definer` included: Ruby
      # calls that member's `method_missing`, or a definer the tables do not hold. `no_definer` for no member.
      def union(answers)
        refusal = answers.empty? ? refusal(:no_definer) : answers.find(&:refused?)
        return refusal if refusal

        Answer.new(sites: ordered(answers.flat_map(&:sites)), reason: nil,
                   tainted: answers.flat_map(&:tainted).uniq.freeze, closed: answers.all?(&:closed))
      end

      # The sides the body of a `def` runs on, given the `sides` discovery filed it under for `owner`: those, and
      # the singleton side as well for an instance `def` of a module that extends itself (a bare `module_function`
      # is recorded so), whose body runs with the module as `self` too.
      def self_sides(owner, sides, scope:)
        return sides unless sides == [:instance] && scope.singleton_extends_of(owner).include?(owner)

        %i[instance singleton].freeze
      end

      # The `def`s of the key discovery filed a `def` under (a {DefinitionSites::DefKey}), on each of its sides,
      # where each side's site set is whole.
      def for_key(key, scope:, sites:)
        found = key.sides.flat_map do |side|
          read = key_sites(SymbolId.new(owner: key.owner, name: key.name, side: side), scope, sites)
          return refusal(read) if read.is_a?(Symbol)

          read
        end
        Answer.new(sites: ordered(found), reason: nil, tainted: EMPTY, closed: false)
      end

      # The headers and class-creating constant writes of the class or module the reference `name` resolves to
      # under `scope` ({ConstantBinding.resolve}; `rooted:` is its argument), or the reason the binding does not
      # stand ({Constants}). `buffer` is the path of the file the reference is written in.
      def for_constant(name, scope:, sites:, rooted: false, buffer: nil)
        binding = ConstantBinding.resolve(name, scope: scope, rooted: rooted)
        return refusal(:no_definer) if binding.nil?
        return refusal(:site_unrecoverable) if binding.undecided?

        reason = rooted ? nil : Constants.refusal_reason(binding, name, scope: scope, sites: sites, buffer: buffer)
        return refusal(reason) if reason

        for_declaration(binding.name, sites: sites, absent: binding_absence(binding.kind))
      end

      # The headers and class-creating constant writes of the class or module the fold keys as `name`.
      def for_declaration(name, sites:, absent: :site_unrecoverable)
        key = sites.header_sites(name)
        return refusal(key.status == :absent ? absent : SITE_STATUS_REASONS.fetch(key.status)) unless key.whole?

        Answer.new(sites: ordered(key.sites), reason: nil, tainted: EMPTY, closed: true)
      end

      # The refusal for a constant no bundle declares as a class: RBS alone declares it, or it is a value.
      def binding_absence(kind)
        %i[class rbs_constant].include?(kind) ? :rbs_site_unavailable : :site_unrecoverable
      end

      def side_answer(class_name, name, side, scope, sites, refined)
        definers = Reflection.method_definers(class_name, name, kind: side, scope: scope, sites: sites)
        set = definers.candidate_set
        return refusal(set.incomplete) if set.incomplete
        return refusal(:refined) if refined && refined_on_chain?(class_name, side, scope, refined)

        chain_answer(definers, Scope::ResolutionChain.for(scope, class_name, side, :methods), name, scope, sites)
      end

      # The answer of a set that is whole on its chain: the refusals of the tail and the externals, then the sites.
      def chain_answer(definers, chain, name, scope, sites)
        set = definers.candidate_set
        tail = tail_definers(set, chain, name, scope)
        blocked = tail.is_a?(Symbol) ? tail : external_refusal(set, scope, sites)
        return refusal(blocked, set) if blocked
        return Absence.no_hit(definers, chain, name, scope) if set.hits.empty? && tail.empty?

        stop = first_hit(set, chain)
        if Overrides.macro_ahead?(chain, stop, name, scope) || Overrides.dynamic_through?(chain, stop, scope)
          return refusal(:site_unrecoverable, set)
        end

        keys = definers.targets | tail
        keys |= tainted_candidates(chain, name, scope, sites) unless set.tainted.empty?
        found = candidate_sites(keys, chain, name, scope, sites)
        return refusal(found, set) if found.is_a?(Symbol)

        Answer.new(sites: found, reason: nil, tainted: set.tainted, closed: definers.closed?)
      end

      # The candidates a taint adds. A tainted set says the tables may not hold what Ruby calls (a removal or a
      # definition under no literal name, an object extended, a mixin no name spells), so its first hit is not
      # asserted alone: every project entry of the chain that records the name joins, and every project module off
      # the chain whose instance side records it, which a mixin the tables cannot place may have put ahead.
      def tainted_candidates(chain, name, scope, sites)
        entries = chain.entries.reject(&:external?)
        on_chain = entries.select { |entry| Inference::DefinerCandidates.records?(scope, entry, name) }
        mixed_in = entries.select { |entry| entry.side == :instance }.map(&:name)
        modules = (sites.method_owners(name, :instance) - mixed_in).select do |owner|
          scope.parameter_envelopes_of(owner).key?(Scope::DiscoveryIndex::ENVELOPE_MODULE_MARK)
        end
        on_chain.map { |entry| SymbolId.new(owner: entry.name, name: name, side: entry.side) } +
          modules.map { |owner| SymbolId.new(owner: owner, name: name, side: :instance) } +
          constant_objects(chain, name, scope, sites)
      end

      # The singleton methods of the name on a constant that is no class or module the project declares
      # (`X = C.new; class << X; def greet`): the object's own, which answer ahead of its class's for an instance.
      def constant_objects(chain, name, scope, sites)
        return EMPTY unless chain.side == :instance

        objects = sites.method_owners(name, :singleton).reject do |owner|
          Reflection.discovered_class?(owner, scope: scope)
        end
        objects.map { |owner| SymbolId.new(owner: owner, name: name, side: :singleton) }
      end

      # Whether a refinement in effect reaches the receiver: one of its class, of an entry of its chain (a
      # superclass, a mixin, under each spelling an external entry may resolve to) or of the implicit tail. A chain
      # cut at its budget cannot be read, which refuses too.
      def refined_on_chain?(class_name, side, scope, refined)
        chain = Scope::ResolutionChain.for(scope, class_name, side, :methods)
        return true if chain.truncated?

        reached = chain.entries.flat_map do |entry|
          (entry.external? ? entry.candidates : [entry.name]).map { |name| [name, entry.side] }
        end
        (reached + IMPLICIT_TAIL).uniq.any? { |name, on| refined.call(name, on) }
      end

      # The first reason an external entry that may answer refuses the set: one neither RBS nor the project
      # knows, a module the project declares whose bodies are not concern-shaped (ADR-119 A7), then one whose
      # declaration is an RBS site, which this slice does not read.
      def external_refusal(set, scope, sites)
        standings = set.externals.map do |entry, standing|
          next standing unless standing == :project_declared

          sites.concern_shaped?(entry.declared_name(scope)) ? nil : :unknown
        end
        return :external_unknown if standings.include?(:unknown)

        :rbs_site_unavailable if standings.include?(:declares)
      end

      # The project definers on the implicit tail (`Object`, `Kernel`, `BasicObject`, a top-level `def`) where the
      # walk reaches it, or the reason the tail refuses: RBS declares the name there, or the chain ends in a
      # superclass no table names. None for an instance of a class that descends from `BasicObject` without
      # `Object`: it has no such tail.
      def tail_definers(set, chain, name, scope)
        return EMPTY unless set.implicit_tail || set.declined == :absent
        return EMPTY if chain.side == :instance && rootless?(chain)
        return Reflection.implicit_tail_definers(name, scope: scope) unless set.implicit_tail
        return :rbs_site_unavailable unless Scope::ResolutionChain::Relevance.external_lacks_on?(scope, ["Object"],
                                                                                                 chain.side, name)

        chain.opaque_tail?(scope) ? :external_unknown : Reflection.implicit_tail_definers(name, scope: scope)
      end

      def rootless?(chain)
        chain.entries.any? { |entry| entry.external? && entry.superclass_edge && entry.candidates == ["BasicObject"] }
      end

      # Every site of every candidate, or the reason one of them yields none: the keys' own sites, and the `def`s
      # of the name discovery files under no owner, in any file ({.ownerless_sites}).
      def candidate_sites(keys, chain, name, scope, sites)
        ownerless = sites.ownerless(name)
        objects, unread = chain.side == :instance ? sites.object_singleton_defs(name) : [EMPTY, EMPTY]
        return :target_moved unless ownerless.unread.empty? && unread.empty?
        return :site_unrecoverable if ownerless.member_rows

        found = ownerless_sites(ownerless, chain) + objects
        keys.each do |key|
          read = key_sites(key, scope, sites)
          return read if read.is_a?(Symbol)

          found.concat(read)
        end
        ordered(found)
      end

      # The ownerless `def`s that may be the receiver's method.
      #
      # - A concern block's `def` on the side it lands on, whichever module holds it: it lands on every includer,
      #   and an `include` the mixin walk does not record (#3606) leaves the includer's chain without the module,
      #   so "no chain of this class holds the concern" does not say the `def` is not this class's method.
      # - A `def` nested in a `def` of a class or module where that class is an instance-side entry of the chain:
      #   it defines an instance method of the class it is written in, and of no other.
      # - Every other one: a `def` in a block or on a local's singleton may land on any class.
      def ownerless_sites(ownerless, chain)
        elsewhere = ownerless.placements.select do |placement|
          (placement.side && placement.side != chain.side) ||
            (placement.owner && !chain.truncated? && !on_chain?(chain, placement.owner))
        end
        blocks = ownerless.block_definitions.select { |block| block.side == chain.side }
        (ownerless.unattributed - elsewhere.map(&:site)) + blocks.map(&:site)
      end

      def on_chain?(chain, owner)
        chain.entries.any? { |entry| entry.name == owner && entry.side == :instance }
      end

      # The index of the set's first hit on `chain`, or the chain's length where it has none.
      def first_hit(set, chain) = set.hits.map(&:index).min || chain.entries.size

      # #143 S4 — `answer` for a receiver or a `self` whose class may be a project subclass, includer or extender
      # of `class_name`: its sites and the sites of every definer such a class puts ahead of `class_name` on one of
      # `sides` ({Overrides.descendants}), or the reason one of them yields none. A refusal stands. Where the classes
      # a module's instance may belong to are beyond the tables ({Overrides.open_includers?}), the answer is `open`,
      # the caller's refusal reason. A nil `open` refuses nothing for that: a caller that labels its answer with an
      # open includer set instead takes the definers the tables do hold.
      def with_descendants(answer, class_name, name, sides, scope:, sites:, open:)
        return answer if answer.refused?
        return refusal(open) if open && sides.any? { |side| Overrides.open_includers?(class_name.to_s, side, scope) }

        keys = sides.flat_map do |side|
          found = Overrides.descendants(class_name.to_s, name.to_sym, side, scope)
          return refusal(found) if found.is_a?(Symbol)

          found
        end
        return answer if keys.empty?

        extra = keys.uniq.flat_map do |key|
          read = key_sites(key, scope, sites)
          return refusal(read) if read.is_a?(Symbol)

          read
        end
        Answer.new(sites: ordered(answer.sites + extra), reason: nil, tainted: answer.tainted, closed: false)
      end

      # The names of `class_name` and of every project class or module whose chain holds it on one of `sides`
      # ({Overrides.holders}): the classes a test file names when it subclasses or reopens one of them.
      def holder_names(class_name, sides, scope:)
        [class_name.to_s, *sides.flat_map { |side| Overrides.holders(class_name.to_s, side, scope).map(&:first) }].uniq
      end

      # The names a dispatch on `class_name` on one of `sides` may read: every entry of its chains (an external
      # entry under each name it may resolve to) and its holders ({.holder_names}).
      def reached_names(class_name, sides, scope:)
        entries = sides.flat_map { |side| Scope::ResolutionChain.for(scope, class_name.to_s, side, :methods).entries }
        names = entries.flat_map { |entry| entry.external? ? entry.candidates : [entry.name] }
        (names + holder_names(class_name, sides, scope: scope)).uniq
      end

      # A key's whole site set, or the reason it is not one. The singleton key of a module that extends itself is
      # in no file's rows: its `def` is the instance key's.
      def key_sites(key, scope, sites)
        read = sites.method_sites(key.owner, key.name, key.side)
        if read.status == :absent && key.side == :singleton && scope.singleton_extends_of(key.owner).include?(key.owner)
          read = sites.method_sites(key.owner, key.name, :instance)
        end
        read.whole? ? read.sites : SITE_STATUS_REASONS.fetch(read.status)
      end

      def ordered(sites)
        sites.uniq.sort_by { |site| [HEADER_ORDER.fetch(site.mechanism, 1), site.path, site.range] }.freeze
      end

      # A refusal for `reason`, one of the internal spec's.
      def refusal(reason, set = nil)
        Answer.new(sites: EMPTY, reason: reason, tainted: set ? set.tainted : EMPTY, closed: false)
      end

      private_class_method :side_answer, :chain_answer, :tainted_candidates, :constant_objects, :refined_on_chain?,
                           :external_refusal, :tail_definers, :rootless?, :first_hit,
                           :candidate_sites, :ownerless_sites, :on_chain?, :key_sites, :ordered, :binding_absence
    end
  end
end

require_relative "definition_answer/constants"
require_relative "definition_answer/absence"
require_relative "definition_answer/overrides"
