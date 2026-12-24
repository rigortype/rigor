# frozen_string_literal: true

# Integration spec for `plugins/rigor-actionmailer/`. Tier 1C of the Rails plugins roadmap. Discovers
# ActionMailer subclasses by walking `app/mailers/` and validates `Mailer.action(args)` call shape (method
# exists, arity matches) and view template existence.

require "spec_helper"

ACTIONMAILER_PLUGIN_LIB = File.expand_path("../../../plugins/rigor-actionmailer/lib", __dir__)
$LOAD_PATH.unshift(ACTIONMAILER_PLUGIN_LIB) unless $LOAD_PATH.include?(ACTIONMAILER_PLUGIN_LIB)
require "rigor-actionmailer"

DEFAULT_MAILERS = {
  "app/mailers/user_mailer.rb" => <<~RUBY,
    class ApplicationMailer
    end
    class UserMailer < ApplicationMailer
      def welcome(user, locale = "en")
        [user, locale]
      end

      def reset_password(user)
        user
      end

      def digest(*entries)
        entries
      end
    end
  RUBY
  "app/views/user_mailer/welcome.html.erb" => "<h1>Welcome</h1>\n",
  "app/views/user_mailer/welcome.text.erb" => "Welcome\n",
  "app/views/user_mailer/reset_password.html.erb" => "<a>Reset</a>\n",
  "app/views/user_mailer/digest.html.erb" => "<p>Digest</p>\n"
}.freeze

RSpec.describe "plugins/rigor-actionmailer" do
  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  let(:plugin_class) { Rigor::Plugin::Actionmailer }

  # Opt into the shared per-process `Cache::Store`. The plugin's `:mailer_index` producer now passes an
  # explicit composed `glob_descriptor` covering both `app/mailers/**/*.rb` and every file under `app/views/`,
  # so cache entries invalidate on mailer or view changes between examples. Without that fix the shared cache
  # served stale `MailerIndex` data (missing-view discovery hid views added in later examples).
  let(:default_run_plugin_cache_store) { :shared }

  describe "recognised mailer calls" do
    it "emits an info diagnostic for `UserMailer.welcome(user)` matching the action's arity" do
      result = run_plugin(
        source: "UserMailer.welcome(:alice).deliver_now\n",
        files: DEFAULT_MAILERS
      )
      info = plugin_diagnostics(result).find { |d| d.rule == "mailer-call" }
      expect(info).not_to be_nil
      expect(info.severity).to eq(:info)
      expect(info.message).to include("UserMailer.welcome")
      expect(info.message).to include("1..2")
    end

    it "accepts a `.with(...).action` chain by treating `.with` as forwarding" do
      result = run_plugin(
        source: "UserMailer.with(user: :alice).welcome(:alice).deliver_later\n",
        files: DEFAULT_MAILERS
      )
      info = plugin_diagnostics(result).find { |d| d.rule == "mailer-call" }
      expect(info).not_to be_nil
      expect(info.message).to include("UserMailer.welcome")
    end

    it "accepts `*args` actions" do
      result = run_plugin(
        source: "UserMailer.digest(:a, :b, :c).deliver_now\n",
        files: DEFAULT_MAILERS
      )
      diags = plugin_diagnostics(result)
      expect(diags.select { |d| d.rule == "wrong-arity" }).to be_empty
      expect(diags.select { |d| d.rule == "mailer-call" }.size).to be >= 1
    end
  end

  describe "wrong-arity diagnostics" do
    it "flags a call with too few arguments" do
      result = run_plugin(
        source: "UserMailer.reset_password.deliver_now\n",
        files: DEFAULT_MAILERS
      )
      err = plugin_diagnostics(result).find { |d| d.rule == "wrong-arity" }
      expect(err).not_to be_nil
      expect(err.message).to include("got 0")
      expect(err.message).to include("UserMailer.reset_password")
    end

    it "flags a call with too many arguments" do
      result = run_plugin(
        source: "UserMailer.welcome(:alice, 'ja', :extra).deliver_now\n",
        files: DEFAULT_MAILERS
      )
      err = plugin_diagnostics(result).find { |d| d.rule == "wrong-arity" }
      expect(err).not_to be_nil
      expect(err.message).to include("got 3")
    end
  end

  # Rails builds `action_methods` from the public instance methods, so the final visibility of each name,
  # read in source order, decides whether `Mailer.name` is an action.
  describe "visibility in source order" do
    let(:mailer) do
      {
        "app/mailers/vis_mailer.rb" => <<~RUBY
          class VisMailer < ApplicationMailer
            def plain; mail; end
            def later_private; mail; end
            private :later_private

            protected

            def reopened; mail; end
            public :reopened
            def stays_protected; mail; end

            private

            public def inline_public; mail; end
            def stays_private; mail; end
            private def inline_private; mail; end

            public

            def back_public; mail; end
            protected def inline_protected; mail; end
          end
        RUBY
      }
    end

    def unknown_actions(names, files)
      source = names.map { |name| "VisMailer.#{name}\n" }.join
      result = run_plugin(source: source, files: files)
      plugin_diagnostics(result).select { |d| d.rule == "unknown-action" }.map { |d| d.message[/VisMailer\.(\w+)/, 1] }
    end

    it "treats a method made public after a protected section as an action" do
      expect(unknown_actions(%w[reopened], mailer)).to eq([])
    end

    it "treats an inline `public def` after a private section as an action" do
      expect(unknown_actions(%w[inline_public], mailer)).to eq([])
    end

    it "treats a `public` section after private as public again" do
      expect(unknown_actions(%w[back_public plain], mailer)).to eq([])
    end

    it "does not treat a public def made private by a later `private :x` as an action" do
      expect(unknown_actions(%w[later_private], mailer)).to eq(%w[later_private])
    end

    it "does not treat protected or private methods, bare or inline, as actions" do
      names = %w[stays_protected stays_private inline_private inline_protected]
      expect(unknown_actions(names, mailer)).to match_array(names)
    end
  end

  describe "unknown-action diagnostics" do
    it "flags a call to an action that the mailer does not define" do
      result = run_plugin(
        source: "UserMailer.unknown_action(:alice).deliver_now\n",
        files: DEFAULT_MAILERS
      )
      err = plugin_diagnostics(result).find { |d| d.rule == "unknown-action" }
      expect(err).not_to be_nil
      expect(err.message).to include("UserMailer.unknown_action")
      expect(err.message).to include("known actions")
    end
  end

  describe "missing-view diagnostics" do
    it "flags actions whose view template is missing under `app/views/<mailer>/`" do
      files = DEFAULT_MAILERS.reject { |path, _| path.start_with?("app/views/user_mailer/welcome") }
      result = run_plugin(
        source: "# noop\n",
        files: files,
        paths: ["app/mailers/user_mailer.rb"]
      )
      missing = plugin_diagnostics(result).select { |d| d.rule == "missing-view" }
      expect(missing.map(&:message)).to include(a_string_including("UserMailer#welcome"))
    end

    it "does not flag actions that have at least one matching view (html OR text)" do
      files = DEFAULT_MAILERS.except("app/views/user_mailer/welcome.text.erb")
      result = run_plugin(
        source: "# noop\n",
        files: files,
        paths: ["app/mailers/user_mailer.rb"]
      )
      missing = plugin_diagnostics(result).select { |d| d.rule == "missing-view" }
      expect(missing.map(&:message).grep(/UserMailer#welcome/)).to be_empty
    end

    it "skips methods that follow a bare `private` (Mastodon AdminMailer shape)" do
      # Mastodon's AdminMailer has `before_action :set_instance` plus `private` followed by `set_instance` /
      # `process_params` / `set_locale` / `set_important_headers!`. None of those are mailer actions; pre-fix
      # they surfaced as missing-view because the discoverer treated every instance `def` as an action.
      files = {
        "app/mailers/admin_mailer.rb" => <<~RUBY,
          class AdminMailer < ApplicationMailer
            before_action :set_instance

            def daily_report
              mail subject: "report"
            end

            private

            def set_instance
              @instance = "x"
            end

            def helper_method
              "helper"
            end
          end
        RUBY
        "app/views/admin_mailer/daily_report.html.erb" => "Hello\n"
      }
      result = run_plugin(
        source: "# noop\n",
        files: files,
        paths: ["app/mailers/admin_mailer.rb"]
      )
      missing = plugin_diagnostics(result).select { |d| d.rule == "missing-view" }
      expect(missing.map(&:message).grep(/set_instance|helper_method/)).to be_empty
    end

    it "skips methods that follow a bare `protected` (not dispatchable as mailer actions)" do
      files = {
        "app/mailers/admin_mailer.rb" => <<~RUBY,
          class AdminMailer < ApplicationMailer
            def daily_report
              mail subject: "report"
            end

            protected

            def shared_setup
              @instance = "x"
            end
          end
        RUBY
        "app/views/admin_mailer/daily_report.html.erb" => "Hello\n"
      }
      result = run_plugin(
        source: "# noop\n",
        files: files,
        paths: ["app/mailers/admin_mailer.rb"]
      )
      missing = plugin_diagnostics(result).select { |d| d.rule == "missing-view" }
      expect(missing.map(&:message).grep(/shared_setup/)).to be_empty
    end

    it "keeps a method after `protected` then `public` as an action" do
      files = {
        "app/mailers/admin_mailer.rb" => <<~RUBY
          class AdminMailer < ApplicationMailer
            protected

            def shared_setup
              @instance = "x"
            end

            public

            def weekly_report
              mail subject: "report"
            end
          end
        RUBY
      }
      result = run_plugin(
        source: "# noop\n",
        files: files,
        paths: ["app/mailers/admin_mailer.rb"]
      )
      missing = plugin_diagnostics(result).select { |d| d.rule == "missing-view" }
      expect(missing.map(&:message).grep(/weekly_report/)).not_to be_empty
      expect(missing.map(&:message).grep(/shared_setup/)).to be_empty
    end

    it "skips methods named explicitly as before_action callback targets" do
      files = {
        "app/mailers/admin_mailer.rb" => <<~RUBY,
          class AdminMailer < ApplicationMailer
            before_action :setup_for_render

            def public_action
              mail
            end

            def setup_for_render
              @x = 1
            end
          end
        RUBY
        "app/views/admin_mailer/public_action.html.erb" => "Hi\n"
      }
      result = run_plugin(
        source: "# noop\n",
        files: files,
        paths: ["app/mailers/admin_mailer.rb"]
      )
      missing = plugin_diagnostics(result).select { |d| d.rule == "missing-view" }
      expect(missing.map(&:message).grep(/setup_for_render/)).to be_empty
    end
  end

  # #2319: a method a callback or view-helper macro names is not an action, so it neither counts as one nor
  # draws a missing-view row. `skip_*` names a callback defined in a parent, so it does not exclude a method.
  # `module_function` switches later defs to private, as it does on the instance side of a module.
  describe "callback and helper declarations (#2319)" do
    def missing_view_messages(files)
      result = run_plugin(source: "# noop\n", files: files, paths: ["app/mailers/real_mailer.rb"])
      plugin_diagnostics(result).select { |d| d.rule == "missing-view" }.map(&:message)
    end

    # Rails dispatches any public instance method, so a callback or helper target is still an action: it
    # takes arguments and is callable, and only the missing-view check skips it.
    let(:switch_files) do
      {
        "app/mailers/concerns/notify_helpers.rb" => <<~RUBY,
          module NotifyHelpers
            def before_switch
              mail
            end

            module_function

            def after_switch
              mail
            end
          end
        RUBY
        "app/mailers/notify_mailer.rb" => <<~RUBY,
          class NotifyMailer < ApplicationMailer
            include NotifyHelpers

            def welcome
              mail
            end
          end
        RUBY
        "app/views/notify_mailer/welcome.html.erb" => "Hi\n"
      }
    end

    it "keeps a callback or helper_method target callable, and an undefined name still unknown" do
      files = {
        "app/mailers/real_mailer.rb" => <<~RUBY
          class RealMailer < ApplicationMailer
            before_action :setup_for_render
            after_deliver :both_action
            helper_method :h1
            def both_action = mail(to: "c")
            def setup_for_render = 1
            def h1 = 2
          end
        RUBY
      }
      source = "RealMailer.both_action.deliver_later\nRealMailer.h1\nRealMailer.setup_for_render\n" \
               "RealMailer.undefined_thing\n"
      unknown = plugin_diagnostics(run_plugin(source: source, files: files))
                .select { |d| d.rule == "unknown-action" }.map(&:message)
      expect(unknown.grep(/`RealMailer\.undefined_thing` is not/)).not_to be_empty
      expect(unknown.grep(/`RealMailer\.(both_action|h1|setup_for_render)` is not/)).to be_empty
    end

    it "excludes the prepend_/after_deliver/helper_method targets and still flags a real action with no view" do
      files = {
        "app/mailers/real_mailer.rb" => <<~RUBY,
          class RealMailer < ApplicationMailer
            prepend_before_action :set_x
            after_deliver :record_delivery
            helper_method :fmt
            def welcome = mail(to: "a")
            def orphan = mail(to: "b")
            def set_x = 1
            def record_delivery = 2
            def fmt = 3
          end
        RUBY
        "app/views/real_mailer/welcome.html.erb" => "Hi\n"
      }
      messages = missing_view_messages(files)
      expect(messages).to include(a_string_including("RealMailer#orphan"))
      expect(messages.grep(/set_x|record_delivery|fmt/)).to be_empty
    end

    it "excludes every non-skip macro the manifest lists, so the discoverer and the manifest cannot diverge" do
      macros = Rigor::Plugin::Actionmailer.manifest.per_invocation_non_action_macros.map(&:to_s)
      expect(macros).to include("prepend_before_action", "append_after_action", "around_deliver", "helper_method")
      targets = macros.reject { |macro| macro.start_with?("skip_") }
      body = targets.map { |macro| "  #{macro} :cb_#{macro}" }.join("\n")
      defs = targets.map { |macro| "  def cb_#{macro}\n    mail\n  end" }.join("\n")
      files = {
        "app/mailers/real_mailer.rb" => "class RealMailer < ApplicationMailer\n#{body}\n#{defs}\n  " \
                                        "def orphan\n    mail\n  end\nend\n"
      }
      messages = missing_view_messages(files)
      expect(messages).to include(a_string_including("RealMailer#orphan"))
      expect(messages.grep(/cb_/)).to be_empty
    end

    it "does not take a method out of the action set when a skip_ macro names it" do
      files = {
        "app/mailers/real_mailer.rb" => <<~RUBY
          class RealMailer < ApplicationMailer
            skip_before_action :inherited_check
            def inherited_check
              mail
            end
          end
        RUBY
      }
      expect(missing_view_messages(files).grep(/inherited_check/)).not_to be_empty
    end

    it "does not count a def after a bare module_function as an action" do
      result = run_plugin(source: "NotifyMailer.after_switch\nNotifyMailer.before_switch\n", files: switch_files)
      unknown = plugin_diagnostics(result).select { |d| d.rule == "unknown-action" }.map(&:message)
      expect(unknown.grep(/`NotifyMailer\.after_switch` is not/)).not_to be_empty
      expect(unknown.grep(/`NotifyMailer\.before_switch` is not/)).to be_empty
    end
  end

  describe "edge cases" do
    it "ignores `.action` calls when the receiver is not a discovered mailer class" do
      result = run_plugin(
        source: "RandomKlass.welcome(:alice).deliver_now\n",
        files: DEFAULT_MAILERS
      )
      diags = plugin_diagnostics(result)
      expect(diags.find { |d| d.message.include?("RandomKlass") }).to be_nil
    end

    it "doesn't validate framework methods that happen to be called on the mailer" do
      # `UserMailer.deliver_later` (no preceding action) is a framework-level call; we don't try to validate it
      # as an action.
      result = run_plugin(
        source: "UserMailer.deliver_later\n",
        files: DEFAULT_MAILERS
      )
      diags = plugin_diagnostics(result)
      expect(diags.select { |d| d.rule == "wrong-arity" }).to be_empty
      expect(diags.select { |d| d.rule == "unknown-action" }).to be_empty
    end
  end

  # #621 — the discoverer used to key `class ::UserMailer` as `"::UserMailer"` and the analyzer papered over
  # it with a `find(name) || find("::#{name}")` retry. Keys are de-rooted at the producer now, which makes a
  # rooted declaration and a plain reopen collide on ONE key — so the index unions them instead of letting
  # the last file in the glob clobber the first.
  describe "rooted declarations and reopens (#621)" do
    let(:rooted_files) do
      {
        "app/mailers/user_mailer.rb" => <<~RUBY,
          class ApplicationMailer
          end
          class ::UserMailer < ApplicationMailer
            def welcome(user)
              user
            end
          end
        RUBY
        "app/views/user_mailer/welcome.html.erb" => "<h1>Welcome</h1>\n"
      }
    end

    # A later-sorting file reopens the rooted declaration under the plain spelling.
    let(:reopen_files) do
      rooted_files.merge(
        "app/mailers/z_user_mailer_ext.rb" => <<~RUBY,
          class ApplicationMailer
          end
          class UserMailer < ApplicationMailer
            def reset_password(user)
              user
            end
          end
        RUBY
        "app/views/user_mailer/reset_password.html.erb" => "<a>Reset</a>\n"
      )
    end

    it "types a rooted mailer's action surface under its plain spelling" do
      result = run_plugin(source: "UserMailer.welcome(:alice).deliver_now\n", files: rooted_files)
      diags = plugin_diagnostics(result)
      expect(diags.select { |d| d.rule == "unknown-action" }).to be_empty
      info = diags.find { |d| d.rule == "mailer-call" }
      expect(info).not_to be_nil
      expect(info.message).to include("UserMailer.welcome")
    end

    it "types a rooted mailer's action surface under the rooted spelling too" do
      result = run_plugin(source: "::UserMailer.welcome(:alice).deliver_now\n", files: rooted_files)
      diags = plugin_diagnostics(result)
      expect(diags.select { |d| d.rule == "unknown-action" }).to be_empty
      expect(diags.find { |d| d.rule == "mailer-call" }).not_to be_nil
    end

    it "keeps the rooted declaration's actions when a later file reopens the class plainly" do
      result = run_plugin(
        source: "UserMailer.welcome(:alice).deliver_now\nUserMailer.reset_password(:alice).deliver_now\n",
        files: reopen_files
      )
      diags = plugin_diagnostics(result)
      expect(diags.select { |d| d.rule == "unknown-action" }.map(&:message)).to be_empty
      expect(diags.select { |d| d.rule == "mailer-call" }.map(&:message))
        .to include(a_string_including("UserMailer.welcome"), a_string_including("UserMailer.reset_password"))
    end

    it "still checks arity against the merged action surface" do
      result = run_plugin(source: "UserMailer.welcome.deliver_now\n", files: reopen_files)
      err = plugin_diagnostics(result).find { |d| d.rule == "wrong-arity" }
      expect(err).not_to be_nil
      expect(err.message).to include("UserMailer.welcome")
      expect(err.message).to include("got 0")
    end

    it "still reports an action neither declaration defines" do
      result = run_plugin(source: "UserMailer.nope(:alice).deliver_now\n", files: reopen_files)
      err = plugin_diagnostics(result).find { |d| d.rule == "unknown-action" }
      expect(err).not_to be_nil
      expect(err.message).to include("UserMailer.nope")
      expect(err.message).to include("reset_password")
      expect(err.message).to include("welcome")
    end
  end

  describe "configuration" do
    let(:custom_files) do
      {
        "app/mailers/custom_mailer.rb" => <<~RUBY,
          class MyBaseMailer; end
          class CustomMailer < MyBaseMailer
            def ping(x); x; end
          end
        RUBY
        "app/views/custom_mailer/ping.html.erb" => "<p>Ping</p>\n"
      }
    end

    let(:custom_plugin_entry) do
      { "gem" => "rigor-actionmailer", "config" => { "mailer_base_classes" => ["MyBaseMailer"] } }
    end

    it "respects custom `mailer_base_classes`" do
      result = run_plugin(
        source: "CustomMailer.ping(1).deliver_now\n",
        files: custom_files,
        plugin_entry: custom_plugin_entry
      )
      info = plugin_diagnostics(result).find { |d| d.rule == "mailer-call" }
      expect(info).not_to be_nil
    end
  end

  # Issue #1056 — the "mailer index did not load" notice is a RUN-scoped disclosure, not a per-file
  # diagnostic. It used to be returned from `#diagnostics_for_file` with no once-guard at all, so the row
  # repeated on every analysed file (and `--workers N` re-multiplied that by each worker's own plugin
  # instance). `spec/rigor/analysis/run_scoped_disclosure_spec.rb` pins the pooled half of the contract.
  describe "the mailer index load error is disclosed once per run (#1056)" do
    before { allow(Rigor::Plugin::Actionmailer::MailerDiscoverer).to receive(:new).and_raise(RuntimeError, "boom") }

    it "emits one row at .rigor.yml:1:1, not one per analysed file" do
      result = run_plugin(
        source: "UserMailer.welcome(1).deliver_later\n",
        files: { "extra1.rb" => "a = 1\n", "extra2.rb" => "b = 2\n" },
        paths: %w[demo.rb extra1.rb extra2.rb],
        cache_store: nil
      )
      rows = plugin_diagnostics(result).select { |d| d.rule == "load-error" }

      expect(rows.size).to eq(1)
      expect([rows.first.path, rows.first.line, rows.first.column]).to eq([".rigor.yml", 1, 1])
      expect(rows.first.severity).to eq(:warning)
      expect(rows.first.message).to include("failed to discover mailers")
    end
  end

  # Issue #4233 — names of two encodings could not be joined into one message.
  it "reports an unknown action called from a file in another encoding, in both directions" do
    latin1 = ->(text) { "# coding: iso-8859-1\n#{text}".encode("ISO-8859-1").b }
    mailer = "class UserMailer < ApplicationMailer\n  def salué\n    mail\n  end\nend\n"
    source = "UserMailer.saluée\n"

    [[mailer, latin1.call(source)], [latin1.call(mailer), source]].each do |mailers, call|
      result = run_plugin(source: call, files: { "app/mailers/user_mailer.rb" => mailers })

      expect(plugin_diagnostics(result).map(&:message))
        .to include("`UserMailer.saluée` is not a defined mailer action (known actions: salué)")
    end
  end
end
