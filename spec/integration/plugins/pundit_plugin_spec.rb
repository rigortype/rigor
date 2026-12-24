# frozen_string_literal: true

# Integration spec for `plugins/rigor-pundit/`. Tier 3B of the Rails plugins roadmap. Discovers Pundit policy
# classes by walking `app/policies/` and validates `authorize(record, :action)` / `policy(record)` /
# `policy_scope(scope)` call sites against the discovered policies.

require "spec_helper"

PUNDIT_PLUGIN_LIB = File.expand_path("../../../plugins/rigor-pundit/lib", __dir__)
$LOAD_PATH.unshift(PUNDIT_PLUGIN_LIB) unless $LOAD_PATH.include?(PUNDIT_PLUGIN_LIB)
require "rigor-pundit"

DEFAULT_POLICIES = {
  "app/policies/post_policy.rb" => <<~RUBY,
    class ApplicationPolicy
    end
    class PostPolicy < ApplicationPolicy
      def show?
        true
      end

      def update?
        true
      end

      def destroy?
        false
      end
    end
  RUBY
  "app/policies/comment_policy.rb" => <<~RUBY
    class ApplicationPolicy; end
    class CommentPolicy < ApplicationPolicy
      def edit?
        true
      end
    end
  RUBY
}.freeze

# Two revisions of the same policy file, used by the cross-process cache-invalidation regression below. The
# second adds an `archive?` predicate.
POLICY_WITHOUT_ARCHIVE = <<~RUBY
  class ApplicationPolicy; end
  class PostPolicy < ApplicationPolicy
    def show?
      true
    end
  end
RUBY

POLICY_WITH_ARCHIVE = <<~RUBY
  class ApplicationPolicy; end
  class PostPolicy < ApplicationPolicy
    def show?
      true
    end

    def archive?
      true
    end
  end
RUBY

RSpec.describe "plugins/rigor-pundit" do
  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  let(:plugin_class) { Rigor::Plugin::Pundit }

  # Issue #1821 — an action name no Symbol can hold (`PolicyIndex#normalize` interns it) is not looked up, instead of
  # raising out of the plugin and losing the file's other diagnostics.
  describe "an action name with invalid bytes" do
    it "raises no plugin runtime error and still reports the other call sites" do
      result = run_plugin(source: "authorize(Post, \"\\xff\")\nauthorize(Post, :update)\n", files: DEFAULT_POLICIES)
      expect(result.diagnostics.map(&:rule)).not_to include("runtime-error")
      expect(plugin_diagnostics(result).map(&:rule)).to include("policy-call")
    end
  end

  describe "recognised authorize calls" do
    it "emits a `policy-call` info diagnostic for `authorize(SomeClass, :action)`" do
      result = run_plugin(
        source: "authorize(Post, :update)\n",
        files: DEFAULT_POLICIES
      )
      info = plugin_diagnostics(result).find { |d| d.rule == "policy-call" }
      expect(info).not_to be_nil
      expect(info.severity).to eq(:info)
      expect(info.message).to include("PostPolicy")
    end

    it "accepts both `:action` and `:action?` as the predicate argument" do
      result = run_plugin(
        source: "authorize(Post, :update?)\nauthorize(Post, :update)\n",
        files: DEFAULT_POLICIES
      )
      diags = plugin_diagnostics(result)
      expect(diags.select { |d| d.rule == "unknown-policy-method" }).to be_empty
      expect(diags.select { |d| d.rule == "policy-call" }.size).to eq(2)
    end

    it "recognises `policy(...)` and `policy_scope(...)` shapes" do
      result = run_plugin(
        source: "policy(Post)\npolicy_scope(Post)\n",
        files: DEFAULT_POLICIES
      )
      info = plugin_diagnostics(result).select { |d| d.rule == "policy-call" }
      expect(info.size).to eq(2)
    end

    it "validates the policy class via the inferred type when the receiver is Nominal[T]" do
      # `String.new("hi")` returns `Nominal[String]` (RBS gives us this for free); the plugin should map that
      # to `StringPolicy`. There's no `StringPolicy` in the default fixtures, so we expect an
      # `unknown-policy-class` rather than a successful `policy-call`. This shows the inferred-type path *does*
      # fire when the type is statically known.
      result = run_plugin(
        source: %(authorize(String.new("hi"), :show)\n),
        files: DEFAULT_POLICIES
      )
      err = plugin_diagnostics(result).find { |d| d.rule == "unknown-policy-class" }
      expect(err).not_to be_nil
      expect(err.message).to include("StringPolicy")
    end
  end

  describe "unknown-policy-method diagnostics" do
    it "flags an authorize call whose action is not a defined predicate" do
      result = run_plugin(
        source: "authorize(Post, :destory)\n",
        files: DEFAULT_POLICIES
      )
      err = plugin_diagnostics(result).find { |d| d.rule == "unknown-policy-method" }
      expect(err).not_to be_nil
      expect(err.message).to include("destory?")
      expect(err.message).to include("destroy")
    end

    it "lists known predicates in the message for actionable feedback" do
      result = run_plugin(
        source: "authorize(Post, :nope)\n",
        files: DEFAULT_POLICIES
      )
      err = plugin_diagnostics(result).find { |d| d.rule == "unknown-policy-method" }
      expect(err.message).to include("show?")
      expect(err.message).to include("update?")
      expect(err.message).to include("destroy?")
    end
  end

  describe "unknown-policy-class diagnostics" do
    it "flags an authorize call whose record's type has no matching policy" do
      result = run_plugin(
        source: "authorize(NoSuchClass, :show)\n",
        files: DEFAULT_POLICIES
      )
      err = plugin_diagnostics(result).find { |d| d.rule == "unknown-policy-class" }
      expect(err).not_to be_nil
      expect(err.message).to include("NoSuchClassPolicy")
    end

    it "suggests a near-match when one exists" do
      # `CommnetPolicy` would fuzzy-match `CommentPolicy`.
      result = run_plugin(
        source: "authorize(Commnet, :edit)\n",
        files: DEFAULT_POLICIES
      )
      err = plugin_diagnostics(result).find { |d| d.rule == "unknown-policy-class" }
      expect(err).not_to be_nil
      expect(err.message).to include("CommentPolicy")
    end
  end

  describe "edge cases" do
    it "silently passes through `authorize` calls when the record's type is not Nominal" do
      result = run_plugin(
        source: "authorize(some_var, :show)\n",
        files: DEFAULT_POLICIES
      )
      diags = plugin_diagnostics(result)
      expect(diags).to be_empty
    end

    it "skips action validation when `authorize` has no second argument" do
      # The implicit form: pundit looks up the action from the controller. We can still check the policy
      # class exists.
      result = run_plugin(
        source: "authorize(Post)\n",
        files: DEFAULT_POLICIES
      )
      diags = plugin_diagnostics(result)
      expect(diags.select { |d| d.rule == "policy-call" }.size).to eq(1)
      expect(diags.select { |d| d.rule == "unknown-policy-method" }).to be_empty
    end

    it "ignores `authorize` calls with an explicit receiver (likely an unrelated method)" do
      result = run_plugin(
        source: "obj.authorize(Post, :show)\n",
        files: DEFAULT_POLICIES
      )
      expect(plugin_diagnostics(result)).to be_empty
    end
  end

  describe "configuration" do
    let(:custom_files) do
      {
        "app/policies/widget_policy.rb" => <<~RUBY
          class MyBasePolicy; end
          class WidgetPolicy < MyBasePolicy
            def show?
              true
            end
          end
        RUBY
      }
    end

    let(:custom_plugin_entry) do
      { "gem" => "rigor-pundit", "config" => { "policy_base_classes" => ["MyBasePolicy"] } }
    end

    it "respects custom `policy_base_classes`" do
      result = run_plugin(
        source: "authorize(Widget, :show)\n",
        files: custom_files,
        plugin_entry: custom_plugin_entry
      )
      info = plugin_diagnostics(result).find { |d| d.rule == "policy-call" }
      expect(info).not_to be_nil
      expect(info.message).to include("WidgetPolicy")
    end
  end

  # Regression: the `:policy_index` producer must pass an explicit `glob_descriptor(@policy_search_paths,
  # "**/*.rb")` to `cache_for`. Without it the cache key only reflects files the `IoBoundary` happened to read
  # in-process — empty at the producer's first call in a fresh process — so a persistent `Cache::Store` shared
  # across `rigor check` runs served a STALE policy index when a policy file changed between processes (editing
  # a policy returned the same cache key, a warm hit, and last session's predicates). See
  # `docs/design/20260601-plugin-mechanism-pre-1.0-review.md` § 2.1.
  describe "cross-process cache invalidation" do
    # Runs the pundit analyzer against `dir` using a FRESH `Cache::Store` rooted at `cache_root`. A fresh store
    # with an empty in-process memo is the faithful simulation of a second `rigor check` process reading the
    # same on-disk cache — the only configuration in which the missing descriptor surfaces as stale output.
    def run_pundit(dir:, cache_root:, source:)
      Rigor::Plugin.unregister!
      File.write(File.join(dir, "demo.rb"), source)
      configuration = Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge(
          "paths" => [File.join(dir, "demo.rb")],
          "plugins" => %w[rigor-pundit]
        )
      )
      Dir.chdir(dir) do
        runner = Rigor::Analysis::Runner.new(
          configuration: configuration,
          cache_store: Rigor::Cache::Store.new(root: cache_root),
          plugin_requirer: lambda { |_name|
            Rigor::Plugin.register(Rigor::Plugin::Pundit)
            true
          }
        )
        guarded_run(runner)
      end
    end

    def unknown_policy_method(result)
      result.diagnostics.find do |d|
        d.source_family == "plugin.pundit" && d.rule == "unknown-policy-method"
      end
    end

    it "recomputes the policy index when a policy file changes between processes" do
      Dir.mktmpdir do |dir|
        Dir.mktmpdir do |cache_root|
          policy_path = File.join(dir, "app", "policies", "post_policy.rb")
          FileUtils.mkdir_p(File.dirname(policy_path))
          source = "authorize(Post, :archive)\n"

          # Process 1: PostPolicy defines no `archive?`, so the call flags `unknown-policy-method`. This warms
          # the on-disk cache.
          File.write(policy_path, POLICY_WITHOUT_ARCHIVE)
          first = run_pundit(dir: dir, cache_root: cache_root, source: source)
          expect(unknown_policy_method(first)).not_to be_nil

          # Add `archive?` to the policy, then run a fresh process against the same on-disk cache. With the
          # `glob_descriptor` fix the changed digest invalidates the cached index and the call is now
          # recognised; without it the stale index keeps flagging `archive`.
          File.write(policy_path, POLICY_WITH_ARCHIVE)
          second = run_pundit(dir: dir, cache_root: cache_root, source: source)
          expect(unknown_policy_method(second)).to be_nil
        end
      end
    end
  end

  # Issue #1056 — the "policy index did not load" notice is a RUN-scoped disclosure, not a per-file
  # diagnostic. It used to be returned from `#diagnostics_for_file` with no once-guard at all, so the row
  # repeated on every analysed file (and `--workers N` re-multiplied that by each worker's own plugin
  # instance). `spec/rigor/analysis/run_scoped_disclosure_spec.rb` pins the pooled half of the contract.
  describe "the policy index load error is disclosed once per run (#1056)" do
    before { allow(Rigor::Plugin::Pundit::PolicyDiscoverer).to receive(:new).and_raise(RuntimeError, "boom") }

    it "emits one row at .rigor.yml:1:1, not one per analysed file" do
      result = run_plugin(
        source: "authorize(post)\n",
        files: { "extra1.rb" => "a = 1\n", "extra2.rb" => "b = 2\n" },
        paths: %w[demo.rb extra1.rb extra2.rb]
      )
      rows = plugin_diagnostics(result).select { |d| d.rule == "load-error" }

      expect(rows.size).to eq(1)
      expect([rows.first.path, rows.first.line, rows.first.column]).to eq([".rigor.yml", 1, 1])
      expect(rows.first.severity).to eq(:warning)
      expect(rows.first.message).to include("failed to discover policies")
    end
  end

  # Issue #4233 — names of two encodings could not be joined into one message.
  it "reports an unknown policy and predicate called from a file in another encoding, in both directions" do
    latin1 = ->(text) { "# coding: iso-8859-1\n#{text}".encode("ISO-8859-1").b }
    policy = "class ApplicationPolicy; end\nclass CaféPolicy < ApplicationPolicy; end\n" \
             "class PostPolicy < ApplicationPolicy\n  def montré?\n    true\n  end\nend\n"
    source = "authorize(Cafés, :show)\nauthorize(Post, :montrée)\n"

    [[policy, latin1.call(source)], [latin1.call(policy), source]].each do |policies, call|
      diags = plugin_diagnostics(run_plugin(source: call, files: { "app/policies/post_policy.rb" => policies }))

      expect(diags.select { |d| d.severity == :error }.map(&:message)).to contain_exactly(
        "no policy class `CafésPolicy` for `authorize` call (did you mean `CaféPolicy`?)",
        "`PostPolicy#montrée?` is not defined (known: montré?) (did you mean `:montré`?)"
      )
    end
  end
end
