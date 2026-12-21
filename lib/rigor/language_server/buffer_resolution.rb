# frozen_string_literal: true

require_relative "uri"
require_relative "../analysis/parse_error_filter"

module Rigor
  module LanguageServer
    # Shared buffer lookup for the LSP providers.
    #
    # Every provider's `provide` opens with the same two steps: translate the document URI to an on-disk path,
    # then fetch the open buffer entry from the buffer table — returning nil to the editor when either is
    # missing. The parse step that follows differs per provider (strict vs error-tolerant, whole-buffer vs
    # cursor-recovery), so only this resolution is shared here.
    module BufferResolution
      private

      # Resolves `[path, entry]` for the document `uri`, or nil when the uri has no file path, no open buffer,
      # or a buffer the server could not keep in sync with the editor (see `BufferTable#apply_changes`) — a
      # position answered from text that has drifted from the editor's is worse than no answer. A caller that
      # destructures `path, entry = buffer_for(uri)` can guard on `entry.nil?` to cover every miss (a nil
      # return leaves both locals nil).
      def buffer_for(uri)
        path = Uri.to_path(uri)
        return nil if path.nil?
        return nil if @buffer_table.desynchronized?(uri)

        entry = @buffer_table[uri]
        return nil if entry.nil?

        [path, entry]
      end

      # Whether the open buffer parses with no error the project's `target_ruby` raises: the gate a provider
      # asks before it reads the buffer. {Analysis::ParseErrorFilter} drops the errors prism reports on code that
      # Ruby runs, so a buffer `rigor check` analyses is one a provider answers on (#4113).
      def parses_cleanly?(path, entry)
        clean_parse?(@project_context.parse_for(path, entry))
      end

      # {#parses_cleanly?} for a parse the provider made itself, with the project's `target_ruby`.
      def clean_parse?(parse_result)
        Analysis::ParseErrorFilter.clean?(parse_result, @project_context.configuration.target_ruby)
      end
    end
  end
end
