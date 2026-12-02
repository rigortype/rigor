# frozen_string_literal: true

require_relative "uri"
require_relative "buffer_resolution"
require_relative "line_index"
require_relative "local_rename"

module Rigor
  module LanguageServer
    # Issue #3565 (#2730 R1, ADR-136) — answers `textDocument/prepareRename` and `textDocument/rename`. This slice
    # renames locals, parameters and block parameters of the open buffer, by {LocalRename}; a method name answers
    # the refusal `target.method`, and every other position answers `null`.
    #
    # The contract is `docs/internal-spec/language-server.md` § "Rename": a refusal is a `RequestFailed` error whose
    # message is the first reason and its first site and whose `data` is the full list of `{code, sites}`; an edit is
    # one versioned `TextDocumentEdit` of name tokens.
    class RenameProvider
      include BufferResolution

      # LSP `RequestFailed`: the request was valid and the server refuses it.
      ERROR_REQUEST_FAILED = -32_803

      def initialize(buffer_table:, project_context:)
        @buffer_table = buffer_table
        @project_context = project_context
      end

      # @param versioned_edits — whether the client applies `documentChanges`; a rename is refused without it.
      # @return `{ range:, placeholder: }`, nil, or `{ error: }`.
      def prepare(uri:, line:, character:, versioned_edits: true)
        answer(uri, line, character, versioned_edits) do |rename, offset, line_index|
          target = rename.prepare(offset)
          next target unless target.is_a?(LocalRename::Target)

          { range: range(line_index, target.start_offset, target.end_offset), placeholder: target.name }
        end
      end

      # @return a `WorkspaceEdit` with one `TextDocumentEdit` at the buffer's version, nil, or `{ error: }`.
      def rename(uri:, line:, character:, new_name:, versioned_edits: true)
        answer(uri, line, character, versioned_edits) do |rename, offset, line_index, entry|
          plan = rename.rename(offset, new_name)
          next plan unless plan.is_a?(LocalRename::Plan)

          edits = plan.edits.map do |edit|
            { range: range(line_index, edit.start_offset, edit.end_offset), newText: utf8(edit.text) }
          end
          { documentChanges: [{ textDocument: { uri: uri, version: entry.version }, edits: edits }] }
        end
      end

      private

      def answer(uri, line, character, versioned_edits)
        _path, entry = buffer_for(uri)
        if entry.nil?
          return failure(nil,
                         [reason("local.buffer-unsynced", "the document is not open or is out of sync")])
        end

        unless versioned_edits
          return failure(nil, [reason("client.cannot-apply", "the client does not apply versioned document changes")])
        end

        line_index = LineIndex.new(entry.bytes)
        offset = line_index.offset(line, character)
        return nil if offset.nil?

        rename = LocalRename.new(entry.bytes, version: @project_context.configuration.target_ruby)
        result = yield(rename, offset, line_index, entry)
        result.is_a?(LocalRename::Refusal) ? failure(line_index, result.reasons) : result
      end

      def reason(code, message) = LocalRename::Reason.new(code: code, message: message, sites: [])

      def failure(line_index, reasons)
        first = reasons.first
        site = first.sites.first
        where = site ? " (line #{line_index.position(site.first)[:line] + 1})" : ""
        data = reasons.map do |entry|
          { code: entry.code, sites: entry.sites.map { |start, finish| range(line_index, start, finish) } }
        end
        { error: { code: ERROR_REQUEST_FAILED, message: "Cannot rename: #{utf8(first.message)}#{where} [#{first.code}]",
                   data: data } }
      end

      def range(line_index, start_offset, end_offset)
        { start: line_index.position(start_offset), end: line_index.position(end_offset) }
      end

      def utf8(text) = text.dup.force_encoding(Encoding::UTF_8).scrub
    end
  end
end
