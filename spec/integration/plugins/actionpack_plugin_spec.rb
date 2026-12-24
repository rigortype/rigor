# frozen_string_literal: true

# Integration spec for `plugins/rigor-actionpack/` (Phase 4 — route-helper consumption). Tests the cross-plugin
# integration end to end: rigor-rails-routes parses `config/routes.rb` and publishes the helper table; the
# loader's ADR-9 topo sort runs `prepare` first; then rigor-actionpack reads the published helper table and
# validates `*_path` / `*_url` calls inside controller files.

require "spec_helper"
require "fileutils"
require "tmpdir"

RAILS_ROUTES_LIB = File.expand_path("../../../plugins/rigor-rails-routes/lib", __dir__)
ACTIONPACK_LIB = File.expand_path("../../../plugins/rigor-actionpack/lib", __dir__)
ACTIVERECORD_LIB = File.expand_path("../../../plugins/rigor-activerecord/lib", __dir__)
$LOAD_PATH.unshift(RAILS_ROUTES_LIB) unless $LOAD_PATH.include?(RAILS_ROUTES_LIB)
$LOAD_PATH.unshift(ACTIONPACK_LIB) unless $LOAD_PATH.include?(ACTIONPACK_LIB)
$LOAD_PATH.unshift(ACTIVERECORD_LIB) unless $LOAD_PATH.include?(ACTIVERECORD_LIB)
require "rigor-rails-routes"
require "rigor-actionpack"
require "rigor-activerecord"

SCHEMA_FOR_PHASE1 = <<~SCHEMA
  ActiveRecord::Schema.define do
    create_table :users do |t|
      t.string :name
      t.string :email
      t.string :role
    end
  end
SCHEMA

USER_MODEL_FOR_PHASE1 = <<~RUBY
  class User < ApplicationRecord
  end
RUBY

DEFAULT_AP_ROUTES_RB = <<~RUBY
  Rails.application.routes.draw do
    root to: "home#index"
    resources :users do
      resources :posts
    end
    resource :profile
    namespace :admin do
      resources :widgets
    end
    get "/about", to: "static#about", as: :about
  end
RUBY

# Issue #2430 — a project `sig/` declaring `Model.find(String)`, the declared boundary `params[:id]` crosses.
MODEL_FIND_SIG = <<~RBS
  class Model
    def self.find: (String id) -> Model
  end
RBS

# The shape of the actionpack 7.2 collection's `Parameters` declaration, hand-written as a stand-in: its
# `[]` is `(untyped) -> untyped`. The #2430 specs run once with it and once without.
PARAMETERS_STANDIN_SIG = <<~RBS
  module ActionController
    class Parameters
      def []: (untyped key) -> untyped
      def require: (untyped key) -> untyped
      def permit: (*untyped filters) -> untyped
    end
  end
RBS

# Issue #2947 — the declaration as gem_rbs_collection's actionpack 8.1 entry gives it, reduced: `expect` and
# `require` answer `untyped`, `permit` answers `Parameters`.
PARAMETERS_EXPECT_SIG = <<~RBS
  module ActionController
    class Parameters
      def expect: (*untyped filters) -> untyped
      def require: (untyped key) -> untyped
      def permit: (*untyped filters) -> Parameters
      def []: (untyped key) -> untyped
    end
  end
RBS

RSpec.describe "plugins/rigor-actionpack" do
  before { Rigor::Plugin.unregister! }
  after { Rigor::Plugin.unregister! }

  # Issue #2430 — writes the project `sig/` files, and returns the `signature_paths` they make; nil when
  # there are none, which leaves the configuration's default in place.
  def write_demo_signatures(dir, signatures)
    return nil if signatures.empty?

    FileUtils.mkdir_p(File.join(dir, "sig"))
    signatures.each { |name, body| File.write(File.join(dir, "sig", name), body) }
    [File.join(dir, "sig")]
  end

  def with_demo(controller_source, routes: DEFAULT_AP_ROUTES_RB, signatures: {})
    Dir.mktmpdir do |dir|
      FileUtils.mkdir_p(File.join(dir, "config"))
      FileUtils.mkdir_p(File.join(dir, "app", "controllers"))
      File.write(File.join(dir, "config", "routes.rb"), routes)
      File.write(File.join(dir, "app", "controllers", "demo_controller.rb"), controller_source)

      configuration = Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge(
          "paths" => [File.join(dir, "app", "controllers")],
          "plugins" => %w[rigor-rails-routes rigor-actionpack],
          "signature_paths" => write_demo_signatures(dir, signatures)
        )
      )

      Dir.chdir(dir) do
        runner = Rigor::Analysis::Runner.new(
          configuration: configuration,
          cache_store: nil,
          plugin_requirer: lambda do |name|
            case File.basename(name, ".rb")
            when "rigor-rails-routes" then Rigor::Plugin.register(Rigor::Plugin::RailsRoutes)
            when "rigor-actionpack" then Rigor::Plugin.register(Rigor::Plugin::Actionpack)
            end
            true
          end
        )
        yield guarded_run(runner)
      end
    end
  end

  def actionpack_diagnostics(result)
    result.diagnostics.select { |d| d.source_family == "plugin.actionpack" }
  end

  describe "recognised helper calls" do
    it "emits an info trace for a bare resources index helper (`users_path`)" do
      with_demo("class C\n  def show\n    users_path\n  end\nend\n") do |result|
        info = actionpack_diagnostics(result).find { |d| d.message.include?("users_path") }
        expect(info).not_to be_nil
        expect(info.severity).to eq(:info)
        expect(info.message).to include("GET /users")
        expect(info.rule).to eq("helper-call")
      end
    end

    it "recognises a positional-arg helper with a trailing keyword hash" do
      source = "class C\n  def show\n    user_path(@user, format: :json)\n  end\nend\n"
      with_demo(source) do |result|
        diags = actionpack_diagnostics(result).select { |d| d.message.include?("user_path") }
        expect(diags.map(&:severity)).to contain_exactly(:info)
      end
    end

    it "recognises nested-resource helpers with the right arity" do
      source = "class C\n  def show\n    user_post_path(@u, @p)\n  end\nend\n"
      with_demo(source) do |result|
        info = actionpack_diagnostics(result).find { |d| d.message.include?("user_post_path") }
        expect(info).not_to be_nil
        expect(info.severity).to eq(:info)
      end
    end

    it "recognises namespaced helpers" do
      source = "class C\n  def show\n    admin_widget_path(@w)\n  end\nend\n"
      with_demo(source) do |result|
        info = actionpack_diagnostics(result).find { |d| d.message.include?("admin_widget_path") }
        expect(info).not_to be_nil
      end
    end

    it "recognises the `_url` form identically to `_path`" do
      source = "class C\n  def show\n    user_url(@user)\n  end\nend\n"
      with_demo(source) do |result|
        info = actionpack_diagnostics(result).find { |d| d.message.include?("user_url") }
        expect(info).not_to be_nil
      end
    end
  end

  describe "request-context reader typing (Phase 5 — typing-obstacle O3)" do
    it "types the implicit-self `params` reader as ActionController::Parameters" do
      source = "class C\n  def create\n    Rigor.dump_type(params)\n  end\nend\n"
      with_demo(source) do |result|
        dump = result.diagnostics.find { |d| d.rule == "dump.type" }
        expect(dump).not_to be_nil
        expect(dump.message).to include("ActionController::Parameters")
      end
    end

    it "types `session` and `request` as their ActionDispatch classes" do
      source = "class C\n  def create\n    Rigor.dump_type(session)\n    Rigor.dump_type(request)\n  end\nend\n"
      with_demo(source) do |result|
        dumps = result.diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)
        expect(dumps).to include(a_string_including("ActionDispatch::Request::Session"))
        expect(dumps).to include(a_string_including("ActionDispatch::Request"))
      end
    end

    it "types `flash` and `cookies` as their ActionDispatch classes" do
      source = "class C\n  def create\n    Rigor.dump_type(flash)\n    Rigor.dump_type(cookies)\n  end\nend\n"
      with_demo(source) do |result|
        dumps = result.diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)
        expect(dumps).to include(a_string_including("ActionDispatch::Flash::FlashHash"))
        expect(dumps).to include(a_string_including("ActionDispatch::Cookies::CookieJar"))
      end
    end

    it "keeps session/request surfaces FP-safe (no undefined-method on delete/xhr?/headers)" do
      source = <<~RUBY
        class C
          def create
            session[:x] = 1
            session.delete(:y)
            request.xhr?
            request.headers["X"]
          end
        end
      RUBY
      with_demo(source) do |result|
        undefined = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
        expect(undefined).to be_empty
      end
    end

    it "keeps the Parameters surface FP-safe (no undefined-method on require/permit/to_unsafe_h)" do
      source = "class C\n  def create\n    params.require(:user).permit(:name)\n    params.to_unsafe_h\n  end\nend\n"
      with_demo(source) do |result|
        undefined = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
        expect(undefined).to be_empty
      end
    end

    it "does not type an explicit-receiver `params` call (implicit-self only)" do
      source = "class C\n  def create\n    Rigor.dump_type(config.params)\n  end\nend\n"
      with_demo(source) do |result|
        dump = result.diagnostics.find { |d| d.rule == "dump.type" }
        expect(dump).not_to be_nil
        expect(dump.message).not_to include("ActionController::Parameters")
      end
    end

    it "keeps the chain off `params.require` / `params.permit` concrete (Phase 5b, #2947)" do
      # Pre-fix `params.require(:user)` returned Dynamic (Parameters ships no RBS), leaking the chained
      # `.permit` and every downstream site to unprotected. `require` is now the gradual carrier (it may
      # return a scalar, #2947), but a `PARAMS_ONLY_CHAIN_METHODS` hop off it answers the plain nominal, so
      # the sites after it stay concrete receivers. `params.permit(:q)` is the plain nominal itself.
      source = <<~RUBY
        class C
          def create
            Rigor.dump_type(params.require(:user))
            Rigor.dump_type(params.require(:user).permit(:name))
            Rigor.dump_type(params.permit(:q))
          end
        end
      RUBY
      with_demo(source) do |result|
        dumps = result.diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)
        expect(dumps.size).to eq(3)
        expect(dumps).to all(include("ActionController::Parameters"))
        expect(dumps[0]).to include("Dynamic[ActionController::Parameters]")
        expect(dumps[1]).not_to include("Dynamic[")
        expect(dumps[2]).not_to include("Dynamic[")
      end
    end

    it "keeps `expect` / `slice` chained off `params` typed as Parameters (#534, #2947)" do
      # `expect` is the gradual carrier (it may return a scalar, #2947); `slice` on `params` itself always
      # returns a Parameters, but `slice` off a carrier may be String#slice or Array#slice, so it stays the
      # carrier. `[]` is deliberately absent — see the control below.
      source = <<~RUBY
        class C
          def create
            Rigor.dump_type(params.expect(user: [:name]))
            Rigor.dump_type(params.slice(:q, :page))
            Rigor.dump_type(params.expect(user: [:name]).slice(:name))
          end
        end
      RUBY
      with_demo(source) do |result|
        dumps = result.diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)
        expect(dumps.size).to eq(3)
        expect(dumps).to all(include("ActionController::Parameters"))
        expect(dumps[1]).not_to include("Dynamic[")
        expect(dumps[2]).to include("Dynamic[ActionController::Parameters]")
      end
    end

    it "leaves `params[:key]` untyped — it returns nil at runtime, and a non-nil nominal folds flow rules (#534)" do
      # Measured before withdrawal: typing `[]` as the non-nil Parameters folded `url.nil?` /
      # `if params[:r]` conditions constant on five working redmine/mastodon controllers.
      source = <<~RUBY
        class C
          def create
            url = params[:back_url]
            if url.nil?
              Rigor.dump_type(url)
            end
          end
        end
      RUBY
      with_demo(source) do |result|
        folds = result.diagnostics.select { |d| d.rule == "flow.always-truthy-condition" }
        expect(folds).to be_empty
      end
    end

    it "types every never-nil Parameters chain link, and keeps the chain through them (#534)" do
      # The admission rule for `PARAMS_ONLY_CHAIN_METHODS`: the Rails implementation must return a
      # Parameters on EVERY path. Contracts read off rails v8.1.0.beta1's strong_parameters.rb.
      links = [
        "params.except(:page)", "params.without(:page)", "params.extract!(:a)", "params.slice!(:a)",
        "params.merge(x: 1)", "params.merge!(x: 1)", "params.reverse_merge(x: 1)",
        "params.reverse_merge!(x: 1)", "params.with_defaults(x: 1)", "params.with_defaults!(x: 1)",
        "params.compact", "params.compact_blank", "params.deep_dup"
      ]
      chains = [
        "params.except(:page).permit(:name)",
        "params.merge(x: 1).require(:user).permit(:name)",
        "params.deep_dup.slice(:a).except(:b)"
      ]
      body = (links + chains).map { |expr| "    Rigor.dump_type(#{expr})" }.join("\n")
      with_demo("class C\n  def create\n#{body}\n  end\nend\n") do |result|
        dumps = result.diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)
        expect(dumps.size).to eq(links.size + chains.size)
        expect(dumps).to all(include("ActionController::Parameters"))
      end
    end

    it "keeps the Parameters-shaped-but-not-Parameters methods OUT of the table (#534)" do
      # The paired negative for the spec above. Each of these looks like a chain link and is not:
      # `compact!` returns nil when nothing changed; `select` without a block returns an Enumerator;
      # `dig` returns a leaf value or nil; `to_h` returns a HashWithIndifferentAccess. Admitting any of
      # them would put a wrong precise type on a value the flow rules then act on.
      source = <<~RUBY
        class C
          def create
            Rigor.dump_type(params.compact!)
            Rigor.dump_type(params.select { |_k, v| v })
            Rigor.dump_type(params.dig(:a, :b))
            Rigor.dump_type(params.to_h)
          end
        end
      RUBY
      with_demo(source) do |result|
        dumps = result.diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)
        expect(dumps.size).to eq(4)
        dumps.each { |d| expect(d).not_to include("ActionController::Parameters") }
      end
    end

    it "does not hijack the same method names on Hash / Array / Kernel receivers (#534)" do
      # `merge` / `slice` / `except` / `compact` are hot core method names. The rule is receiver-gated
      # on the Parameters nominal, so the core answers must survive intact — this is the regression the
      # widened table could plausibly cause.
      source = <<~RUBY
        class C
          def create
            Rigor.dump_type({ a: 1 }.merge(b: 2))
            Rigor.dump_type([1, 2].slice(0))
            Rigor.dump_type(require("set"))
          end
        end
      RUBY
      with_demo(source) do |result|
        dumps = result.diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)
        expect(dumps.size).to eq(3)
        dumps.each { |d| expect(d).not_to include("ActionController::Parameters") }
        expect(dumps[0]).to include("a: 1").and include("b: 2")
        expect(dumps[1]).to include("1")
      end
    end

    it "keeps the widened Parameters surface FP-safe (no undefined-method on the new links)" do
      source = <<~RUBY
        class C
          def create
            params.except(:page).each { |k, v| [k, v] }
            params.merge(x: 1).to_unsafe_h
            params.deep_dup.whatever_rails_adds
          end
        end
      RUBY
      with_demo(source) do |result|
        undefined = result.diagnostics.select { |d| d.rule == "call.undefined-method" }
        expect(undefined).to be_empty
      end
    end

    # --- `Parameters#[]` adjudication controls (#534 item 1) -------------------------------------
    #
    # `#[]` is the largest pair on both survey apps and stays untyped anyway. The two specs below pin
    # the exact probe shapes that rejected each candidate typing, so a future attempt has to break a
    # named assertion rather than rediscover the hazard. They are paired with the must-fire control
    # below, so neither can pass because the rules are off or the fixture went unanalysed.
    it "keeps a `params[:key]` condition unfolded — the `[] -> Parameters` hazard (#534)" do
      # Both assertions discriminate: they pass on the shipped answer (`[]` -> Dynamic) and fail under
      # `#[] -> Parameters`, which is what makes them a pin rather than a decoration.
      #
      # 1. A non-nil nominal makes `params[:full]` always-truthy, so the ternary folds to its true arm,
      #    `mode` types `:full` instead of `:full | :short`, and `mode == :short` — live code — draws
      #    `flow.always-truthy-condition` ("condition is always falsey").
      # 2. The same fold proves the `if url.nil?` arm unreachable, so its body types `bot`.
      source = <<~RUBY
        class C
          def create
            mode = params[:full] ? :full : :short
            return "s" if mode == :short

            url = params[:back_url]
            if url.nil?
              Rigor.dump_type(url)
            end
            "f"
          end
        end
      RUBY
      with_demo(source) do |result|
        folds = result.diagnostics.select { |d| d.rule == "flow.always-truthy-condition" }
        expect(folds).to be_empty
        dump = result.diagnostics.find { |d| d.rule == "dump.type" }
        expect(dump).not_to be_nil
        expect(dump.message).not_to include("bot")
      end
    end

    # #574 / #534 item 1 — the positive half. The two hazard controls around this one are ABSENCE
    # assertions, and absence is also what a regression to `Dynamic` produces, so on their own they
    # would keep passing if the typing silently went away. This pins the answer itself.
    # #2430 — the answer is the gradual carrier, `Dynamic` over the nilable facet. Asserting the `Dynamic[`
    # wrapper keeps the pin from passing on a silent regression to the bare union (which drops it).
    it "types `params[:key]` as a gradual carrier over nilable Parameters (#2430)" do
      source = <<~RUBY
        class C
          def create
            Rigor.dump_type(params[:q])
            Rigor.dump_type(params[:user][:name])
          end
        end
      RUBY
      with_demo(source) do |result|
        dumps = result.diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)
        expect(dumps.size).to eq(2)
        expect(dumps).to all(include("Dynamic[ActionController::Parameters?]"))
      end
    end

    # Issue #2430 — a `params[:key]` read is a gradual carrier, so it crosses a declared `String` parameter.
    # The control call is a real mismatch and must still fire: without it, silence could be the harness
    # going dark rather than the boundary accepting the carrier.
    describe "a `params[:key]` value at a declared String parameter (#2430)" do
      let(:source) do
        <<~RUBY
          class C
            def show
              Model.find(params[:id])
              Model.find(42)
            end
          end
        RUBY
      end

      it "is silent with the Parameters RBS stand-in in the project sig/, and the control fires" do
        signatures = { "model.rbs" => MODEL_FIND_SIG, "parameters.rbs" => PARAMETERS_STANDIN_SIG }
        with_demo(source, signatures: signatures) do |result|
          mismatches = result.diagnostics.select { |d| d.rule == "call.argument-type-mismatch" }
          expect(mismatches.size).to eq(1)
          expect(mismatches.first.message).to include("got 42")
        end
      end

      it "is silent with no Parameters declaration in the project sig/, and the control fires" do
        with_demo(source, signatures: { "model.rbs" => MODEL_FIND_SIG }) do |result|
          mismatches = result.diagnostics.select { |d| d.rule == "call.argument-type-mismatch" }
          expect(mismatches.size).to eq(1)
          expect(mismatches.first.message).to include("got 42")
        end
      end
    end

    # Issue #2430 — the chain on the carrier still dispatches to the strong-parameters hook. The dump is the
    # proof: a chain that stopped resolving would answer `Dynamic[top]`, and `.to_h` must dispatch without an
    # `undefined-method` on the carrier.
    it "keeps `.permit`, `.require` and `.to_h` dispatching on a `params[:key]` carrier (#2430)" do
      source = <<~RUBY
        class C
          def create
            Rigor.dump_type(params[:user].permit(:name))
            Rigor.dump_type(params[:user].require(:name))
            Rigor.dump_type(params[:user].to_h)
            Rigor.dump_type(params[:tags].permit!)
          end
        end
      RUBY
      with_demo(source) do |result|
        dumps = result.diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)
        expect(dumps.size).to eq(4)
        expect(dumps[3]).to include("ActionController::Parameters")
        expect(dumps[3]).not_to include("Dynamic[")
        # `permit` off a carrier can only raise or return a real Parameters (#2947): the plain nominal.
        expect(dumps[0]).to include("ActionController::Parameters")
        expect(dumps[0]).not_to include("Dynamic[")
        # `require` off a carrier may return a scalar: still the gradual carrier.
        expect(dumps[1]).to include("Dynamic[ActionController::Parameters]")
        expect(result.diagnostics.map(&:rule)).not_to include("call.undefined-method")
      end
    end

    # Issue #2947 — `expect` / `require` can return a scalar, so a scalar's method on the result is not an
    # undefined method on Parameters. Run with and without the Parameters RBS; `permit` still answers
    # Parameters, so a method Parameters lacks still reports once the RBS makes the class known.
    describe "scalar use of `params.expect` / `params.require` (#2947)" do
      let(:source) do
        <<~RUBY
          class C
            def index
              params.expect(:sort).to_sym
              params.expect(:preview_time).match?(/\\A\\d/)
              params.require(:id).to_sym
              params.permit(:name).no_such_method
            end
          end
        RUBY
      end

      def undefined_methods(result)
        result.diagnostics.select { |d| d.rule == "call.undefined-method" }.map(&:message)
      end

      it "is silent on the scalar uses and reports `permit(...).no_such_method` with the RBS" do
        with_demo(source, signatures: { "parameters.rbs" => PARAMETERS_EXPECT_SIG }) do |result|
          messages = undefined_methods(result)
          expect(messages.size).to eq(1)
          expect(messages.first).to include("no_such_method")
        end
      end

      it "is silent on Array / String methods that share a chain name, called on a carrier" do
        probe = <<~RUBY
          class C
            def index
              params[:ids].compact.first
              params[:name].slice(0, 3).upcase
              params.require(:ids).compact.size
              params.expect(ids: []).slice(0, 2).first
              params[:tags].without("x").join(",")
              params[:tags].compact_blank.join(",")
              params[:tags].deep_dup.first
              params[:tags].extract! { |t| t }.first
            end
          end
        RUBY
        [{ "parameters.rbs" => PARAMETERS_EXPECT_SIG }, {}].each do |signatures|
          with_demo(probe, signatures: signatures) do |result|
            expect(undefined_methods(result)).to be_empty
          end
        end
      end

      it "is silent on the scalar uses with no Parameters RBS" do
        with_demo(source) do |result|
          expect(undefined_methods(result)).to be_empty
        end
      end

      it "types the chain heads as the gradual carrier, which keeps `.permit` resolving" do
        dump_source = <<~RUBY
          class C
            def index
              Rigor.dump_type(params.expect(:sort))
              Rigor.dump_type(params.require(:id).permit(:name))
              Rigor.dump_type(params.require(:a).require(:b))
            end
          end
        RUBY
        [{}, { "parameters.rbs" => PARAMETERS_EXPECT_SIG }].each do |signatures|
          with_demo(dump_source, signatures: signatures) do |result|
            dumps = result.diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)
            expect(dumps.size).to eq(3)
            expect(dumps[0]).to include("Dynamic[ActionController::Parameters]")
            expect(dumps[1]).to include("ActionController::Parameters")
            expect(dumps[2]).to include("Dynamic[ActionController::Parameters]")
          end
        end
      end

      it "does not fold a `params.require(:flag)` condition: it may be a scalar or false" do
        flag_source = <<~RUBY
          class C
            def index
              Rigor.dump_type(params.require(:flag) ? 1 : 2)
            end
          end
        RUBY
        with_demo(flag_source) do |result|
          dump = result.diagnostics.find { |d| d.rule == "dump.type" }
          expect(dump.message).to include("1 | 2")
        end
      end

      it "still types `permit` and `slice` as the plain nominal" do
        dump_source = <<~RUBY
          class C
            def index
              Rigor.dump_type(params.permit(:a))
              Rigor.dump_type(params.slice(:a))
            end
          end
        RUBY
        with_demo(dump_source) do |result|
          dumps = result.diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)
          expect(dumps.size).to eq(2)
          expect(dumps).to all(include("ActionController::Parameters").and(satisfy { |m| !m.include?("Dynamic[") }))
        end
      end
    end

    # Issue #2430 — a nil-check guard on a `params[:key]` read stays silent. This is a labelled guard: the
    # guarded forms are silent under the bare union and under the carrier alike, so no removal of the fix
    # line fails it. The unguarded assigned form is pinned by the possible-nil spec below.
    it "keeps a nil-check guard on a `params[:key]` read silent (#2430 guard)" do
      source = <<~RUBY
        class C
          def create
            q = params[:q]
            return if q.nil?
            q.strip
            r = params[:r]
            r.strip if r
          end
        end
      RUBY
      with_demo(source) do |result|
        rules = result.diagnostics.map(&:rule)
        expect(rules).not_to include("call.possible-nil-receiver")
        expect(rules).not_to include("call.undefined-method")
      end
    end

    # Issue #2430 — the same guard with an actionpack collection installed. The stand-in declares
    # `ActionController::Parameters` without `strip`, so the bare union made both guarded reads report
    # `call.undefined-method` on the narrowed `Parameters` arm: the guard narrowed correctly and the
    # carrier's nominal arm was still wrong. The gradual carrier is silent. This example pins the fix line,
    # so reverting `params_read_type` to the bare union fails it.
    it "keeps a nil-check guard on a `params[:key]` read silent with an actionpack collection (#2430)" do
      source = <<~RUBY
        class C
          def create
            q = params[:q]
            return if q.nil?
            q.strip
            r = params[:r]
            r.strip if r
          end
        end
      RUBY
      with_demo(source, signatures: { "parameters.rbs" => PARAMETERS_STANDIN_SIG }) do |result|
        rules = result.diagnostics.map(&:rule)
        expect(rules).not_to include("call.undefined-method")
        expect(rules).not_to include("call.possible-nil-receiver")
      end
    end

    # Issue #2430 — the carrier gate is pinned from both sides. An untyped value that is not a `params`
    # carrier keeps its own answer, `Dynamic[top]`. Reducing `params_carrier_facet?` to a bare `Dynamic` test
    # would hand this value the `params` answer, and the examples fail. Dropping the `controller_scope?` gate
    # survives on purpose: a carrier is minted only by the controller-only `params` reader, so no carrier
    # exists outside a controller for that gate to refuse.
    it "gives a non-params untyped value no `params` carrier (#2430)" do
      source = <<~RUBY
        class C
          def create
            raw = Object.new.instance_variable_get(:@x)
            Rigor.dump_type(raw[:x])
            Rigor.dump_type(raw.permit(:a))
          end
        end
      RUBY
      with_demo(source) do |result|
        dumps = result.diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)
        expect(dumps.size).to eq(2)
        expect(dumps).to all(include("Dynamic[top]"))
        expect(dumps).to all(satisfy { |m| !m.include?("ActionController::Parameters") })
      end
    end

    # Issue #1101 — the layer under the typing above. `params[:key]` is `Parameters | nil`, and until the
    # dispatcher projected a composite receiver the whole union landed `Dynamic[top]`: the `Parameters`
    # arm resolves only through the user-class ancestor fallback, a tier BELOW the one that distributed
    # unions. `#to_s` is the selector this harness can assert without loading a second plugin —
    # `#present?` / `#blank?` come from `rigor-activesupport-core-ext`'s `Object` rows, which the survey
    # configs enable and this one does not.
    it "answers a method call on the nilable `params[:key]` carrier without a false positive (#1101, #2430)" do
      source = <<~RUBY
        class C
          def create
            Rigor.dump_type(params[:q].to_s)
            Rigor.dump_type(params[:q].nil?)
          end
        end
      RUBY
      with_demo(source) do |result|
        dumps = result.diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)
        # #2430 changed the answer, and the reason is the engine, not the plugin. The carrier is `Dynamic`,
        # and the composite-receiver tier projects a `Union` receiver but not a `Dynamic` one, so `to_s` is
        # no longer resolved arm by arm (it was `"" | String` on the bare union). The gradual `Dynamic[top]`
        # is a loss of precision, not a false positive (ADR-5). `nil?` answers `bool` on every receiver.
        expect(dumps[0]).to include("Dynamic[top]")
        expect(dumps[1]).to include("bool")
      end
    end

    it "draws no possible-nil-receiver on an assigned `params[:key]` — the `[] -> Parameters?` hazard (#534)" do
      # `#[] -> Parameters | nil` fixes every fold above and still carries the chain, but
      # `call.possible-nil-receiver` fires on `Prism::LocalVariableReadNode` receivers
      # (`CheckRules::NilReceiver.diagnostic`'s local-read restriction) — i.e. exactly the
      # `q = params[:q]; q.strip` shape Rails controllers use constantly — at error severity, once
      # per unguarded use.
      source = <<~RUBY
        class C
          def create
            q = params[:q]
            q.strip
            attrs = params[:user]
            attrs.permit(:name)
          end
        end
      RUBY
      with_demo(source) do |result|
        nil_receivers = result.diagnostics.select { |d| d.rule == "call.possible-nil-receiver" }
        expect(nil_receivers).to be_empty
        # #574 — the chain still carries, so the silence is the rule declining on an unknowable witness
        # rather than the typing having evaporated back to `Dynamic`.
        expect(result.diagnostics.map(&:rule)).not_to include("call.undefined-method")
      end
    end

    it "CONTROL: the harness fires undefined-method and possible-nil-receiver in this fixture shape" do
      # The must-fire sibling for the three `#[]` controls above.
      source = <<~RUBY
        class C
          def create
            "a string".no_such_method_on_string
            s = ["a", nil].sample
            s.upcase
          end
        end
      RUBY
      with_demo(source) do |result|
        rules = result.diagnostics.map(&:rule)
        expect(rules).to include("call.undefined-method")
        expect(rules).to include("call.possible-nil-receiver")
      end
    end

    it "CONTROL: the harness fires the truthiness fold in this fixture shape" do
      # The must-fire sibling for the Arm-A pin: three specs above assert
      # `flow.always-truthy-condition` empty, which a rule-id rename would vacuate silently.
      source = <<~RUBY
        class C
          def create
            flag = true
            "y" if flag
          end
        end
      RUBY
      with_demo(source) do |result|
        rules = result.diagnostics.map(&:rule)
        expect(rules).to include("flow.always-truthy-condition")
      end
    end

    it "does not re-type `require` / `permit` on a non-Parameters receiver" do
      # The receiver gate is `ActionController::Parameters` — a bare `require 'x'` (Kernel) or a `permit`
      # on some other object must not become Parameters.
      source = <<~RUBY
        class C
          def create
            Rigor.dump_type(require("set"))
          end
        end
      RUBY
      with_demo(source) do |result|
        dump = result.diagnostics.find { |d| d.rule == "dump.type" }
        expect(dump).not_to be_nil
        expect(dump.message).not_to include("ActionController::Parameters")
      end
    end
  end

  # Issue #534 "same lane" — the request predicates and the FlashHash chain. Each contract read off
  # Rails v8.0.2 / rack v3.1.8. Written as paired assertions for the same reason #578's block is: the
  # value of every answer here is that it is HONEST, and the negatives are what discriminate an honest
  # answer from a merely useful-looking one.
  #
  # `request.format` was withdrawn from this batch under review and is filed separately: a
  # `Mime::Type | Mime::NullType` union is nil-free, so unlike `true | false` it is NOT flow-inert, and
  # `Mime::NullType` carries an explicit `def nil?; true; end` that a nil-free union mismodels.
  describe "the request / flash surface (#534)" do
    def type_dumps(result)
      result.diagnostics.select { |d| d.rule == "dump.type" }.map(&:message)
    end

    def rule_ids(result)
      result.diagnostics.map(&:rule)
    end

    it "types every genuine-boolean request predicate as `bool`" do
      # The admission rule: a zero-argument predicate whose Rails/Rack body cannot return a non-boolean.
      # `request_method == POST` x10 from Rack::Request::Helpers, `/XMLHttpRequest/i.match?` for
      # xhr?/xml_http_request?, `scheme == "https" || scheme == "wss"` for ssl?, two `LOCALHOST.match?`
      # conjuncts for local?, `FORM_DATA_MEDIA_TYPES.include?(media_type)` for form_data?.
      names = Rigor::Plugin::Actionpack::REQUEST_PREDICATE_METHODS
      body = names.map { |n| "    Rigor.dump_type(request.#{n})" }.join("\n")
      with_demo("class C\n  def create\n#{body}\n  end\nend\n") do |result|
        expect(type_dumps(result).size).to eq(names.size)
        expect(type_dumps(result)).to all(eq("dump_type: bool"))
      end
    end

    it "leaves `request.format` untyped — withdrawn from this batch under review (#534)" do
      # The pin for the withdrawal, so re-adding the rule has to break a named assertion rather than
      # slip back in. `Mime::Type | Mime::NullType` is nil-free, hence not flow-inert the way the
      # predicates' `true | false` is, and `Mime::NullType` defines `nil?` as `true` — a
      # nil-masquerading object a nil-free union mismodels. Typing it needs its own adjudication.
      source = <<~RUBY
        class C
          def create
            Rigor.dump_type(request.format)
          end
        end
      RUBY
      with_demo(source) do |result|
        expect(type_dumps(result)).to eq(["dump_type: Dynamic[top]"])
      end
    end

    it "keeps a `request.format` condition unfolded — the withdrawn union's hazard (#534)" do
      # The shape review used to reject the union: no dump assertion, so what turns it red is the false
      # positive itself. Under `format -> Mime::Type | Mime::NullType` the ternary folds to `:f` and the
      # live `mode == :n` guard draws `flow.always-truthy-condition`.
      source = <<~RUBY
        class C
          def create
            mode = request.format ? :f : :n
            return "a" if mode == :n

            "b"
          end

          def nil_branch
            return "none" if request.format.nil?

            "some"
          end
        end
      RUBY
      with_demo(source) do |result|
        expect(rule_ids(result)).not_to include("flow.always-truthy-condition")
        expect(rule_ids(result)).not_to include("flow.unreachable-branch")
      end
    end

    it "types the FlashHash chain, and reads the arity of `keep` / `discard`" do
      # `now` is `@now ||= FlashNow.new(self)`. `keep` / `discard` are `k ? self[k] : self`, so only the
      # zero-argument spelling has an answer this plugin can name — given a key they are leaf reads and
      # must fall through to the untyped verdict below.
      source = <<~RUBY
        class C
          def create
            Rigor.dump_type(flash.now)
            Rigor.dump_type(flash.keep)
            Rigor.dump_type(flash.discard)
            Rigor.dump_type(flash.keep(:notice))
          end
        end
      RUBY
      with_demo(source) do |result|
        expect(type_dumps(result)).to eq(
          [
            "dump_type: ActionDispatch::Flash::FlashNow",
            "dump_type: ActionDispatch::Flash::FlashHash",
            "dump_type: ActionDispatch::Flash::FlashHash",
            "dump_type: Dynamic[top]"
          ]
        )
      end
    end

    it "does not hijack the predicate / flash names on other receivers" do
      # `post?`, `keep` and `now` are ordinary method names. Both rules are receiver-gated on the
      # request-context nominals, so a project's own object keeps its answers.
      source = <<~RUBY
        class Poll
          def post?
            true
          end

          def keep
            "kept"
          end
        end

        class C
          def create
            Rigor.dump_type(Poll.new.post?)
            Rigor.dump_type(Poll.new.keep)
            Rigor.dump_type(Time.now)
          end
        end
      RUBY
      with_demo(source) do |result|
        expect(type_dumps(result)).to eq(["dump_type: true", 'dump_type: "kept"', "dump_type: Time"])
      end
    end

    it "keeps the new surface FP-safe (no undefined-method on the chains)" do
      source = <<~RUBY
        class C
          def create
            flash.now[:alert] = "oops"
            flash.now.whatever_rails_adds
            flash.keep.discard
            flash.keep.sweep
          end
        end
      RUBY
      with_demo(source) do |result|
        expect(rule_ids(result)).not_to include("call.undefined-method")
      end
    end

    # --- the `bool` adjudication ------------------------------------------------------------------
    #
    # `flow.always-truthy-condition` fires when the flow proves a condition folds to ONE constant, and
    # `true | false` never does. Verified by construction: typing the predicates `Constant[true]`
    # instead turns the control-flow example below red with four firings, so `bool` — the union — is
    # precisely what makes them admissible. (The operator example stays green under that arm; it is a
    # plain regression pin for a shape nothing currently folds, and leans on the CONTROL below for its
    # liveness.) Contrast `Parameters#[]` (#578), where the candidate was a non-nil nominal standing in
    # for a value that is nil at runtime, and the fold it licensed was real.
    it "draws no fold on a predicate control-flow guard — the `bool` question (#534)" do
      # The ternary is the exact shape that rejected `Parameters#[] -> Parameters`: there `mode`
      # collapsed to one arm and the live `==` guard after it fired. Here `mode` keeps both arms.
      source = <<~RUBY
        class C
          def create
            return unless request.post?

            if request.xhr?
              1
            else
              2
            end
          end

          def ternary
            mode = request.get? ? :read : :write
            return "r" if mode == :read

            "w"
          end
        end
      RUBY
      with_demo(source) do |result|
        expect(rule_ids(result)).not_to include("flow.always-truthy-condition")
        expect(rule_ids(result)).not_to include("flow.unreachable-branch")
      end
    end

    it "draws no fold on predicate boolean operators (#534)" do
      source = <<~RUBY
        class C
          def boolean_ops
            request.post? && request.xhr?
            x = !request.get?
            y = request.ssl? || request.local?
            [x, y]
          end

          def raise_guard
            raise "not a post" unless request.post?

            request.xhr?
          end
        end
      RUBY
      with_demo(source) do |result|
        expect(rule_ids(result)).not_to include("flow.always-truthy-condition")
        expect(rule_ids(result)).not_to include("flow.unreachable-branch")
      end
    end

    # --- `[]=` needs nothing ----------------------------------------------------------------------
    it "already types a flash / session write as its RHS, with no rule for `[]=` (#534)" do
      # Ruby's assignment-expression semantics fix the value of `flash[:k] = v` at `v` whatever `[]=`
      # returns, and the engine already models that. This is the pin for NOT adding a `[]=` rule: a
      # contribution here could only agree with this answer or contradict it. The corpus's
      # "`FlashHash#[]=` 127 / 29" is a named-receiver *pair* count, which no return type can move.
      source = <<~RUBY
        class C
          def create
            Rigor.dump_type(flash[:notice] = "hi")
            Rigor.dump_type(session[:user_id] = 1)
            Rigor.dump_type(flash.now[:alert] = :bad)
          end
        end
      RUBY
      with_demo(source) do |result|
        expect(type_dumps(result)).to eq(['dump_type: "hi"', "dump_type: 1", "dump_type: :bad"])
      end
    end

    # --- the leaf-read adjudication ---------------------------------------------------------------
    it "keeps `flash[:key]` and `session[:key]` untyped (#534)" do
      source = <<~RUBY
        class C
          def leaf_reads
            Rigor.dump_type(flash[:notice])
            Rigor.dump_type(session[:user_id])
          end
        end
      RUBY
      with_demo(source) do |result|
        expect(type_dumps(result)).to eq(["dump_type: Dynamic[top]"] * 2)
      end
    end

    it "draws no possible-nil-receiver on an assigned leaf read — the `String?` arm (#534)" do
      # Deliberately carries NO dump assertion, so the thing that turns it red is the false positive
      # itself and not merely a changed type. Verified: under `flash[:k] -> String | nil`,
      # `note.upcase` fires `call.possible-nil-receiver` at ERROR severity. `uid.to_i` stays silent
      # under that arm because `NilClass` has `to_i`, which is what makes the noise unpredictable
      # rather than absent — and is why the fixture uses two different methods.
      source = <<~RUBY
        class C
          def assigned_use
            uid = session[:user_id]
            uid.to_i
            note = flash[:notice]
            note.upcase
          end
        end
      RUBY
      with_demo(source) do |result|
        expect(rule_ids(result)).not_to include("call.possible-nil-receiver")
      end
    end

    it "keeps a leaf-read condition unfolded — the non-nil `String` arm (#534)" do
      # The other arm, same construction: no dump assertion, so the false positive is the trigger.
      # Verified: under `flash[:k] -> String`, the ternary folds to `:flash` and the live
      # `mode == :plain` guard draws `flow.always-truthy-condition` — a diagnostic on a branch the
      # program takes. This is `Parameters#[]`'s Arm A (#578) reproduced on FlashHash.
      source = <<~RUBY
        class C
          def ternary
            mode = flash[:notice] ? :flash : :plain
            return "f" if mode == :plain

            "p"
          end

          def session_guard
            return unless session[:user_id]

            "in"
          end
        end
      RUBY
      with_demo(source) do |result|
        expect(rule_ids(result)).not_to include("flow.always-truthy-condition")
      end
    end

    it "CONTROL: the harness fires all three rules the negatives above assert absent" do
      # The must-fire sibling for this whole block — without it, a rule-id rename or an unanalysed
      # fixture would make every negative pass while reporting nothing.
      source = <<~RUBY
        class C
          def create
            "a string".no_such_method_on_string
            s = ["a", nil].sample
            s.upcase
            flag = true
            "y" if flag
          end
        end
      RUBY
      with_demo(source) do |result|
        expect(rule_ids(result)).to include("call.undefined-method")
        expect(rule_ids(result)).to include("call.possible-nil-receiver")
        expect(rule_ids(result)).to include("flow.always-truthy-condition")
      end
    end
  end

  describe "helper-call error diagnostics (canonically delegated to rigor-rails-routes)" do
    # rigor-actionpack and rigor-rails-routes both consume the same `:helper_table` fact. To avoid every
    # typo'd / wrong-arity helper call surfacing twice (once per plugin) on every Rails project, the actionpack
    # plugin emits only the info-level route-resolution (`helper-call`) and defers `unknown-helper` /
    # `wrong-helper-arity` to rigor-rails-routes. Mastodon pre-fix saw +301 duplicate errors from this overlap.
    # These specs assert the new contract: rails-routes still fires.
    it "rigor-rails-routes fires `unknown-helper` with a did-you-mean suggestion on a typo" do
      source = "class C\n  def show\n    usres_path\n  end\nend\n"
      with_demo(source) do |result|
        err = result.diagnostics.find do |d|
          d.source_family == "plugin.rails-routes" && d.rule == "unknown-helper"
        end
        expect(err).not_to be_nil
        expect(err.severity).to eq(:error)
        expect(err.message).to include("usres_path")
        expect(err.message).to include("users_path")
      end
    end

    it "actionpack stays silent on the unknown helper (no duplicate)" do
      source = "class C\n  def show\n    usres_path\n  end\nend\n"
      with_demo(source) do |result|
        ap_unknown = actionpack_diagnostics(result).select { |d| d.rule == "unknown-helper" }
        expect(ap_unknown).to be_empty
      end
    end

    it "rigor-rails-routes fires the arity-mismatch diagnostic on overflow" do
      # `about_path` is arity 0 — `accepts_arity?` allows `arity + 1` for the trailing-options-hash idiom, so
      # we pass 2 explicit args to overflow past the `0 + 1` tolerance. Underflow (passing 0 args to a
      # non-zero-arity helper) is silenced inside controller paths because of Rails' implicit-params-fill pattern.
      source = "class C\n  def show\n    about_path(1, 2)\n  end\nend\n"
      with_demo(source) do |result|
        err = result.diagnostics.find do |d|
          d.source_family == "plugin.rails-routes" && d.rule == "wrong-arity"
        end
        expect(err).not_to be_nil
        expect(err.severity).to eq(:error)
      end
    end

    it "actionpack stays silent on the arity mismatch (no duplicate)" do
      source = "class C\n  def show\n    about_path(1, 2)\n  end\nend\n"
      with_demo(source) do |result|
        ap_arity = actionpack_diagnostics(result).select { |d| d.rule == "wrong-helper-arity" }
        expect(ap_arity).to be_empty
      end
    end
  end

  describe "scope filtering" do
    it "skips files outside `controller_search_paths`" do # rubocop:disable RSpec/ExampleLength
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "config"))
        FileUtils.mkdir_p(File.join(dir, "lib"))
        File.write(File.join(dir, "config", "routes.rb"), DEFAULT_AP_ROUTES_RB)
        File.write(File.join(dir, "lib", "noncontroller.rb"), "usres_path\n")

        configuration = Rigor::Configuration.new(
          Rigor::Configuration::DEFAULTS.merge(
            "paths" => [File.join(dir, "lib")],
            "plugins" => %w[rigor-rails-routes rigor-actionpack]
          )
        )

        Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration,
            cache_store: nil,
            plugin_requirer: lambda do |name|
              case File.basename(name, ".rb")
              when "rigor-rails-routes" then Rigor::Plugin.register(Rigor::Plugin::RailsRoutes)
              when "rigor-actionpack" then Rigor::Plugin.register(Rigor::Plugin::Actionpack)
              end
              true
            end
          )
          result = guarded_run(runner)
          # The rails-routes plugin still validates the `usres_path` call (its own walker doesn't filter by
          # path), but actionpack's path filter must skip the lib/ file.
          ap_diags = result.diagnostics.select { |d| d.source_family == "plugin.actionpack" }
          expect(ap_diags).to be_empty
        end
      end
    end
  end

  describe "filter chains (Phase 2)" do
    def with_controllers(controllers:, routes: DEFAULT_AP_ROUTES_RB)
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "config"))
        FileUtils.mkdir_p(File.join(dir, "app", "controllers"))
        File.write(File.join(dir, "config", "routes.rb"), routes)
        controllers.each do |relative, contents|
          full = File.join(dir, "app", "controllers", relative)
          FileUtils.mkdir_p(File.dirname(full))
          File.write(full, contents)
        end
        configuration = Rigor::Configuration.new(
          Rigor::Configuration::DEFAULTS.merge(
            "paths" => [File.join(dir, "app", "controllers")],
            "plugins" => %w[rigor-rails-routes rigor-actionpack]
          )
        )
        Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: nil,
            plugin_requirer: lambda { |name|
              case File.basename(name, ".rb")
              when "rigor-rails-routes" then Rigor::Plugin.register(Rigor::Plugin::RailsRoutes)
              when "rigor-actionpack" then Rigor::Plugin.register(Rigor::Plugin::Actionpack)
              end
              true
            }
          )
          yield guarded_run(runner)
        end
      end
    end

    # Issue #4233
    it "suggests a method of the parent to a filter in another encoding, in both directions" do
      latin1 = ->(text) { "# coding: iso-8859-1\n#{text}".encode("ISO-8859-1").b }
      child = "class UsersController < ApplicationController\n  before_action :vérifie\nend\n"
      parent = "class ApplicationController\n  def vérifier; end\nend\n"

      [[parent, latin1.call(child)], [latin1.call(parent), child]].each do |base, sub|
        controllers = { "application_controller.rb" => base, "users_controller.rb" => sub }
        with_controllers(controllers: controllers) do |result|
          expect(actionpack_diagnostics(result).map(&:message))
            .to include(include("`before_action :vérifie` references no method", "Did you mean `:vérifier`?"))
        end
      end
    end

    it "emits a `filter-call` info trace for a `before_action` referencing a defined method" do
      with_controllers(controllers: {
                         "users_controller.rb" => <<~RUBY
                           class UsersController
                             before_action :authenticate!
                             def authenticate!; end
                           end
                         RUBY
                       }) do |result|
        info = actionpack_diagnostics(result).find { |d| d.rule == "filter-call" }
        expect(info).not_to be_nil
        expect(info.severity).to eq(:info)
        expect(info.message).to include("before_action :authenticate!")
      end
    end

    # Issue #1821 — `"\xff".to_sym` raises EncodingError; a filter name no Symbol holds is skipped.
    it "skips a filter name with invalid bytes and still traces the readable one" do
      controller = "class UsersController\n  before_action \"\\xff\", :authenticate!\n  def authenticate!; end\nend\n"
      with_controllers(controllers: { "users_controller.rb" => controller }) do |result|
        expect(result.diagnostics.map(&:rule)).not_to include("runtime-error")
        expect(actionpack_diagnostics(result).map(&:rule)).to include("filter-call")
      end
    end

    it "fires `unknown-filter-method` with a did-you-mean for a typo'd filter name" do
      with_controllers(controllers: {
                         "users_controller.rb" => <<~RUBY
                           class UsersController
                             before_action :authenticat!
                             def authenticate!; end
                           end
                         RUBY
                       }) do |result|
        err = actionpack_diagnostics(result).find { |d| d.rule == "unknown-filter-method" }
        expect(err).not_to be_nil
        expect(err.severity).to eq(:error)
        expect(err.message).to include("authenticat!")
        expect(err.message).to include("Did you mean `:authenticate!`?")
      end
    end

    it "resolves filter methods inherited from a parent controller (one level)" do
      with_controllers(controllers: {
                         "application_controller.rb" => "class ApplicationController\n  def authenticate!; end\nend\n",
                         "users_controller.rb" => <<~RUBY
                           class UsersController < ApplicationController
                             before_action :authenticate!
                           end
                         RUBY
                       }) do |result|
        diags = actionpack_diagnostics(result)
        expect(diags.select { |d| d.rule == "unknown-filter-method" }).to be_empty
        expect(diags.select { |d| d.rule == "filter-call" }).not_to be_empty
      end
    end

    it "ignores the trailing `only:` / `except:` keyword hash when validating filter names" do
      with_controllers(controllers: {
                         "users_controller.rb" => <<~RUBY
                           class UsersController
                             before_action :set_user, only: %i[show edit]
                             def set_user; end
                             def show; end
                             def edit; end
                           end
                         RUBY
                       }) do |result|
        # `:show` and `:edit` are action names, NOT filter names — Phase 2 must NOT flag them as unknown
        # filters. (Phase 2.5 will validate the action-name arguments separately.)
        unknown = actionpack_diagnostics(result).select { |d| d.rule == "unknown-filter-method" }
        expect(unknown).to be_empty
      end
    end

    it "supports the full filter DSL family (skip_before_action, around_action, prepend_*)" do
      with_controllers(controllers: {
                         "users_controller.rb" => <<~RUBY
                           class UsersController
                             skip_before_action :authenticate!
                             around_action :log_request
                             prepend_before_action :setup
                             def authenticate!; end
                             def log_request; end
                             def setup; end
                           end
                         RUBY
                       }) do |result|
        infos = actionpack_diagnostics(result).select { |d| d.rule == "filter-call" }
        expect(infos.length).to eq(3)
      end
    end

    it "resolves filter methods transitively through `include` chains (Mastodon shape)" do
      # AccountsController includes SignatureAuthentication, SignatureAuthentication includes
      # SignatureVerification, SignatureVerification defines `require_account_signature!`. Pre-fix all 177
      # such Mastodon call sites surfaced as `unknown-filter-method`.
      with_controllers(controllers: {
                         "concerns/signature_verification.rb" => <<~RUBY,
                           module SignatureVerification
                             def require_account_signature!; end
                           end
                         RUBY
                         "concerns/signature_authentication.rb" => <<~RUBY,
                           module SignatureAuthentication
                             include SignatureVerification
                           end
                         RUBY
                         "accounts_controller.rb" => <<~RUBY
                           class AccountsController
                             include SignatureAuthentication

                             before_action :require_account_signature!
                           end
                         RUBY
                       }) do |result|
        diags = actionpack_diagnostics(result)
        expect(diags.select { |d| d.rule == "unknown-filter-method" }).to be_empty
        expect(diags.select { |d| d.rule == "filter-call" }).not_to be_empty
      end
    end

    # ──────────────────────────────────────────────────────
    # Mastodon shape: `module Admin; class AccountsController < BaseController; end; end` (nested-module form).
    # Pre-fix this registered the inner class as bare `AccountsController`, clobbering the top-level
    # `app/controllers/accounts_controller.rb` entry. The fix threads the enclosing module qualifier through
    # the AST walk so the entry's `class_name` is fully qualified.
    # ──────────────────────────────────────────────────────

    it "qualifies a nested-module class declaration with its enclosing scope" do
      with_controllers(controllers: {
                         "application_controller.rb" => "class ApplicationController\n  def require_user!; end\nend\n",
                         "admin/base_controller.rb" => <<~RUBY,
                           module Admin
                             class BaseController < ApplicationController
                               def admin_only!; end
                             end
                           end
                         RUBY
                         "admin/accounts_controller.rb" => <<~RUBY
                           module Admin
                             class AccountsController < BaseController
                               before_action :admin_only!
                               before_action :require_user!
                             end
                           end
                         RUBY
                       }) do |result|
        unknown = actionpack_diagnostics(result).select { |d| d.rule == "unknown-filter-method" }
        expect(unknown).to be_empty
      end
    end

    it "walks the full ancestor chain (multi-level inheritance)" do
      # `Admin::AccountsController < Admin::BaseController < ApplicationController` — `require_user!` is
      # defined on the GRANDPARENT. Pre-fix only the immediate parent was walked, so this case false-fired.
      with_controllers(controllers: {
                         "application_controller.rb" => <<~RUBY,
                           class ApplicationController
                             def require_user!; end
                           end
                         RUBY
                         "admin/base_controller.rb" => <<~RUBY,
                           module Admin
                             class BaseController < ApplicationController
                             end
                           end
                         RUBY
                         "admin/accounts_controller.rb" => <<~RUBY
                           module Admin
                             class AccountsController < BaseController
                               before_action :require_user!
                             end
                           end
                         RUBY
                       }) do |result|
        unknown = actionpack_diagnostics(result).select { |d| d.rule == "unknown-filter-method" }
        expect(unknown).to be_empty
      end
    end

    it "resolves a parent class name lexically (Admin::BaseController over top-level BaseController)" do
      with_controllers(controllers: {
                         "base_controller.rb" => <<~RUBY,
                           class BaseController
                             def top_level_only!; end
                           end
                         RUBY
                         "admin/base_controller.rb" => <<~RUBY,
                           module Admin
                             class BaseController
                               def admin_only!; end
                             end
                           end
                         RUBY
                         "admin/accounts_controller.rb" => <<~RUBY
                           module Admin
                             class AccountsController < BaseController
                               before_action :admin_only!
                             end
                           end
                         RUBY
                       }) do |result|
        unknown = actionpack_diagnostics(result).select { |d| d.rule == "unknown-filter-method" }
        expect(unknown).to be_empty
      end
    end

    it "resolves skip_before_action :name through the ancestor chain" do
      # The dominant Mastodon case (13 of 42 errors pre-fix): `skip_before_action :require_functional!`
      # references a filter declared on the parent.
      with_controllers(controllers: {
                         "application_controller.rb" => <<~RUBY,
                           class ApplicationController
                             before_action :require_functional!
                             def require_functional!; end
                           end
                         RUBY
                         "accounts_controller.rb" => <<~RUBY
                           class AccountsController < ApplicationController
                             skip_before_action :require_functional!
                           end
                         RUBY
                       }) do |result|
        unknown = actionpack_diagnostics(result).select { |d| d.rule == "unknown-filter-method" }
        expect(unknown).to be_empty
      end
    end

    it "suppresses unknown-filter-method when the controller includes a gem-shipped (unresolved) concern" do
      # Devise / Pundit-style: the controller `include`s a module whose source isn't in `app/controllers/`. We
      # can't see what methods that module provides, so an unrecognized `before_action :authenticate_user!`
      # MUST stay silent — the method could legitimately come from the unresolved include.
      with_controllers(controllers: {
                         "application_controller.rb" => <<~RUBY
                           class ApplicationController
                             include Devise::Controllers::Helpers

                             before_action :authenticate_user!
                           end
                         RUBY
                       }) do |result|
        diags = actionpack_diagnostics(result)
        expect(diags.select { |d| d.rule == "unknown-filter-method" }).to be_empty
      end
    end

    it "suppresses unknown-filter-method when the controller inherits from a gem-shipped (unresolved) parent" do
      # Devise/Doorkeeper-style:
      #   class Auth::ConfirmationsController < Devise::ConfirmationsController
      # The gem-shipped parent's own ancestor chain is invisible to us, so a `skip_before_action
      # :check_self_destruct!` against a filter that the parent's ancestors might legitimately define MUST
      # stay silent — same rationale as the unresolved-include case above.
      with_controllers(controllers: {
                         "auth/confirmations_controller.rb" => <<~RUBY
                           class Auth::ConfirmationsController < Devise::ConfirmationsController
                             skip_before_action :check_self_destruct!
                             skip_before_action :require_functional!
                           end
                         RUBY
                       }) do |result|
        diags = actionpack_diagnostics(result)
        expect(diags.select { |d| d.rule == "unknown-filter-method" }).to be_empty
      end
    end

    # #621 — `ControllerDiscoverer` ASSIGNED each declaration into the entry Hash, so a controller declared
    # in two files kept only the one that sorted later in the glob and every filter target the other file
    # defined surfaced as a false `unknown-filter-method`. The rooted spelling made it worse: `module Admin;
    # class ::UsersController` was keyed as the nonsense `"Admin::UsersController"`, which the analyzer's
    # own (identical) qualification could not name either.
    describe "rooted declarations and reopens (#621)" do
      it "keeps the earlier declaration's methods when a later file reopens the controller" do
        with_controllers(controllers: {
                           "a_users_controller.rb" => <<~RUBY,
                             class UsersController
                               before_action :authenticate!
                               def authenticate!; end
                             end
                           RUBY
                           "z_users_controller_ext.rb" => <<~RUBY
                             class UsersController
                               before_action :set_user
                               def set_user; end
                             end
                           RUBY
                         }) do |result|
          diags = actionpack_diagnostics(result)
          expect(diags.select { |d| d.rule == "unknown-filter-method" }.map(&:message)).to be_empty
          expect(diags.select { |d| d.rule == "filter-call" }.size).to eq(2)
        end
      end

      it "merges a ROOTED reopen into the same entry as the plain declaration" do
        with_controllers(controllers: {
                           "a_users_controller.rb" => <<~RUBY,
                             class ::UsersController
                               before_action :authenticate!
                               def authenticate!; end
                             end
                           RUBY
                           "z_users_controller_ext.rb" => <<~RUBY
                             class UsersController
                               before_action :set_user
                               def set_user; end
                             end
                           RUBY
                         }) do |result|
          diags = actionpack_diagnostics(result)
          expect(diags.select { |d| d.rule == "unknown-filter-method" }.map(&:message)).to be_empty
          expect(diags.select { |d| d.rule == "filter-call" }.size).to eq(2)
        end
      end

      it "keeps the parent class a rooted declaration spells when the reopen omits it" do
        with_controllers(controllers: {
                           "application_controller.rb" =>
                             "class ApplicationController\n  def authenticate!; end\nend\n",
                           "a_users_controller.rb" => "class ::UsersController < ApplicationController\nend\n",
                           "z_users_controller_ext.rb" => <<~RUBY
                             class UsersController
                               before_action :authenticate!
                             end
                           RUBY
                         }) do |result|
          diags = actionpack_diagnostics(result)
          expect(diags.select { |d| d.rule == "unknown-filter-method" }).to be_empty
          expect(diags.select { |d| d.rule == "filter-call" }).not_to be_empty
        end
      end

      it "keys a controller declared rooted INSIDE a module as the top-level constant it names" do
        with_controllers(controllers: {
                           "admin/users_controller.rb" => <<~RUBY
                             module Admin
                               class ::UsersController
                                 before_action :authenticate!
                                 def authenticate!; end
                               end
                             end
                           RUBY
                         }) do |result|
          diags = actionpack_diagnostics(result)
          expect(diags.select { |d| d.rule == "unknown-filter-method" }).to be_empty
          expect(diags.select { |d| d.rule == "filter-call" }).not_to be_empty
        end
      end

      it "still fires unknown-filter-method for a name neither declaration defines" do
        with_controllers(controllers: {
                           "a_users_controller.rb" => <<~RUBY,
                             class ::UsersController
                               def authenticate!; end
                             end
                           RUBY
                           "z_users_controller_ext.rb" => <<~RUBY
                             class UsersController
                               before_action :authenticat!
                               def set_user; end
                             end
                           RUBY
                         }) do |result|
          err = actionpack_diagnostics(result).find { |d| d.rule == "unknown-filter-method" }
          expect(err).not_to be_nil
          expect(err.severity).to eq(:error)
          expect(err.message).to include("authenticat!")
          # The merged method set is what the suggestion is drawn from — proof the union reached the rule.
          expect(err.message).to include("Did you mean `:authenticate!`?")
        end
      end
    end
  end

  describe "render targets (Phase 3)" do
    def with_render_demo(controller_source, views: {})
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "config"))
        FileUtils.mkdir_p(File.join(dir, "app", "controllers"))
        File.write(File.join(dir, "config", "routes.rb"), DEFAULT_AP_ROUTES_RB)
        File.write(File.join(dir, "app", "controllers", "users_controller.rb"), controller_source)
        views.each do |relative, contents|
          full = File.join(dir, "app", "views", relative)
          FileUtils.mkdir_p(File.dirname(full))
          File.write(full, contents)
        end
        configuration = Rigor::Configuration.new(
          Rigor::Configuration::DEFAULTS.merge(
            "paths" => [File.join(dir, "app", "controllers")],
            "plugins" => %w[rigor-rails-routes rigor-actionpack]
          )
        )
        Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: nil,
            plugin_requirer: lambda { |name|
              case File.basename(name, ".rb")
              when "rigor-rails-routes" then Rigor::Plugin.register(Rigor::Plugin::RailsRoutes)
              when "rigor-actionpack" then Rigor::Plugin.register(Rigor::Plugin::Actionpack)
              end
              true
            }
          )
          yield guarded_run(runner)
        end
      end
    end

    it "resolves `render :show` to `app/views/users/show.html.erb`" do
      with_render_demo(
        "class UsersController\n  def show\n    render :show\n  end\nend\n",
        views: { "users/show.html.erb" => "<h1>Show</h1>\n" }
      ) do |result|
        info = actionpack_diagnostics(result).find { |d| d.rule == "render-target" }
        expect(info).not_to be_nil
        expect(info.severity).to eq(:info)
        expect(info.message).to include("users/show")
        expect(info.message).to include(".html.erb")
      end
    end

    it "resolves `render \"shared/header\"` to `app/views/shared/header.html.erb`" do
      with_render_demo(
        "class UsersController\n  def show\n    render \"shared/header\"\n  end\nend\n",
        views: { "shared/header.html.erb" => "<header></header>\n" }
      ) do |result|
        info = actionpack_diagnostics(result).find { |d| d.rule == "render-target" }
        expect(info).not_to be_nil
        expect(info.message).to include("shared/header")
      end
    end

    it "resolves `render partial: \"user\"` to `app/views/users/_user.html.erb`" do
      with_render_demo(
        "class UsersController\n  def show\n    render partial: \"user\"\n  end\nend\n",
        views: { "users/_user.html.erb" => "<%= @user %>\n" }
      ) do |result|
        info = actionpack_diagnostics(result).find { |d| d.rule == "render-target" }
        expect(info).not_to be_nil
        expect(info.message).to include("users/_user")
      end
    end

    # Issue #4233 — the template was looked up by the escape as it is written.
    it "resolves a template named with an escape" do
      with_render_demo(
        "class UsersController\n  def show\n    render :\"sh\\x6fw\"\n  end\nend\n",
        views: { "users/show.html.erb" => "<h1>Show</h1>\n" }
      ) do |result|
        expect(actionpack_diagnostics(result).map(&:rule)).to include("render-target")
      end
    end

    it "fires `missing-template` when the resolved view doesn't exist" do
      with_render_demo(
        "class UsersController\n  def show\n    render :missing\n  end\nend\n"
      ) do |result|
        err = actionpack_diagnostics(result).find { |d| d.rule == "missing-template" }
        expect(err).not_to be_nil
        expect(err.severity).to eq(:error)
        expect(err.message).to include("users/missing")
      end
    end

    it "checks `.text.erb` as a fallback extension" do
      with_render_demo(
        "class UsersController\n  def show\n    render :show\n  end\nend\n",
        views: { "users/show.text.erb" => "Show\n" }
      ) do |result|
        info = actionpack_diagnostics(result).find { |d| d.rule == "render-target" }
        expect(info).not_to be_nil
        expect(info.message).to include(".text.erb")
      end
    end

    it "ignores `render plain:` / `render json:` / `render layout:` and other non-template shapes" do
      with_render_demo(
        <<~RUBY
          class UsersController
            def show; render plain: "ok"; end
            def as_json; render json: { ok: true }; end
            def with_layout; render layout: "admin"; end
          end
        RUBY
      ) do |result|
        renders = actionpack_diagnostics(result).select do |d|
          %w[render-target missing-template].include?(d.rule)
        end
        expect(renders).to be_empty
      end
    end
  end

  describe "strong parameters (Phase 1)" do
    def with_strong_params(controller_source)
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "config"))
        FileUtils.mkdir_p(File.join(dir, "app", "controllers"))
        FileUtils.mkdir_p(File.join(dir, "app", "models"))
        FileUtils.mkdir_p(File.join(dir, "db"))
        File.write(File.join(dir, "config", "routes.rb"), DEFAULT_AP_ROUTES_RB)
        File.write(File.join(dir, "db", "schema.rb"), SCHEMA_FOR_PHASE1)
        File.write(File.join(dir, "app", "models", "user.rb"), USER_MODEL_FOR_PHASE1)
        File.write(File.join(dir, "app", "controllers", "users_controller.rb"), controller_source)
        configuration = Rigor::Configuration.new(
          Rigor::Configuration::DEFAULTS.merge(
            "paths" => [File.join(dir, "app", "controllers")],
            "plugins" => %w[rigor-rails-routes rigor-activerecord rigor-actionpack]
          )
        )
        Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration, cache_store: nil,
            plugin_requirer: lambda { |name|
              case File.basename(name, ".rb")
              when "rigor-rails-routes" then Rigor::Plugin.register(Rigor::Plugin::RailsRoutes)
              when "rigor-activerecord" then Rigor::Plugin.register(Rigor::Plugin::Activerecord)
              when "rigor-actionpack" then Rigor::Plugin.register(Rigor::Plugin::Actionpack)
              end
              true
            }
          )
          yield guarded_run(runner)
        end
      end
    end

    it "emits a `permit-call` info trace for `params.require(:user).permit(:name)`" do
      with_strong_params(<<~RUBY) do |result|
        class UsersController
          def create
            params.require(:user).permit(:name, :email)
          end
        end
      RUBY
        info = actionpack_diagnostics(result).find { |d| d.rule == "permit-call" }
        expect(info).not_to be_nil
        expect(info.severity).to eq(:info)
        expect(info.message).to include("User")
      end
    end

    it "reads an escaped model and permit key by their values" do
      source = "class UsersController\n  def create\n    " \
               "params.require(:\"us\\x65r\").permit(:\"n\\x61me\")\n  end\nend\n"
      with_strong_params(source) do |result|
        permits = actionpack_diagnostics(result).select { |d| d.rule.include?("permit") }
        expect(permits.map(&:message)).to eq(["Action Pack permit `name` resolves to a column on `User`."])
      end
    end

    # Issue #4233 — names of two encodings could not be joined into one message.
    it "suggests a column to a permit key in another encoding, in both directions" do
      latin1 = ->(text) { "# coding: iso-8859-1\n#{text}".encode("ISO-8859-1").b }
      schema = SCHEMA_FOR_PHASE1.sub(/\bname\b/, "prénom")
      source = "class UsersController\n  def create\n    params.require(:user).permit(:prénomz)\n  end\nend\n"

      [[schema, latin1.call(source)], [latin1.call(schema), source]].each do |columns, controller|
        stub_const("SCHEMA_FOR_PHASE1", columns)
        with_strong_params(controller) do |result|
          expect(actionpack_diagnostics(result).map(&:message))
            .to include("Action Pack permit `prénomz` is not a column on `User`. Did you mean `:prénom`?")
        end
      end
    end

    it "fires `unknown-permit-key` with did-you-mean for a non-column kwarg" do
      with_strong_params(<<~RUBY) do |result|
        class UsersController
          def create
            params.require(:user).permit(:name, :rol)
          end
        end
      RUBY
        err = actionpack_diagnostics(result).find { |d| d.rule == "unknown-permit-key" }
        expect(err).not_to be_nil
        expect(err.severity).to eq(:error)
        expect(err.message).to include("rol")
        expect(err.message).to include("Did you mean `:role`?")
      end
    end

    it "does not fire unknown-permit-key for a virtual (non-column, non-typo) attribute" do
      # Permitting a virtual attribute is ordinary Rails — Devise's `password` / `password_confirmation`,
      # a state-machine `*_event`, an `attr_accessor` setter. None is a column and none is a near-typo of
      # one, so the strong-params check (a typo detector) must stay silent.
      with_strong_params(<<~RUBY) do |result|
        class UsersController
          def create
            params.require(:user).permit(:name, :password, :password_confirmation, :remember_me)
          end
        end
      RUBY
        expect(actionpack_diagnostics(result).select { |d| d.rule == "unknown-permit-key" }).to be_empty
      end
    end

    it "skips silently when the model isn't in the published index" do
      with_strong_params(<<~RUBY) do |result|
        class UsersController
          def create
            params.require(:ghost).permit(:any_key_at_all)
          end
        end
      RUBY
        diags = actionpack_diagnostics(result).select do |d|
          %w[permit-call unknown-permit-key].include?(d.rule)
        end
        expect(diags).to be_empty
      end
    end

    it "passes through non-literal `:permit` arguments without recognising them" do
      with_strong_params(<<~RUBY) do |result|
        class UsersController
          def create
            keys = [:name]
            params.require(:user).permit(*keys)
          end
        end
      RUBY
        diags = actionpack_diagnostics(result).select do |d|
          d.rule == "unknown-permit-key"
        end
        expect(diags).to be_empty
      end
    end
  end

  describe "nested-module controllers — analyzer matches discoverer qualification" do
    # The `ControllerDiscoverer` (separate slice) qualifies a nested-module declaration as
    # `Admin::DomainBlocksController`. The analyzer's `diagnose_filters` / `diagnose_renders` MUST resolve the
    # same qualified name from the AST, or filter validation silently no-ops and render-target paths point at
    # the wrong directory (`domain_blocks/` vs `admin/domain_blocks/`).

    def with_nested_module_controller(path:, contents:, views: {})
      Dir.mktmpdir do |dir|
        materialise_nested_module_fixture(dir, path, contents, views)
        Dir.chdir(dir) do
          yield guarded_run(nested_module_runner(dir))
        end
      end
    end

    def materialise_nested_module_fixture(dir, path, contents, views)
      FileUtils.mkdir_p(File.join(dir, "config"))
      File.write(File.join(dir, "config", "routes.rb"), DEFAULT_AP_ROUTES_RB)
      full = File.join(dir, "app", "controllers", path)
      FileUtils.mkdir_p(File.dirname(full))
      File.write(full, contents)
      views.each do |relative, body|
        view_full = File.join(dir, "app", "views", relative)
        FileUtils.mkdir_p(File.dirname(view_full))
        File.write(view_full, body)
      end
    end

    def nested_module_runner(dir)
      configuration = Rigor::Configuration.new(
        Rigor::Configuration::DEFAULTS.merge(
          "paths" => [File.join(dir, "app", "controllers")],
          "plugins" => %w[rigor-rails-routes rigor-actionpack]
        )
      )
      Rigor::Analysis::Runner.new(
        configuration: configuration, cache_store: nil,
        plugin_requirer: lambda { |name|
          case File.basename(name, ".rb")
          when "rigor-rails-routes" then Rigor::Plugin.register(Rigor::Plugin::RailsRoutes)
          when "rigor-actionpack" then Rigor::Plugin.register(Rigor::Plugin::Actionpack)
          end
          true
        }
      )
    end

    it "resolves `render :new` from a nested-module controller against the qualified view directory" do
      with_nested_module_controller(
        path: "admin/domain_blocks_controller.rb",
        contents: <<~RUBY,
          module Admin
            class DomainBlocksController
              def new
                render :new
              end
            end
          end
        RUBY
        views: { "admin/domain_blocks/new.html.erb" => "<h1>New</h1>\n" }
      ) do |result|
        info = actionpack_diagnostics(result).find { |d| d.rule == "render-target" }
        expect(info).not_to be_nil
        expect(info.message).to include("admin/domain_blocks/new")
        missing = actionpack_diagnostics(result).select { |d| d.rule == "missing-template" }
        expect(missing).to be_empty
      end
    end

    it "validates filter chains on a nested-module controller via the qualified ControllerIndex entry" do
      with_nested_module_controller(
        path: "admin/domain_blocks_controller.rb",
        contents: <<~RUBY
          module Admin
            class DomainBlocksController
              before_action :authenticate_admin!
              def authenticate_admin!; end
            end
          end
        RUBY
      ) do |result|
        unknown = actionpack_diagnostics(result).select { |d| d.rule == "unknown-filter-method" }
        expect(unknown).to be_empty
        info = actionpack_diagnostics(result).find { |d| d.rule == "filter-call" }
        expect(info).not_to be_nil
      end
    end
  end

  describe "graceful degradation" do
    it "runs as a no-op when rigor-rails-routes isn't loaded (helper table absent)" do # rubocop:disable RSpec/ExampleLength
      Dir.mktmpdir do |dir|
        FileUtils.mkdir_p(File.join(dir, "app", "controllers"))
        File.write(
          File.join(dir, "app", "controllers", "demo_controller.rb"),
          "class C\n  def show\n    users_path\n  end\nend\n"
        )

        configuration = Rigor::Configuration.new(
          Rigor::Configuration::DEFAULTS.merge(
            "paths" => [File.join(dir, "app", "controllers")],
            "plugins" => %w[rigor-actionpack]
          )
        )

        Dir.chdir(dir) do
          runner = Rigor::Analysis::Runner.new(
            configuration: configuration,
            cache_store: nil,
            plugin_requirer: lambda do |name|
              Rigor::Plugin.register(Rigor::Plugin::Actionpack) if File.basename(name, ".rb") == "rigor-actionpack"
              true
            end
          )
          result = guarded_run(runner)
          ap_diags = result.diagnostics.select { |d| d.source_family == "plugin.actionpack" }
          # Without the helper table, Phase 4 silently no-ops.
          expect(ap_diags).to be_empty
        end
      end
    end
  end

  # Issue #4233
  it "reports a route helper whose name is in another encoding" do
    source = "# coding: iso-8859-1\nclass DemoController\n  def a = caf\xE9_path\nend\n".b
    routes = "# coding: iso-8859-1\nRails.application.routes.draw do\n  " \
             "get \"/caf\xE9\", to: \"demo#a\", as: :caf\xE9\nend\n".b
    with_demo(source, routes: routes) do |result|
      expect(actionpack_diagnostics(result).map(&:message))
        .to include("Action Pack helper `café_path` → GET /café (action: custom).")
    end
  end
end
