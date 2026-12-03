# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/configuration"

# ADR-116 WD14 F1 (#3575): a call on a `Rigor::Plugin` interface value (ADR-130 WD3) reads the member's
# `RBS::Extended` return override before it builds its `Resolved`, as the return path does. `other`, declared
# without one, is the control. Gate C's branch coverage cannot see the `||` this exit is;
# the parity row `interface_return_override` (#3645) pins it there, and this example pins it in the suite.
RSpec.describe "an interface member's return override (ADR-130 WD3)" do
  def run_check
    FileUtils.mkdir_p("lib")
    FileUtils.mkdir_p("sig")
    File.write(File.join("sig", "named.rbs"), <<~RBS)
      module Rigor
        module Plugin
          interface _Named
            %a{rigor:v1:return: non-empty-string}
            def name: () -> String
            def other: () -> String
          end
        end
      end

      class User
        def label: (Rigor::Plugin::_Named x) -> void
      end
    RBS
    File.write(File.join("lib", "user.rb"), <<~RUBY)
      class User
        def label(x)
          Rigor.dump_type(x.name)
          Rigor.dump_type(x.other)
        end
      end
    RUBY
    configuration = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "signature_paths" => %w[sig], "workers" => 0)
    )
    guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib])
  end

  around do |example|
    Dir.mktmpdir("rigor-interface-override-") { |dir| Dir.chdir(dir) { example.run } }
  end

  it "answers the override, and the declared return without one" do
    dumps = run_check.diagnostics.select { |d| d.qualified_rule == "dump.type" }
                     .map { |d| d.message.delete_prefix("dump_type: ") }
    expect(dumps).to eq(%w[non-empty-string String])
  end
end
