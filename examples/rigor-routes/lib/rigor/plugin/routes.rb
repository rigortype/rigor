# frozen_string_literal: true

require "rigor/plugin"

require_relative "routes/route_table"
require_relative "routes/walker"

module Rigor
  module Plugin
    # Example plugin: validates Rails-style route helper calls (`users_path`, `edit_user_path(@user.id)`, …) against a
    # YAML route table read from the project. This is the reference example for **slice 2 (`Plugin::IoBoundary` /
    # `Plugin::TrustPolicy`)** and **slice 6 (`Plugin::Base.producer` / `#cache_for`)** — the two facets the earlier
    # `rigor-lisp-eval` and `rigor-units` examples did not exercise.
    #
    # ## Architecture
    #
    # - `init` reads the configured `routes_file` path from the
    #   plugin's frozen `config` Hash. Default: `config/routes.yml`.
    # - A memoised `RouteTable` is loaded through `#producer_value`
    #   (ADR-60 WD4), which runs the `:route_table` producer via
    #   `#cache_for` and caches the result (nil included) on the
    #   instance — so the node rule and the file rule share one round
    #   trip. The producer block reads the file through
    #   `IoBoundary#read_file` (so `TrustPolicy` validates the path AND
    #   the boundary records a `:digest` `FileEntry`); ADR-60 WD3
    #   record-and-validate captures that digest into the dependency
    #   descriptor after the block runs, so subsequent runs hit the
    #   cache when `routes.yml` is unchanged. A malformed / missing /
    #   denied file is rescued into `#producer_error`; the file rule
    #   emits one load-error warning for it.
    # - A `node_rule Prism::CallNode` (the engine-owned walk, ADR-37)
    #   validates every implicit-receiver `*_path` / `*_url` call —
    #   `Walker.helper_call` is the matcher it applies — against the
    #   table for existence and arity (= number of `:foo` placeholders
    #   in the path template). Unknown helpers carry a "did you mean"
    #   suggestion via `Plugin::Base.suggest` (`DidYouMean::SpellChecker`).
    #   `#diagnostics_for_file` is left with only the file-level
    #   load-error emission.
    #
    #
    # ## Usage
    #
    # `.rigor.yml`:
    #
    #     plugins:
    #       - gem: rigor-routes
    #         config:
    #           routes_file: config/routes.yml   # default; optional
    class Routes < Rigor::Plugin::Base
      manifest(
        id: "routes",
        version: "0.1.0",
        description: "Validates Rails-style route helper calls against a YAML route table.",
        config_schema: {
          "routes_file" => { kind: :string, default: "config/routes.yml" }
        }
      )

      # Cached producer (slice 6-A). The block runs through `instance_exec` so `@routes_file`, `io_boundary`, and
      # private helpers are all in scope. Under ADR-60 WD3 record-and-validate, the `io_boundary.read_file` BELOW runs
      # inside the block, and its `FileEntry` digest is captured into the dependency descriptor *after* the block runs —
      # so editing `routes.yml` invalidates the cache with nothing to wire up by hand. (A producer that globbed a
      # directory would add `watch:` to cover file additions; this one reads a single named file.)
      producer :route_table do |_params|
        contents = io_boundary.read_file(@routes_file)
        RouteTable.parse(contents)
      end

      def init(_services)
        @routes_file = config["routes_file"]
      end

      # ADR-37 — per-call helper validation over the engine-owned walk. The engine hands us every `CallNode`;
      # `Walker.helper_call` gates on the implicit-receiver `*_path` / `*_url` shape, and each match is checked against
      # the route table. `#producer_value` (ADR-60 WD4) loads and memoises the table on this instance, so the node rule
      # and the file rule below share one `#cache_for` round-trip. When the table failed to load the file rule owns the
      # single load-error warning; the node rule stays silent.
      node_rule Prism::CallNode do |node, _scope, path|
        table = producer_value(:route_table)
        next [] if table.nil? || table.empty?

        base, kind = Walker.helper_call(node)
        next [] if base.nil?

        diagnostics_for_call(path, node, base, kind, table)
      end

      # File-level only: the run-scoped load-error disclosure. Per-call validation runs over the engine-owned walk via
      # the node rule above, so this hook is reserved for the one diagnostic a per-node walk cannot express — the
      # project-global "routes file did not load" warning. It is handed to `#disclose_once` (issue #1051) rather than
      # returned: a `@load_error_emitted` flag is per plugin INSTANCE, and a fork-pool worker has its own, so
      # `--workers N` used to emit N copies, each positioned at whichever file that worker analysed first. The engine
      # emits a disclosure once per `(plugin, key)` per RUN, at `.rigor.yml:1:1`.
      #
      # `#producer_value` runs the `:route_table` producer through `#cache_for`; a `StandardError` the producer raises
      # (missing / malformed / access-denied `routes.yml`) is rescued into `#producer_error`. ADR-60 WD3
      # record-and-validate captures the in-block `routes.yml` read into the dependency descriptor, so the cache
      # invalidates on edit with nothing to wire up by hand.
      def diagnostics_for_file(path:, scope:, root:) # rubocop:disable Lint/UnusedMethodArgument
        table = producer_value(:route_table)
        return [] unless table.nil?

        disclose_once(
          :route_table_load_failed,
          message: load_error_message,
          severity: :warning,
          rule: "load-error"
        )
        []
      end

      private

      def diagnostics_for_call(path, node, base, kind, table)
        entry = table.find(base)
        return [unknown_route_diagnostic(path, node, base, kind, table)] unless entry

        actual_arity = call_argument_count(node)
        if actual_arity == entry.arity
          [recognised_diagnostic(path, node, base, kind, entry)]
        else
          [arity_mismatch_diagnostic(path, node, base, kind, entry, actual_arity)]
        end
      end

      def call_argument_count(node)
        return 0 if node.arguments.nil?

        node.arguments.arguments.size
      end

      # A name keeps the encoding of its file, and the messages are UTF-8.
      def printed(name) = Rigor::Source::Utf8Text.of(name.to_s)

      def recognised_diagnostic(path, node, base, kind, entry)
        diagnostic(
          node, path: path,
                severity: :info,
                rule: "path-helper",
                message: "#{printed(base)}_#{kind} → #{entry.method} #{entry.path}"
        )
      end

      def unknown_route_diagnostic(path, node, base, kind, table)
        # ADR-60 WD4 — the shared `DidYouMean::SpellChecker` helper, also used by the engine for `NoMethodError` hints.
        suggestion = self.class.suggest(base, table.names)
        hint = suggestion ? " (did you mean `#{printed(suggestion)}_#{kind}`?)" : ""
        diagnostic(
          node, path: path,
                severity: :error,
                rule: "unknown-route",
                message: "no route helper `#{printed(base)}_#{kind}`#{hint}"
        )
      end

      def arity_mismatch_diagnostic(path, node, base, kind, entry, actual)
        params = entry.params.map { |p| ":#{p}" }.join(", ")
        plural = entry.arity == 1 ? "argument" : "arguments"
        params_clause = entry.arity.zero? ? "no arguments" : "#{entry.arity} #{plural} (#{params})"
        diagnostic(
          node, path: path,
                severity: :error,
                rule: "wrong-arity",
                message: "`#{printed(base)}_#{kind}` expects #{params_clause}, got #{actual}"
        )
      end

      # The run-scoped disclosure's message, tailored to the `StandardError` class `#producer_value` rescued into
      # `#producer_error(:route_table)`. There is no call node to position at — which is the point of a disclosure: the
      # engine owns the position (`.rigor.yml:1:1`), so this plugin builds no `Diagnostic` at all for it.
      def load_error_message
        case (error = producer_error(:route_table))
        when Plugin::AccessDeniedError
          "rigor-routes: #{error.message}"
        when Errno::ENOENT
          "rigor-routes: routes file `#{@routes_file}` not found; helper checks skipped"
        when ArgumentError, Psych::SyntaxError
          "rigor-routes: failed to parse `#{@routes_file}`: #{error.message}"
        else
          "rigor-routes: could not load `#{@routes_file}`: #{error&.message}"
        end
      end
    end

    Rigor::Plugin.register(Routes)
  end
end
