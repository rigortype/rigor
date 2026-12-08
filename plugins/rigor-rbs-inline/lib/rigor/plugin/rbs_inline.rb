# frozen_string_literal: true

require "rigor/plugin"
require "digest"
require "rigor/inline_rbs_reader"
require_relative "rbs_inline/same_line_annotations"
require_relative "rbs_inline/extrbs_comments"
require_relative "rbs_inline/readers/stray_comment_bytes"
require_relative "rbs_inline/readers/synthesized_parameters"
require_relative "rbs_inline/readers/gem_reader"
require_relative "rbs_inline/readers/builtin_reader"

# ADR-32 — bundled `rigor-rbs-inline` plugin.
#
# Synthesises RBS from project Ruby files that carry rbs-inline-shaped comments (`#: () -> T`, `# @rbs
# name: T`, `# @rbs return: T`, attribute `#:`, …) and contributes the result to the analysis environment
# through the `source_rbs_synthesizer:` manifest hook.
#
# Since ADR-93 WD1 the default is `require_magic_comment: false`: a file is processed whenever it actually
# carries an annotation (see {Readers::GemReader#annotated?}), with only the upstream `# rbs_inline: disabled`
# directive opting a file out. Set `require_magic_comment: true` to restore the old ADR-32 WD2 gate that
# processed only files opening with `# rbs_inline: enabled`.
module Rigor
  module Plugin
    # The gem reader (`reader: rbs-inline`) needs the upstream `rbs-inline` library; the built-in reader, the
    # default on `rbs` 4.1.0 and newer (ADR-141), does not. So the library is loaded when it resolves and its
    # absence is silent here: when it leaves the project with no reader, {RbsInline#prepare} says so as a
    # run-level warning (ADR-141 WD1), which reaches every output format where a load-time `warn` reached only
    # stderr, and printed even when the built-in reader made the gem unnecessary.
    require "prism"
    # The built-in reader needs `rbs` with or without the gem, and `rigor plugins` builds the plugin before
    # anything else has required it.
    require "rbs"
    begin
      require "rbs/inline"
      RBS_INLINE_AVAILABLE = true
      RBS_INLINE_LOAD_ERROR = nil
    rescue ::LoadError => e
      RBS_INLINE_AVAILABLE = false
      RBS_INLINE_LOAD_ERROR = e.message.dup.freeze
    end

    class RbsInline < Rigor::Plugin::Base
      # Synthesizer callable invoked once per project Ruby source file by `Environment.for_project` at
      # env-build time. Returns the synthesised RBS source as a String, or `nil` when the file contributes
      # nothing (no annotation in the default mode, no magic comment under `require_magic_comment: true`,
      # or a parse error per WD6).
      #
      # ADR-141 WD2 — a thin window over the reader the project resolved to ({Readers::GemReader} or
      # {Readers::BuiltinReader}), so the engine, the specs and the other plugin files keep one callable. It
      # also owns the provenance annotations both readers write.
      class Synthesizer
        # The RBS annotation the synthesizer writes on every member whose type upstream DEFAULTED rather
        # than read off an annotation (issue #823). Its meaning is normative in
        # `docs/type-specification/rbs-extended.md`: the declaration states the member's presence and its
        # parameters, and says nothing about what it returns, so the engine infers the return from the body
        # instead of adopting the placeholder. `Rigor::RbsExtended.inferred_return?` is the reader.
        INFERRED_RETURN_ANNOTATION = "rigor:v1:inferred-return"

        # The RBS annotation the synthesizer writes on every member where upstream defaulted EVERY type
        # slot — every parameter and the return alike — because the author's comment block asserted nothing
        # about this member's own contract (issue #991). This is a strictly narrower condition than
        # {INFERRED_RETURN_ANNOTATION}: that one fires whenever the return alone defaulted, which is also
        # true of a member whose parameters WERE annotated (`# @rbs num: Float` with no `# @rbs return:`).
        # This annotation distinguishes "nobody said anything about this member" from "the return half was
        # left to inference" — the two collapse under return-only provenance, because no equivalent
        # per-parameter survivor exists to separate them (see {Readers::GemReader::DEFAULTED_TYPE_NAME}), so this constant
        # exists precisely to carry that missing half. Its meaning is normative in
        # `docs/type-specification/rbs-extended.md`. `Rigor::RbsExtended.inferred_signature?` is the reader.
        INFERRED_SIGNATURE_ANNOTATION = "rigor:v1:inferred-signature"

        # ADR-141 WD3 — written by the built-in reader on a class or module it declares by name only, because it
        # cannot state the rest without a wrong fact: a superclass the code writes with no matching `@rbs inherits`
        # tag, `Data.define(*FIELDS)`, a name an `@rbs!` block declares. Normative in
        # `docs/type-specification/rbs-extended.md`; `Rigor::RbsExtended::OPAQUE_DIRECTIVE` is the engine's name.
        OPAQUE_ANNOTATION = "rigor:v1:opaque"

        # ADR-141 WD3 — written by the built-in reader on a member, class or module carrying an annotation the
        # reader did not read, so a tool that writes signatures from the code (`rigor sig-gen`) leaves it alone.
        # Normative in `docs/type-specification/rbs-extended.md`.
        ANNOTATION_NOT_READ_ANNOTATION = "rigor:v1:annotation-not-read"

        # @param require_magic_comment — see {Readers::GemReader#initialize}.
        # @param reader — ADR-141: which reader this synthesizer runs, `:builtin`, `:gem`, or nil (no reader
        #   available, so the file contributes nothing).
        # @param summarize_gem_only — ADR-141 WD5: whether {#run_summary} reports the grammar only the gem reads
        #   that the built-in reader dropped. True only when the built-in reader was chosen implicitly and the gem
        #   is loaded, so the user has a reader for it one setting away.
        def initialize(require_magic_comment:, reader: :gem, summarize_gem_only: false)
          @reader = reader
          @summarize_gem_only = summarize_gem_only
          @implementation =
            case reader
            when :builtin then Readers::BuiltinReader.new(require_magic_comment: require_magic_comment)
            when :gem
              Readers::GemReader.new(require_magic_comment: require_magic_comment) if RBS_INLINE_AVAILABLE
            end
          freeze
        end

        attr_reader :reader

        # Return value contract:
        # - `String` (non-empty)          → successful synthesis
        # - `nil`                         → no contribution
        # - `[:error, message_string]`    → parse failed, surface info diagnostic per ADR-32 WD6
        # - `[:ok, source, [message, …]]` → synthesis succeeded, but an annotation was parsed and NOT
        #                                   honoured; surface info diagnostics per ADR-32 WD12
        def call(source_file_path)
          @implementation&.call(source_file_path)
        end

        # ADR-141 WD5 — the one run-level line that totals what the built-in reader dropped as grammar only the
        # gem reads, or nil. `notices` is every `[path, message]` notice this plugin's synthesis reported in the
        # run, read back from the run's reporter so a cached synthesis counts as a fresh one. The engine asks any
        # synthesizer that answers this method, and emits a non-nil answer once, at the configuration file.
        def run_summary(notices)
          return nil unless @summarize_gem_only

          counts = Hash.new { |hash, name| hash[name] = [0, {}] }
          notices.each do |path, message|
            name = Readers::BuiltinReader.gem_only_construct(message)
            next if name.nil?

            counts[name][0] += 1
            counts[name][1][path] = true
          end
          return nil if counts.empty?

          gem_only_summary(counts)
        end

        private

        def gem_only_summary(counts)
          files = counts.values.flat_map { |_, paths| paths.keys }.uniq.size
          listed = counts.sort_by { |name, (count, _)| [-count, name] }.map do |name, (count, paths)|
            "#{name} #{count} (#{files_phrase(paths.size)})"
          end
          "the built-in inline-RBS reader, the default on `rbs` 4.1.0 and newer, dropped grammar only the " \
            "`rbs-inline` gem reads in #{files_phrase(files)}: #{listed.join(', ')}. The gem is " \
            "installed: set `reader: rbs-inline` in the rbs-inline plugin's config to read these with it, or " \
            "`reader: builtin` to keep the built-in reader without this line. Each file's own notice names the line."
        end

        def files_phrase(count) = count == 1 ? "1 file" : "#{count} files"
      end

      manifest(
        id: "rbs-inline",
        version: "0.1.0",
        description: "Ingests rbs-inline-shaped comments " \
                     "(`# @rbs name: T`, `#: () -> T`, …) as RBS contributions.",
        config_schema: { "require_magic_comment" => :boolean, "reader" => :string },
        source_rbs_synthesizer: nil # set per-instance below
      )

      # Per-instance synthesizer — built from the manifest's default + the project's plugin config. The
      # manifest `source_rbs_synthesizer:` is nil at the class level so the registry sees the instance's
      # override (returned by `#manifest`, which `Plugin::Registry#source_rbs_synthesizers` consults via
      # `plugin.manifest.source_rbs_synthesizer`).
      #
      # ADR-93 WD1 — `require_magic_comment` defaults to `false`: annotations are official type sources
      # "always parsed whenever present" per the binding spec (overview.md § Compatibility hierarchy), so
      # a file is processed when it actually carries an annotation, with the magic comment not required.
      # The magic-comment-free mode is annotation-presence-gated (see {Readers::GemReader#annotated?}), so an
      # unannotated file contributes nothing and the flip cannot regress it. Set `require_magic_comment:
      # true` in `.rigor.yml` to restore the ADR-32 opt-in behaviour; `# rbs_inline: disabled` remains the
      # per-file opt-out either way (honoured by upstream unconditionally).
      def initialize(services:, config: {})
        super
        @require_magic_comment = config.fetch("require_magic_comment", false) ? true : false
        # `rbs` is loaded by now, so its version is read from the constant rather than from RubyGems, whose state
        # a non-main Ractor (where a plugin may be built) cannot touch.
        @configured_reader = config["reader"]
        resolution = Rigor::InlineRbsReader.resolve(
          @configured_reader,
          builtin: Rigor::InlineRbsReader.builtin_available?(rbs_version: ::RBS::VERSION),
          gem: RBS_INLINE_AVAILABLE
        )
        raise ArgumentError, resolution.error if resolution.error

        @reader = resolution.reader
        @synthesizer = Synthesizer.new(
          require_magic_comment: @require_magic_comment,
          reader: resolution.reader,
          summarize_gem_only: @configured_reader.nil? && resolution.reader == :builtin && RBS_INLINE_AVAILABLE
        )
        # Build the per-instance manifest eagerly (before `freeze`) so the registry's repeated reads
        # return the same object and we don't need to mutate a frozen instance later.
        base = self.class.manifest
        @manifest_with_synth = build_manifest_with_synthesizer(base)
        freeze
      end

      attr_reader :synthesizer

      # ADR-141 WD1 — a plugin with no reader contributes nothing, and says so once per run, as a warning at the
      # configuration file: `reader: rbs-inline` without the gem, or, unset, an `rbs` older than 4.1.0 without it.
      # (Unset, the plugin is auto-wired only when a reader is available, so this needs an explicit `plugins:`
      # entry.)
      def prepare(_services)
        disclose_once(:no_reader, message: no_reader_message, severity: :warning) if @reader.nil?
        nil
      end

      # ADR-141 WD2 — the per-file synthesizer cache keys on this entry, and the text a file renders to is a
      # function of the parser that read its comments, whose version moves neither the manifest version nor
      # the engine source key. So the entry folds in the `rbs` version (the built-in reader) and the
      # `rbs-inline` version the plugin actually loaded (the gem reader, which may come from the project's
      # bundle rather than RubyGems' active set), once per plugin rather than per file. Both are frozen
      # constants, which a non-main Ractor may read.
      def plugin_entry
        entry = super
        inline_version = RBS_INLINE_AVAILABLE ? ::RBS::Inline::VERSION : "none"
        # The reader the plugin resolved to, not the `reader:` it was given: an unset `reader:` resolves by the
        # build's default (ADR-141 WD7), which moves no input above, so a flip of that default must not serve the
        # other reader's cached text.
        Rigor::Cache::Descriptor::PluginEntry.new(
          id: entry.id,
          version: entry.version,
          config_hash: Digest::SHA256.hexdigest(
            [entry.config_hash, ::RBS::VERSION, inline_version, @reader.to_s].join("\0")
          )
        )
      end

      # Override the manifest-level `source_rbs_synthesizer:` (which is nil at the class level) with the
      # per-instance synthesizer built from the merged config. The registry reads this through
      # `plugin.manifest.source_rbs_synthesizer`.
      def manifest
        @manifest_with_synth
      end

      private

      def no_reader_message
        minimum = Rigor::InlineRbsReader::BUILTIN_MIN_RBS
        unloaded = "the `rbs-inline` gem could not be loaded (#{RBS_INLINE_LOAD_ERROR})"
        if @configured_reader == "rbs-inline"
          "`reader: rbs-inline` is set, but #{unloaded}, so this plugin reads no inline-RBS annotation in this " \
            "run. Install the `rbs-inline` gem, or remove `reader:` to use the built-in reader of `rbs` #{minimum} " \
            "or newer."
        else
          "`rbs` #{::RBS::VERSION} is older than #{minimum}, so its built-in inline-RBS parser is not used, and " \
            "#{unloaded}, so this plugin reads no inline-RBS annotation in this run. Use `rbs` #{minimum} or " \
            "newer, or install the `rbs-inline` gem."
        end
      end

      def build_manifest_with_synthesizer(base)
        Rigor::Plugin::Manifest.new(
          id: base.id,
          version: base.version,
          description: base.description,
          config_schema: base.config_schema,
          produces: base.produces,
          consumes: base.consumes,
          owns_receivers: base.owns_receivers,
          open_receivers: base.open_receivers,
          type_node_resolvers: base.type_node_resolvers,
          block_as_methods: base.block_as_methods,
          heredoc_templates: base.heredoc_templates,
          trait_registries: base.trait_registries,
          hkt_registrations: base.hkt_registrations,
          hkt_definitions: base.hkt_definitions,
          signature_paths: base.signature_paths,
          protocol_contracts: base.protocol_contracts,
          source_rbs_synthesizer: @synthesizer
        )
      end
    end

    Rigor::Plugin.register(RbsInline)
  end
end
