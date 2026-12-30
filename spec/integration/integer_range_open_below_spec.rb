# frozen_string_literal: true

# An integer range with no lower bound has a Symbol `min` (`Type::IntegerRange::NEG_INFINITY`).
# `OptimisticOrigin.size_bound?` called `min.zero?` on it, which raised NoMethodError, and `rigor check` reported
# `internal analyzer error` on a correct program (#4257 introduced the call). The program below narrows an Integer
# to a range open below and reads its truthiness; it must analyse with no crash and no diagnostic.

require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/configuration"

RSpec.describe "an integer range open below, tested for truthiness" do
  def program
    <<~RUBY
      def f(n)
        return unless n.is_a?(Integer)
        if n < 0
          m = n
          if m
            m
          end
        end
      end
    RUBY
  end

  def run_source(source)
    FileUtils.mkdir_p("lib")
    File.write(File.join("lib", "demo.rb"), source)
    configuration = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "workers" => 0)
    )
    guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib])
  end

  around do |example|
    Dir.mktmpdir("rigor-open-below-") { |dir| Dir.chdir(dir) { example.run } }
  end

  it "analyses without an internal analyzer error and reports nothing" do
    result = run_source(program)
    expect(result.diagnostics.map(&:message).grep(/internal analyzer error/)).to be_empty
    expect(result.diagnostics.map(&:qualified_rule).reject { |r| r == "dump.type" }).to be_empty
  end
end
