# frozen_string_literal: true

# Integration spec for `plugins/rigor-rails-i18n/`. Tier 1B of the Rails plugins roadmap. Reads
# `config/locales/*.yml`, builds a flat `dotted_key` catalogue per locale, and validates every literal-string
# `t(...)` / `I18n.t(...)` call site.

require "spec_helper"

RAILS_I18N_PLUGIN_LIB = File.expand_path("../../../plugins/rigor-rails-i18n/lib", __dir__)
$LOAD_PATH.unshift(RAILS_I18N_PLUGIN_LIB) unless $LOAD_PATH.include?(RAILS_I18N_PLUGIN_LIB)
require "rigor-rails-i18n"

# `%{name}` is the I18n interpolation placeholder syntax — RuboCop's `Style/FormatStringToken` would prefer
# `%<name>s`, but here the YAML payload is data the plugin parses, not a Ruby format string.
# rubocop:disable-next Style/FormatStringToken
DEFAULT_LOCALES = {
  "config/locales/en.yml" => <<~YAML,
    en:
      users:
        welcome: "Welcome, %{name}"
        bye: "Bye"
      errors:
        messages:
          blank: "can't be blank"
  YAML
  "config/locales/ja.yml" => <<~YAML
    ja:
      users:
        welcome: "ようこそ、%{name}さん"
        bye: "さようなら"
  YAML
}.freeze

RSpec.describe "plugins/rigor-rails-i18n" do
  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  let(:plugin_class) { Rigor::Plugin::RailsI18n }

  # Opt into the shared per-process `Cache::Store`. The plugin's `:locale_index` producer now passes an
  # explicit `glob_descriptor` covering `config/locales/**/*.{yml,yaml}`, so cache entries invalidate when
  # locale YAML files differ between examples — letting the malformed-YAML test surface a fresh load error
  # rather than reading a healthy cache entry left over from a prior valid-YAML example.
  let(:default_run_plugin_cache_store) { :shared }

  describe "recognised translation calls" do
    it "emits an info diagnostic for `t('users.welcome')` listing the resolving locales" do
      result = run_plugin(
        source: "t('users.welcome', name: 'Alice')\n",
        files: DEFAULT_LOCALES
      )
      info = plugin_diagnostics(result).find { |d| d.rule == "translation-call" }
      expect(info).not_to be_nil
      expect(info.severity).to eq(:info)
      expect(info.message).to include("users.welcome")
      expect(info.message).to include("en")
      expect(info.message).to include("ja")
    end

    it "recognises `I18n.t(...)` and `I18n.translate(...)` shapes" do
      result = run_plugin(
        source: "I18n.t('users.bye')\nI18n.translate('users.bye')\n",
        files: DEFAULT_LOCALES
      )
      infos = plugin_diagnostics(result).select { |d| d.rule == "translation-call" }
      expect(infos.size).to eq(2)
    end

    it "silently passes through calls with non-literal keys" do
      result = run_plugin(
        source: "key = 'users.welcome'\nt(key, name: 'Alice')\n",
        files: DEFAULT_LOCALES
      )
      diags = plugin_diagnostics(result)
      expect(diags.select { |d| d.rule == "translation-call" }).to be_empty
      expect(diags.select { |d| d.rule == "unknown-key" }).to be_empty
    end
  end

  describe "unknown-key diagnostics" do
    it "flags a key that is missing in every locale and suggests a near match" do
      result = run_plugin(
        source: "t('users.welcom')\n",
        files: DEFAULT_LOCALES
      )
      err = plugin_diagnostics(result).find { |d| d.rule == "unknown-key" }
      expect(err).not_to be_nil
      expect(err.message).to include("users.welcom")
      expect(err.message).to include("users.welcome")
    end

    it "accepts a pluralization namespace whose CLDR subkeys exist" do
      # Mastodon-derived regression: `t('accounts.posts', count: n)` resolves through `accounts.posts.{one,other}`.
      # The parent `accounts.posts` itself has no leaf value, but it IS a valid pluralization namespace.
      result = run_plugin(
        source: "t('accounts.posts', count: 3)\n",
        files: {
          # rubocop:disable-next Style/FormatStringToken -- I18n YAML uses %{count}, not annotated form
          "config/locales/en.yml" => <<~YAML
            en:
              accounts:
                posts:
                  one: "%{count} post"
                  other: "%{count} posts"
          YAML
        }
      )
      diags = plugin_diagnostics(result)
      expect(diags.select { |d| d.rule == "unknown-key" }).to be_empty
    end
  end

  describe "missing-locale diagnostics" do
    let(:plugin_entry_with_ja) do
      {
        "gem" => "rigor-rails-i18n",
        "config" => { "configured_locales" => %w[en ja] }
      }
    end

    it "flags a key that resolves only in some configured locales" do
      result = run_plugin(
        source: "t('errors.messages.blank')\n",
        files: DEFAULT_LOCALES,
        plugin_entry: plugin_entry_with_ja
      )
      missing = plugin_diagnostics(result).find { |d| d.rule == "missing-locale" }
      expect(missing).not_to be_nil
      expect(missing.message).to include("ja")
    end

    it "suppresses `missing-locale` when the call passes `default:`" do
      result = run_plugin(
        source: "t('errors.messages.blank', default: 'fallback')\n",
        files: DEFAULT_LOCALES,
        plugin_entry: plugin_entry_with_ja
      )
      expect(plugin_diagnostics(result).select { |d| d.rule == "missing-locale" }).to be_empty
    end
  end

  describe "interpolation diagnostics" do
    it "flags a missing required interpolation" do
      result = run_plugin(
        source: "t('users.welcome')\n",
        files: DEFAULT_LOCALES
      )
      err = plugin_diagnostics(result).find { |d| d.rule == "wrong-interpolation" }
      expect(err).not_to be_nil
      expect(err.message).to include("name")
    end

    it "warns about an extra interpolation key not used by any locale's value" do
      result = run_plugin(
        source: "t('users.welcome', name: 'Alice', extra: 'unused')\n",
        files: DEFAULT_LOCALES
      )
      warn = plugin_diagnostics(result).find { |d| d.rule == "extra-interpolation" }
      expect(warn).not_to be_nil
      expect(warn.message).to include("extra")
    end

    it "ignores reserved I18n option keys (default:, scope:, locale:, count:)" do
      result = run_plugin(
        source: "t('users.bye', default: 'bye', scope: :other, locale: :en, count: 1)\n",
        files: DEFAULT_LOCALES
      )
      expect(plugin_diagnostics(result).select { |d| d.rule == "extra-interpolation" }).to be_empty
    end
  end

  describe "lazy key expansion" do
    let(:controller_locales) do
      {
        "config/locales/en.yml" => <<~YAML
          en:
            users:
              show:
                qr_code_expired: "QR code has expired"
              index:
                title: "Users"
            admin:
              reports:
                index:
                  heading: "Reports"
        YAML
      }
    end

    it "expands `.key` in a controller action to `controller.action.key`" do
      ctrl_source = <<~RUBY
        class UsersController
          def show
            t(".qr_code_expired")
          end
        end
      RUBY
      result = run_plugin(
        source: "# noop\n",
        files: controller_locales.merge("app/controllers/users_controller.rb" => ctrl_source),
        paths: ["app/controllers/users_controller.rb"]
      )
      diags = plugin_diagnostics(result)
      expect(diags.select { |d| d.rule == "unknown-key" }).to be_empty
      info = diags.find { |d| d.rule == "translation-call" }
      expect(info).not_to be_nil
      expect(info.message).to include("users.show.qr_code_expired")
    end

    it "expands `.key` for a namespaced controller (admin/reports_controller.rb)" do
      ctrl_source = <<~RUBY
        module Admin
          class ReportsController
            def index
              t(".heading")
            end
          end
        end
      RUBY
      result = run_plugin(
        source: "# noop\n",
        files: controller_locales.merge("app/controllers/admin/reports_controller.rb" => ctrl_source),
        paths: ["app/controllers/admin/reports_controller.rb"]
      )
      diags = plugin_diagnostics(result)
      expect(diags.select { |d| d.rule == "unknown-key" }).to be_empty
      info = diags.find { |d| d.rule == "translation-call" }
      expect(info).not_to be_nil
      expect(info.message).to include("admin.reports.index.heading")
    end

    it "silently skips a lazy key used outside any controller file" do
      result = run_plugin(
        source: "t('.title')\n",
        files: controller_locales
      )
      diags = plugin_diagnostics(result)
      expect(diags.select { |d| d.rule == "unknown-key" }).to be_empty
      expect(diags.select { |d| d.rule == "translation-call" }).to be_empty
    end

    it "silently skips a lazy key at the top level of a controller file (no enclosing def)" do
      ctrl_source = "LABEL = t(\".title\")\n"
      result = run_plugin(
        source: "# noop\n",
        files: controller_locales.merge("app/controllers/users_controller.rb" => ctrl_source),
        paths: ["app/controllers/users_controller.rb"]
      )
      diags = plugin_diagnostics(result)
      expect(diags.select { |d| d.rule == "unknown-key" }).to be_empty
    end

    it "flags a lazy key that does not exist in the locale after expansion" do
      ctrl_source = <<~RUBY
        class UsersController
          def show
            t(".nonexistent_key")
          end
        end
      RUBY
      result = run_plugin(
        source: "# noop\n",
        files: controller_locales.merge("app/controllers/users_controller.rb" => ctrl_source),
        paths: ["app/controllers/users_controller.rb"]
      )
      err = plugin_diagnostics(result).find { |d| d.rule == "unknown-key" }
      expect(err).not_to be_nil
      expect(err.message).to include("users.show.nonexistent_key")
    end
  end

  describe "view template lazy key expansion" do
    # Use per-test cache to avoid cross-test pollution from the shared cache store (view_diagnostics is a new
    # producer and the shared cache doesn't know how to invalidate it across different tmpdir-based tests).
    let(:default_run_plugin_cache_store) { nil }

    # rubocop:disable-next Style/FormatStringToken
    let(:view_locales) do
      {
        "config/locales/en.yml" => <<~YAML
          en:
            setting:
              index:
                title: "Settings"
                push_notification: "Push Notification"
                greeting: "Hello, %{name}"
            home:
              index:
                title: "Welcome"
            admin:
              users:
                new:
                  heading: "New User"
            users:
              form:
                label: "Label"
            profiles:
              index:
                mobile_title: "Mobile Welcome"
            talks:
              card:
                title: "Talk Title"
                nested:
                  deep:
                    key: "Deep"
        YAML
      }
    end

    it "expands `t('.title')` in a view to `<scope>.<key>`" do
      result = run_plugin(
        source: "# noop\n",
        files: view_locales.merge(
          "app/views/setting/index.html.erb" => "<%= t('.title') %>\n"
        )
      )
      diags = plugin_diagnostics(result)
      info = diags.find { |d| d.rule == "translation-call" && d.message.include?("setting.index.title") }
      expect(info).not_to be_nil
    end

    it "flags a lazy key in a view that does not exist in any locale" do
      result = run_plugin(
        source: "# noop\n",
        files: view_locales.merge(
          "app/views/setting/index.html.erb" => "<h1><%= t('.nonexistent') %></h1>\n"
        )
      )
      diags = plugin_diagnostics(result)
      err = diags.find { |d| d.rule == "unknown-key" && d.message.include?("setting.index.nonexistent") }
      expect(err).not_to be_nil
    end

    it "scans Haml templates for lazy keys" do
      result = run_plugin(
        source: "# noop\n",
        files: view_locales.merge(
          "app/views/home/index.html.haml" => "= t('.title')\n"
        )
      )
      diags = plugin_diagnostics(result)
      info = diags.find { |d| d.rule == "translation-call" && d.message.include?("home.index.title") }
      expect(info).not_to be_nil
    end

    it "expands lazy keys in namespaced view paths" do
      result = run_plugin(
        source: "# noop\n",
        files: view_locales.merge(
          "app/views/admin/users/new.html.erb" => "<h2><%= t('.heading') %></h2>\n"
        )
      )
      diags = plugin_diagnostics(result)
      info = diags.find { |d| d.rule == "translation-call" && d.message.include?("admin.users.new.heading") }
      expect(info).not_to be_nil
    end

    it "recognises `I18n.t('.key')` in view templates" do
      result = run_plugin(
        source: "# noop\n",
        files: view_locales.merge(
          "app/views/setting/index.html.erb" => "<%= I18n.t('.push_notification') %>\n"
        )
      )
      diags = plugin_diagnostics(result)
      info = diags.find { |d| d.rule == "translation-call" && d.message.include?("setting.index.push_notification") }
      expect(info).not_to be_nil
    end

    it "scans multiple view files for lazy keys" do
      result = run_plugin(
        source: "# noop\n",
        files: view_locales.merge(
          "app/views/setting/index.html.erb" => "<%= t('.title') %>\n",
          "app/views/home/index.html.erb" => "<%= t('.title') %>\n"
        )
      )
      diags = plugin_diagnostics(result)
      infos = diags.select { |d| d.rule == "translation-call" }
      expect(infos.size).to eq(2)
    end

    it "silently skips view files with no lazy keys" do
      result = run_plugin(
        source: "# noop\n",
        files: view_locales.merge(
          "app/views/home/index.html.erb" => "<h1>Static content</h1>\n"
        )
      )
      diags = plugin_diagnostics(result)
      expect(diags.select { |d| d.rule == "translation-call" }).to be_empty
    end

    it "silently skips view files outside view_search_paths" do
      result = run_plugin(
        source: "# noop\n",
        files: view_locales
      )
      diags = plugin_diagnostics(result)
      expect(diags.select { |d| d.rule == "translation-call" }).to be_empty
    end

    it "strips the leading underscore from partial templates" do
      result = run_plugin(
        source: "# noop\n",
        files: view_locales.merge(
          "app/views/users/_form.html.erb" => "<%= t('.label') %>\n"
        )
      )
      diags = plugin_diagnostics(result)
      info = diags.find { |d| d.rule == "translation-call" && d.message.include?("users.form.label") }
      expect(info).not_to be_nil
    end

    it "strips the variant suffix from view paths" do
      result = run_plugin(
        source: "# noop\n",
        files: view_locales.merge(
          "app/views/profiles/index.html+mobile.erb" => "<%= t('.mobile_title') %>\n"
        )
      )
      diags = plugin_diagnostics(result)
      info = diags.find { |d| d.rule == "translation-call" && d.message.include?("profiles.index.mobile_title") }
      expect(info).not_to be_nil
    end

    it "scans Slim templates for lazy keys" do
      result = run_plugin(
        source: "# noop\n",
        files: view_locales.merge(
          "app/views/talks/_card.html.slim" => "= t('.title')\n"
        )
      )
      diags = plugin_diagnostics(result)
      info = diags.find { |d| d.rule == "translation-call" && d.message.include?("talks.card.title") }
      expect(info).not_to be_nil
    end

    it "extracts lazy keys from calls with interpolation arguments" do
      result = run_plugin(
        source: "# noop\n",
        files: view_locales.merge(
          "app/views/setting/index.html.erb" => "<%= t('.greeting', name: @user.name) %>\n"
        )
      )
      diags = plugin_diagnostics(result)
      info = diags.find { |d| d.rule == "translation-call" && d.message.include?("setting.index.greeting") }
      expect(info).not_to be_nil
    end

    it "expands nested dotted lazy keys" do
      result = run_plugin(
        source: "# noop\n",
        files: view_locales.merge(
          "app/views/talks/_card.html.erb" => "<%= t('.nested.deep.key') %>\n"
        )
      )
      diags = plugin_diagnostics(result)
      info = diags.find { |d| d.rule == "translation-call" && d.message.include?("talks.card.nested.deep.key") }
      expect(info).not_to be_nil
    end

    # Issue #1060 — the view scan is registered through `#emit_once`, so it is emitted once per RUN at each
    # row's own view position. It used to be returned from whichever file a plugin instance analysed first,
    # behind a per-instance flag, which `--workers 2` turned into two copies of every view row.
    describe "under the fork pool" do
      def view_rows_for(dir, workers:)
        configuration = build_plugin_configuration(
          dir: dir, plugin_entry: default_plugin_entry, paths: Array.new(6) { |i| "file_#{i}.rb" }
        )
        runner = Rigor::Analysis::Runner.new(
          configuration: configuration, cache_store: nil, plugin_requirer: build_plugin_requirer,
          **(workers ? { workers: workers } : {})
        )
        diagnostics = Dir.chdir(dir) { guarded_run(runner).diagnostics }
        expect(diagnostics.map(&:rule)).not_to include("pool-degraded")
        diagnostics.select { |d| d.source_family == "plugin.rails-i18n" && d.path.start_with?("app/views/") }
                   .map { |d| [d.path, d.line, d.column, d.severity, d.rule, d.message] }
      end

      it "emits each view row exactly once, at its view position, identically sequential and pooled" do
        Dir.mktmpdir do |dir|
          materialize_files(dir, view_locales.merge(
                                   "app/views/setting/index.html.erb" => "<h1><%= t('.nonexistent') %></h1>\n",
                                   "app/views/home/index.html.erb" => "<%= t('.title') %>\n"
                                 ))
          6.times { |i| File.write(File.join(dir, "file_#{i}.rb"), "x_#{i} = #{i}\n") }

          sequential = view_rows_for(dir, workers: nil)
          pooled = view_rows_for(dir, workers: 2)

          expect(sequential.map(&:first)).to contain_exactly("app/views/home/index.html.erb",
                                                             "app/views/setting/index.html.erb")
          expect(sequential.map { |row| row[4] }).to contain_exactly("translation-call", "unknown-key")
          expect(pooled).to eq(sequential)
        end
      end
    end
  end

  describe "load errors" do
    it "emits a `load-error` warning for a malformed YAML file" do
      malformed_yaml = "en:\n  bad:\n :: oops"
      files = { "config/locales/bad.yml" => malformed_yaml }
      result = run_plugin(
        source: "# noop\n",
        files: files
      )
      load_err = plugin_diagnostics(result).find { |d| d.rule == "load-error" }
      expect(load_err).not_to be_nil
      expect(load_err.message).to include("YAML syntax error")
      expect(load_err.message).to include("bad.yml")
    end
  end

  describe "configuration" do
    let(:custom_files) do
      {
        "i18n/en.yml" => <<~YAML
          en:
            greeting: "Hello"
        YAML
      }
    end

    let(:custom_plugin_entry) do
      {
        "gem" => "rigor-rails-i18n",
        "config" => { "locale_search_paths" => ["i18n"] }
      }
    end

    it "respects custom `locale_search_paths`" do
      result = run_plugin(
        source: "t('greeting')\n",
        files: custom_files,
        plugin_entry: custom_plugin_entry
      )
      info = plugin_diagnostics(result).find { |d| d.rule == "translation-call" }
      expect(info).not_to be_nil
    end
  end

  # Issue #1821 — `"\xff".to_sym` raises EncodingError; an option key no Symbol holds is not collected.
  describe "an options hash with an invalid-byte String key" do
    it "collects only the keys a Symbol can hold" do
      call_node = Prism.parse("t(\"x\", \"\\xff\" => 1, ok: 2)").value.statements.body.first
      options = Rigor::Plugin::RailsI18n::Analyzer.options_hash(call_node)
      expect(options.fetch(:all_keys)).to eq(Set[:ok])
    end
  end

  # Issue #4221 — the key reached the spell checker, whose `ArgumentError` dropped every other key of the file.
  it "keeps the other keys' diagnostics beside a key with invalid bytes" do
    result = run_plugin(source: "I18n.t(\"a.\\xff\")\nI18n.t(\"users.nope\")\n",
                        files: { "config/locales/en.yml" => "en:\n  users:\n    name: Name\n" })

    expect(plugin_diagnostics(result).map(&:rule)).to eq(["unknown-key"])
    expect(plugin_diagnostics(result).first.message).to include("users.nope")
  end

  it "reads the other interpolation keys beside one with invalid bytes" do
    source = "# coding: us-ascii\nI18n.t(\"hello\", :\"a\\xB1\" => 1, name: 2)\nI18n.t(\"hello\", nope: 1)\n"
    locale = "en:\n  hello: \"Hi %{name}\"\n" # rubocop:disable Style/FormatStringToken
    result = run_plugin(source: source, files: { "config/locales/en.yml" => locale })

    expect(plugin_diagnostics(result).map { |d| [d.line, d.rule] })
      .to eq([[2, "translation-call"], [3, "translation-call"], [3, "wrong-interpolation"], [3, "extra-interpolation"]])
  end

  it "reports a key and an interpolation of another encoding beside the UTF-8 locale file" do
    source = "# coding: iso-8859-1\nI18n.t(\"caf\xE9\")\nI18n.t(\"nope\")\nI18n.t(\"hello\", pr\xE9nom: 1)\n".b
    locale = "en:\n  café: Coffee\n  hello: \"Hi %{prénom}\"\n"
    result = run_plugin(source: source, files: { "config/locales/en.yml" => locale })

    expect(plugin_diagnostics(result).map { |d| [d.line, d.rule] })
      .to include([2, "unknown-key"], [3, "unknown-key"], [4, "wrong-interpolation"])
  end
end
