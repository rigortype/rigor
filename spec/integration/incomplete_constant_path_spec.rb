# frozen_string_literal: true

require "spec_helper"

# Issue #4123 — a constant path a syntax error left incomplete. `ConstantPathNode#full_name` raises an error class for
# it that Prism 2.0 renamed, and its last name can be missing.
RSpec.describe "an incomplete constant path" do
  include RunnerHelpers

  {
    "Foo::::Bar\n" => "a missing middle name",
    "Foo::.run(1)\n" => "a missing last name",
    "Foo::::Bar.run(1)\n" => "a missing middle name in a receiver",
    "a, Foo:: = 1, 2\n" => "a missing name in a write",
    "class Foo::::Bar\nend\n" => "a missing name in a class header",
    "class ::\nend\n" => "a class with no name",
    "module ::\nend\n" => "a module with no name",
    "class Shop\n  class ::\n  end\nend\n" => "a class with no name in a class body",
    "class Shop\n  module ::\n  end\nend\n" => "a module with no name in a class body",
    "def shop\n  class ::\n  end\nend\n" => "a class with no name in a def body",
    "def shop\n  module ::\n  end\nend\n" => "a module with no name in a def body"
  }.each do |source, shape|
    it "gives only its syntax error for #{shape}, and the other file keeps its own" do
      result = analyze(files: { "broken.rb" => source, "other.rb" => "1.upcasee\n" })
      broken, rest = result.diagnostics.partition { it.path.end_with?("broken.rb") }
      expect(broken).not_to be_empty
      expect(broken.map(&:rule).uniq).to eq(result.diagnostics.map(&:rule).uniq - ["call.undefined-method"])
      expect(rest.map(&:rule)).to eq(["call.undefined-method"])
    end
  end
end
