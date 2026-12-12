# frozen_string_literal: true

require_relative "../rooted_glob"

module Rigor
  module Effects
    # Everything an effect envelope may be written in, as `[buffer name, RBS source]` pairs
    # (ADR-103 WD5 / WD6; #383 / #384).
    #
    # Two strata, and the exclusion is the point: the project's own `signature_paths:` tree (or the
    # `sig/` default `Environment.for_project` falls back to) plus the loader's **virtual** entries —
    # which is how rbs-inline's `# @rbs %a{…}` comments and a plugin's `source_rbs` synthesis arrive.
    # Gem-shipped and bundled RBS is deliberately absent: WD6 makes project-authored envelopes the
    # checked stratum, so a `%a{pure}` in rbs core cannot bound a project method that shares its key.
    #
    # Shared by the envelope check and the run-cache probe's envelope-lane decline, so the two never
    # disagree about what counts as "the project's own signatures".
    module SignatureSources
      # Where `Environment.for_project` looks when no `signature_paths:` is configured. Spelled again
      # here rather than required, because the constant is private to {Rigor::Environment} and a walk
      # over the project's own files has no business reaching into its builder.
      DEFAULT_ROOTS = ["sig"].freeze

      # A cheap text pre-filter for "does this source carry an effect annotation at all". It matches
      # the two payloads the envelope reader honours and nothing else, so a signature tree with no
      # effect annotation is answered by one regex per file and never parsed. It is a ROUTING test,
      # not the grammar — `RbsExtended.parse_effect_annotation` is still what decides meaning.
      #
      # RBS accepts five bracket pairs for an annotation, and the reader sees only the text inside
      # them, so the hint must accept all five too: routing on `%a{` alone made a `%a(pure)` project
      # invisible to the run-cache probe, which then served the fast path while a bound existed —
      # the silent-lane shape the #428 family is about. Over-matching (a mismatched closer) is safe:
      # the cost is one declined fast path or one parsed file, never a missed bound.
      ANNOTATION_BRACKETS = { "{" => "}", "(" => ")", "[" => "]", "|" => "|", "<" => ">" }.freeze
      ANNOTATION_HINT = Regexp.union(
        ANNOTATION_BRACKETS.map do |opener, closer|
          /%a#{Regexp.escape(opener)}\s*(?:pure\s*#{Regexp.escape(closer)}|rigor:v1:effect\b)/
        end
      ).freeze

      # A `virtual:<plugin-id>:<source path>` buffer is rbs-inline's (or a plugin's) synthesized RBS for
      # a Ruby file the author actually wrote in. Naming that file is what a reader can act on, so the
      # synthetic prefix comes off before the name is made project-relative.
      VIRTUAL_BUFFER_PATTERN = /\Avirtual:[^:]*:/

      module_function

      # The path a reader can open, for a buffer name from {.collect}: the `.rbs` file as configured,
      # or the `.rb` file behind a `virtual:` buffer, project-relative either way.
      def source_path(name)
        stripped = name.to_s.sub(VIRTUAL_BUFFER_PATTERN, "")
        root = "#{Dir.pwd}#{File::SEPARATOR}"
        stripped.start_with?(root) ? stripped[root.length..] : stripped
      end

      # @param signature_paths — the configured roots; empty / nil takes the default.
      # @param virtual_rbs — the loader's virtual entries.
      def collect(signature_paths:, virtual_rbs: nil)
        files = roots(signature_paths).flat_map { |root| RootedGlob.glob(root, "**/*.rbs").sort }
        # Issue #3472 — under `rigor mcp` a FIFO signature file would block the per-file read below (and
        # its rescue would swallow a refusal raised inside the block), so refuse before collecting.
        if defined?(::Rigor::Configuration) && ::Rigor::Configuration.respond_to?(:refuse_non_regular_file!)
          files.each do |path|
            ::Rigor::Configuration.refuse_non_regular_file!(path, kind: "signature")
          end
        end
        sources = files.filter_map do |path|
          [path, File.read(path)]
        rescue StandardError
          nil
        end
        sources + Array(virtual_rbs).map { |name, content| [name.to_s, content.to_s] }
      end

      def roots(signature_paths)
        signature_paths.nil? || signature_paths.empty? ? DEFAULT_ROOTS : signature_paths
      end

      # The first `[name, content, line]` carrying an effect annotation, or nil. Line numbers are
      # 1-based and count into `content`, which for a `virtual:` buffer is the SYNTHESIZED text — the
      # caller re-anchors it against the Ruby file when that matters. The line is the one the annotation
      # opens on. The match runs over the whole content, as {RbsExtended::EnvelopeScanner}'s pre-filter
      # does, so an annotation written across lines (`%a{` / `pure` / `}`) is found too (#3680).
      def first_annotated(sources)
        sources.each do |name, content|
          match = ANNOTATION_HINT.match(content)
          return [name, content, content[0, match.begin(0)].count("\n") + 1] if match
        end
        nil
      end
    end
  end
end
