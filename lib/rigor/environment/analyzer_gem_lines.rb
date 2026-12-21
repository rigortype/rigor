# frozen_string_literal: true

module Rigor
  class Environment
    # Issue #4110 — the default libraries whose RBS comes from a gem Rigor itself runs on, and the check that drops
    # one when the project's lockfile locks that gem on a different release line.
    #
    # `prism` and `rbs` load through {DEFAULT_LIBRARIES}, so their signatures are the ones shipped with the copy of
    # each gem the ANALYZER runs on, and the project's bundle copy is skipped ({BundleSigDiscovery::SKIPPED_GEMS_BY_DEFAULT})
    # so the two never double-declare. That is right while both copies are on one release line. Across a major the
    # API differs (prism 2.x adds `ParseResult#continuable?` and drops `ParseResult#attach_comments!`), and judging
    # the project's calls against the analyzer's RBS reports `call.undefined-method` on correct code. So when the
    # lockfile locks one of these gems on another major, the library is not loaded: the gem is then an RBS-less
    # locked gem, its constants resolve through the missing-gem path, and calls on its receivers read
    # `Dynamic[top]` (ADR-5). The project's own copy of the RBS is not loaded in its place.
    module AnalyzerGemLines
      # Library name → the version of the gem this process runs on. Both gems are loaded by the time an
      # environment is built (the parser and the RBS loader), so the constants are read, not `Gem.loaded_specs`,
      # which a non-main Ractor may not touch.
      def self.running_versions
        {
          "prism" => defined?(::Prism::VERSION) ? ::Prism::VERSION : nil,
          "rbs" => defined?(::RBS::VERSION) ? ::RBS::VERSION : nil
        }
      end

      # Library → the default libraries whose signatures name its types. The `rbs` gem's `sig/` writes
      # `Prism::Location` and friends without declaring `prism` in its manifest, so without `prism` every such
      # class fails its definition build and warns. Dropping `prism` drops these with it.
      DEPENDENTS = { "prism" => %w[rbs].freeze }.freeze

      # The library names among `prism` / `rbs` whose locked version in `locked_gems` (a
      # {LockfileResolver.locked_gems} map) has a different major than `running` reports, plus their
      # {DEPENDENTS}. A gem the lockfile does not lock, or whose version either side cannot parse, is kept.
      def self.mismatched(locked_gems, running: running_versions)
        return [] if locked_gems.nil? || locked_gems.empty?

        names = running.filter_map do |name, version|
          locked = locked_gems[name]
          next unless locked && version

          locked_major = major(locked.version)
          running_major = major(version)
          name if locked_major && running_major && locked_major != running_major
        end
        names.flat_map { |name| [name, *DEPENDENTS.fetch(name, [])] }.uniq
      end

      def self.major(version)
        Integer(version.to_s[/\A\d+/], exception: false)
      end
      private_class_method :major
    end
  end
end
