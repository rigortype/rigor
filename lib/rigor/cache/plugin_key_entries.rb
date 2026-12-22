# frozen_string_literal: true

require "digest"

require_relative "descriptor"
require_relative "engine_source"
require_relative "../source/project_parse"

module Rigor
  module Cache
    # The config rows in the key of every value a plugin computed (a `producer` value, a synthesized RBS text),
    # whatever its inputs: the engine that ran the plugin ({EngineSource}, issue #1009), and the Prism and the
    # `target_ruby` its discoverers parse project source with (issue #4123). Neither moves with the plugin's version
    # or with the files read, so without a row a run under another target read the previous one's catalog.
    module PluginKeyEntries
      PARSE_KEY = "project-parse"

      module_function

      # Raises {EngineSource::Unavailable} as {EngineSource.key_config_entries} does.
      def config_entries
        parse = Digest::SHA256.hexdigest(Source::ProjectParse.cache_identity)
        EngineSource.key_config_entries + [Descriptor::ConfigEntry.new(key: PARSE_KEY, value_hash: parse)]
      end
    end
  end
end
