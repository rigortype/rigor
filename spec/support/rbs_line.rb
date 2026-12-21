# frozen_string_literal: true

# Issue #4102 — rbs 4.3 changed a set of core signatures that some specs pin through inference. The gemspec
# supports `rbs >= 3.0, < 5.0` and CI's `rbs-compat` job runs the 3.x line too, so a spec whose answer
# follows one of those signatures reads the installed line here instead of hard-coding either side.
module RbsLine
  V4_3 = Gem::Version.new("4.3.0")

  # @return true on rbs 4.3 or later.
  def self.v4_3?
    Gem::Version.new(::RBS::VERSION) >= V4_3
  end
end
