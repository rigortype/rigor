# frozen_string_literal: true

require "prism"

require_relative "file_reader"
require_relative "contract_reader"
require_relative "members"
require_relative "plugins"
require_relative "slot"
require_relative "../analysis/incremental_session"
require_relative "../analysis/parse_error_filter"
require_relative "../cache/incremental_snapshot"
require_relative "../cache/store"
require_relative "../sig_gen/alias_index"
require_relative "../sig_gen/type_elaborator"
require_relative "../source/project_parse"

module Rigor
  module Lens
    # The check-equivalent computation behind `rigor lens` (docs/internal-spec/lens.md § Computation). The session
    # is the `--incremental` one rooted at the configuration's `paths:`, so it shares the snapshot with
    # `rigor check --incremental`; the targets are forced into the run and read inside it, on the seeded index.
    class Run # rubocop:disable Metrics/ClassLength
      # One target's answer: `status` is `ok` or a failure reason; the rest is set only for `ok`.
      Target = Data.define(:argument, :path, :absolute, :status, :reason, :reader, :diagnostics, :inputs)
      Outcome = Data.define(:targets, :member_rows, :plugins, :warm)

      attr_reader :claim_contexts

      def raw_contracts
        @contract_reader&.raw_contracts || {}
      end

      # @param root — the project root (absolute); every path in the answer is relative to it
      def initialize(configuration:, root:, arguments:, workers:)
        @configuration = configuration
        @root = root
        @arguments = arguments
        @argument_paths = arguments.to_set { |argument| File.expand_path(argument) }
        @workers = workers
        reset_captures
        @capture_errors = {}
        @plugins = []
      end

      def call = Source::ProjectParse.with_target(@configuration.target_ruby) { analyse_targets }

      private

      def analyse_targets
        session = build_session
        project = session.project_files.to_h { |path| [File.expand_path(path), path] }
        resolved = mark_duplicates(@arguments.map { |argument| resolve(argument, project) })
        forced = resolved.filter_map { |entry| entry[:session_path] }
        session.force_targets = forced.uniq
        diagnostics, warm = analyse(session, forced.uniq)
        targets = resolved.map { |entry| target(entry, diagnostics, session) }
        Outcome.new(targets: targets, member_rows: members(targets, session), plugins: @plugins, warm: warm)
      end

      def build_session
        cache_root = @configuration.cache_path
        Analysis::IncrementalSession.new(
          configuration: @configuration,
          cache_store: Cache::Store.new(root: cache_root, max_bytes: @configuration.cache_max_bytes),
          workers: @workers, on_file_indexed: method(:capture)
        )
      end

      # A warm run is a recheck that forced the targets. A cold one is a baseline: a sequential baseline indexes
      # every target in this process, a pooled one in workers where the callback never runs. The session also
      # falls back to a baseline after a recheck whose seeds it no longer trusts, and the captures that recheck
      # made are stale. So after a pooled baseline the captures are dropped and one forced recheck, on the
      # baseline's fresh state, reads the targets again.
      def analyse(session, forced)
        fingerprint = Cache::IncrementalSnapshot.fingerprint(configuration: @configuration,
                                                             roots: @configuration.paths)
        snapshot = Cache::IncrementalSnapshot.new(root: @configuration.cache_path)
        diagnostics, warm = session.run_incremental(snapshot: snapshot, fingerprint: fingerprint)
        missing = forced.reject { |path| @captured.key?(File.expand_path(path)) }
        if (!warm && @workers.positive?) || !missing.empty?
          reset_captures
          diagnostics = session.recheck.diagnostics
        end
        [diagnostics, warm]
      end

      def reset_captures
        @captured = {}
        @contracts = {}
        @defaulted_blocks = {}
        @site_paths = {}
        @claim_contexts = {}
      end

      # A file requested again, in any spelling, is answered once: the later entries read `duplicate`, naming the
      # argument that carries the answer, so every site key stays unique in the document.
      def mark_duplicates(entries)
        first = {}
        entries.map do |entry|
          next entry unless entry[:status] == "ok"

          seen = first[entry[:absolute]]
          first[entry[:absolute]] ||= entry[:argument]
          next entry unless seen

          entry.merge(status: "duplicate", reason: "the same file as #{seen}", session_path: nil)
        end
      end

      def resolve(argument, project)
        absolute = File.expand_path(argument)
        entry = { argument: argument, absolute: absolute, path: relative(absolute) }
        return entry.merge(status: "not_found", reason: "no such file") unless File.file?(absolute)
        return entry.merge(status: "not_ruby", reason: "not a Ruby source file") unless absolute.end_with?(".rb")

        session_path = project[absolute]
        return entry.merge(status: "outside_project", reason: "not under the configured paths:") unless session_path

        entry.merge(status: "ok", session_path: session_path)
      end

      # The runner's index callback. An error here never reaches the run: it is recorded, and the target reads
      # `failed` with the reason.
      def capture(path, parse_result, scope, index)
        absolute = File.expand_path(path)
        return unless @argument_paths.include?(absolute)

        @plugins = Plugins.loaded(scope.environment) if @plugins.empty?
        read_target(absolute, parse_result, scope, index)
        @capture_errors.delete(absolute)
      rescue StandardError => e
        @captured.delete(absolute)
        @capture_errors[absolute] = "#{e.class}: #{e.message}"
      end

      def read_target(absolute, parse_result, scope, index)
        reader = FileReader.new(path: relative(absolute), parse_result: parse_result, index: index,
                                spell: speller(scope.environment)).read
        reader.sites.each do |site|
          @site_paths[site.data["key"]] = absolute
          read_constant_value(site, scope) if site.data["kind"] == "constant"
          Members.scopes_of(site.data).product(site.data["members"]).each do |member_scope, name|
            read_contract(site.data["owner"], member_scope, name, scope)
          end
        end
        @captured[absolute] = reader
        @claim_contexts[absolute] = scope
      end

      # The constant's type as `check` reads it ({Reflection.constant_type_for}): the value the project's source
      # publishes for the name (every write joined, a mutated one widened) over any declaration, else its RBS
      # declaration, else unknown.
      def read_constant_value(site, scope)
        name = site.data["name"]
        published = scope.in_source_constants[name]
        site.data["value"] =
          if published
            published_slot(published, scope.environment)
          else
            declared_slot(site, contract_reader(scope.environment).read_constant(name, scope.environment), scope)
          end
      end

      # The rbs-inline plugin declares every constant of a file it reads, typing an unannotated one from its
      # literal (`[]` as `Array[untyped]`), and reads only a `#:` trailing the assignment as its type: an inline
      # declaration is the constant's own only when that is the site's one contract comment. Otherwise it is the
      # plugin's default, which `check` reads all the same: that type, `inferred`. A `Class.new` / `Module.new`
      # value is the exception, which `check` types through its own write reading, not the default `untyped`.
      # An inline declaration from another file says nothing about this site: when the name is written in two
      # files, the one the environment kept decides, and this site's own comment may say otherwise.
      def declared_slot(site, declared, scope)
        return Slot.unavailable("not_computed") if declared.nil?
        return declared unless declared["provenance"] == "inline"
        return Slot.unavailable("not_computed") unless own_inline_declaration?(site, scope)
        return declared if trailing_type?(site)
        return Slot.unavailable("not_computed") if anonymous_namespace?(site.node.value)

        published_slot(scope.environment.constant_for_name(site.data["name"]), scope.environment)
      end

      def own_inline_declaration?(site, scope)
        buffer = scope.environment.rbs_loader&.constant_declaration(site.data["name"])&.last
        path = @site_paths.fetch(site.data["key"])
        buffer&.end_with?(":#{path}") || false
      end

      def anonymous_namespace?(node)
        return false unless node.is_a?(Prism::Node)
        return true if node.is_a?(Prism::CallNode) && node.name == :new && node.receiver &&
                       %w[Class Module].include?(node.receiver.slice.delete_prefix("::"))

        node.compact_child_nodes.any? { |child| anonymous_namespace?(child) }
      end

      def trailing_type?(site)
        comments = site.contract_comments
        comments.size == 1 && comments.first.location.start_line == site.node.location.end_line &&
          comments.first.location.slice.start_with?("#:")
      end

      def published_slot(type, environment)
        return Slot.unavailable("not_computed") if type.nil?
        return Slot.dynamic("inferred", nil) if type.is_a?(Type::Dynamic)

        spelled = speller(environment).call(type, nil)
        spelled == "untyped" ? Slot.dynamic("inferred", nil) : Slot.typed(spelled, "inferred")
      rescue StandardError
        Slot.unavailable("not_computed")
      end

      def read_contract(owner, member_scope, name, scope)
        key = [owner, member_scope, name]
        return if @contracts.key?(key)

        reader = contract_reader(scope.environment)
        @contracts[key] = reader.read(owner, member_scope.to_sym, name, scope)
        return if @contracts[key]

        @defaulted_blocks[key] = reader.read_defaulted_block(owner, member_scope.to_sym, name, scope)
      end

      def target(entry, diagnostics, session)
        base = { argument: entry[:argument], path: entry[:path], absolute: entry[:absolute], status: entry[:status],
                 reason: entry[:reason], reader: nil, diagnostics: nil, inputs: nil }
        return Target.new(**base) unless entry[:status] == "ok"

        reader = @captured[entry[:absolute]]
        own = diagnostics.select { |diagnostic| File.expand_path(diagnostic.path.to_s) == entry[:absolute] }
        if reader
          return Target.new(**base, reader: reader, diagnostics: own,
                                    inputs: inputs(session, entry[:session_path]))
        end

        Target.new(**base, **uncaptured(entry[:absolute], own))
      end

      # A forced target the run did not read: one that does not parse stops before indexing; otherwise reading it
      # failed, or the run never indexed it.
      def uncaptured(absolute, own)
        if parse_errors?(absolute)
          { status: "parse_error", reason: "the file does not parse", diagnostics: own }
        else
          { status: "failed", reason: @capture_errors.fetch(absolute, "the file was not analysed") }
        end
      rescue StandardError => e
        # The parse itself failed (an unsupported `target_ruby`, say): the run's own parse did too.
        { status: "failed", reason: "#{e.class}: #{e.message}" }
      end

      def parse_errors?(absolute)
        target_ruby = @configuration.target_ruby
        !Analysis::ParseErrorFilter.clean?(Prism.parse_file(absolute, version: target_ruby), target_ruby)
      end

      def inputs(session, session_path)
        rows = session.dependency_sources(session_path).filter_map do |source|
          absolute = File.expand_path(source)
          next if absolute == File.expand_path(session_path) || !File.file?(absolute)

          { "path" => relative(absolute), "digest" => Lens.digest(File.binread(absolute)) }
        end
        rows.sort_by { |input| input["path"] }
      end

      def members(targets, session)
        # A file requested twice, in any spelling, contributes its declarations once.
        readers = targets.filter_map { |target| target.reader && [target.absolute, target.reader] }.to_h
        sites = readers.values.flat_map(&:sites)
        omissions = readers.values.flat_map(&:omissions)
        requested = readers.keys.to_set
        Members.new(sites: sites, omissions: omissions, contracts: @contracts, defaulted_blocks: @defaulted_blocks,
                    elsewhere: elsewhere(session, requested), site_paths: @site_paths).build
      end

      # Other project files that define a member, from the per-file discovery bundles the session keeps. The bundle
      # paths are resolved once; each member then costs one lookup per bundle.
      def elsewhere(session, requested)
        bundles = session.seed_bundles.filter_map do |path, bundle|
          absolute = File.expand_path(path)
          [relative(absolute), bundle] unless requested.include?(absolute)
        end
        lambda do |owner, scope, name|
          entries = bundles.filter_map do |path, bundle|
            line = defined_line(bundle, owner, scope, name)
            line == false ? nil : { "path" => path, "line" => line }
          end
          entries.sort_by { |entry| entry["path"] }
        end
      end

      # The line a bundle records for the member, nil when it defines the member without a recorded line (an
      # `attr_*`), or false when it does not define it.
      # A top-level `def` is recorded under discovery's own key, apart from `class Object`; both count for
      # `Object#name`.
      def defined_line(bundle, owner, scope, name)
        owners = if owner == "Object" && scope == "instance"
                   [owner,
                    Inference::ScopeIndexer::TOP_LEVEL_DEF_KEY]
                 else
                   [owner]
                 end
        owners.each do |key|
          line = defined_line_for(bundle, key, scope, name)
          return line unless line == false
        end
        false
      end

      def defined_line_for(bundle, owner, scope, name)
        table = scope == "singleton" ? bundle[:singleton_def_sources] : bundle[:def_sources]
        source = table&.dig(owner, name.to_sym)
        return Integer(source.to_s.split(":").last) if source

        kinds = bundle[:methods]&.dig(owner, name.to_sym)
        return false if kinds.nil?
        return nil if kinds == :both || kinds.to_s == scope

        false
      end

      def speller(environment)
        @alias_index ||= SigGen::AliasIndex.build(environment: environment, signature_paths: signature_roots,
                                                  excluded_paths: plugin_signature_paths(environment))
        lambda do |type, owner|
          @alias_index.fold(SigGen::TypeElaborator.elaborate(type, environment: environment).erase_to_rbs, owner)
        end
      end

      def contract_reader(environment)
        @contract_reader ||= ContractReader.new(
          Provenance.new(root: @root, signature_roots: signature_roots.map { |path| File.expand_path(path.to_s) },
                         plugin_roots: plugin_roots(environment))
        )
      end

      # `{absolute signature directory => plugin id}` for every loaded plugin that ships signatures.
      def plugin_roots(environment)
        plugins = environment&.plugin_registry&.plugins || []
        plugins.each_with_object({}) do |plugin, roots|
          Array(plugin.signature_paths).each { |path| roots[File.expand_path(path.to_s)] = plugin.manifest.id }
        end
      rescue StandardError
        {}
      end

      def signature_roots
        @signature_roots ||= Environment.project_signature_roots(@configuration.signature_paths)
      end

      def plugin_signature_paths(environment)
        environment&.plugin_registry&.signature_paths || []
      rescue StandardError
        []
      end

      def relative(absolute)
        Pathname(absolute).relative_path_from(Pathname(@root)).to_s
      end
    end
  end
end
