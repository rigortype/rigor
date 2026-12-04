# frozen_string_literal: true

require "digest"
require "prism"

require_relative "receiver_classes"
require_relative "lookups"

module Rigor
  module References
    # ADR-136 WD3 — two readings of a call's receiver that the types alone do not give.
    #
    # - **An overridable receiver** ({#overridable?}). A receiver produced by a call that a lookup from some project
    #   descendant of that call's receiver class may answer first (`make.label` where a subclass's `make`, or a module
    #   a subclass mixes in, returns another class), or by an instance variable that code only a descendant runs may
    #   write, is typed from the ancestor's definition: a lower bound of what runs. The verdict reads it as
    #   `site.lower-bound-receiver`.
    # - **Visibility** ({#reachable}). A lookup that lands on a private method behind an explicit receiver other than
    #   `self`, or on a protected one where `self` is not an instance of the method's owner or a descendant, raises
    #   `NoMethodError` (or reaches `method_missing`): it lands nowhere. A visibility the tables hold as contested
    #   leaves the landing unsure.
    #
    # The descendants are {ReverseAncestry}'s, the same inversion the family reads. What runs only on a descendant is
    # each entry of its chain ahead of the ancestor: its own body, a module it or a class between mixes in, a library
    # module. A library module answers the name unless RBS knows it and it does not declare the name, and it may write
    # any instance variable. Whether a project entry writes one is read from the bodies that declare it
    # (`Reflection::DefinitionSites#header_sites`); a body that cannot be read as the fold read it counts as writing it.
    class ReceiverReads
      IVAR_WRITES = [
        Prism::InstanceVariableWriteNode, Prism::InstanceVariableOperatorWriteNode, Prism::InstanceVariableOrWriteNode,
        Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableTargetNode
      ].freeze
      # Calls that write an instance variable by a name no literal need fix.
      IVAR_SETTERS = %i[instance_variable_set instance_variables_set remove_instance_variable].freeze

      def initialize(name:, scope:, ancestry:, sites:)
        @name = name.to_sym
        @scope = scope
        @ancestry = ancestry
        @sites = sites
        @writes = {}
        @trees = {}
        @below = {}
      end

      # Whether a link of the receiver chain (`receiver`, its receiver, …) is a call some project descendant of the
      # link's own receiver class overrides, or an instance variable a project descendant of `self`'s class writes.
      def overridable?(receiver, index, scope)
        link = receiver
        while link
          case link
          when Prism::CallNode
            return true if call_overridable?(link, index, scope)

            link = link.receiver
          when Prism::InstanceVariableReadNode
            return ivar_overridable?(link.name, scope)
          else
            return false
          end
        end
        false
      end

      # The landing a call site reaches, given the target's visibility.
      def reachable(landing, node, scope)
        target = landing.target
        receiver = node.receiver
        return landing if target.nil? || receiver.nil? || receiver.is_a?(Prism::SelfNode)

        key = target.side == :singleton ? [:singleton, @name] : @name
        if @scope.discovery.contested?(:discovered_method_visibilities, [target.owner, key])
          return Lookups::Landing.new(kind: :unsure, target: nil, reason: "surface.incomplete-hierarchy")
        end

        case @scope.discovered_method_visibility(target.owner, @name, singleton: target.side == :singleton)
        when :private then ABSENT
        when :protected then self_within?(target, scope) ? landing : ABSENT
        else landing
        end
      end

      ABSENT = Lookups::Landing.new(kind: :absent, target: nil, reason: nil)
      private_constant :ABSENT

      private

      def call_overridable?(call, index, scope)
        base = call.receiver
        type = base.nil? || base.is_a?(Prism::SelfNode) ? scope.self_type : (index[base] || scope).type_of(base)
        sides = type && ReceiverClasses.of(type)
        return false unless sides.is_a?(Array)

        sides.any? { |owner, side| overridden_below?(owner, side, call.name) }
      end

      def ivar_overridable?(ivar, scope)
        sides = scope.self_type && ReceiverClasses.of(scope.self_type)
        return true unless sides.is_a?(Array)

        sides.any? do |upto|
          below_any?(upto, [:ivar, ivar]) { |entry, _modules| entry.external? || writes?(entry.name, ivar) }
        end
      end

      def writes?(class_name, ivar)
        @writes.fetch([class_name, ivar]) { @writes[[class_name, ivar]] = read_writes(class_name, ivar) }
      end

      def read_writes(class_name, ivar)
        found = @sites.header_sites(class_name)
        return true unless found.whole?

        found.sites.any? { |site| body_writes?(site, ivar) }
      end

      def body_writes?(site, ivar)
        tree = tree_of(site)
        body = tree && node_spanning(tree, *site.range)
        return true if body.nil?

        stack = [body]
        until stack.empty?
          node = stack.pop
          return true if IVAR_WRITES.any? { |kind| node.is_a?(kind) } && node.name == ivar
          return true if node.is_a?(Prism::CallNode) && IVAR_SETTERS.include?(node.name)

          stack.concat(node.compact_child_nodes)
        end
        false
      end

      # The tree of a declaring file, parsed from the bytes whose digest the site carries; nil when the file's bytes
      # are no longer those.
      def tree_of(site)
        @trees.fetch(site.path) do
          bytes = File.binread(site.path)
          @trees[site.path] = Digest::SHA256.hexdigest(bytes) == site.digest ? Prism.parse(bytes).value : nil
        rescue SystemCallError
          @trees[site.path] = nil
        end
      end

      # The node whose location is exactly `[start, finish)`.
      def node_spanning(node, start, finish)
        location = node.location
        return node if location.start_offset == start && location.end_offset == finish

        child = node.compact_child_nodes.find do |inner|
          inner.location.start_offset <= start && finish <= inner.location.end_offset
        end
        child && node_spanning(child, start, finish)
      end

      def overridden_below?(owner, side, name)
        below_any?([owner, side], [:call, name]) { |entry, modules| entry_defines?(entry, name, modules) }
      end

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
        entry.candidates.empty? || entry.candidates.any? do |candidate|
          !Reflection.rbs_class_known?(candidate, scope: @scope) || !rbs_method(candidate, entry.side, name).nil?
        end
      end

      def rbs_method(owner, side, name)
        if side == :singleton
          Reflection.singleton_method_definition(owner, name, scope: @scope)
        else
          Reflection.instance_method_definition(owner, name, scope: @scope)
        end
      end

      # Whether `self` at the call site is an instance of the protected method's owner or of one of its descendants.
      def self_within?(target, scope)
        sides = scope.self_type && ReceiverClasses.of(scope.self_type)
        return false unless sides.is_a?(Array)

        owner_side = [target.owner, target.side]
        sides.all? { |side| side == owner_side || @ancestry.descendants(*owner_side).include?(side) }
      end
    end
  end
end
