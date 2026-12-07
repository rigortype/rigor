# frozen_string_literal: true

module Rigor
  # ADR-141 — which reader turns inline-RBS comments into declarations: the parser built into `rbs` 4.x
  # (`builtin`, the default) or the upstream `rbs-inline` gem (`rbs-inline`, an explicit fallback). One place
  # answers it, so the auto-wire gate in `Configuration::Loader` and the `rigor-rbs-inline` plugin cannot
  # disagree about what is available.
  #
  # Two switches staged the move (ADR-141 WD7), and both are on:
  #
  # - {builtin_implemented?} turns the built-in reader on for an explicit `reader: builtin`.
  # - {builtin_default?} makes it the implicit default: an unset `reader:` resolves to the built-in reader where
  #   it is available, else to the gem, else to none. It flipped last, in its own change, so setting it back to
  #   false reverts the flip alone and an unset `reader:` resolves to the gem again.
  #
  # They are readers over module state, not constants, so the self-check does not fold the dormant branches
  # away as always-falsey and a spec can stub them.
  module InlineRbsReader
    READERS = %w[builtin rbs-inline].freeze

    # The `rbs` release that gained `def self.` support and the non-ASCII offset fix, below which
    # `RBS::InlineParser` is not used (ADR-141 WD1).
    BUILTIN_MIN_RBS = "4.1.0"

    @builtin_implemented = true
    @builtin_default = true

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

      version_at_least?(rbs_version.to_s, BUILTIN_MIN_RBS)
    end

    # `version >= minimum` by RubyGems' ordering, without `Gem::Version`: its constructor reads a class variable a
    # non-main Ractor may not touch, and the plugin asks this while it builds, which may be inside one. Numeric
    # segments compare as numbers, and a letter segment (`4.1.0.pre1`) sorts below the release it precedes.
    def self.version_at_least?(version, minimum)
      left = version.scan(/\d+|[a-z]+/i)
      right = minimum.scan(/\d+|[a-z]+/i)
      [left.size, right.size].max.times do |index|
        a = left[index]
        b = right[index]
        order = version_segment_order(a, b)
        return order.positive? unless order.zero?
      end
      true
    end

    def self.version_segment_order(left, right)
      return 0 if left == right
      return -version_segment_order(right, left) if left.nil?

      # `left` is past the end of the other version: a trailing zero changes nothing, a number makes it newer and
      # a letter makes it a prerelease of the other.
      if right.nil?
        return -1 unless left.match?(/\A\d+\z/)

        return left.to_i.zero? ? 0 : 1
      end

      left_numeric = left.match?(/\A\d+\z/)
      right_numeric = right.match?(/\A\d+\z/)
      return left.to_i <=> right.to_i if left_numeric && right_numeric
      return left_numeric ? 1 : -1 if left_numeric != right_numeric

      left <=> right
    end
    private_class_method :version_at_least?, :version_segment_order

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
