# frozen_string_literal: true

require "prism"

require_relative "uri"
require_relative "buffer_resolution"
require_relative "line_index"
require_relative "../reflection/local_binding"

module Rigor
  module LanguageServer
    # Issue #3561 (#143 S1) — answers `textDocument/definition`. This slice answers locals, parameters and block
    # parameters, by {Reflection::LocalBinding} over the buffer's Prism tree: no discovery fold and no typing. Every
    # other target answers `null` with the reason `no_target` until the later slices of #143 land.
    #
    # The contract is `docs/internal-spec/language-server.md` § "Definition": a list of `Location`s, or of
    # `LocationLink`s for a client that declares `textDocument.definition.linkSupport`, or `null`; every `null` is
    # logged as one line naming its reason.
    class DefinitionProvider
      include BufferResolution

      # The reasons this slice can refuse with; the closed list is the internal spec's.
      REASONS = %i[no_target syntax_error buffer_unsynced implicit_local].freeze

      # @param log — receives one line per `null` answer. Defaults to the server's STDERR, which editors show in their
      #   server output.
      def initialize(buffer_table:, project_context:, log: ->(message) { warn "rigor-lsp: #{message}" })
        @buffer_table = buffer_table
        @project_context = project_context
        @log = log
      end

      # @param link_support — true when the client declares `textDocument.definition.linkSupport`.
      # @return an Array of LSP `Location` (or `LocationLink`) payloads, or nil.
      def provide(uri:, line:, character:, link_support: false)
        path, entry = buffer_for(uri)
        return refuse(:buffer_unsynced, uri) if entry.nil?

        parse_result = Prism.parse(entry.bytes, filepath: path, version: @project_context.configuration.target_ruby)
        return refuse(:syntax_error, uri) unless parse_result.errors.empty?

        line_index = LineIndex.new(entry.bytes)
        offset = line_index.offset(line, character)
        return refuse(:no_target, uri) if offset.nil?

        answer(LocalBinding.at(parse_result.value, offset), offset, uri, line_index, link_support)
      end

      private

      LocalBinding = Reflection::LocalBinding
      private_constant :LocalBinding

      def answer(binding, offset, uri, line_index, link_support)
        return refuse(:implicit_local, uri) if binding == :implicit_local

        declaration = binding&.declaration
        return refuse(:no_target, uri) if declaration.nil?

        target = name_range(line_index, declaration.start_offset, declaration.end_offset)
        return [{ uri: uri, range: target }] unless link_support

        origin = binding.occurrences.find do |occ|
          offset.between?(occ.start_offset, occ.end_offset)
        end
        location = declaration.node.location
        [{
          originSelectionRange: name_range(line_index, origin.start_offset, origin.end_offset),
          targetUri: uri,
          targetRange: name_range(line_index, location.start_offset, location.end_offset),
          targetSelectionRange: target
        }]
      end

      def name_range(line_index, start_offset, end_offset)
        { start: line_index.position(start_offset), end: line_index.position(end_offset) }
      end

      def refuse(reason, uri)
        @log.call("definition: null (#{reason}) for #{uri}")
        nil
      end
    end
  end
end
