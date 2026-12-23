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

      # `configured_target` is the `target_ruby` of the plugin's configuration, which `Plugin::Base#parse_source`
      # parses with whether or not the calling thread has a target installed (issue #4143). It adds to the row only
      # where it differs from the installed one.
      #
      # Raises {EngineSource::Unavailable} as {EngineSource.key_config_entries} does.
      def config_entries(configured_target = nil)
        identity = Source::ProjectParse.cache_identity
        unless configured_target.nil? || configured_target == Source::ProjectParse.target_ruby
          identity = "#{identity}:#{configured_target}"
        end
        parse = Digest::SHA256.hexdigest(identity)
        EngineSource.key_config_entries + [Descriptor::ConfigEntry.new(key: PARSE_KEY, value_hash: parse)]
      end
    end
  end
end
