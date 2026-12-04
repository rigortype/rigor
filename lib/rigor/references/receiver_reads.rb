# frozen_string_literal: true

require "digest"
require "prism"

require_relative "receiver_classes"
require_relative "lookups"

module Rigor
  module References
    # ADR-136 WD3 — two readings of a call's receiver that the types alone do not give.
    #
    # - **An overridable receiver** ({#overridable?}). A receiver produced by a call that a project descendant of
    #   that call's receiver class overrides (`make.label` where a subclass's `make` returns another class), or by an
    #   instance variable a project descendant of `self`'s class writes, is typed from the ancestor's definition: a
    #   lower bound of what runs. The verdict reads it as `site.lower-bound-receiver`.
    # - **Visibility** ({#reachable}). A lookup that lands on a private method behind an explicit receiver other than
    #   `self`, or on a protected one where `self` is not an instance of the method's owner or a descendant, raises
    #   `NoMethodError` (or reaches `method_missing`): it lands nowhere. A visibility the tables hold as contested
    #   leaves the landing unsure.
    #
    # The descendants are {ReverseAncestry}'s, the same inversion the family reads. Whether a descendant writes an
    # instance variable is read from the bodies that declare it (`Reflection::DefinitionSites#header_sites`); a body
    # that cannot be read as the fold read it counts as writing it.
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

        sides.any? do |owner, side|
          side == :instance && @ancestry.descendants(owner, :instance).any? do |found, found_side|
            found_side == :instance && writes?(found, ivar)
          end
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
        @ancestry.descendants(owner, side).any? do |found, found_side|
          if found_side == :singleton
            !@scope.singleton_def_for(found, name).nil? || @scope.discovered_method?(found, name, :singleton)
          else
            !@scope.user_def_for(found, name).nil? || @scope.discovered_method?(found, name, :instance)
          end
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
