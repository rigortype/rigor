# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

# #3639 — `require` runs a gem's body once per process, and `Plugin.unregister!` (which the suite calls
# between examples) empties the registry without undoing it. A later load of the same gem by name then sees
# `require` no-op and nothing newly registered; it must still resolve the gem, whichever way the gem was
# first required. Each example writes its own gem, because a real `require` cannot be repeated.
RSpec.describe Rigor::Plugin::Loader do
  describe ".load after Plugin.unregister! (#3639)" do
    let(:configuration) { Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("plugins" => plugins)) }
    let(:services) do
      Rigor::Plugin::Services.new(reflection: Rigor::Reflection, type: Rigor::Type::Combinator,
                                  configuration: configuration)
    end
    let(:gem_lib) { Dir.mktmpdir("rigor-3639") }
    let(:suffix) { "#{Process.clock_gettime(Process::CLOCK_MONOTONIC, :nanosecond)}#{rand(1_000_000)}" }
    let(:gem_name) { "rigor-zz3639-#{suffix}" }
    let(:plugin_id) { "zz3639-#{suffix}" }
    let(:plugins) { [gem_name] }
    let(:real_requirer) { ->(name) { require File.join(gem_lib, "#{name}.rb") } }

    before do
      Rigor::Plugin.unregister!
      const = "Zz3639Plugin#{suffix}"
      FileUtils.mkdir_p(File.join(gem_lib, "zz3639"))
      File.write(File.join(gem_lib, "zz3639", "#{suffix}.rb"), <<~RUBY)
        class #{const} < Rigor::Plugin::Base
          manifest(id: #{plugin_id.inspect}, version: "0.1.0")
        end
        Rigor::Plugin.register(#{const})
      RUBY
      File.write(File.join(gem_lib, "#{gem_name}.rb"), "require_relative #{"zz3639/#{suffix}".inspect}\n")
    end

    after do
      Rigor::Plugin.unregister!
      FileUtils.rm_rf(gem_lib)
    end

    def load_registry
      described_class.load(configuration: configuration, services: services, requirer: real_requirer)
    end

    it "resolves a bare-name gem the loader first loaded" do
      expect(load_registry.ids).to eq([plugin_id])
      Rigor::Plugin.unregister!

      registry = load_registry

      expect(registry.load_errors).to be_empty
      expect(registry.ids).to eq([plugin_id])
    end

    it "resolves a bare-name gem required directly before any loader ran" do
      real_requirer.call(gem_name)
      Rigor::Plugin.unregister!

      registry = load_registry

      expect(registry.load_errors).to be_empty
      expect(registry.ids).to eq([plugin_id])
    end

    context "with an `id:` entry" do
      let(:plugins) { [{ "gem" => gem_name, "id" => plugin_id }] }

      it "resolves the id after the registry was emptied" do
        expect(load_registry.ids).to eq([plugin_id])
        Rigor::Plugin.unregister!

        registry = load_registry

        expect(registry.load_errors).to be_empty
        expect(registry.ids).to eq([plugin_id])
      end
    end

    # A meta-gem such as `rigor-rails` registers plugins whose files live outside its own `lib/`, and is
    # listed with `id:`. Only the memo its first load recorded names those, so the memo outlives the registry.
    context "with an `id:` entry for a plugin a meta-gem loads from outside its own lib directory" do
      let(:plugins) { [{ "gem" => gem_name, "id" => "#{plugin_id}-sibling" }] }

      def sibling_dir = "#{gem_lib}-sibling"

      before do
        FileUtils.mkdir_p(sibling_dir)
        File.write(File.join(sibling_dir, "sibling.rb"), <<~RUBY)
          class Zz3639Sibling#{suffix} < Rigor::Plugin::Base
            manifest(id: #{"#{plugin_id}-sibling".inspect}, version: "0.1.0")
          end
          Rigor::Plugin.register(Zz3639Sibling#{suffix})
        RUBY
        File.write(File.join(gem_lib, "#{gem_name}.rb"), "require #{File.join(sibling_dir, 'sibling.rb').inspect}\n",
                   mode: "a")
      end

      after { FileUtils.rm_rf(sibling_dir) }

      it "resolves the id after the registry was emptied" do
        expect(load_registry.ids).to eq(["#{plugin_id}-sibling"])
        Rigor::Plugin.unregister!

        registry = load_registry

        expect(registry.load_errors).to be_empty
        expect(registry.ids).to eq(["#{plugin_id}-sibling"])
      end
    end
  end

  # The order #3639 was reported from: a spec file requires `rigor-sorbet` at load time, the suite empties the
  # registry, then the dispatch-parity fixture's `.rigor.yml` loads the gem by its bare name.
  describe "the dispatch-parity fixture after `rigor-sorbet` was required and unregistered (#3639)" do
    it "loads the Sorbet plugin" do
      require described_class.bundled_plugin_path("rigor-sorbet")
      Rigor::Plugin.unregister!
      fixture = File.expand_path("../../integration/fixtures/dispatch_parity", __dir__)
      configuration = Dir.chdir(fixture) { Rigor::Configuration.load(".rigor.yml") }
      services = Rigor::Plugin::Services.new(reflection: Rigor::Reflection, type: Rigor::Type::Combinator,
                                             configuration: configuration)

      registry = described_class.load(configuration: configuration, services: services)

      expect(registry.load_errors).to be_empty
      expect(registry.ids).to eq(["sorbet"])
    ensure
      Rigor::Plugin.unregister!
    end
  end

  # A spec's fake requirer can record its fake class under a real gem's name (the topological-sort examples in
  # loader_spec.rb do, through a `stub_const` that ends with the example). Once the real gem is loaded, a
  # re-load serves the gem's own class, never the fake.
  describe "a real gem whose memo a fake requirer overwrote" do
    it "loads the gem's own plugin class" do
      require described_class.bundled_plugin_path("rigor-activerecord")
      Rigor::Plugin.unregister!
      fake = Class.new(Rigor::Plugin::Base) { manifest(id: "activerecord", version: "0.0.0") }
      stub_const("Zz3639FakeActiverecordPlugin", fake)
      configuration = Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge("plugins" => ["rigor-activerecord"])
      )
      services = Rigor::Plugin::Services.new(reflection: Rigor::Reflection, type: Rigor::Type::Combinator,
                                             configuration: configuration)
      fake_requirer = lambda { |_name|
        Rigor::Plugin.register(fake)
        true
      }
      expect(described_class.load(configuration: configuration, services: services, requirer: fake_requirer)
               .plugins.map(&:class)).to eq([fake])
      hide_const("Zz3639FakeActiverecordPlugin")
      Rigor::Plugin.unregister!

      registry = described_class.load(configuration: configuration, services: services)

      expect(registry.load_errors).to be_empty
      expect(registry.plugins.map(&:class)).to eq([Rigor::Plugin::Activerecord])
    ensure
      Rigor::Plugin.unregister!
    end
  end

  # The same no-op `require` outside the suite: `rigor-sassc` requires `rigor-ffi` itself, so a project listing
  # `rigor-sassc` before `rigor-ffi` reached the `rigor-ffi` entry with its `require` already satisfied and no
  # memo entry under that gem name, and lost the FFI plugin to "did not register any plugin".
  describe "an FFI sub-plugin listed before rigor-ffi" do
    it "loads both plugins" do
      Rigor::Plugin.unregister!
      configuration = Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge("plugins" => %w[rigor-sassc rigor-ffi])
      )
      services = Rigor::Plugin::Services.new(reflection: Rigor::Reflection, type: Rigor::Type::Combinator,
                                             configuration: configuration)

      registry = described_class.load(configuration: configuration, services: services)

      expect(registry.load_errors).to be_empty
      expect(registry.ids).to contain_exactly("sassc", "ffi")
    ensure
      Rigor::Plugin.unregister!
    end
  end
end
