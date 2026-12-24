# frozen_string_literal: true

require_relative "../language_server/project_context"
require_relative "project"

module Rigor
  module Navigation
    # ADR-142 WD6 (#4183) — the one project world `rigor mcp` keeps between navigation calls (contract
    # `docs/internal-spec/mcp.md` § "The held world"). It holds at most one
    # {LanguageServer::ProjectContext}, keyed by the working directory and the configuration file loaded, and nothing
    # is written to disk. Whether the world still describes the disk is asked inside the call
    # ({LanguageServer::ProjectContext#catch_up}).
    #
    # Not thread-safe: the server answers one request at a time.
    class HeldWorld
      Held = Data.define(:key, :context)
      private_constant :Held

      def initialize
        @held = nil
      end

      # Yields the context for `configuration`, the held one when it was built for the same key, and holds it for the
      # next call once the block returns. A block that raises leaves nothing held, so a half-built world serves no
      # later call; a target the command refuses as written ({Project::InputError}) built nothing wrong and keeps it.
      def use(configuration)
        key = [Dir.pwd, configuration.config_display_path].freeze
        held = @held
        context = held.context if held && held.key == key
        context ||= LanguageServer::ProjectContext.new(configuration: configuration)
        @held = nil
        begin
          result = yield(context)
        rescue Project::InputError
          @held = Held.new(key: key, context: context)
          raise
        end
        @held = Held.new(key: key, context: context)
        result
      ensure
        # No position index, so no typed file, outlives the call.
        context&.retain_positions([])
      end
    end
  end
end
