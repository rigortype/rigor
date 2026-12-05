# frozen_string_literal: true

require "digest"
require "prism"

module Rigor
  module References
    # ADR-136 WD3 — whether the bodies that declare a class or module write any instance variable, for
    # {ReceiverReads#self_open?}: an ivar write of any name, an `instance_variable_set` or an attribute writer
    # (`attr_writer`, `attr_accessor`). A body that cannot be read as the fold read it counts as writing one. The
    # bodies are `Reflection::DefinitionSites#header_sites`, parsed from bytes whose digest the site carries; a nested
    # class or module body is another class's.
    class IvarWrites
      WRITES = [
        Prism::InstanceVariableWriteNode, Prism::InstanceVariableOperatorWriteNode, Prism::InstanceVariableOrWriteNode,
        Prism::InstanceVariableAndWriteNode, Prism::InstanceVariableTargetNode
      ].freeze
      WRITER_CALLS = %i[instance_variable_set attr_writer attr_accessor].freeze

      def initialize(sites)
        @sites = sites
        @found = {}
        @trees = {}
      end

      # Whether a body declaring `owner` writes an instance variable.
      def any?(owner) = @found.fetch(owner) { @found[owner] = read(owner) }

      private

      def read(owner)
        found = @sites.header_sites(owner)
        return true unless found.whole?

        found.sites.any? do |site|
          tree = tree_of(site)
          body = tree && node_spanning(tree, *site.range)
          body.nil? || writes?(body)
        end
      end

      def writes?(body)
        stack = [body]
        until stack.empty?
          node = stack.pop
          next if !node.equal?(body) && (node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode))
          return true if WRITES.any? { |kind| node.is_a?(kind) }
          return true if node.is_a?(Prism::CallNode) && WRITER_CALLS.include?(node.name)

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
    end
  end
end
