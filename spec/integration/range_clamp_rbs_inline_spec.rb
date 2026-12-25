# frozen_string_literal: true

# Issue #4199 — on rbs < 4.4 the `Range#clamp` overlay answered the receiver's element type for a `Range[untyped]`
# argument, so a method of the argument's bound type was reported as undefined. The program is the issue's, in a class
# and typed by inline annotations. The `sig/`-typed examples are in `ruby41_core_methods_spec.rb`, which CI also runs
# on rbs 3.x, where the plugin's gem is not installed.

require "spec_helper"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/configuration"

RSpec.describe "Range#clamp with a range argument under rbs-inline (#4199)" do
  around do |example|
    Dir.mktmpdir("rigor-range-clamp-") { |dir| Dir.chdir(dir) { example.run } }
  ensure
    Rigor::Plugin.unregister!
  end

  # Requires and registers the bundled plugin from source; see `arity_declared_source_method_spec.rb`.
  def require_rbs_inline_plugin
    plugin_lib = File.expand_path("../../plugins/rigor-rbs-inline/lib", __dir__)
    $LOAD_PATH.unshift(plugin_lib) unless $LOAD_PATH.include?(plugin_lib)
    require "rigor-rbs-inline"
    Rigor::Plugin.unregister!
    lambda do |_name|
      Rigor::Plugin.register(Rigor::Plugin::RbsInline)
      true
    end
  end

  def run_check(source)
    FileUtils.mkdir_p("lib")
    File.write(File.join("lib", "probe.rb"), source)
    plugin_requirer = require_rbs_inline_plugin
    configuration = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge(
        "paths" => %w[lib], "workers" => 0,
        "plugins" => [{ "gem" => "rigor-rbs-inline", "id" => "rbs-inline" }]
      )
    )
    guarded_run(
      Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil, plugin_requirer: plugin_requirer),
      %w[lib]
    )
  end

  # rbs 4.4.0 declares the method itself, and its `Range[E | T]` reads the union.
  let(:range_form) do
    Gem::Version.new(RBS::VERSION) < Gem::Version.new("4.4") ? "Range[Dynamic[top]]" : "Range[Dynamic[top] | Integer]"
  end

  it "reports nothing on the issue's program, and still reads the inline types" do
    result = run_check(<<~RUBY)
      # rbs_inline: enabled

      class Probe
        # @rbs r: Range[Integer]
        # @rbs ru: Range[untyped]
        # @rbs u: untyped
        def probe(r, ru, u)
          r.clamp(ru).begin.nan?
          r.clamp(u..5).begin.nan?
          r.clamp(ru).no_such_method
        end
      end
    RUBY

    expect(result.diagnostics.map { |d| [d.line, d.qualified_rule, d.message] }).to eq(
      [[10, "call.undefined-method", "undefined method `no_such_method' for #{range_form}"]]
    )
  end
end
