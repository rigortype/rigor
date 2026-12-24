# frozen_string_literal: true

# The parser a bundled plugin hands its discoverers and scanners (`Plugin::Base#parse_source`), for a spec that
# drives one of them without a run. Ask for it after `Dir.chdir`: the plugin reads under the current directory.
module PluginSourceParser
  # prism 2.x reports both shapes for every `version:`; CRuby 4.0 compiles them.
  SHAPES = <<~RUBY
    def self.remember
      CACHE ||= 1
    rescue => LAST_ERROR
    end
  RUBY

  def self.plugin(plugin_class, target_ruby: "4.0")
    configuration = Rigor::Configuration.new("target_ruby" => target_ruby)
    services = Rigor::Plugin::Services.new(reflection: Rigor::Reflection, type: Rigor::Type::Combinator,
                                           configuration: configuration)
    plugin_class.new(services: services)
  end

  def self.for(plugin_class, target_ruby: "4.0")
    plugin(plugin_class, target_ruby: target_ruby).method(:parse_source)
  end
end
