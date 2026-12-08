# frozen_string_literal: true

# Issue #3597 — an interface the project declares INLINE is the project's own. The `rbs-inline` gem reader reads a
# `# @rbs!` block, so `_Honker` is declared in the file's virtual buffer and in no `sig/` file. The one-overload
# interface check runs for it (`Environment::ProjectAuthoredInterfaces`, the virtual-buffer arm).

require "spec_helper"
require "tmpdir"

unless defined?(RBS_INLINE_PLUGIN_LIB)
  RBS_INLINE_PLUGIN_LIB = File.expand_path(
    "../../../plugins/rigor-rbs-inline/lib", __dir__
  )
end
$LOAD_PATH.unshift(RBS_INLINE_PLUGIN_LIB) unless $LOAD_PATH.include?(RBS_INLINE_PLUGIN_LIB)
require "rigor-rbs-inline"

RSpec.describe "plugins/rigor-rbs-inline: an interface declared in an `@rbs!` block as a parameter (#3597)" do
  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  let(:plugin_class) { Rigor::Plugin::RbsInline }

  it "checks an argument against the inline interface" do
    source = <<~RUBY
      # rbs_inline: enabled

      # @rbs!
      #   interface _Honker
      #     def honk: () -> String
      #   end

      class Goat
        def bleat = "meh" #: String
      end

      class Goose
        def honk = "honk" #: String
      end

      class Yard
        # @rbs (_Honker h) -> String
        def call(h) = h.honk
      end

      Yard.new.call(Goose.new)
      Yard.new.call(Goat.new)
      Yard.new.call(1)
    RUBY
    entry = { "gem" => "rigor-rbs-inline", "config" => { "reader" => "rbs-inline" } }
    lines = run_plugin(plugin_entry: entry, source: source).diagnostics
                                                           .select { |d| d.rule == "call.argument-type-mismatch" }
                                                           .map(&:line)
    expect(lines).to eq([22, 23])
  end
end
