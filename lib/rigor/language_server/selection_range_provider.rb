# frozen_string_literal: true

require "prism"

require_relative "uri"
require_relative "buffer_resolution"
require_relative "line_index"
require_relative "../source/node_children"

module Rigor
  module LanguageServer
    # Answers `textDocument/selectionRange` requests. For each position, returns a linked list of
    # SelectionRange entries — innermost first, each pointing at its `parent` (the next-wider expression).
    # Editors use this for "expand selection": one keystroke moves up the chain, another moves further out, all
    # the way to the root.
    class SelectionRangeProvider
      include BufferResolution

      def initialize(buffer_table:, project_context:)
        @buffer_table = buffer_table
        @project_context = project_context
      end

      # @param positions — LSP positions, each `{ line:, character: }` 0-based.
      # @return one `SelectionRange` per position, or nil when the URI / buffer isn't resolvable.
      def provide(uri, positions)
        path, entry = buffer_for(uri)
        return nil if entry.nil?

        parse_result = Prism.parse(entry.bytes, filepath: path,
                                                version: @project_context.configuration.target_ruby)
        root = parse_result.value
        line_index = LineIndex.new(entry.bytes)

        positions.map do |pos|
          offset = line_index.offset(pos.fetch(:line), pos.fetch(:character))
          next nil if offset.nil?

          build_chain(root, offset, line_index)
        end
      end

      private

      # Walks the AST top-down; each node whose location encloses `offset` gets appended to the chain. Returns
      # root→innermost.
      def ancestor_chain(node, offset, chain = [])
        return chain unless node.is_a?(Prism::Node)
        return chain unless node.location && offset_in?(node.location, offset)

        chain << node
        node.rigor_each_child { |child| ancestor_chain(child, offset, chain) }
        chain
      end

      def offset_in?(location, offset)
        offset.between?(location.start_offset, location.end_offset)
      end

      # Folds the root→innermost chain into the LSP `SelectionRange` linked-list shape — innermost on the
      # outside (the request's return value) with `parent` chained outward. Editor "expand selection" follows
      # `.parent` one step per invocation.
      def build_chain(root, offset, line_index)
        chain = ancestor_chain(root, offset)
        return nil if chain.empty?

        chain.reduce(nil) do |parent, node|
          { range: line_index.range(node.location), parent: parent }
        end
      end
    end
  end
end
