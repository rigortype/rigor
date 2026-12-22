# frozen_string_literal: true

require "rigor/plugin"
require "rigor/source/project_parse"

require_relative "rspec/scope_walker"
require_relative "rspec/analyzer"
require_relative "rspec/matcher_analyzer"
require_relative "rspec/let_scope_index"
require_relative "rspec/let_type_resolver"

module Rigor
  module Plugin
    # rigor-rspec — validates RSpec `let` / `subject` declarations within each describe / context scope,
    # narrows `expect(x).to MATCHER` assertions downstream, and binds `let`/`subject` locals to their
    # inferred return types inside `it` bodies.
    #
    # Tier 3A of the [Rails plugins roadmap](../../../../../docs/design/20260508-rails-plugins-roadmap.md).
    # Ships four checks:
    #
    # 1. **Duplicate `let` / `subject` declarations** in the same scope (`warning`). RSpec's runtime lets
    #    the last declaration win, so the first one is silently shadowed — almost always a copy-paste bug.
    # 2. **Self-referencing `let` / `subject`** — calling the declared name *inside* its own block body
    #    (`error`). At runtime this infinite-loops; users typically meant to call a different method or
    #    forgot to introduce a `super`.
    # 3. **`expect(x).to MATCHER` narrowing** — narrows the named local `x` on the post-call edge for eight
    #    matchers (see `MatcherAnalyzer`).
    # 4. **`let`/`subject` local binding** — binds `let` / `subject` names in `it` bodies to the block's
    #    inferred return type (see `LetTypeResolver`).
    #
    # ## Configuration
    #
    # No configuration knobs. The plugin walks every analysed file for `RSpec.describe ... do` blocks; spec
    # files outside the project's `paths:` are not scanned.
    #
    # ## Limitations
    #
    # - **No let-typo detection.** Detecting an `it` block's reference to a misspelled `let` name requires
    #   resolving every method call inside the block against the let scope chain, the included modules,
    #   the matchers DSL, and helper methods. Reliable diagnostics here need a much heavier walker — see
    #   the README's `Future direction`.
    # - **No mock-target validation.** `expect(x).to receive(:nme)` validating against `x`'s methods is a
    #   separate slice; it overlaps with the engine's general method-existence diagnostics and needs
    #   careful coordination to avoid double-firing.
    # - **No shared-context resolution.** `include_context`, `shared_context`, and `it_behaves_like` are
    #   recognised as scope-opening calls but their declarations are not pulled into the host scope.
    # - **Constant validation is not done here.** `RSpec.describe SomeClass do` does not validate
    #   `SomeClass`; the engine's constant-resolution diagnostics already catch that.
    class Rspec < Rigor::Plugin::Base
      manifest(
        id: "rspec",
        target_gems: ["rspec-core"],
        version: "0.3.0",
        description: "Validates RSpec `let` / `subject` declarations within each scope; " \
                     "narrows expect(x).to <matcher> assertions downstream in `it` bodies; " \
                     "binds let / subject locals to their inferred return type (Pillar 2 " \
                     "Slice 2) — `let(:user) { User.new(...) }` / `let(:user) { create(:user) }` / " \
                     "`subject { described_class.new(...) }`.",
        consumes: [
          { plugin_id: "factorybot", name: :factory_index, optional: true }
        ],
        additional_initializers: [
          # ADR-38 block-form: `before { @ivar = … }`, `let(:x) { @ivar = … }`, and `subject { @ivar = … }`
          # establish ivar state before `it` bodies run. Declaring them here suppresses the
          # read-before-write nil widening that would otherwise appear on those ivars in `it` / `specify`
          # sibling blocks.
          Rigor::Plugin::AdditionalInitializer.new(
            receiver_constraint: "RSpec::ExampleGroup",
            block_methods: %i[before let subject]
          )
        ]
      )

      def init(_services)
        # Per-path `LetScopeIndex` cache. The let-binding `dynamic_return` rule (and its `file_methods:`
        # gate) consult the index per call node; building it once per file is essential for performance.
        @let_index_cache = {}
      end

      def diagnostics_for_file(path:, scope:, root:) # rubocop:disable Lint/UnusedMethodArgument
        # Build the let-scope index for this file while we have the parsed root in hand — the let-binding
        # rule picks it up from `@let_index_cache` keyed on path.
        @let_index_cache[path] ||= LetScopeIndex.build(root)
        Analyzer.diagnose(path: path, root: root).map { |diag| build_diagnostic(diag) }
      end

      # ADR-37 slice 2 — matcher narrowing (`expect(x).to be_a(T)` → `post_return_facts` on `x`),
      # method-gated by the engine on the expectation verbs.
      narrowing_facts methods: %i[to not_to to_not] do |call_node, scope|
        MatcherAnalyzer.contribution_for(call_node, scope: scope)&.post_return_facts
      end

      # ADR-52 slice 5a — binds local reads in `it` / spec bodies to their `let(:name) { ... }` block's
      # inferred return type. The name set varies per file (each spec file's `describe`/`let` structure),
      # so the rule gates on the per-file `file_methods:` form: the engine resolves the file's let names
      # once per analysed file and consults the block only for a listed name; the line-scoped shadowing
      # resolution stays in the block.
      dynamic_return file_methods: ->(path) { let_names_for(path) } do |call_node, scope|
        let_binding_return_type(call_node, scope)
      end

      # ADR-88 WD1 — both contributions are per-file: the matcher narrowing facts come from the call's own AST
      # and, for `eq` / `eql`, from the local's current type and the scope's project discovery (whether the
      # project defines `==` / `eql?` on a core class); the `let`-binding return types come from each spec
      # file's OWN `describe`/`let` structure (`let` is file-scoped). A spec file's edit changes its own
      # content (re-analysed already). The one cross-file input — the optional factorybot `:factory_index`
      # fact this plugin consumes — is itself an ADR-9 publication captured in the incremental fact-surface
      # digest via factorybot's own channel, so it need not appear here. A stable sentinel declares "no OWN
      # cross-file fact surface", keeping the plugin incremental-capable; `--verify-incremental` backstops
      # the claim.
      def incremental_state_fingerprint
        "per-file-lets"
      end

      private

      # The `file_methods:` gate set — every `let` / `subject` name the file declares anywhere. A safe
      # over-approximation of the block's own `let_block_at` line-scoped lookup (a name read outside its
      # describe scope passes the gate and is declined by the block).
      def let_names_for(path)
        let_scope_index_for(path)&.let_names || []
      end

      # When the call node is a no-receiver method call (`user`, `subject`, etc.) inside an RSpec
      # `describe` block whose lets include a matching name, return the let block's inferred type.
      def let_binding_return_type(call_node, scope)
        return nil if scope.nil?
        return nil unless candidate_call?(call_node)

        index = let_scope_index_for(scope.source_path)
        return nil if index.nil?

        line = call_node.location.start_line
        block_node = index.let_block_at(line, call_node.name)
        return nil if block_node.nil?

        describe_const = index.describe_const_at(line)
        LetTypeResolver.resolve(
          block_node,
          describe_const: describe_const,
          factory_index: read_fact(plugin_id: "factorybot", name: :factory_index),
          environment: scope.environment
        )
      end

      def candidate_call?(call_node)
        call_node.is_a?(Prism::CallNode) &&
          call_node.receiver.nil? &&
          call_node.block.nil? &&
          # Calls with arguments are matcher / DSL invocations, not let-bound name reads. `subject` /
          # `user` etc. without args are the implicit-method-call shape RSpec uses to expose let / subject
          # in `it` bodies.
          (call_node.arguments.nil? || call_node.arguments.arguments.empty?)
      end

      def let_scope_index_for(path)
        return nil if path.nil?
        return @let_index_cache[path] if @let_index_cache.key?(path)

        @let_index_cache[path] = build_let_scope_index(path)
      end

      def build_let_scope_index(path)
        source = io_boundary.read_file(path)
        parse_result = Source::ProjectParse.parse(source)
        return nil unless parse_result.errors.empty?

        LetScopeIndex.build(parse_result.value)
      rescue Rigor::Plugin::AccessDeniedError, Errno::ENOENT
        nil
      end

      def build_diagnostic(diag)
        Rigor::Analysis::Diagnostic.new(
          path: diag.path, line: diag.line, column: diag.column,
          message: diag.message, severity: diag.severity, rule: diag.rule
        )
      end
    end

    Rigor::Plugin.register(Rspec)
  end
end
