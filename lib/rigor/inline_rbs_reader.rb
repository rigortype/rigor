# frozen_string_literal: true

module Rigor
  # ADR-141 — which reader turns inline-RBS comments into declarations: the parser built into `rbs` 4.x
  # (`builtin`, the default) or the upstream `rbs-inline` gem (`rbs-inline`, an explicit fallback). One place
  # answers it, so the auto-wire gate in `Configuration::Loader` and the `rigor-rbs-inline` plugin cannot
  # disagree about what is available.
  #
  # The built-in reader itself lands in a later change (ADR-141 WD7), so the two switches below stay `false`
  # here and the selection resolves to the gem exactly as it did before this module existed:
  #
  # - {builtin_implemented?} turns the built-in reader on for an explicit `reader: builtin`.
  # - {builtin_default?} makes it the implicit default. It flips last, in its own change, so the flip can be
  #   reverted alone (WD7).
  #
  # They are readers over module state, not constants, so the self-check does not fold the dormant branches
  # away as always-falsey and a spec can stub them.
  module InlineRbsReader
    READERS = %w[builtin rbs-inline].freeze

    # The `rbs` release that gained `def self.` support and the non-ASCII offset fix, below which
    # `RBS::InlineParser` is not used (ADR-141 WD1).
    BUILTIN_MIN_RBS = "4.1.0"

    @builtin_implemented = false
    @builtin_default = false

    class << self
      attr_reader :builtin_implemented, :builtin_default

      alias builtin_implemented? builtin_implemented
      alias builtin_default? builtin_default
    end

    # `reader` is `:builtin`, `:gem`, or nil when no reader is available. `error` is a message when an
    # explicit `reader:` value cannot be honoured, and nil otherwise.
    Resolution = Data.define(:reader, :error)

    # ADR-141 WD1. `configured` is the plugin's `reader:` value, or nil when unset.
    def self.resolve(configured, builtin: builtin_available?, gem: gem_available?)
      case configured
      when nil then Resolution.new(reader: implicit_reader(builtin, gem), error: nil)
      when "builtin" then resolve_builtin(builtin)
      when "rbs-inline" then Resolution.new(reader: (gem ? :gem : nil), error: nil)
      else
        Resolution.new(
          reader: nil,
          error: "config key \"reader\" must be one of #{READERS.inspect}, got #{configured.inspect}"
        )
      end
    end

    # True when `RBS::InlineParser` can be used: the built-in reader is implemented and the resolved `rbs` is
    # 4.1.0 or newer. The version comes from RubyGems, not `::RBS::VERSION`: the auto-wire gate asks this while
    # the configuration loads, before `rbs` is required, and the probe must not load it.
    def self.builtin_available?(rbs_version: nil)
      return false unless builtin_implemented?

      # Read only once the switch is on: RubyGems module state is off limits to a non-main Ractor, and a
      # plugin builds inside one.
      rbs_version ||= resolved_rbs_version
      return false unless rbs_version

      Gem::Version.new(rbs_version.to_s) >= Gem::Version.new(BUILTIN_MIN_RBS)
    end

    def self.resolved_rbs_version
      Gem.loaded_specs["rbs"]&.version || Gem::Specification.find_by_name("rbs").version
    rescue Gem::LoadError
      nil
    end
    private_class_method :resolved_rbs_version

    # A probe with no load side effect: it does not `require` the library, only asks whether RubyGems can
    # resolve the name. `Gem::Specification.find_by_name` raises `Gem::MissingSpecError` (a `Gem::LoadError`)
    # when the gem is absent. ADR-90's project-bundle fallback resolves the same name at the plugin's own
    # `require` time.
    def self.gem_available?
      Gem::Specification.find_by_name("rbs-inline")
      true
    rescue Gem::LoadError
      false
    end

    # True when the implicit selection finds a reader — the condition ADR-93's auto-wire gate asks.
    def self.reader_available?
      !resolve(nil).reader.nil?
    end

    def self.implicit_reader(builtin, gem)
      return :builtin if builtin && builtin_default?

      gem ? :gem : nil
    end
    private_class_method :implicit_reader

    def self.resolve_builtin(builtin)
      return Resolution.new(reader: :builtin, error: nil) if builtin

      reason = if builtin_implemented?
                 "needs `rbs` #{BUILTIN_MIN_RBS} or newer"
               else
                 "is not implemented in this build yet"
               end
      Resolution.new(reader: nil, error: "config key \"reader\" is \"builtin\", but the built-in reader #{reason}; " \
                                         "use \"rbs-inline\"")
    end
    private_class_method :resolve_builtin
  end
end
