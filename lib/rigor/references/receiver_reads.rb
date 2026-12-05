# frozen_string_literal: true

require "prism"

require_relative "receiver_classes"
require_relative "lookups"
require_relative "value_sources"
require_relative "ivar_writes"

module Rigor
  module References
    # ADR-136 WD3 — two readings of a call's receiver that the types alone do not give.
    #
    # - **An overridable receiver** ({#overridable?}). A receiver whose value may come from a call that a lookup from
    #   some project descendant of that call's receiver class may answer first (`make.label`, `x = make; x.label`,
    #   `@item = build` read as `@item.label`, where a subclass's `make` or `build`, or a module a subclass mixes in,
    #   returns another class), or from an instance variable that code only a descendant runs may write, is typed from
    #   the ancestor's definition: a lower bound of what runs. {ValueSources} follows the value; the verdict reads it
    #   as `site.lower-bound-receiver`.
    # - **Visibility** ({#reachable}). A lookup whose first visibility entry for the name along the receiver's chain
    #   is private, behind an explicit receiver other than `self`, or protected where `self` is not an instance of
    #   that entry's class or a descendant, raises `NoMethodError` (or reaches `method_missing`): it lands nowhere. A
    #   visibility the tables hold as contested leaves the landing unsure.
    #
    # The descendants are {ReverseAncestry}'s, the same inversion the family reads. What runs only on a descendant is
    # each entry of its chain ahead of the ancestor: its own body, a module it or a class between mixes in, a library
    # module. A library module answers the name unless RBS knows it and it does not declare the name, and it may write
    # any instance variable unless RBS knows it. Whether a project entry writes one is read from the bodies that
    # declare it ({ValueSources#ivar_writes}).
    class ReceiverReads
      def initialize(name:, scope:, ancestry:, sites:)
        @name = name.to_sym
        @scope = scope
        @ancestry = ancestry
        @below = {}
        @active = {}
        @open = {}
        @ivar_bodies = IvarWrites.new(sites)
        @sources = ValueSources.new(reads: self, scope: scope, ancestry: ancestry)
      end

      # Whether the receiver's value, read in `frame` ({ValueSources::Frame}), may be a lower bound of what runs.
      def overridable?(receiver, frame) = @sources.risky?(receiver, frame)

      # Whether a lookup of `name` from some project descendant of `[owner, side]` may stop before it reaches it.
      def overridden_below?(owner, side, name)
        below_any?([owner, side], [:call, name]) { |entry, modules| entry_defines?(entry, name, modules) }
      end

      # Whether `self`'s class or module, any of `sides` (nil when unknown), has a project descendant, includer or
      # extender that may change what a self call or an instance variable gives: one whose chain, ahead of it, holds
      # a project entry that defines any method or writes any instance variable, or a library module RBS does not
      # know; or a module whose includer set is open. An unknown `self` is a guard: the verdict reads a receiver rooted
      # at it as `site.unknown-self`, and a value hop to a self call there falls to the by-name test beside it.
      def self_open?(sides)
        return true unless sides.is_a?(Array)

        sides.any? { |side| @open.fetch(side) { @open[side] = side_open?(*side) } }
      end

      # The landing a call site whose receiver is `side` reaches, given the visibility Ruby's lookup meets first.
      def reachable(landing, side, node, scope)
        target = landing.target
        receiver = node.receiver
        return landing if target.nil? || receiver.nil? || receiver.is_a?(Prism::SelfNode)

        visibility, owner_side = visibility_along(side, target)
        case visibility
        when :contested then UNSURE
        when :private then ABSENT
        when :protected then self_within?(owner_side, scope) ? landing : ABSENT
        else landing
        end
      end

      # `[visibility, [owner, side]]` of the first entry of `side`'s chain, up to the target's, that records the name's
      # visibility: a `private :label` in a subclass with no def of its own is an entry ahead of the definer's (Ruby's
      # ZSUPER method entry), which the call meets first. `:contested` where the tables hold that slot as contested;
      # nil where no entry records one. The stop at the target is a guard: discovery records the visibility of every
      # `def`, so the walk meets the target's entry before it would pass it.
      def visibility_along(side, target)
        @ancestry.chain(*side).entries.each do |entry|
          next if entry.external?

          singleton = entry.side == :singleton
          key = singleton ? [:singleton, @name] : @name
          at = [entry.name, entry.side]
          return [:contested, at] if @scope.discovery.contested?(:discovered_method_visibilities, [entry.name, key])

          found = @scope.discovered_method_visibility(entry.name, @name, singleton: singleton)
          return [found, at] if found
          break if at == [target.owner, target.side]
        end
        nil
      end

      INSTANCE_KINDS = [:instance, Scope::DiscoveryIndex::METHOD_KIND_BOTH].freeze
      SINGLETON_KINDS = [:singleton, Scope::DiscoveryIndex::METHOD_KIND_BOTH].freeze
      ABSENT = Lookups::Landing.new(kind: :absent, target: nil, reason: nil)
      UNSURE = Lookups::Landing.new(kind: :unsure, target: nil, reason: "surface.incomplete-hierarchy")
      private_constant :ABSENT, :UNSURE, :INSTANCE_KINDS, :SINGLETON_KINDS

      private

      # Whether some project descendant of `upto` holds, ahead of `upto` in its own chain, an entry the block accepts:
      # a subclass, a module a subclass or an includer mixes in, a library module. Those run only on the descendant's
      # instances. The closing `true` is a guard: the inversion found each descendant on a chain that holds `upto`, so
      # the walk always reaches it; a chain that did not may hold one anywhere.
      def below_any?(upto, key, &)
        @ancestry.descendants(*upto).any? do |below|
          memo = [below, upto, key]
          @below.fetch(memo) { @below[memo] = ahead_of?(below, upto, &) }
        end
      end

      def side_open?(owner, side)
        return true if side == :instance && @ancestry.module?(owner) && @ancestry.open?(owner)

        below_any?([owner, side], [:active]) do |entry, modules|
          entry.external? ? !library_known?(entry) : active?(entry, modules)
        end
      end

      # Whether a project chain entry defines a method of its own or writes an instance variable.
      def active?(entry, modules)
        @active.fetch([entry.name, entry.side, modules]) do
          @active[[entry.name, entry.side, modules]] = defines_any?(entry, modules) || @ivar_bodies.any?(entry.name)
        end
      end

      # The extend fold copies an extended module's instance methods onto the extender's singleton side: a singleton
      # method that a module of the chain defines, with no def of the extender's own, is that module's.
      def defines_any?(entry, modules)
        singleton = entry.side == :singleton
        kinds = singleton ? SINGLETON_KINDS : INSTANCE_KINDS
        names = (@scope.discovered_methods[entry.name] || {}).filter_map { |name, kind| name if kinds.include?(kind) }
        nodes = singleton ? @scope.discovered_singleton_def_nodes : @scope.discovered_def_nodes
        names |= (nodes[entry.name] || {}).keys
        return !names.empty? unless singleton

        names.any? { |name| own_singleton?(entry.name, name, modules) }
      end

      def own_singleton?(owner, name, modules)
        found = @scope.singleton_def_for(owner, name)
        return modules.none? { |module_name| @scope.user_def_for(module_name, name).equal?(found) } if found

        modules.none? { |module_name| @scope.discovered_method?(module_name, name, :instance) }
      end

      def ahead_of?(below, upto)
        entries = @ancestry.chain(*below).entries
        modules = entries.reject { |entry| entry.external? || entry.side != :instance }.map(&:name)
        entries.each do |entry|
          return false if !entry.external? && [entry.name, entry.side] == upto
          return true if yield(entry, modules)
        end
        true
      end

      # Whether a chain entry defines `name`; a library entry does unless RBS knows every class it may be and none of
      # them declares the name.
      def entry_defines?(entry, name, modules)
        return library_defines?(entry, name) if entry.external?
        if entry.side == :instance
          return !@scope.user_def_for(entry.name, name).nil? || @scope.discovered_method?(entry.name, name, :instance)
        end

        found = @scope.singleton_def_for(entry.name, name)
        # The extend fold copies an extended module's def onto the extender's singleton table: that module's own
        # entry, further down this chain, answers for it.
        return false if found && modules.any? { |module_name| @scope.user_def_for(module_name, name).equal?(found) }

        !found.nil? || @scope.discovered_method?(entry.name, name, :singleton)
      end

      def library_defines?(entry, name)
        !library_known?(entry) || entry.candidates.any? { |candidate| !rbs_method(candidate, entry.side, name).nil? }
      end

      # Whether RBS knows every class a library entry may be.
      def library_known?(entry)
        candidates = entry.candidates
        !candidates.empty? && candidates.all? { |candidate| Reflection.rbs_class_known?(candidate, scope: @scope) }
      end

      def rbs_method(owner, side, name)
        if side == :singleton
          Reflection.singleton_method_definition(owner, name, scope: @scope)
        else
          Reflection.instance_method_definition(owner, name, scope: @scope)
        end
      end

      # Whether `self` at the call site is an instance of the entry that made the method protected, or of one of its
      # descendants.
      def self_within?(owner_side, scope)
        sides = scope.self_type && ReceiverClasses.of(scope.self_type)
        return false unless sides.is_a?(Array)

        sides.all? { |side| side == owner_side || @ancestry.descendants(*owner_side).include?(side) }
      end
    end
  end
end
