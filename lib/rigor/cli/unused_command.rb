# frozen_string_literal: true

require "optionparser"
require_relative "../json_text"
require_relative "json_document"

require_relative "../configuration"
require_relative "../analysis/path_expansion"
require_relative "../analysis/reachability/scan"
require_relative "../analysis/reachability/scan_cache"
require_relative "../analysis/reachability/graph"
require_relative "../analysis/reachability/plugin_roots"
require_relative "../analysis/reachability/signature_scan"
require_relative "../analysis/reachability/project_files"
require_relative "../cache/store"
require_relative "options"
require_relative "command"
require_relative "../project_environment"
require_relative "../rooted_glob"
require_relative "../references/corpus"

module Rigor
  class CLI
    # ADR-102 — executes `rigor unused`.
    #
    # Reports project constants that nothing reachable references. It is a REPORT, never a diagnostic: the
    # measured precision of this signal is 7.0% on an adjudicated corpus target
    # (`docs/notes/20260813-unused-constant-fp-baseline.md`), so its output is a review queue, not a defect
    # list, and it never enters `rigor check`'s stream at any severity (WD1). Exits 0 whatever it finds.
    #
    # Like {CheckCommand}, it aggregates one command's concerns — the two scans, the graph, and both
    # render formats — that read clearer together than split across micro-classes, so it carries the
    # same ClassLength exemption.
    class UnusedCommand < Command # rubocop:disable Metrics/ClassLength
      USAGE = "Usage: rigor unused [options] [paths]"

      # WD7 — the REFERENCE corpus is wider than the ANALYSIS corpus. `.rake` files sit inside `paths:` and
      # reference project constants, but `PathExpansion::RUBY_GLOB` never reads them, which made them pure
      # artifacts on two of three corpus targets. Harvesting references from a file is far cheaper than
      # type-checking it, so the report takes the wider set.
      #
      # Which files are Ruby is the references corpus's call (ADR-136): its extensions, its basenames and a
      # Ruby shebang. A class named only by `exe/tool` or a `Rakefile` is referenced, and the set is read from the
      # same walk the glob used, so the exclusions it applied still hold (see {#reference_files}).

      # Templates and data files that carry class names as strings. A name here is NOT counted as a reference —
      # a YAML value is far weaker evidence than a constant node, and treating it as proof would silently hide
      # real dead code. It demotes the declaration to `cannot-decide` instead, with the file named, so the
      # reader judges it (ADR-102 WD4).
      TEMPLATE_GLOB = "**/*.{erb,haml,slim,yml,yaml,json}"

      def run
        options = parse_options
        return CLI::EXIT_USAGE if options == :usage_error

        with_configuration(options.fetch(:config)) { |configuration| report_unused(options, configuration) }
      end

      # The parser this command parses with, built without parsing anything: the catalogue reads the
      # flags and formats from it (ADR-126 WD3). `options` is only written by the switches' blocks.
      def option_parser(options = {})
        OptionParser.new do |opts|
          opts.banner = USAGE
          Options.add_config(opts, options)
          Options.add_format(opts, options, "Output format: text (default) or json")
          opts.on("--entry-point=GLOB", "Treat declarations in files matching GLOB as roots (repeatable)") do |v|
            options[:entry_points] << v
          end
          opts.on("--limit=N", Integer, "Print at most N candidates (default: all)") { |v| options[:limit] = v }
          # WD5 — refuse rather than silently absorb. A reachability answer is sound only over a full run, and a
          # user who asked for the fast path must not silently get the slow one.
          opts.on("--incremental", "(unsupported)") { options[:incremental] = true }
        end
      end

      private

      def report_unused(options, configuration)
        paths = @argv.empty? ? configuration.paths : @argv
        establish_root(configuration)
        scan_cache = open_scan_cache(configuration)
        declarations, references, dynamic_uses, shadows, ancestries, aliases = scan(paths, configuration, scan_cache)
        references.concat(signature_references(configuration))
        dynamic_uses.concat(template_mentions(declarations, scan_cache))

        contribution = Analysis::Reachability::PluginRoots.collect(configuration: configuration,
                                                                   cache_store: cache_store(configuration))
        references.concat(plugin_references(contribution.references))
        graph = build_graph(configuration, options, contribution,
                            declarations: declarations, references: references, dynamic_uses: dynamic_uses,
                            shadows: shadows, ancestries: ancestries, aliases: aliases)
        emit(graph.report, options, supply: root_supply(contribution.roots, declarations))
        scan_cache.save
        0
      end

      # A scan's role and the spelling it records depend on the root and the working directory (#1760): a role
      # reads every spelling below either ({#role_of}), and a relative path argument is recorded as written
      # relative to the working directory.
      def open_scan_cache(configuration)
        cwd = canonical(Dir.pwd)
        spelled = cwd == @root ? "" : ":#{cwd}"
        Analysis::Reachability::ScanCache.open(configuration.cache_path, target_ruby: configuration.target_ruby,
                                                                         root: "#{@root}#{spelled}")
      end

      # The root, and its spellings: the realpath and the logical directory it was named by.
      def establish_root(configuration)
        @root = project_root(configuration)
        logical = @root == canonical(Dir.pwd) ? Dir.pwd : configuration.exclude_base
        @root_spellings = [@root, File.absolute_path(logical)].uniq
      end

      # The project root (#1760), realpath'd: the config file's directory, unless the config sits below the
      # working directory (`--config=ci/rigor.yml` from the project root), where the working directory is the
      # project. Run from a subdirectory, or from a directory unrelated to the config, it is the config's.
      # The root never rises above the config's directory or the working directory, so the role rules, which
      # anchor `qa/`, `e2e/` and `features/` at the root, keep reading the project; an analysed path outside
      # it reads as `../…`.
      def project_root(configuration)
        base = canonical(configuration.exclude_base)
        cwd = canonical(Dir.pwd)
        inside?(base, cwd) && base != cwd ? cwd : base
      end

      def inside?(path, dir)
        path.start_with?("#{dir.chomp('/')}/")
      end

      # The directories the wider corpus is read from: the root, and the working directory when it lies
      # outside the root. Reading the working directory too keeps the corpus no narrower than it was when
      # the working directory alone was read; a reference only ever makes a declaration more reachable.
      def corpus_dirs
        cwd = canonical(Dir.pwd)
        cwd == @root || inside?(cwd, @root) ? [@root] : [@root, cwd]
      end

      def build_graph(configuration, options, contribution, declarations:, **scanned)
        Analysis::Reachability::Graph.new(
          declarations: declarations, **scanned,
          root_fqns: root_fqns(declarations, options.fetch(:entry_points)) + contribution.roots,
          foreign: foreign_predicate(configuration)
        )
      end

      def parse_options
        options = { config: nil, format: "text", entry_points: [], limit: nil }
        option_parser(options).parse!(@argv)
        return usage_error if options[:incremental]

        options
      rescue OptionParser::ParseError => e
        @err.puts(e.message)
        :usage_error
      end

      def usage_error
        @err.puts("rigor unused does not support --incremental: reachability is only sound over a whole-project " \
                  "run, so an incremental pass would report constants as unused merely because the files that " \
                  "reference them were served from cache. Re-run without --incremental.")
        :usage_error
      end

      # Declarations come from the analysed paths; references additionally from the wider corpus (WD7).
      # A wider-corpus file's own declarations come back as shadows: never nodes, only what that file's own
      # references resolve to first (#1732).
      # Every file is consulted every run — an unchanged one contributes its cached scan, so the
      # whole-project completeness the `--incremental` refusal protects is unaffected.
      #
      # A file is parsed once however it is spelled (#1760), but every spelling of it keeps what it referred
      # to under its own path and role, exactly as when each spelling was scanned separately: dropping a
      # spelling lost its role, and with it a production reference a `spec/` symlink to the same file would
      # otherwise have hidden. Only the declarations are taken once, from the first analysed spelling, which
      # is the one the report prints; any other spelling's declarations are shadows, as a wider-corpus
      # file's are (#1732).
      def scan(paths, configuration, cache)
        out = { declarations: [], references: [], dynamic_uses: [], shadows: [], ancestries: [], aliases: [] }
        file_spellings(paths, configuration).sort.each do |real, list|
          primary, analysed = list.find { |_, declared| declared } || list.first
          result = cache.serve(:scan, primary) { read_and_scan(primary, real, configuration) }
          next if result.nil?

          out[analysed ? :declarations : :shadows].concat(result.declarations)
          # An ancestry edge is a fact about the program, not about the file's role, so one spelling carries it.
          out[:ancestries].concat(result.ancestries)
          out[:aliases].concat(result.aliases)
          list.map(&:first).each { |file| add_spelling(out, result, file, real, primary) }
        end
        out.values_at(:declarations, :references, :dynamic_uses, :shadows, :ancestries, :aliases)
      end

      def add_spelling(out, result, file, real, primary)
        out[:shadows].concat(result.declarations.map { |d| d.with(path: file) }) unless file == primary
        role = role_of(file, real)
        out[:references].concat(result.references.map { |r| r.with(path: file, role: role) })
        out[:dynamic_uses].concat(result.dynamic_uses.map { |u| respelled(u, file, role) })
      end

      # `{realpath => [[spelling, analysed?], ...]}`: the analysed spellings first, in `paths:` order, then
      # the wider corpus's.
      def file_spellings(paths, configuration)
        analysed = Analysis::PathExpansion.ruby_files(paths, configuration.exclude_patterns,
                                                      base: configuration.exclude_base)
        spellings = Hash.new { |hash, real| hash[real] = [] }
        analysed.each { |file| spellings[canonical(file)] << [file, true] }
        reference_files(paths, configuration).each { |file| spellings[canonical(file)] << [file, false] }
        spellings = spellings.transform_values { |list| list.uniq(&:first) }
        @analysed_spellings = spellings.transform_values do |list|
          list.filter_map do |file, analysed|
            file if analysed
          end
        end
        spellings
      end

      def respelled(use, file, role)
        use.with(path: file, role: role, site: use.site && "#{file}:#{use.line}")
      end

      # The reference corpus is the PROJECT, not the analysed paths. A constant declared in `lib/` is commonly
      # referenced from `config/initializers`, a `.rake` task, or a spec — none of which are in `paths:` — and
      # treating those as absent is what manufactured artifacts on two of three corpus targets in #345.
      # Widening the *declaration* set the same way would cancel the gain (measured: +1 / −3 / +2 candidates,
      # ADR-102 WD2), which is exactly why the two corpora are separated rather than both widened.
      #
      # The files are read from every {#corpus_dirs} entry (#1760): running from a subdirectory or through a
      # symlinked spelling reads the same project.
      def reference_files(_paths, configuration)
        absolute = Analysis::PathExpansion.reject_excluded(project_files_list, configuration.exclude_patterns,
                                                           base: configuration.exclude_base)
        absolute.select { |file| ruby_reference?(file) }
      end

      # Every project file under every corpus directory (see {#reference_files}). The walk is `**/*` without dotfile
      # matching, as the old `**/*.{rb,rake}` was, and {Analysis::Reachability::ProjectFiles.own} applies the vendor,
      # `tmp/` and submodule exclusions. Configured `exclude:` patterns are applied to this list before any file is
      # opened, so an excluded file costs a path comparison and nothing more (#4068 review).
      def project_files_list
        corpus_dirs.flat_map do |dir|
          Analysis::Reachability::ProjectFiles.own(Dir.glob("**/*", base: dir), dir).map { |rel| File.join(dir, rel) }
        end.uniq
      end

      # Ruby by name, or by a shebang read from the file's head, on any extension: the corpus's own test (ADR-136).
      # A directory, FIFO or other non-regular file is skipped before it is opened, since opening a FIFO blocks.
      # A file that cannot be read is skipped rather than raised.
      def ruby_reference?(file)
        return false unless File.file?(file)
        return true if References::Corpus.ruby_name?(File.basename(file))

        References::Corpus.ruby_shebang?(read_head(file))
      end

      # The first SHEBANG_PROBE_BYTES of the file, or "" when that bound cuts the first line short: a shebang read
      # from a cut line could match `ruby` at the cut through the regexp's `\z`, so only a complete first line counts.
      def read_head(file)
        head = File.open(file, "rb") { |io| io.read(References::Corpus::SHEBANG_PROBE_BYTES) }.to_s
        head.bytesize < References::Corpus::SHEBANG_PROBE_BYTES || head.include?("\n") ? head : ""
      rescue SystemCallError, IOError
        ""
      end

      # The role is read from the file's realpath relative to the project root (#1760), so `test/helper.rb`
      # is test code whichever directory the command runs from. A file outside the root reads as `../…`,
      # which names no directory above the root.
      def read_and_scan(file, real, configuration)
        Analysis::Reachability::Scan.call(path: file, source: File.read(file),
                                          target_ruby: configuration.target_ruby,
                                          role: role_of(file, real))
      rescue SystemCallError
        nil
      end

      # Absolute paths of the project's own files matching `glob`, under every corpus directory.
      def project_files(glob)
        corpus_dirs.flat_map do |dir|
          Analysis::Reachability::ProjectFiles.own(Dir.glob(glob, base: dir), dir).map { |rel| File.join(dir, rel) }
        end.uniq
      end

      def canonical(path)
        File.realpath(path)
      rescue SystemCallError
        File.absolute_path(path)
      end

      # A file's role (#1760), read from its spellings as written below the project root or the working
      # directory: the first one below the root decides, and any of them reading as test code makes it test
      # code, so a `features/` tree below a subdirectory run's working directory stays test code as it was when
      # the working directory was the only root. The realpath is read only when no written spelling lies below
      # either: a symlink whose target runs through a `test/` directory must not turn the production files
      # reached through it into test code.
      def role_of(file, real)
        spellings = below(file, @root_spellings) + below(file, cwd_spellings)
        spellings = below(real, @root_spellings) + below(real, cwd_spellings) if spellings.empty?
        role_for = Analysis::Reachability::Scan.method(:role_for)
        return :test if spellings.uniq.any? { |path| role_for.call(path) == :test }

        role_for.call(spellings.first || relative_to_root(real))
      end

      # `path` relative to every directory in `dirs` it lies below.
      def below(path, dirs)
        absolute = File.absolute_path(path)
        dirs.filter_map { |dir| absolute.delete_prefix("#{dir.chomp('/')}/") if inside?(absolute, dir) }.uniq
      end

      # The working directory as its realpath and, when the shell's `PWD` names it, as that logical spelling.
      def cwd_spellings
        @cwd_spellings ||= begin
          logical = ENV.fetch("PWD", nil)
          real = canonical(Dir.pwd)
          logical && canonical(logical) == real ? [real, Dir.pwd, logical].uniq : [real, Dir.pwd].uniq
        end
      end

      def relative_to_root(real)
        prefix = "#{@root.chomp('/')}/"
        return real.delete_prefix(prefix) if real.start_with?(prefix)

        Pathname.new(real).relative_path_from(Pathname.new(@root)).to_s
      rescue ArgumentError
        real
      end

      # A constant named only from the project's own `sig/` is referenced — the #345 probe reported exactly this
      # as a false candidate until an RBS-side hook was added, because `Reflection.resolve_constant_type` is
      # source-side only. A signature also DECLARES, though, and {Analysis::Reachability::SignatureScan} is
      # what keeps the two apart (issue #363).
      def signature_references(configuration)
        Array(configuration.signature_paths).flat_map do |dir|
          next [] unless File.directory?(dir)

          RootedGlob.glob(dir, "**/*.rbs").flat_map { |file| Analysis::Reachability::SignatureScan.call(file) }
        end
      end

      # #350 — a plugin's `:reachability_references` fact enters the graph exactly where a scanned file-level
      # reference does: `from: nil` (so it seeds) carrying the role the plugin claimed. That is what keeps a
      # class named only by a FactoryBot `class:` string in the `reachable only from tests` section instead of
      # promoting it to production-reachable, which rooting it would have done silently.
      #
      # `path` is a synthetic marker rather than a file: the graph never reads a reference's path (rows are
      # located from the DECLARATION site), and inventing a plausible-looking file path for a fact would be a
      # worse lie than an obviously synthetic one.
      def plugin_references(rows)
        rows.map do |reference|
          Analysis::Reachability::Scan::Reference.new(as_written: reference.name, nesting: [].freeze, from: nil,
                                                      role: reference.role, path: "(plugin)", line: 1)
        end
      end

      def template_mentions(declarations, cache)
        names = declarations.map(&:fqn)
        return [] if names.empty?

        project_files(TEMPLATE_GLOB).flat_map do |absolute|
          rel = relative_to_root(absolute)
          haystack = cache.serve(:runs, absolute) { constant_bearing_text(File.read(absolute).scrub) }
          names.filter_map do |fqn|
            next unless haystack.include?(fqn)

            Analysis::Reachability::Scan::DynamicUse.new(name: nil, prefix: fqn, site: nil,
                                                         reason: "named as a string in #{rel}",
                                                         path: rel, line: 1, scope: :exact)
          end
        rescue SystemCallError, ArgumentError
          []
        end
      end

      # A maximal run of constant-path characters carrying at least one capital — the only substrings a
      # declaration FQN can occur inside, since an FQN starts with a capital and uses this charset alone.
      # An occurrence cannot cross a non-charset character, so `include?` over the de-duplicated runs
      # (joined by a character outside the charset) answers exactly what `include?` over the whole text
      # did, on a fraction of the bytes: a locale YAML or fixture JSON is almost entirely lowercase prose,
      # and scanning 21 MB of it per declaration name was 81% of this command's wall time on mastodon.
      CONSTANT_BEARING_RUN = /[A-Za-z0-9_:]*[A-Z][A-Za-z0-9_:]*/
      private_constant :CONSTANT_BEARING_RUN

      def constant_bearing_text(text)
        text.scan(CONSTANT_BEARING_RUN).uniq.join("\n")
      end

      # A glob is matched against every analysed spelling of the declaration's file, and each of them and its
      # realpath relative to the project root (#1760) and to the working directory:
      # `configuration.paths` are expanded to absolute, so a user-written `--entry-point=lib/entry.rb` would
      # otherwise never match anything and silently produce a root set of zero.
      def root_fqns(declarations, globs)
        return [] if globs.empty?

        matcher = Analysis::Reachability::ProjectFiles.method(:entry_point_match?)
        declarations.filter_map do |d|
          real = canonical(d.path)
          dirs = @root_spellings + cwd_spellings
          written = @analysed_spellings.fetch(real, [d.path]) | [d.path]
          spellings = [*written, relative_to_root(real), *written.flat_map { |w| below(w, dirs) }, *below(real, dirs)]
          d.fqn if globs.any? { |g| spellings.any? { |path| matcher.call(g, path) } }
        end
      end

      # WD6 — ownership means "declared FIRST here". Reopening a gem or stdlib class registers it as a project
      # declaration, which produced three of redmine's artifacts from a single initializer. A name the bundled
      # (non-project) environment already knows is not ours to call unused. The project's own `sig/` is
      # deliberately excluded from this environment, so a project class that ships a signature stays owned.
      # That exclusion is the ONLY thing withheld: the dependency-discovery axes (issue #882, the shape of
      # #821) must be passed, because "outside the project" is exactly what they describe. Without the
      # bundle's per-gem `sig/` and an installed `rbs collection`, a gem-declared class the project reopens
      # is unknown to this environment, reads as project-owned, and lands in the candidate list — a false
      # positive in a report whose measured precision cannot afford one.
      #
      # The cache store makes the environment a Marshal restore instead of a cold RBS build on every
      # invocation — the same ADR-54 slot `rigor check` reads, keyed apart by this environment's own
      # (sig-less) descriptor. The discovered bundle and collection directories ride in the loader's
      # signature paths, so the descriptor digests them and this slot still cannot be served a run whose
      # dependency sources differ. The report only ever asks "is this name known", which the cached
      # environment answers identically: the one thing the cache degrades is `RBS::Location`, and no
      # location is read here.
      def foreign_predicate(configuration)
        env = Environment.for_project(libraries: configuration.libraries, signature_paths: [],
                                      cache_store: cache_store(configuration),
                                      required_features: ProjectEnvironment.required_features(configuration),
                                      **ProjectEnvironment.dependency_discovery_options(configuration))
        ->(fqn) { !env.singleton_for_name(fqn).nil? }
      rescue Environment::CoreRootError
        # Issue #2517 — answering "unknown" for every name would report against no core at all.
        raise
      rescue StandardError
        ->(_fqn) { false }
      end

      # One store per run, shared by the environment build and the plugin-roots collection. Nil when the
      # store cannot be opened — both consumers already treat a nil store as "recompute", which was this
      # command's only mode before it had a cache at all.
      def cache_store(configuration)
        return @cache_store if defined?(@cache_store)

        @cache_store = Cache::Store.new(root: configuration.cache_path)
      rescue StandardError
        @cache_store = nil
      end

      # ADR-102 § Consequences — "a root source that OVER-supplies silently hides real dead code, which is
      # worse than one that under-supplies, so each plugin's contribution needs its own corpus check". A
      # supplied root naming a constant the project does not declare is inert in the graph, but it is the
      # observable symptom of a root source drifting away from the code — a renamed controller, an
      # inflection the plugin gets wrong, a convention that stopped holding. Reporting the count makes that
      # drift measurable on a real project instead of invisible.
      Supply = Data.define(:supplied, :unmatched)
      private_constant :Supply

      def root_supply(plugin_roots, declarations)
        declared = declarations.to_set(&:fqn)
        Supply.new(supplied: plugin_roots.size, unmatched: plugin_roots.count { |fqn| !declared.include?(fqn) })
      end

      def emit(report, options, supply:)
        @out.puts(options.fetch(:format) == "json" ? json(report, options, supply) : text(report, options, supply))
      end

      def json(report, options, supply)
        payload = {
          declared: report.declared, reachable: report.reachable, roots: report.roots, edges: report.edges,
          namespaces: report.namespaces,
          plugin_roots: supply.supplied, plugin_roots_unmatched: supply.unmatched,
          candidates: rows_json(report.candidates, options), test_only: rows_json(report.test_only, options),
          undecidable: limited(report.undecidable, options).map do |u|
            { name: u.fqn, path: u.path, line: u.line, reason: u.reason }
          end
        }
        JsonText.pretty(JsonDocument.stamp(payload))
      end

      def rows_json(rows, options)
        limited(rows, options).map { |c| { name: c.fqn, path: c.path, line: c.line } }
      end

      def text(report, options, supply)
        lines = ["Reachability", "  declared (project-owned): #{report.declared}",
                 "  roots:                    #{report.roots}#{plugin_root_note(supply)}",
                 "  reachable:                #{report.reachable}",
                 "  candidates:               #{report.candidates.size}",
                 "  reachable only from tests: #{report.test_only.size}",
                 "  cannot decide:            #{report.undecidable.size}",
                 "  namespace-only (excluded):  #{report.namespaces}"]
        lines.concat(section("Candidates — nothing reachable references these", report.candidates, options))
        lines.concat(section("Reachable only from test code — live test, dead production path",
                             report.test_only, options))
        lines.concat(undecidable_section(report.undecidable, options))
        lines << ""
        lines << "These are CANDIDATES, not findings. The measured precision of this report on an adjudicated"
        lines << "corpus target is 7% — every row needs a human to confirm it. Roots a framework supplies come"
        lines << "from the project's plugins, so a framework Rigor has no plugin for still reads as an upper bound."
        lines.join("\n")
      end

      # `(N from plugins, M matched nothing)` — omitted entirely when no plugin contributed, so a
      # non-Rails project's report is unchanged. A non-zero `matched nothing` is the over-supply signal
      # described on {#root_supply}: those roots claim constants this project does not declare.
      def plugin_root_note(supply)
        return "" if supply.supplied.zero?

        " (#{supply.supplied} from plugins, #{supply.unmatched} matched no declaration)"
      end

      def undecidable_section(rows, options)
        return [] if rows.empty?

        out = ["", "Cannot decide — something can name these at runtime (#{rows.size})"]
        limited(rows, options).each_with_index do |u, i|
          out << format("  %<n>3d  %<name>-52s %<path>s:%<line>d", n: i + 1, name: u.fqn, path: u.path,
                                                                   line: u.line)
          out << "       #{u.reason}"
        end
        out
      end

      def section(title, rows, options)
        return [] if rows.empty?

        out = ["", "#{title} (#{rows.size})"]
        limited(rows, options).each_with_index do |c, i|
          out << format("  %<n>3d  %<name>-52s %<path>s:%<line>d", n: i + 1, name: c.fqn, path: c.path, line: c.line)
        end
        out
      end

      def limited(candidates, options)
        limit = options.fetch(:limit)
        limit ? candidates.first(limit) : candidates
      end
    end
  end
end
