# frozen_string_literal: true

require "prism"

require_relative "uri"
require_relative "buffer_resolution"
require_relative "line_index"
require_relative "hover_renderer"
require_relative "../environment"
require_relative "../scope"
require_relative "../source/node_locator"
require_relative "../inference/scope_indexer"

module Rigor
  module LanguageServer
    # Answers `textDocument/hover` requests by running the same NodeLocator + ScopeIndexer + `Scope#type_of`
    # chain that `rigor type-of` already drives. The LSP wraps the result in a `Hover` payload with markdown
    # contents.
    #
    # Per LSP spec § "Position":
    # - `line` and `character` are 0-based.
    # - `character` counts UTF-16 code units; {LineIndex} converts it to the byte column Rigor counts, and the hover
    #   range back (#2795).
    class HoverProvider
      include BufferResolution

      def initialize(buffer_table:, project_context:, renderer: HoverRenderer.new)
        @buffer_table = buffer_table
        @project_context = project_context
        @renderer = renderer
      end

      # @return an LSP `Hover` payload or nil when no
      #   expression sits at the queried position. Returning nil
      #   maps to `result: null` per the LSP spec — clients
      #   suppress the hover popup in that case.
      def provide(uri:, line:, character:)
        path, entry = buffer_for(uri)
        return nil if entry.nil?

        parse_result = Prism.parse(entry.bytes, filepath: path, version: @project_context.configuration.target_ruby)
        return nil unless parse_result.errors.empty?

        # Rigor's NodeLocator uses 1-based line / byte column; LSP uses 0-based line / UTF-16 column. Translate at the
        # boundary.
        line_index = LineIndex.new(entry.bytes)
        column = line_index.byte_column(line, character)
        node = locate_node(source: entry.bytes, root: parse_result.value, line: line + 1, character: column + 1)
        return nil if node.nil?

        scope = @project_context.seeded_scope_for(path: path, bytes: entry.bytes)
        index = Inference::ScopeIndexer.index(parse_result.value, default_scope: scope)
        node_scope = index[node]
        type = node_scope.type_of(node)

        @renderer.render(node: node, type: type, node_scope_lookup: index, line_index: line_index)
      end

      private

      def locate_node(source:, root:, line:, character:)
        Source::NodeLocator.at_position(source: source, root: root, line: line, column: character)
      rescue Source::NodeLocator::OutOfRangeError
        nil
      end
    end
  end
end
