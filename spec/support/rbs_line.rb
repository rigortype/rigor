# frozen_string_literal: true

# Issue #4102 — rbs 4.3 changed a set of core signatures that some specs pin through inference. The gemspec
# supports `rbs >= 3.0, < 5.0`, so a spec whose answer follows one of those signatures reads the installed line
# here instead of hard-coding either side. CI's `rbs-compat` job runs `spec/rigor/environment` and the few specs its
# matrix names, so an arm outside them was verified locally only, a gap #4111 tracks.
module RbsLine
  V4_3 = Gem::Version.new("4.3.0")
  V4_4 = Gem::Version.new("4.4.0")

  # @return true on rbs 4.3 or later.
  def self.v4_3?
    Gem::Version.new(::RBS::VERSION) >= V4_3
  end

  # @return true on rbs 4.4 or later, which declares Ruby 4.1's core methods itself.
  def self.v4_4?
    Gem::Version.new(::RBS::VERSION) >= V4_4
  end
end
