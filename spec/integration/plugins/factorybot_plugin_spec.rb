# frozen_string_literal: true

# Integration spec for `plugins/rigor-factorybot/`. Phase 1 (a) — self-contained validation of FactoryBot
# entry calls against a per-run factory index.

require "spec_helper"

FACTORYBOT_PLUGIN_LIB = File.expand_path("../../../plugins/rigor-factorybot/lib", __dir__)
# `ACTIVERECORD_PLUGIN_LIB` is also defined by `activerecord_plugin_spec.rb`. Guard against the double
# definition so running both specs in the same process does not warn `already initialized constant`.
unless defined?(ACTIVERECORD_PLUGIN_LIB)
  ACTIVERECORD_PLUGIN_LIB = File.expand_path("../../../plugins/rigor-activerecord/lib", __dir__)
end
$LOAD_PATH.unshift(FACTORYBOT_PLUGIN_LIB) unless $LOAD_PATH.include?(FACTORYBOT_PLUGIN_LIB)
$LOAD_PATH.unshift(ACTIVERECORD_PLUGIN_LIB) unless $LOAD_PATH.include?(ACTIVERECORD_PLUGIN_LIB)
require "rigor-factorybot"
require "rigor-activerecord"

PHASE1C_USERS_FACTORY = <<~RUBY
  FactoryBot.define do
    factory :user do
      name { "Alice" }
    end
  end
RUBY

PHASE1C_SCHEMA = <<~SCHEMA
  ActiveRecord::Schema.define do
    create_table :users do |t|
      t.string :name
      t.string :email
      t.string :role
    end
  end
SCHEMA

PHASE1C_USER_MODEL = "class User < ApplicationRecord\nend\n"

DEFAULT_USERS_FACTORY_RB = <<~RUBY
  FactoryBot.define do
    factory :user do
      name { "Alice" }
      email { "alice@example.com" }
      role { "member" }
    end

    factory :post do
      title { "Hello" }
      body { "" }
    end
  end
RUBY

RSpec.describe "plugins/rigor-factorybot" do
  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  let(:plugin_class) { Rigor::Plugin::Factorybot }

  describe "recognised entry calls" do
    it "emits a `factory-call` info trace for `FactoryBot.create(:user)`" do
      result = run_plugin(
        source: "FactoryBot.create(:user)\n",
        files: { "spec/factories/users.rb" => DEFAULT_USERS_FACTORY_RB }
      )
      info = plugin_diagnostics(result).find { |d| d.rule == "factory-call" }
      expect(info).not_to be_nil
      expect(info.severity).to eq(:info)
      expect(info.message).to include(":user")
      expect(info.message).to include("name, email, role")
    end

    it "recognises every entry method (build / build_stubbed / attributes_for / *_list)" do
      result = run_plugin(
        source: <<~RUBY,
          FactoryBot.build(:user)
          FactoryBot.build_stubbed(:user)
          FactoryBot.attributes_for(:user)
          FactoryBot.create_list(:user, 3)
        RUBY
        files: { "spec/factories/users.rb" => DEFAULT_USERS_FACTORY_RB }
      )
      infos = plugin_diagnostics(result).select { |d| d.rule == "factory-call" }
      expect(infos.length).to eq(4)
    end

    it "recognises the legacy FactoryGirl receiver" do
      result = run_plugin(
        source: "FactoryGirl.create(:user)\n",
        files: { "spec/factories/users.rb" => DEFAULT_USERS_FACTORY_RB }
      )
      info = plugin_diagnostics(result).find { |d| d.rule == "factory-call" }
      expect(info).not_to be_nil
    end

    it "stays silent on entry calls with non-literal factory names (passes through)" do
      result = run_plugin(
        source: <<~RUBY,
          name = :user
          FactoryBot.create(name)
        RUBY
        files: { "spec/factories/users.rb" => DEFAULT_USERS_FACTORY_RB }
      )
      diags = plugin_diagnostics(result)
      expect(diags).to be_empty
    end

    it "stays silent on plain `create(...)` calls (no FactoryBot receiver)" do
      result = run_plugin(
        source: "create(:user)\n",
        files: { "spec/factories/users.rb" => DEFAULT_USERS_FACTORY_RB }
      )
      diags = plugin_diagnostics(result)
      expect(diags).to be_empty
    end
  end

  # Issue #4117 — prism 2.x reports these two shapes and CRuby 4.0 compiles them; a factory file holding one
  # used to be skipped whole, so every call into it was an `unknown-factory` error.
  describe "a factory file holding a shape Ruby 4.0 accepts" do
    {
      "a constant compound-write inside a def" => "def self.sequence_start\n  FOO ||= 1\nend\n",
      "a def-level rescue into a constant" => "def self.sequence_start\n  load\nrescue => LAST_ERROR\nend\n"
    }.each do |shape, definition|
      it "keeps the factories of a file with #{shape}" do
        result = run_plugin(
          source: "FactoryBot.create(:user)\n",
          files: { "spec/factories/users.rb" => definition + DEFAULT_USERS_FACTORY_RB }
        )
        expect(plugin_diagnostics(result).map(&:rule)).to eq(["factory-call"])
      end
    end

    it "still skips a factory file with a syntax error" do
      result = run_plugin(
        source: "FactoryBot.create(:user)\nFactoryBot.create(:admin)\n",
        files: {
          "spec/factories/users.rb" => "def broken(\n#{DEFAULT_USERS_FACTORY_RB}",
          "spec/factories/admins.rb" => "FactoryBot.define do\n  factory :admin do\n  end\nend\n"
        }
      )
      expect(plugin_diagnostics(result).map(&:rule)).to contain_exactly("unknown-factory", "factory-call")
    end
  end

  describe "error diagnostics" do
    it "fires `unknown-factory` with a did-you-mean suggestion on a typo" do
      result = run_plugin(
        source: "FactoryBot.create(:usre)\n",
        files: { "spec/factories/users.rb" => DEFAULT_USERS_FACTORY_RB }
      )
      err = plugin_diagnostics(result).find { |d| d.rule == "unknown-factory" }
      expect(err).not_to be_nil
      expect(err.severity).to eq(:error)
      expect(err.message).to include(":usre")
      expect(err.message).to include("Did you mean `:user`?")
    end

    it "fires `unknown-attribute` with a did-you-mean suggestion on a typo'd kwarg" do
      result = run_plugin(
        source: "FactoryBot.create(:user, name: \"X\", rol: \"admin\")\n",
        files: { "spec/factories/users.rb" => DEFAULT_USERS_FACTORY_RB }
      )
      err = plugin_diagnostics(result).find { |d| d.rule == "unknown-attribute" }
      expect(err).not_to be_nil
      expect(err.severity).to eq(:error)
      expect(err.message).to include(":rol")
      expect(err.message).to include("Did you mean `:role`?")
    end

    it "passes a literal-key kwarg whose name matches a declared attribute" do
      result = run_plugin(
        source: "FactoryBot.create(:user, name: \"X\", email: \"a@b.c\")\n",
        files: { "spec/factories/users.rb" => DEFAULT_USERS_FACTORY_RB }
      )
      errs = plugin_diagnostics(result).select { |d| d.rule == "unknown-attribute" }
      expect(errs).to be_empty
    end
  end

  describe "factory discovery" do
    it "picks up factories from a single-file `spec/factories.rb`" do
      result = run_plugin(
        source: "FactoryBot.create(:user)\n",
        files: {
          "spec/factories.rb" => "FactoryBot.define do\n  factory :user do\n    name { 'X' }\n  end\nend\n"
        }
      )
      info = plugin_diagnostics(result).find { |d| d.rule == "factory-call" }
      expect(info).not_to be_nil
    end

    it "skips `add_attribute` and method_missing forms inside trait blocks (Phase 1 (a) limitation)" do
      result = run_plugin(
        source: "FactoryBot.create(:user, only_in_trait: true)\n",
        files: {
          "spec/factories/users.rb" => <<~RUBY
            FactoryBot.define do
              factory :user do
                name { "Alice" }
                trait :admin do
                  only_in_trait { true }
                end
              end
            end
          RUBY
        }
      )
      # `:only_in_trait` is declared inside `trait :admin do ... end`, which Phase 1 (a) doesn't recurse into.
      # Hence the kwarg surfaces as `unknown-attribute`.
      err = plugin_diagnostics(result).find { |d| d.rule == "unknown-attribute" }
      expect(err).not_to be_nil
    end
  end

  describe "Phase 1 (c) AR column cross-check" do
    def run_factorybot_with_ar(source)
      Rigor::Plugin.unregister!
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "spec", "factories"))
        FileUtils.mkdir_p(File.join(dir, "db"))
        FileUtils.mkdir_p(File.join(dir, "app", "models"))
        File.write(File.join(dir, "spec", "factories", "users.rb"), PHASE1C_USERS_FACTORY)
        File.write(File.join(dir, "db", "schema.rb"), PHASE1C_SCHEMA)
        File.write(File.join(dir, "app", "models", "user.rb"), PHASE1C_USER_MODEL)
        File.write(File.join(dir, "demo.rb"), source)
        configuration = Rigor::Configuration.new(
          Rigor::Configuration::DEFAULTS.merge(
            "paths" => [File.join(dir, "demo.rb")],
            "plugins" => %w[rigor-activerecord rigor-factorybot]
          )
        )
        Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: nil,
            plugin_requirer: lambda { |name|
              # #194 slice 2 — a bundled plugin now arrives as its engine-anchored absolute path; basename
              # recovers the gem name (a bare name passes through unchanged).
              case File.basename(name, ".rb")
              when "rigor-activerecord" then Rigor::Plugin.register(Rigor::Plugin::Activerecord)
              when "rigor-factorybot" then Rigor::Plugin.register(Rigor::Plugin::Factorybot)
              end
              true
            }
          )
          yield guarded_run(runner)
        end
      end
    end

    it "accepts a column-only kwarg that's NOT in the factory's declared attributes" do
      # The factory only declares `:name`. Without the AR cross-check, `:email` would surface as
      # unknown-attribute. With Phase 1 (c) the email column is in the model's index, so the kwarg is accepted.
      run_factorybot_with_ar("FactoryBot.create(:user, email: \"x@y.z\")\n") do |result|
        unknown = result.diagnostics.select do |d|
          d.source_family == "plugin.factorybot" && d.rule == "unknown-attribute"
        end
        expect(unknown).to be_empty
      end
    end

    it "still flags a kwarg that's neither a factory attr nor a model column" do
      run_factorybot_with_ar("FactoryBot.create(:user, totally_unknown: 42)\n") do |result|
        err = result.diagnostics.find do |d|
          d.source_family == "plugin.factorybot" && d.rule == "unknown-attribute"
        end
        expect(err).not_to be_nil
        expect(err.message).to include("totally_unknown")
      end
    end

    it "leaves the unknown-factory diagnostic firing on a typo'd factory name" do
      run_factorybot_with_ar("FactoryBot.create(:usre, email: \"x\")\n") do |result|
        err = result.diagnostics.find do |d|
          d.source_family == "plugin.factorybot" && d.rule == "unknown-factory"
        end
        expect(err).not_to be_nil
      end
    end
  end

  # Pillar 2 Slice 3 — factory definitions as struct-shape facts. The `:factory_index` ADR-9 publication now
  # carries per-factory `model_class` so downstream consumers (Slice 2's `let(:user) { create(:user) }` SUT
  # binding, future `rigor-shoulda-matchers`-style cross-checks) can map a factory name to a Ruby class.
  describe "Pillar 2 Slice 3 — factory entry model_class" do
    # Drives the FactoryDiscoverer directly via a temp dir. The full integration through `producer
    # :factory_index` is exercised by every downstream consumer spec (e.g. rspec_plugin_spec /
    # shoulda_matchers_plugin_spec patterns) — these focused tests pin the Entry shape change.
    def factory_index_for(files)
      Dir.mktmpdir do |dir|
        files.each do |relative, contents|
          full = File.join(dir, relative)
          FileUtils.mkdir_p(File.dirname(full))
          File.write(full, contents)
        end
        io = Class.new do
          def read_file(path) = File.read(path)
          # ADR-45 WD1b (#613) — the discoverer probes through the boundary now; the fake answers without
          # recording, which is all this shape-focused test needs.
          def file?(path) = File.file?(path)
          def directory?(path) = File.directory?(path)
        end.new
        Rigor::Plugin::Factorybot::FactoryDiscoverer.new(
          io_boundary: io,
          search_paths: files.keys.map { |relative| File.join(dir, relative) },
          parser: PluginSourceParser.for(Rigor::Plugin::Factorybot)
        ).discover
      end
    end

    it "inflects model_class from a simple factory name (:user → User)" do
      index = factory_index_for(
        "spec/factories/users.rb" => "FactoryBot.define do\n  factory :user do\n  end\nend\n"
      )
      expect(index.find("user").model_class).to eq("User")
    end

    it "camelizes snake_case factory names (:blog_post → BlogPost)" do
      index = factory_index_for(
        "spec/factories/blog_posts.rb" => "FactoryBot.define do\n  factory :blog_post do\n  end\nend\n"
      )
      expect(index.find("blog_post").model_class).to eq("BlogPost")
    end

    it "honours an explicit `class: <Const>` keyword option" do
      index = factory_index_for(
        "spec/factories/admin.rb" => <<~RUBY
          FactoryBot.define do
            factory :admin, class: AdminUser do
            end
          end
        RUBY
      )
      expect(index.find("admin").model_class).to eq("AdminUser")
    end

    it "honours an explicit `class: <ConstantPath>` keyword option" do
      index = factory_index_for(
        "spec/factories/admin.rb" => <<~RUBY
          FactoryBot.define do
            factory :admin, class: Accounts::AdminUser do
            end
          end
        RUBY
      )
      expect(index.find("admin").model_class).to eq("Accounts::AdminUser")
    end

    it "honours an explicit `class: \"<String>\"` keyword option" do
      index = factory_index_for(
        "spec/factories/admin.rb" => <<~RUBY
          FactoryBot.define do
            factory :admin, class: "Admin::Manager" do
            end
          end
        RUBY
      )
      expect(index.find("admin").model_class).to eq("Admin::Manager")
    end

    it "preserves attribute_names alongside the new model_class field" do
      index = factory_index_for(
        "spec/factories/users.rb" => <<~RUBY
          FactoryBot.define do
            factory :user do
              name  { "Alice" }
              email { "a@b" }
            end
          end
        RUBY
      )
      entry = index.find("user")
      expect(entry.attribute_names).to contain_exactly("name", "email")
      expect(entry.model_class).to eq("User")
    end
  end

  # Issue #4233 — a name kept the file's encoding and could not be joined to the UTF-8 message.
  describe "names in another encoding or spelled with escapes" do
    def diagnose(factory, source)
      plugin_diagnostics(run_plugin(source: source, files: { "spec/factories/users.rb" => factory }))
        .reject { |d| d.rule == "factory-call" }.map(&:message)
    end

    let(:latin_factory) do
      "# coding: iso-8859-1\nFactoryBot.define do\n  factory :user do\n    pr\xE9nom { 1 }\n  end\nend\n".b
    end

    it "accepts a declared attribute and reports an unknown one" do
      source = "# coding: iso-8859-1\nFactoryBot.create(:user, pr\xE9nom: 1)\n" \
               "FactoryBot.create(:user, pr\xE9nomz: 1)\n".b

      expect(diagnose(latin_factory, source)).to contain_exactly(
        "FactoryBot factory `:user` has no declared attribute `:prénomz`. Did you mean `:prénom`?"
      )
    end

    it "joins names from a factory and a call in another encoding, in both directions" do
      latin1 = ->(text) { "# coding: iso-8859-1\n#{text}".encode("ISO-8859-1").b }
      factory = "FactoryBot.define do\n  factory :usér do\n    prénom { 1 }\n  end\n  " \
                "factory :user do\n    prénom { 1 }\n  end\nend\n"
      source = "FactoryBot.create(:usérs)\nFactoryBot.create(:user, prénomz: 1)\n"

      [[factory, latin1.call(source)], [latin1.call(factory), source]].each do |factories, call|
        expect(diagnose(factories, call)).to contain_exactly(
          include("(:usérs) — factory not declared", "Did you mean `:usér`?"),
          "FactoryBot factory `:user` has no declared attribute `:prénomz`. Did you mean `:prénom`?"
        )
      end
    end

    it "traces a call to a factory in another encoding" do
      factory = "# coding: iso-8859-1\nFactoryBot.define do\n  factory :us\xE9r do\n    a { 1 }\n  end\nend\n".b
      result = run_plugin(source: "# coding: iso-8859-1\nFactoryBot.create(:us\xE9r)\n".b,
                          files: { "spec/factories/users.rb" => factory })

      expect(plugin_diagnostics(result).map(&:message))
        .to eq(["FactoryBot.create(:usér) — declared attributes: a."])
    end

    it "reports an unknown factory" do
      expect(diagnose(latin_factory, "# coding: iso-8859-1\nFactoryBot.create(:us\xE9r)\n".b))
        .to contain_exactly(include("FactoryBot.create(:usér) — factory not declared", "Did you mean `:user`?"))
    end

    it "reads an escaped attribute key by its value, and skips one with invalid bytes" do
      source = "# coding: us-ascii\nFactoryBot.create(:user, \"na\\x6de\": 1)\n" \
               "FactoryBot.create(:user, \"na\\xB1\": 1)\n"

      expect(diagnose(DEFAULT_USERS_FACTORY_RB, source)).to eq([])
    end
  end
end
