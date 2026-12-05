# frozen_string_literal: true

require "digest"
require "prism"

module Rigor
  module References
    # ADR-136 WD3 — the writes of an instance variable in the bodies that declare a class or module, for
    # {ValueSources}: each write's value with the node holding its locals (the `def` it sits in, or the body), or
    # {UNKNOWN} where a body may write it by a name no literal fixes (`instance_variable_set`), lets any caller write
    # it (`attr_writer`, `attr_accessor`), or cannot be read as the fold read it. The bodies are
    # `Reflection::DefinitionSites#header_sites`, parsed from bytes whose digest the site carries.
    #
    # Two readings are guards today: an attribute writer (the engine types an `attr_writer` or `attr_accessor`
    # ivar as untyped, which the verdict reads first) and a multiple assignment's right-hand side (the engine types
    # such an ivar as no class).
    class IvarWrites
      UNKNOWN = :unknown
      WRITES = [
        Prism::InstanceVariableWriteNode, Prism::InstanceVariableOperatorWriteNode, Prism::InstanceVariableOrWriteNode,
        Prism::InstanceVariableAndWriteNode
      ].freeze
      # Calls that write an instance variable by a name no literal need fix.
      SETTERS = %i[instance_variable_set instance_variables_set remove_instance_variable].freeze
      # Macros that let any caller write the instance variable of a name they list.
      WRITER_MACROS = %i[attr_writer attr_accessor].freeze

      def initialize(sites)
        @sites = sites
        @found = {}
        @trees = {}
      end

      # `[[value, root]…]` for every write of `ivar` in the bodies that declare `owner`, or {UNKNOWN}.
      def of(owner, ivar) = @found.fetch([owner, ivar]) { @found[[owner, ivar]] = read(owner, ivar) }

      private

      def read(owner, ivar)
        found = @sites.header_sites(owner)
        return UNKNOWN unless found.whole?

        writes = []
        found.sites.each do |site|
          tree = tree_of(site)
          body = tree && node_spanning(tree, *site.range)
          return UNKNOWN if body.nil? || collect(body, ivar, writes) == UNKNOWN
        end
        writes
      end

      def collect(body, ivar, writes)
        stack = [[body, body]]
        until stack.empty?
          node, root = stack.pop
          next if !node.equal?(body) && (node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode))
          return UNKNOWN if unseen?(node, ivar)

          value = value_of(node, ivar)
          writes << [value, root] if value
          inner = node.is_a?(Prism::DefNode) ? node : root
          node.compact_child_nodes.each { |child| stack << [child, inner] }
        end
        writes
      end

      def value_of(node, ivar)
        case node
        when *WRITES then node.name == ivar ? node.value : nil
        when Prism::MultiWriteNode then if targets([*node.lefts, node.rest,
                                                    *node.rights]).include?(ivar)
                                          node.value
                                        end
        when Prism::ForNode then targets(node.index).include?(ivar) ? node.collection : nil
        end
      end

      def unseen?(node, ivar)
        return false unless node.is_a?(Prism::CallNode)
        return true if SETTERS.include?(node.name)
        return false unless WRITER_MACROS.include?(node.name) && node.receiver.nil?

        attribute = ivar.to_s.delete_prefix("@")
        (node.arguments&.arguments || []).any? do |argument|
          !(argument.is_a?(Prism::SymbolNode) || argument.is_a?(Prism::StringNode)) || argument.unescaped == attribute
        end
      end

      def targets(node)
        names = []
        stack = node.is_a?(Array) ? node.dup : [node]
        until stack.empty?
          current = stack.pop
          next if current.nil?

          names << current.name if current.is_a?(Prism::InstanceVariableTargetNode)
          stack.concat(current.compact_child_nodes)
        end
        names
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
