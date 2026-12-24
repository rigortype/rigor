# frozen_string_literal: true

require "rigor/plugin"

require_relative "actionpack/analyzer"
require_relative "actionpack/effects"
require_relative "actionpack/controller_discoverer"
require_relative "actionpack/controller_index"
require_relative "actionpack/controller_scan"
require_relative "actionpack/erb_compiler"
require_relative "actionpack/render_locals"
require_relative "actionpack/view_assigns"
require_relative "actionpack/view_units"

module Rigor
  module Plugin
    # rigor-actionpack — validates Action Pack DSL calls in controller files.
    #
    # **Phase 4 of the Action Pack plugin family** (route-helper consumption). Reads the `:helper_table`
    # fact published by `rigor-rails-routes` (ADR-9 cross-plugin API) and validates every implicit-self
    # `*_path` / `*_url` call inside files under `controller_search_paths` (default `app/controllers`).
    #
    # Tier 2 of the [Rails plugins roadmap](../../../../../docs/design/20260508-rails-plugins-roadmap.md).
    # Phase 1 (strong-parameters → AR column validation), Phase 2 (filter chains), and Phase 3 (render
    # targets) are separate rules over the same walk; each phase composes additively under the same plugin
    # id.
    #
    # ## Configuration
    #
    #     plugins:
    #       - gem: rigor-rails-routes      # producer (must come first
    #                                       # in `Configuration#plugins`
    #                                       # ordering, OR the loader's
    #                                       # ADR-9 topo sort handles it)
    #       - gem: rigor-actionpack
    #         config:
    #           controller_search_paths: ["app/controllers"]   # default; optional
    #
    # ## What it checks
    #
    # - **Trace** — recognised `*_path` / `*_url` helpers emit a `helper-call` info diagnostic naming
    #   the action and path. Unknown helpers (`unknown-helper`) and arity mismatches (`wrong-arity`)
    #   are reported by `rigor-rails-routes`, which owns the helper table, so this plugin does not
    #   repeat them.
    #
    # ## Limitations
    #
    # - Implicit-self calls only. `Rails.application.routes.url_helpers.users_path` and other
    #   explicit-receiver shapes are passed through; they're rare in controller code and the helper
    #   table doesn't include any extra context to validate them.
    # - Files outside `controller_search_paths` are skipped by every phase's rule. The plugin doesn't try
    #   to detect "is this a controller?" by class hierarchy.
    # - When `rigor-rails-routes` is not installed (or its helper table is empty), Phase 4 silently
    #   degrades to a no-op. No load-error diagnostic is emitted; the user gets the "no checks
    #   happened" failure mode rather than a wall of "is this configured right?" warnings.
    class Actionpack < Rigor::Plugin::Base
      manifest(
        id: "actionpack",
        target_gems: ["actionpack"],
        # ADR-37: the four phases (helper / filter / render / strong-params) run per-call over the
        # engine-owned walk; the enclosing controller is read from the node-rule `NodeContext`
        # ancestors. Nested-module qualification is preserved — `module Admin; class
        # DomainBlocksController` resolves as `Admin::DomainBlocksController` (matching the
        # `ControllerDiscoverer`), so render paths and filter-chain validation on nested controllers are
        # correct.
        # Bumped 2026-09-02 (#534 "same lane") — the request predicates and the FlashHash chain join the
        # typed surface. `0.9.0`'s successor is `1.0.0`, not `0.10.0`: AGENTS.md's single-digit rule binds
        # recursively at every position, and it applies here because a manifest version is a cache key
        # rather than a gem release (so the no-autonomous-bump rule does not).
        # Bumped 2026-09-02 (#621) — a reopened controller's `def`s are UNIONed rather than clobbered by
        # the later file in the glob, so a cached 1.0.0 index can be missing the filter targets the merge
        # restores.
        # Bumped 2026-09-17 (#393) — the plugin gained `template_globs:` and compiles `app/views/**/*.erb`
        # into template units, so the answer for a project with views is a different answer entirely and
        # a cached 1.2.0 run has no view rows in it.
        # Bumped 2026-09-10 (#534 item 7) — the plugin gained a bundled `sig/` (ADR-25) naming the
        # `ActionController` namespace and the errors controllers rescue, so the constants stop resolving
        # to `untyped`. `ActionController::Parameters` and the `ActionDispatch` readers stay undeclared;
        # `sig/action_controller.rbs` documents why that absence is load-bearing.
        # Bumped 2026-09-17 (#1047) — the plugin now traces render-site `locals:` into a partial's unit and
        # compiles LAYOUTS (a `yield` rewrite), so a cached 1.3.0 run is missing both the layout units and
        # every seeded local.
        # Bumped 2026-09-18 (#1065) — the claim grew the non-ERB handlers, which the plugin declines and
        # the engine reads as "a template exists here and has no unit". The bump is belt-and-braces: what
        # actually invalidates is the claim itself, through the glob row in `TemplateUnits#digest` and the
        # `claimed_globs` equality the carry checks. A manifest version is in no cache key of its own.
        # Bumped 2026-10-27 (#2430) — `params[...]` answers the gradual `Dynamic[Parameters | nil]` rather than
        # the bare union, so a cached 1.5.0 run carries the non-gradual answer at every `params[:k]` argument.
        version: "1.6.0",
        description: "Validates Action Pack route-helper calls and filter chains inside controllers, and types the request-context readers (`params` / `session` / `request` / `flash`) and their chains.",
        config_schema: {
          "controller_search_paths" => { kind: :array, default: ["app/controllers"] },
          "view_search_paths" => { kind: :array, default: ["app/views"] },
          # #393 — whether the ordinary `call.*` type checks are reported INSIDE a compiled template. The
          # `flow.*` family is no longer gated on this knob: #1047 removed the binding gap that made it
          # unsound in a view, and it reports by default like every other family.
          # Off by default: the synthesised `self` is an open receiver and the seeds are deliberately
          # narrow, so the typing half of a view unit is not yet precise enough to be worth a diagnostic
          # per template line, while the EFFECTS half needs no receiver precision at all and is what the
          # view layer is analysed for first. A project that wants `@user.nmae` in `show.html.erb` can
          # turn it on; see `docs/manual/plugins/rigor-actionpack.md`.
          "view_type_checks" => { kind: :boolean, default: false }
        },
        consumes: [
          { plugin_id: "rails-routes", name: :helper_table, optional: true },
          { plugin_id: "activerecord", name: :model_index, optional: true }
        ],
        # ADR-25 (#534 item 7) — the framework-namespace signatures. See `sig/action_controller.rbs` for
        # the admission rule and, more importantly, for what it refuses to declare, and
        # `sig/action_view.rbs` for the one class a template unit's `self` is typed as.
        signature_paths: ["sig"],
        # #393 — the ERB templates this plugin compiles into {Plugin::TemplateUnit}s. A manifest row is
        # read without running plugin code, so it cannot consult `view_search_paths:`; a project that
        # moves its views away from `app/views` gets no units, which is the quiet answer rather than a
        # wrong one. Both `show.html.erb` and the bare `show.erb` shape are claimed.
        # #1065 — the non-ERB handlers are claimed and DECLINED. Nothing here is compiled, and
        # {#template_units_for_file} returns `[]` for every one of them; what the claim buys is the
        # engine knowing a template exists at that logical name, which is what stops a `.js` render's
        # format fallback from resolving past `_row.js.haml` onto `_row.html.erb`. Action View runs the
        # Haml file. The list is the handlers a Rails app actually keeps under `app/views` — the common
        # third-party template gems, plus Action View's own `builder` and `ruby`. It is NOT exhaustive:
        # `raw` and `html` are Action View handlers too and are deliberately left out, because a claim on
        # `*.html` would key a file whose name carries no format at all. A handler nobody claims is
        # invisible, and its fallback behaves as it did before this claim existed.
        template_globs: ["app/views/**/*.erb",
                         "app/views/**/*.{haml,slim,jbuilder,builder,rabl,ruby}"],
        # ADR-26 — every class the bundled signature names is declared so the CONSTANT resolves; none of
        # them enumerates a method surface, so `ParameterMissing#param` and its siblings must stay
        # lenient rather than becoming `call.undefined-method` on a rescue body.
        open_receivers: [
          "ActionController::ActionControllerError",
          "ActionController::BadRequest",
          "ActionController::RoutingError",
          "ActionController::UrlGenerationError",
          "ActionController::MethodNotAllowed",
          "ActionController::NotImplemented",
          "ActionController::UnknownFormat",
          "ActionController::InvalidAuthenticityToken",
          "ActionController::InvalidCrossOriginRequest",
          "ActionController::MissingExactTemplate",
          "ActionController::ParameterMissing",
          "ActionController::UnpermittedParameters",
          # #393 — the view context every template unit's `self` is typed as. Declared in
          # `sig/action_view.rbs` so the name resolves, open so the helper surface stays lenient.
          "ActionView::Base"
        ],
        # ADR-125 (#575) — Rails instantiates a fresh controller per request and runs exactly one action on
        # it, so ivar writes in two different public actions are never live together and
        # `def.ivar-write-mismatch` stops comparing them. Neither root has a signature (see `sig/action_controller.rbs`
        # for why); the rule matches an undeclared superclass by its written name.
        per_invocation_classes: ["ActionController::Base", "ActionController::API"],
        # A public method these macros name is a callback or a view helper, not an action: it runs inside
        # whichever action triggers it, so its writes stay compared with every action's (#575's A1 decision).
        per_invocation_non_action_macros: %i[
          before_action prepend_before_action append_before_action skip_before_action
          after_action prepend_after_action append_after_action skip_after_action
          around_action prepend_around_action append_around_action skip_around_action
          helper_method
        ],
        # ADR-103 WD10 / WD14 (#387) — see {Effects} for what each row is and why.
        effect_root: "rails",
        effect_labels: %w[
          rails.response.write rails.session.read rails.session.write rails.cookie.write rails.flash.write
        ],
        effect_attributions: Effects.attributions,
        effect_entry_points: Effects.entry_points
      )

      # Phase 2 cached producer — the controller index built from `controller_search_paths`. `watch:`
      # (ADR-60 WD3) covers every `.rb` file under those roots so the cache invalidates when a
      # controller is added, removed, or edited; the discoverer's in-block `io_boundary` reads are
      # captured into the dependency descriptor too, so no explicit priming is needed.
      producer :controller_index, watch: -> { [[@controller_search_paths, "**/*.rb"]] } do |_params|
        ControllerDiscoverer.new(
          io_boundary: io_boundary,
          search_paths: @controller_search_paths,
          parser: method(:parse_source)
        ).discover
      end

      # #393 / #1047 — the diagnostic family a compiled template does not report while `view_type_checks:`
      # is off (its default). Measured rather than assumed, on the private corpus copies recorded in
      # `docs/notes/20260917-erb-template-units.md` and `docs/notes/20260917-render-locals-and-layouts.md`.
      #
      # `call.` is the receiver-precision family. `self` is an open `ActionView::Base` and the seeds are
      # deliberately narrow, so what this family would report about a view is mostly a statement about what
      # the synthesis does not know yet.
      #
      # **`flow.` was here and is not any more (#1047).** It was suppressed for one measured reason: with
      # no render-site `locals:`, redmine's standard optional-local preamble
      # (`<% path = nil unless defined? path %>` in `app/views/common/_other.html.erb`) really did assign
      # nil in the compiled Ruby, and the flow rules folded three live branches on a partial Rails renders
      # correctly. {RenderLocals} binds those names from the three sites that render that partial, the
      # preamble stops being a fresh assignment, and the corpus re-measured with `flow.` UNSUPPRESSED is
      # byte-identical to the corpus with it suppressed — on redmine (506 templates, layouts included) and
      # on mastodon (46). The suppression was a stand-in for a missing binding, so it goes when the binding
      # arrives rather than staying as a habit.
      SUPPRESSED_VIEW_RULES = ["call."].freeze

      # #1047 — where the project's view helpers live, read only for the names they `def`: a template's
      # `defined?(current_user)` tests a HELPER, not an optional local, and must not seed one
      # ({ViewUnits.self_declared_locals}). Rails' own convention and not a config knob, for the reason
      # `template_globs:` is not one either.
      HELPER_SEARCH_PATHS = ["app/helpers"].freeze

      def init(_services)
        @controller_search_paths = Array(config.fetch("controller_search_paths")).map(&:to_s)
        @view_search_paths = Array(config.fetch("view_search_paths")).map(&:to_s)
        @view_type_checks = config.fetch("view_type_checks") ? true : false
      end

      # #393 — one ERB template compiled into one {Plugin::TemplateUnit}. Called once per matched file, on
      # the parent, before any analysis (ADR-16 Tier D as revived by #392).
      #
      # The three synthesised bindings and where each comes from:
      #
      # - `self_type:` — {ViewUnits::SELF_TYPE}, a declared-but-open `ActionView::Base`, so every helper
      #   call resolves lenient rather than drawing a finding per line.
      # - `locals:` — the names every RENDER SITE passes ({RenderLocals}, #1047), overlaid with the Rails
      #   7.1 strict-locals comment where a template carries one. The seed is what makes Prism read `user`
      #   as a local rather than as a method call, which is what a `defined? user` preamble needs.
      # - `ivar_seeds:` — the assigns of the controller actions that render this template, through
      #   {ViewAssigns}. A partial has none: its bindings belong to the render site.
      #
      # A compiler whose line numbering could not be measured declines the file rather than reporting at
      # lines it cannot vouch for — {ErbCompiler::Unmappable} propagates, and the seam turns it into one
      # `:plugin_loader` `runtime-error` row naming the template.
      #
      # ## Compiled Ruby that does not parse declines the file, silently
      #
      # A template is not Ruby, and the compiled form of one is not always Ruby either: a `case` split
      # across tags with markup between the `case` and its first `when` is invalid anywhere. Handing such a
      # body to the engine would put TWO parse diagnostics on a template Rails renders perfectly — a false
      # positive per file, which is the one outcome this feature may not have (AGENTS.md). So the compiled
      # Ruby is parsed and a body that does not parse declines the file through the seam's own `[]` door:
      # no unit, no diagnostic, no effects.
      #
      # A LAYOUT used to be the bulk of that residue — `<%= yield %>` is legal ERB and illegal Ruby outside
      # a method — and since #1047 it is not: {ErbCompiler::YIELD_METHOD} rewrites the keyword into a call
      # on the view context, so all four of redmine's layouts and both of mastodon's compile. The residue
      # is one `case` under stdlib ERB and none under Erubi.
      #
      # The cost is one Prism parse per template on the parent, and since #1047 both that parse and the
      # compile are the ones {RenderLocals} already performed while building its index.
      def template_units_for_file(path:, source:)
        # #1065 — a claimed non-ERB handler is read for its NAME and nothing else: this plugin compiles
        # ERB, and a `.haml` body handed to an ERB compiler would be garbage rather than a decline.
        return [] unless path.end_with?(ERB_SUFFIX)

        name = ViewUnits.logical_name(path, @view_search_paths)
        # Scrubbed ONCE, here, and handed to both readers. Scrubbing inside the compiler alone left
        # `ViewUnits.strict_locals` matching a Regexp against the raw bytes, and a single invalid byte
        # anywhere in a template carrying a strict-locals comment raised out of the hook — which the seam
        # correctly turns into an `error`-severity `:plugin_loader` row, so one mis-encoded view failed
        # the whole run.
        text = ErbCompiler.scrub(source)
        revalidate_indexes
        compiled, line_map, transform, parsed = render_locals.compiled_for(path, text) || compile_now(text)
        return [] unless parsed

        [
          Rigor::Plugin::TemplateUnit.new(
            logical_name: name, path: path, ruby_source: compiled, line_map: line_map,
            self_type: ViewUnits::SELF_TYPE,
            locals: template_locals(name, text),
            ivar_seeds: view_assigns.seeds_for(name), transform_id: transform,
            suppressed_rules: @view_type_checks ? [] : SUPPRESSED_VIEW_RULES
          )
        ]
      end

      # The one handler this plugin compiles; every other claimed template is declined for its name.
      ERB_SUFFIX = ".erb"

      # The compile the {RenderLocals} cache could not answer — an editor's in-flight bytes, or a template
      # the index never globbed. Same four values the cache carries.
      def compile_now(text)
        compiled, line_map, transform = ErbCompiler.compile(text)
        [compiled, line_map, transform, !parse_source(compiled).nil?]
      end
      private :compile_now

      # A template's locals, from three sources that each say a name is bound, weakest first so the
      # strongest wins a type: every name the template itself tests for with `defined?` or `local_assigns`
      # (its author's own optional-local declaration, which needs no render site — #1047's review found
      # the render-site index alone misses a `locals: opts` site, a helper-side `render` and a local no
      # site passes at all), the render sites {RenderLocals} could read, and the strict-locals comment.
      def template_locals(name, text)
        ViewUnits.self_declared_locals(text, helpers: render_locals.helper_methods)
                 .merge(render_locals.seeds_for(name))
                 .merge(ViewUnits.strict_locals(text))
      end
      private :template_locals

      # #1047 — the two parent-side indexes are memoised on this instance, and a long-lived
      # `LanguageServer::ProjectContext` keeps the instance across publishes. A memo that is never
      # revalidated keeps a render site's locals after the site changed on disk, which is a `flow.` row
      # on a correct partial until the process restarts.
      #
      # So the indexes are revalidated once per COLLECTION PASS, against a fingerprint of every controller,
      # helper and template they read ({RenderLocals::Builder.fingerprint}: one glob and one `stat` per
      # file). The collector announces a pass through {#template_units_pass_started}; the check itself is
      # deferred to the pass's first `#template_units_for_file`, so a warm pass that carries every unit and
      # compiles nothing pays nothing. Inferring the pass from the order of paths was tried and is not
      # enough: a warm pass offers only the editor's buffer, so switching buffers after a render site
      # changed on disk was served from the stale index whichever way the two paths sorted.
      #
      # Revalidating at the FIRST call of the pass rather than when an edited template's own bytes arrive is
      # load-bearing too: `_card.html.erb` globs before `show.html.erb`, so a reset triggered by `show` would
      # come after `_card`'s unit had already been built from the stale index. The collector's whole-claim
      # carry decision ({Analysis::TemplateUnitCollector}) is the other half: it is what re-offers `_card`.
      def template_units_pass_started
        @index_pass_pending = true
      end

      def revalidate_indexes
        return unless @index_pass_pending

        @index_pass_pending = false
        drop_indexes unless indexes_fresh?
      end
      private :revalidate_indexes

      def indexes_fresh?
        return true if @render_locals.nil?

        @render_locals.fingerprint == index_fingerprint
      end
      private :indexes_fresh?

      def drop_indexes
        @render_locals = nil
        @view_assigns = nil
      end
      private :drop_indexes

      def index_fingerprint
        RenderLocals::Builder.fingerprint(
          io_boundary: io_boundary, controller_search_paths: @controller_search_paths,
          view_search_paths: @view_search_paths, helper_search_paths: HELPER_SEARCH_PATHS
        )
      rescue StandardError
        nil
      end
      private :index_fingerprint

      # The controller-assigns index, built once per run on the parent. Deliberately NOT a `producer` —
      # a producer's value is cached against the run key, and this is consulted from the template-unit
      # hook, which runs before the analysis a producer belongs to.
      def view_assigns
        @view_assigns ||= begin
          ViewAssigns::Builder.new(
            io_boundary: io_boundary, search_paths: @controller_search_paths, parser: method(:parse_source)
          ).build
        rescue StandardError
          ViewAssigns.empty
        end
      end
      private :view_assigns

      # #1047 — the render-site `locals:` index, and the compiled source every template was read through
      # while it was built. Lazy and parent-only for the same reason {#view_assigns} is: it answers a
      # question the analysis has not begun to ask yet. See {RenderLocals} for what a site contributes, and
      # {#revalidate_indexes} for when a memoised index is dropped. A builder that raised is memoised as
      # the empty index too — otherwise every hook call re-globbed and recompiled the project to fail
      # again — and its nil fingerprint never equals a real one, so the next pass retries it.
      def render_locals
        @render_locals ||= begin
          RenderLocals::Builder.new(
            io_boundary: io_boundary, controller_search_paths: @controller_search_paths,
            view_search_paths: @view_search_paths, helper_search_paths: HELPER_SEARCH_PATHS,
            view_assigns: view_assigns, parser: method(:parse_source)
          ).build
        rescue StandardError
          RenderLocals.empty
        end
      end
      private :render_locals

      # ADR-37 — the four Action Pack phases run per-call over the engine-owned walk. Each rule gates on
      # `controller_file?(path)` (the plugin only validates files under `controller_search_paths`,
      # exactly as the former `diagnostics_for_file` top-level guard did), then delegates to a per-node
      # `Analyzer.*_violations_for` and positions each location-free `Violation` with `Base#diagnostic`.
      # The filter / render phases read the enclosing controller from the node-rule `NodeContext`
      # ancestors (its fifth block argument).

      # Phase 4 — route-helper consumption. `:helper_table` is rigor-rails-routes's published fact
      # (ADR-9), read lazily via `read_fact`.
      node_rule Prism::CallNode do |node, _scope, path|
        next [] unless controller_file?(path)

        table = read_fact(plugin_id: "rails-routes", name: :helper_table)
        next [] if table.nil? || table.empty?

        diagnostics_for(Analyzer.helper_violations_for(call_node: node, helper_table: table), path: path, node: node)
      end

      # Phase 2 — filter-chain validation. Skips silently when the controller index is absent or
      # doesn't recognise the enclosing class.
      node_rule Prism::CallNode do |node, _scope, path, _fc, context|
        next [] unless controller_file?(path)

        index = producer_value(:controller_index)
        next [] if index.nil? || index.empty?

        diagnostics_for(
          Analyzer.filter_violations_for(call_node: node, ancestors: context.ancestors, controller_index: index),
          path: path, node: node
        )
      end

      # Phase 3 — render-target validation against the configured `view_search_paths`. Recognised purely
      # from the call site + the enclosing controller name, so no per-controller pre-discovery is
      # needed; the controller index is consulted only to suppress gem-shipped-view false positives.
      node_rule Prism::CallNode do |node, _scope, path, _fc, context|
        next [] unless controller_file?(path)

        diagnostics_for(
          Analyzer.render_violations_for(
            call_node: node, ancestors: context.ancestors, path: path,
            view_search_roots: @view_search_paths, io_boundary: io_boundary,
            controller_index: producer_value(:controller_index)
          ),
          path: path, node: node
        )
      end

      # Phase 1 — strong-parameter validation. Reads the `:model_index` fact from the cross-plugin fact
      # store (published by rigor-activerecord) and validates every `params.require(:user).permit(:name,
      # :email)` chain against the User model's column list.
      node_rule Prism::CallNode do |node, _scope, path|
        next [] unless controller_file?(path)

        index = read_fact(plugin_id: "activerecord", name: :model_index)
        next [] if index.nil? || index.empty?

        diagnostics_for(Analyzer.permit_violations_for(call_node: node, model_index: index), path: path, node: node)
      end

      # Phase 5 (2026-07-04) — type the implicit-self request-context readers (`params`, `session`,
      # `request`, `flash`, `cookies`) inside controllers. The typing-obstacle probe
      # (docs/notes/20260704-rails-coverage-onboarding-carrier-trap.md, obstacle O3) found `params`
      # typing to `Dynamic[top]` the single largest protection-coverage hole on real Rails apps:
      # `params[:x]` is the #1 dispatch cluster (redmine app+lib: `[]` 2378 sites) and `session[:x] =` a
      # large share of the `[]=` cluster, all unprotected because the receiver is Dynamic.
      #
      # Each returns a bare nominal with NO bundled RBS on purpose. That makes the reader a *concrete*
      # receiver (so `coverage --protection` counts the site as protected and the dispatch resolves
      # against a named class) while its method surface stays engine-lenient — Rigor does not fire
      # `undefined-method` on a class it has no RBS for, so `params.require(...).permit(...)`,
      # `session.delete(:x)`, `request.xhr?`, and every other method on these stay FP-safe. Shipping a
      # partial RBS would re-introduce the carrier-additivity trap (a declared class drops every member
      # the RBS omits → false `undefined-method`). ADR-5: this types the container, never the caller's
      # argument, so the values stay lenient.
      REQUEST_CONTEXT_READER_TYPES = {
        params: "ActionController::Parameters",
        session: "ActionDispatch::Request::Session",
        request: "ActionDispatch::Request",
        flash: "ActionDispatch::Flash::FlashHash",
        cookies: "ActionDispatch::Cookies::CookieJar"
      }.freeze

      dynamic_return methods: REQUEST_CONTEXT_READER_TYPES.keys do |call_node, scope|
        next nil unless call_node.is_a?(Prism::CallNode)
        next nil unless call_node.receiver.nil?   # the implicit-self reader
        next nil unless call_node.arguments.nil?  # `params`, not `params(x)`
        next nil unless controller_scope?(scope)

        class_name = REQUEST_CONTEXT_READER_TYPES[call_node.name]
        next nil if class_name.nil?

        Rigor::Type::Combinator.nominal_of(class_name)
      end

      # Phase 5b (2026-07-10) — keep the strong-parameters fluent chain typed. `params` types to
      # `ActionController::Parameters` (above), but the chained `params.require(:user).permit(:name)` /
      # `params.permit(...)` calls returned `Dynamic` at the first hop (Parameters ships no bundled RBS,
      # so a call on it resolves lenient-to-Dynamic), leaking every downstream site (`.permit`, `.to_h`,
      # `.each`) to unprotected. The methods that return another `Parameters` (`PARAMS_ONLY_CHAIN_METHODS`)
      # gate on a `Parameters` receiver and re-type the result as the same
      # lenient nominal — the sites after them stay concrete receivers and `coverage --protection` counts
      # them as protected. `require` / `expect` are the exception below: the receiver of the call right
      # after one is the carrier, which is not a concrete receiver.
      #
      # `require` and `expect` may return a scalar at runtime (`params.require(:id) → String`), so the
      # earlier "RBS-less nominal is FP-safe" reading of them (2026-07, #534) is withdrawn by #2947: it held
      # only while Parameters shipped no RBS. Once the collection's declaration is loaded, a nominal answer
      # reports a scalar's method as `call.undefined-method`. They answer the gradual carrier
      # `Dynamic[Parameters]` (`SCALAR_CAPABLE_CHAIN_METHODS`), which keeps the chain resolvable and is quiet
      # with or without the RBS. The GitLab strong-params survey (108 leaked `.permit` sites) is the demand.
      # Issue #534 — `expect` and `slice` joined 2026-09-01 (63 and 38 sites on mastodon).
      #
      # ## The admission rule for the nominal table (`PARAMS_ONLY_CHAIN_METHODS`)
      #
      # A method belongs here **iff its Rails implementation returns an `ActionController::Parameters`
      # on every path** — either a fresh `new_instance_with_inherited_permitted_status(...)` or `self`.
      # That is a stronger bar than "usually returns Parameters", and it is the bar that keeps the
      # entry FP-safe, because the RBS-less nominal buys leniency on the *method surface* only:
      #
      # - Method-surface rules DO decline on it. `call.undefined-method` bails at
      #   `Rigor::Reflection.rbs_class_known?` (lib/rigor/analysis/check_rules.rb) because Rigor
      #   ships no RBS for Parameters, and the argument / arity rules gate on the same predicate. So
      #   `params.slice(:a).whatever_rails_adds` never fires, and a scalar-shaped
      #   use of a Parameters-typed value (`.to_i`, `.strip`, string interpolation) resolves lenient
      #   -to-Dynamic rather than to a diagnostic.
      # - **Flow rules do NOT.** Truthiness folding, ternary arm selection and `.nil?` folding key on
      #   the type being *nil-free*, not on whether Rigor knows its methods. A non-nil nominal standing
      #   in for a value that is nil at runtime is a wrong precise type, and the folds it licenses are
      #   real diagnostics on correct code. This is why the table admits only never-nil methods, and
      #   why `#[]` is excluded below.
      #
      # Return contracts verified against rails v8.1.0.beta1
      # (`actionpack/lib/action_controller/metal/strong_parameters.rb`). Deliberately excluded even
      # though they are Parameters-shaped: `compact!` (`self if @parameters.compact!` — returns nil
      # when nothing changed, :1038); `select` / `reject` / `filter` / `transform_keys` /
      # `transform_values` (`to_enum(...)` without a block, so the answer depends on the call's block
      # argument, :1004/:1018/:934/:917); `select!` / `keep_if`, whose doc comment ("returns nil if no
      # changes were made") contradicts its body (`self`, :1010) — a contradiction that could resolve
      # either way on a future Rails, and the demand does not justify betting on it; `dig` / `fetch` /
      # `to_h` / `to_unsafe_h`, which return a caller value, nil, or a HashWithIndifferentAccess.
      # `reject!` / `delete_if` / `compact_blank!` DO return `self` on every path (:1024/:1028/:1050)
      # and are admissible under the same argument — deferred only to keep this change at the
      # reviewed set; admit them with the next batch.
      #
      # ## `Parameters#[]`: rejected 2026-09-01, adopted 2026-09-05 (issue #534 item 1, #574)
      #
      # `#[]` is the single largest named-receiver pair on both survey apps (redmine 581, mastodon
      # ~475), so it is the entry with by far the most to gain — and both typings of it were measured
      # on a fixture controller of ordinary Rails idioms before being rejected:
      #
      # - **`#[] -> Parameters` (non-nil).** Types the whole chain (`params[:a][:b][:c]` resolves), but
      #   the non-nil nominal is a *wrong* precise type at a missing key, and the flow rules act on it.
      #   Every `params[:k]` condition becomes always-truthy, so a ternary over one folds to its true
      #   arm: `mode = params[:full] ? :full : :short` types `mode` as `:full`, and the live guard
      #   `return if mode == :short` draws `flow.always-truthy-condition` — a diagnostic on a branch
      #   the program really takes. The same fold proves `if url.nil?` unreachable and types its body
      #   `bot`. This reproduces the withdrawal measured on five working redmine/mastodon controllers.
      #   (A shape like `x = params[:flag] ? nil : "a"; x.upcase` also changes answer, but it is a true
      #   positive both before and after — `String | nil` genuinely can be nil — so it is evidence of
      #   the fold, not of an FP. The two shapes above are the ones that are silent today and wrong
      #   under this typing, which is why they are what the spec pins.)
      # - **`#[] -> Parameters | nil`.** Fixes every fold above (no ternary collapse, no `bot` branch)
      #   and still carries the chain — `params[:user][:name]` types `Parameters?` and
      #   `params[:user].permit(:name)` types `Parameters`, because the dispatcher strips the nil arm
      #   for the receiver gate. Idiomatic *chained* reads stay silent too: `call.possible-nil-receiver`
      #   restricts itself to `Prism::LocalVariableReadNode` receivers (`CheckRules::NilReceiver.diagnostic`), so
      #   `params[:q].strip` cannot fire. What it does fire on is the assigned form — `q = params[:q];
      #   q.strip` — at **error** severity, once per unguarded use. Guarded forms (`return if q.nil?`,
      #   `if q`, `q&.strip`, `|| ""`) all narrow correctly and stay silent, so this is not a broken
      #   rule; it is the rule working, on a shape working Rails controllers use constantly. Adopting
      #   it would put an error on correct code in exchange for a coverage metric.
      #
      # The first trade is still refused: `-> Parameters` buys protection-coverage with false positives,
      # which inverts the project's ordering of those two goods (AGENTS.md: "false positives outrank
      # worst-case static reading").
      #
      # The SECOND is no longer a trade. The `possible-nil-receiver` firing above was never this typing
      # being wrong — it was the rules-level vacuity #574 describes, and the paragraph that stood here
      # named the precondition exactly: "a receiver-position nullable the flow rules read as unknown
      # rather than as nil". #574's witness gate is that change. `ActionController::Parameters` ships no
      # RBS and has no project source, so the gate now reads it as UNKNOWN rather than as a full witness,
      # the nil-arm has nothing confirming it, and the rule declines. `q = params[:q]; q.strip` is silent
      # on the shape that rejected this typing, measured through the real CLI rather than argued.
      #
      # The control specs stay, and they still bite: they pin the HAZARD (no truthiness fold, no `bot`
      # branch, no possible-nil firing), not the Dynamic answer, so they go red if either typing's
      # hazard ever returns — and they now carry a positive assertion that `params[:k]` types
      # `Dynamic[ActionController::Parameters?]` (#2430), so a silent regression to bare `Dynamic[top]`
      # or to the non-nil nominal fails them too.
      # The links that return an `ActionController::Parameters` on every path (checked against Rails 8.x
      # `strong_parameters.rb`). Only these may be typed as the nominal.
      PARAMS_ONLY_CHAIN_METHODS = %i[
        permit permit! slice
        except without extract! slice!
        merge merge! reverse_merge reverse_merge! with_defaults with_defaults!
        compact compact_blank deep_dup
      ].freeze

      # Issue #2947 — `require` and `expect` are NOT in the nominal table above. Rails returns the value itself:
      # `require` is `self[key]` (a scalar, or an Array for an Array of keys) and `expect` is `values.first`
      # for one key, else an Array. The "RBS-less nominal is lenient" argument holds only while Parameters
      # ships no RBS; with the collection's declaration loaded, a nominal answer reports `.to_sym` on a
      # scalar as `call.undefined-method`. They answer the gradual carrier `Dynamic[Parameters]` instead:
      # quiet at every boundary, and the chain keeps resolving through the carrier-gated rule.
      SCALAR_CAPABLE_CHAIN_METHODS = %i[require expect].freeze

      STRONG_PARAMS_CHAIN_METHODS = (PARAMS_ONLY_CHAIN_METHODS + SCALAR_CAPABLE_CHAIN_METHODS).freeze

      dynamic_return receivers: [REQUEST_CONTEXT_READER_TYPES[:params]], methods: PARAMS_ONLY_CHAIN_METHODS do |call_node, _scope|
        next nil unless call_node.is_a?(Prism::CallNode)

        Rigor::Type::Combinator.nominal_of(REQUEST_CONTEXT_READER_TYPES[:params])
      end

      dynamic_return receivers: [REQUEST_CONTEXT_READER_TYPES[:params]], methods: SCALAR_CAPABLE_CHAIN_METHODS do |call_node, _scope|
        next nil unless call_node.is_a?(Prism::CallNode)

        Rigor::Type::Combinator.dynamic(Rigor::Type::Combinator.nominal_of(REQUEST_CONTEXT_READER_TYPES[:params]))
      end

      # Issue #2430 / #2947 — the chain on a carrier receiver (`params[:user].permit(:name)`,
      # `params.require(:user).permit(:name)`). A carrier often holds an Array or a String at runtime, and
      # those define many of the chain names with other returns (`compact`, `slice`, `without`, `deep_dup`,
      # `extract!`, ...), so only `permit` / `permit!` — which no core or ActiveSupport class defines — can
      # answer the plain nominal there: such a call raises NoMethodError or returns a real Parameters, and
      # the plain nominal keeps the sites after it concrete receivers for `coverage --protection`. Every
      # other chain method stays the gradual carrier.
      CARRIER_NOMINAL_CHAIN_METHODS = %i[permit permit!].freeze

      dynamic_return methods: STRONG_PARAMS_CHAIN_METHODS do |call_node, scope|
        next nil unless call_node.is_a?(Prism::CallNode)

        receiver = call_node.receiver
        next nil unless receiver
        next nil unless controller_scope?(scope)
        next nil unless params_carrier_facet?(scope.type_of(receiver))

        nominal = Rigor::Type::Combinator.nominal_of(REQUEST_CONTEXT_READER_TYPES[:params])
        CARRIER_NOMINAL_CHAIN_METHODS.include?(call_node.name) ? nominal : Rigor::Type::Combinator.dynamic(nominal)
      end

      # Issue #534 item 1, reopened by #574. `#[]` is the single largest named-receiver pair on both survey
      # apps (redmine 581, mastodon ~475). The honest contract is `Parameters | nil` — a missing key really
      # returns nil — and the block comment above records why that typing was REJECTED in 2026-09-01: it put
      # `call.possible-nil-receiver` at ERROR severity on `q = params[:q]; q.strip`, a shape working Rails
      # controllers use constantly.
      #
      # That firing was a rules-level vacuity, not this typing being wrong, and #574 fixed it: the
      # possible-nil witness gate counted a named-but-RBS-less arm as answerable, so a plugin-minted
      # nominal with no RBS and no project source stood in as a full witness for a question nothing could
      # answer. With the gate requiring a KNOWABLE arm, the nil-arm has no confirmed witness and the rule
      # declines — which is the FP-first ordering, and what the comment above named as the precondition
      # ("a receiver-position nullable the flow rules read as unknown rather than as nil").
      #
      # The non-nil `-> Parameters` typing stays rejected on its own merits, unchanged: it makes every
      # `params[:k]` condition always-truthy and folds a ternary over one to its true arm.
      #
      # Issue #2430 — the answer is a GRADUAL carrier, `Dynamic[Parameters | nil]`, not the bare union.
      # A declared boundary (a `String` parameter, a `-> String` return) rejects the bare union, because
      # `Acceptance` passes only a `Dynamic` through every boundary, and a scalar param is a `String` at
      # runtime. The static facet keeps the strong-params chain typed: the carrier-gated rules below
      # dispatch on the facet, so `params[:user][:name]` and `params[:user].permit(:name)` keep resolving.
      # The control hazards (no truthiness fold, no `bot`, no possible-nil on `q = params[:q]`) are
      # unchanged, because the facet is the same `Parameters | nil` union.
      dynamic_return receivers: [REQUEST_CONTEXT_READER_TYPES[:params]], methods: %i[[]] do |call_node, _scope|
        next nil unless call_node.is_a?(Prism::CallNode)

        params_read_type
      end

      # Issue #2430 — `Dynamic` is not a `Nominal`, so the receiver-gated rules never see a carrier
      # receiver. These two rules gate on the carrier's facet instead, and only inside a controller: a
      # carrier is minted by the `params` reader, which is controller-only, so no other scope can hold one.
      dynamic_return methods: %i[[]] do |call_node, scope|
        next nil unless call_node.is_a?(Prism::CallNode)

        receiver = call_node.receiver
        next nil unless receiver
        next nil unless controller_scope?(scope)
        next nil unless params_carrier_facet?(scope.type_of(receiver))

        params_read_type
      end

      # The `params` carrier's static facet as a `Dynamic`: `Parameters | nil`, gradual at every boundary.
      def params_read_type
        Rigor::Type::Combinator.dynamic(
          Rigor::Type::Combinator.union(
            Rigor::Type::Combinator.nominal_of(REQUEST_CONTEXT_READER_TYPES[:params]),
            Rigor::Type::Combinator.constant_of(nil)
          )
        )
      end

      # True when `type` is a `Dynamic` whose facet is `Parameters` or `Parameters | nil`: the carrier a
      # `params[...]` read answers, and the value a chained `[]` / strong-params call receives.
      def params_carrier_facet?(type)
        return false unless type.is_a?(Rigor::Type::Dynamic)

        facet = type.static_facet
        members = facet.is_a?(Rigor::Type::Union) ? facet.members : [facet]
        non_nil = members.reject { |member| member.is_a?(Rigor::Type::Constant) && member.value.nil? }
        non_nil.size == 1 && non_nil.first.is_a?(Rigor::Type::Nominal) &&
          non_nil.first.class_name == REQUEST_CONTEXT_READER_TYPES[:params]
      end

      # Phase 5c (2026-09-02, issue #534 "same lane") — the rest of the request-context surface the
      # corpus sweep measured after the #578 / #585 batch: `request.post?` 28 and `request.xhr?` 27 on
      # the two apps, `flash.now` inside the redmine 147 / mastodon 29 flash cluster. Each is typed from
      # its Rails/Rack source contract, verified at v8.0.2 / rack v3.1.8.
      #
      # ## The predicates return a real `bool`, and a real `bool` does not fold
      #
      # Every method in this table is a zero-argument predicate whose body is a genuine boolean
      # expression — `request_method == POST` and its nine siblings in `Rack::Request::Helpers`,
      # `/XMLHttpRequest/i.match?(...)` for `xhr?` / `xml_http_request?`, `scheme == "https" || scheme ==
      # "wss"` for `ssl?`, two `LOCALHOST.match?` conjuncts for `local?`, and
      # `FORM_DATA_MEDIA_TYPES.include?(media_type)` for `form_data?`. None can return a non-boolean, so
      # `true | false` is the exact type rather than an approximation.
      #
      # `bool` is a UNION of the two constants, and that is what makes it FP-safe where a nominal would
      # not be: `flow.always-truthy-condition` fires when the flow proves the condition folds to ONE
      # constant, and a union of both never does. Measured on the shapes controllers actually write —
      # `return unless request.post?`, `if request.xhr? … else … end`, `mode = request.get? ? :a : :b`
      # followed by a live `mode == :a` guard, `request.post? && x`, `!request.get?` — the answer is zero
      # diagnostics, unchanged from the `Dynamic[top]` baseline. This is the opposite of the
      # `Parameters#[]` case (#578): there the candidate type was a non-nil *nominal* standing in for a
      # value that is nil at runtime, and the fold it licensed was wrong.
      #
      # The distinction the predicates turn on is *inertness*, not truthfulness, and it is narrower than
      # it looks: a two-constant union is inert because neither arm can be eliminated, while ANY nil-free
      # type — nominal or union of nominals — is not. `request.format` was withdrawn from this batch on
      # exactly that point (see below).
      REQUEST_PREDICATE_METHODS = %i[
        get? post? put? patch? delete? head? options? trace? link? unlink?
        xhr? xml_http_request? ssl? local? form_data?
      ].freeze

      dynamic_return receivers: [REQUEST_CONTEXT_READER_TYPES[:request]], methods: REQUEST_PREDICATE_METHODS do |call_node, _scope|
        next nil unless call_node.is_a?(Prism::CallNode)
        next nil unless call_node.arguments.nil?
        next nil unless call_node.block.nil?

        Rigor::Type::Combinator.union(
          Rigor::Type::Combinator.constant_of(true),
          Rigor::Type::Combinator.constant_of(false)
        )
      end

      # The FlashHash methods whose Rails body returns something this plugin can name on every path.
      #
      # - `now` is `@now ||= FlashNow.new(self)` — a memoised, never-nil `ActionDispatch::Flash::FlashNow`.
      #   It is the carrier behind `flash.now[:alert] = "…"`, the second-most-written flash idiom.
      # - `keep` and `discard` are `k ? self[k] : self`, so they are admissible ONLY in their
      #   zero-argument form, where the answer is `self` — a FlashHash. Given a key they return a leaf
      #   value or nil, which is the hazard below. The rule reads the arity syntactically, so the two
      #   spellings get different answers from the same table row.
      #
      # Both nominals are RBS-less, hence lenient, for the reason `REQUEST_CONTEXT_READER_TYPES`
      # documents.
      FLASH_CHAIN_TYPES = {
        now: "ActionDispatch::Flash::FlashNow",
        keep: REQUEST_CONTEXT_READER_TYPES[:flash],
        discard: REQUEST_CONTEXT_READER_TYPES[:flash]
      }.freeze

      # `keep` / `discard` answer `self` only when called with no key.
      FLASH_SELF_RETURNING_METHODS = %i[keep discard].freeze

      dynamic_return receivers: [REQUEST_CONTEXT_READER_TYPES[:flash]], methods: FLASH_CHAIN_TYPES.keys do |call_node, _scope|
        next nil unless call_node.is_a?(Prism::CallNode)
        next nil unless call_node.arguments.nil?
        next nil unless call_node.block.nil?

        class_name = FLASH_CHAIN_TYPES[call_node.name]
        next nil if class_name.nil?

        Rigor::Type::Combinator.nominal_of(class_name)
      end

      # ## What deliberately does NOT land here (issue #534, adjudicated 2026-09-02)
      #
      # **`request.format` was withdrawn from this batch and is filed as its own issue.** It was written
      # as `Mime::Type | Mime::NullType` — a union read straight off `formats.first ||
      # Mime::NullType.instance` — and review found the reasoning behind it wrong on the point that
      # matters. A two-class union of nominals is NOT flow-inert the way `true | false` is: neither Mime
      # arm is falsey, so the whole union is nil-free, and `mode = request.format ? :f : :n; return "a" if
      # mode == :n` draws `flow.always-truthy-condition`. That fold is truthful at runtime — `format`
      # really never returns nil — but truthfulness is not the bar this plugin has been holding, and the
      # fold was never adjudicated against the shapes controllers write.
      #
      # `Mime::NullType` is what makes it more than a paperwork problem. It is a nil-MASQUERADING object:
      # `mime_type.rb` (v8.0.2) gives it an explicit `def nil?; true; end`, so a nil-free union is the
      # wrong model of it, and mastodon's `account_controller_concern.rb` really does branch on
      # `request.format.nil?`. Measured today, `.nil?` on the union does not fold — but that is a
      # consequence of the arms being RBS-less, not of anything this table asserts, and nothing pinned it.
      # Typing `format` needs a nil-aware answer and its own adjudication, not a row here.
      #
      # **`FlashHash#[]=` and `Session#[]=` need no rule, and adding one could only do harm.** Two
      # independent measurements say so. First, Ruby's assignment-expression semantics make the value of
      # `flash[:notice] = msg` the RHS whatever `[]=` returns, and Rigor already models that: on a
      # controller fixture with no plugin rule at all, `flash[:notice] = "hi"` types `"hi"` and
      # `session[:user_id] = 1` types `1`. Second, `coverage --protection` scores a fixture of five such
      # writes at **6/6 (100%)** — the lens measures *receiver* concreteness, and `flash` / `session` are
      # already concrete nominals, so there is no coverage to win either. The corpus's "`FlashHash#[]=`
      # 127 / 29" is a *named-receiver pair* count (a dispatch whose method does not resolve), which no
      # return-type contribution can move. A rule here could only agree with the answer already given, or
      # contradict it.
      #
      # **`FlashHash#[]` and `Session#[]` stay untyped, and both candidate arms were run.** Both are leaf
      # reads — `@flashes[k.to_s]` and the session delegate's `[]` — returning whatever was stored, or
      # nil for a key that is not set, so this is `Parameters#[]` (#578) again and it measures the same:
      #
      # - **non-nil `String`**: `mode = flash[:notice] ? :flash : :plain` folds to `:flash`, and the live
      #   `mode == :plain` guard draws `flow.always-truthy-condition` — a diagnostic on a branch the
      #   program takes.
      # - **`String | nil`**: no folds, but `note = flash[:notice]; note.upcase` fires
      #   `call.possible-nil-receiver` at ERROR severity — the assigned-then-used shape controllers write
      #   constantly. (`uid.to_i` is silent because `NilClass` has `to_i`, which makes the noise
      #   unpredictable rather than absent.)
      #
      # One false positive each, on ordinary controller code, in exchange for a coverage number. Session
      # is if anything worse than Parameters: `session[:user_id]` is *the* nil-checked read in Rails, so
      # the fold lands on the guard that matters most. Reopening either needs the same rules-level change
      # #574 tracks, not a plugin table row. The specs pin both arms as executable controls.

      private

      # True when the current `self` is a controller — the enclosing class is one the discoverer
      # indexed, or its name follows the Rails `*Controller` convention (covering controllers outside
      # `controller_search_paths`, e.g. one shipped by an engine). Typing `params` is precision-additive,
      # so the name-convention fallback is FP-safe.
      def controller_scope?(scope)
        self_type = scope&.self_type
        return false unless self_type.respond_to?(:class_name)

        name = self_type.class_name
        return false if name.nil?

        index = producer_value(:controller_index)
        # `ControllerIndex#find` de-roots the query itself (#621) — no retry arm here.
        return true if index&.find(name)

        name.end_with?("Controller")
      end

      def controller_file?(path)
        @controller_search_paths.any? do |root|
          # The runner may pass `path` as either an absolute path (when `paths:` was configured
          # absolutely) or a relative one (when configured relatively). The `controller_search_paths`
          # knob is always project-root-relative. Match the configured root as a /-bracketed substring
          # so both shapes resolve.
          path.include?("/#{root}/") || path.start_with?("#{root}/") || path == root
        end
      end
    end

    Rigor::Plugin.register(Actionpack)
  end
end
