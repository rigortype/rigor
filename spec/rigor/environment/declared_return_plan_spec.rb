# frozen_string_literal: true

# Issue #4511 — `String#html_safe` answers `ActiveSupport::SafeBuffer` where another signature of the build declares
# that class under `String`, and `String` everywhere else. Rigor declares no `SafeBuffer` itself.
#
# The bundled signatures exist twice, as the gem overlay and as the plugin's `sig/`, so the examples run over both.
require "spec_helper"
require "tmpdir"
require "fileutils"
require "rigor/cache/store"

plugin_lib = File.expand_path("../../../plugins/rigor-activesupport-core-ext/lib", __dir__)
$LOAD_PATH.unshift(plugin_lib) unless $LOAD_PATH.include?(plugin_lib)
require "rigor-activesupport-core-ext"

RSpec.describe "issue #4511 String#html_safe and ActiveSupport::SafeBuffer" do
  root = File.expand_path("../../..", __dir__)
  sources = {
    "the gem overlay" => File.join(root, "data/gem_overlay/activesupport"),
    "the plugin's sig/" => File.join(root, "plugins/rigor-activesupport-core-ext/sig")
  }

  let(:safe_buffer) { "module ActiveSupport\n  class SafeBuffer < String\n  end\nend\n" }

  around { |example| Dir.mktmpdir("rigor-declared-return-") { |dir| Dir.chdir(dir) { example.run } } }

  def write(path, content)
    FileUtils.mkdir_p(File.dirname(path))
    File.write(path, content)
    File.dirname(File.expand_path(path))
  end

  def loader(bundled, project: nil, other: nil, plugin: nil, virtual_rbs: [])
    project &&= write("sig/project.rbs", project)
    other &&= write("gem_sig/other.rbs", other)
    plugin &&= write("plugin_sig/plugin.rbs", plugin)
    deferred = [bundled, plugin].compact
    Rigor::Environment::RbsLoader.new(
      libraries: [], signature_paths: [project, other].compact + deferred, deferred_signature_paths: deferred,
      project_signature_paths: [project].compact, virtual_rbs: virtual_rbs
    )
  end

  # The returns of `String#html_safe`, with the guard that `String` itself built and nothing failed.
  def returns(loader)
    method = loader.instance_method(class_name: "String", method_name: :html_safe)
    expect(loader.instance_method(class_name: "String", method_name: :squish)).not_to be_nil
    expect(loader.definition_build_failures).to be_empty
    method.method_types.map { |type| type.type.return_type.to_s }
  end

  sources.each do |label, bundled|
    context "with #{label}" do
      it "answers the SafeBuffer the project's sig/ declares" do
        expect(returns(loader(bundled, project: safe_buffer))).to eq(["::ActiveSupport::SafeBuffer"])
      end

      it "answers the SafeBuffer the project's inline RBS declares" do
        expect(returns(loader(bundled, virtual_rbs: [["virtual:lib/a.rb", safe_buffer]])))
          .to eq(["::ActiveSupport::SafeBuffer"])
      end

      it "answers the SafeBuffer a gem's signature declares" do
        expect(returns(loader(bundled, other: safe_buffer))).to eq(["::ActiveSupport::SafeBuffer"])
      end

      it "answers the SafeBuffer another plugin's signature declares" do
        expect(returns(loader(bundled, plugin: safe_buffer))).to eq(["::ActiveSupport::SafeBuffer"])
      end

      it "answers a SafeBuffer that inherits String through another class" do
        rbs = "class Text < String\nend\nclass ActiveSupport::SafeBuffer < Text\nend\n"
        expect(returns(loader(bundled, project: rbs))).to eq(["::ActiveSupport::SafeBuffer"])
      end

      it "answers String when nothing declares the class" do
        expect(returns(loader(bundled))).to eq(["::String"])
      end

      # Guard: the stub pass declares the class `Probe#a` names, and a stub is not a declaration.
      it "answers String when a project signature only names the class" do
        rbs = "class Probe\n  def a: () -> ActiveSupport::SafeBuffer\nend\n"
        expect(returns(loader(bundled, project: rbs))).to eq(["::String"])
      end

      # The stub pass resolves the unresolved environment a second time.
      it "keeps the answer when the build also stubs a missing type" do
        rbs = "#{safe_buffer}class Probe\n  def a: () -> Missing::Type\nend\n"
        expect(returns(loader(bundled, project: rbs))).to eq(["::ActiveSupport::SafeBuffer"])
      end

      # rbs 3.x fails the whole environment on this kind clash instead of dropping the file.
      it "answers String when the file declaring the class is dropped from the build",
         if: RBS::VERSION.start_with?("4.") do
        rbs = "#{safe_buffer}module String\nend\n"
        expect(returns(loader(bundled, project: rbs))).to eq(["::String"])
      end

      {
        "a class with no superclass" => "module ActiveSupport\n  class SafeBuffer\n  end\nend\n",
        "a class under another root" => "module ActiveSupport\n  class SafeBuffer < Array[String]\n  end\nend\n",
        "a generic class" => "module ActiveSupport\n  class SafeBuffer[T] < String\n  end\nend\n",
        "a module" => "module ActiveSupport\n  module SafeBuffer\n  end\nend\n",
        "a class alias" => "class Text < String\nend\nmodule ActiveSupport\n  class SafeBuffer = Text\nend\n"
      }.each do |shape, rbs|
        it "answers String when SafeBuffer is #{shape}" do
          expect(returns(loader(bundled, project: rbs))).to eq(["::String"])
        end
      end

      it "terminates on a superclass cycle" do
        rbs = "class Loop < ActiveSupport::SafeBuffer\nend\nclass ActiveSupport::SafeBuffer < Loop\nend\n"
        method = loader(bundled, project: rbs).instance_method(class_name: "String", method_name: :html_safe)
        expect(method.method_types.map(&:to_s)).to eq(["() -> ::String"])
      end

      it "leaves the project's own String#html_safe as written" do
        rbs = "#{safe_buffer}class String\n  def html_safe: () -> String\nend\n"
        expect(returns(loader(bundled, project: rbs))).to eq(["::String"])
      end

      it "composes with a gem's own String#html_safe" do
        rbs = "#{safe_buffer}class String\n  def html_safe: () -> ActiveSupport::SafeBuffer\nend\n"
        expect(returns(loader(bundled, other: rbs)).uniq).to eq(["::ActiveSupport::SafeBuffer"])
      end

      it "reads a bundled file reached through a symlink" do
        File.symlink(bundled, "linked")
        expect(returns(loader(File.expand_path("linked"), project: safe_buffer))).to eq(["::ActiveSupport::SafeBuffer"])
      end
    end
  end

  describe "through the runner" do
    let(:code) do
      <<~RUBY
        class Probe
          def buffer = "x".html_safe
          def str = "x".html_safe
          def int = "x".html_safe
        end
        "x".html_safe.upcase
        "x".html_safe.upcaze
        ActiveSupport::SafeBuffer.new("x").safe_concat("y") if $PROGRAM_NAME == "other"
      RUBY
    end
    let(:probe_rbs) do
      "class Probe\n  def buffer: () -> ActiveSupport::SafeBuffer\n  def str: () -> String\n  " \
        "def int: () -> Integer\nend\n"
    end
    let(:undeclared_rows) do
      [[2, "def.return-type-mismatch"], [4, "def.return-type-mismatch"], [7, "call.undefined-method"]]
    end

    before do
      write("Gemfile.lock", "GEM\n  remote: https://rubygems.org/\n  specs:\n    activesupport (7.1.3)\n\n" \
                            "PLATFORMS\n  ruby\n\nDEPENDENCIES\n  activesupport\n")
      write("code.rb", code)
      write("sig/probe.rbs", probe_rbs)
    end

    after { Rigor::Plugin.unregister! }

    def rows(plugins, cache_store: nil)
      Rigor::Plugin.unregister!
      requirer = lambda do |_name|
        Rigor::Plugin.register(Rigor::Plugin::ActivesupportCoreExt)
        true
      end
      configuration = Rigor::Configuration.new(
        "paths" => ["code.rb"], "signature_paths" => ["sig"], "plugins" => plugins,
        "bundler" => { "lockfile" => "Gemfile.lock", "auto_detect" => true }
      )
      result = guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: cache_store,
                                                       plugin_requirer: requirer))
      expect(result.diagnostics.map(&:rule)).not_to include("rbs.coverage.definition-build-failed")
      result.diagnostics.select { |d| File.basename(d.path) == "code.rb" }.map { |d| [d.line, d.rule] }
    end

    { "the overlay" => [], "the plugin" => ["rigor-activesupport-core-ext"] }.each do |label, plugins|
      it "accepts html_safe as the declared SafeBuffer and as String, and reports a typo, with #{label}" do
        write("sig/safe_buffer.rbs", safe_buffer + "class ActiveSupport::SafeBuffer\n  " \
                                                   "def safe_concat: (String) -> self\nend\n")
        found = rows(plugins)
        expect(found).to include([7, "call.undefined-method"])
        expect(found.map(&:first)).not_to include(2, 3, 6, 8)
      end

      # Guard: what every project without the declaration sees, unchanged.
      it "reports as before when nothing declares the class, with #{label}" do
        expect(rows(plugins)).to eq(undeclared_rows)
      end

      it "follows the declaration across cached runs, with #{label}" do
        store = -> { Rigor::Cache::Store.new(root: File.expand_path(".rigor/cache")) }
        expect(rows(plugins, cache_store: store.call)).to eq(undeclared_rows)
        write("sig/safe_buffer.rbs", safe_buffer)
        declared = rows(plugins)
        2.times { expect(rows(plugins, cache_store: store.call)).to eq(declared) }
        expect(declared.map(&:first)).not_to include(2)
        File.delete("sig/safe_buffer.rbs")
        expect(rows(plugins, cache_store: store.call)).to eq(undeclared_rows)
      end
    end
  end
end
