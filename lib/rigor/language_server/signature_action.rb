# frozen_string_literal: true

require "digest"
require "prism"

require_relative "uri"
require_relative "../project_environment"
require_relative "../sig_gen"

module Rigor
  module LanguageServer
    # Issue #2728 — the "write the inferred signature" code action: for a `def` that nothing declares, the line
    # `rigor sig-gen` would write for that one method, as an edit to the `sig/` file `rigor sig-gen --write` would write
    # it to. Specified in `docs/internal-spec/language-server.md` § "Code actions" / "Writing the inferred signature".
    #
    # Nothing here renders RBS or decides where it goes: the line is the {SigGen::Generator}'s candidate for the method,
    # and the text around it is the {SigGen::Writer}'s dry-run merge of that one candidate. This class only turns the
    # merged text into a `WorkspaceEdit`, and declines whenever the merge does more than insert the method.
    class SignatureAction
      KIND = "refactor.rewrite"

      # The change annotation every edit carries; `needsConfirmation` makes the client preview the edit before applying.
      ANNOTATION_ID = "rigor.writeSignature"

      # A `def` with an rbs-inline annotation in the comment block above it or on its line is declared inline; the
      # return-type inlay hint withholds on the same test.
      INLINE_ANNOTATION = /\A#(?::|\s*@rbs\b)/

      # How many file versions' generator runs are kept. A run is keyed on the file's bytes, so an edit-and-save
      # moves to a new key; the bound keeps a long session from holding every version it saw.
      MEMO_SIZE = 4

      # What the client can apply: `change_annotations` (`workspace.workspaceEdit.changeAnnotationSupport`) and
      # `create_files` (`resourceOperations` includes `create`).
      Client = Data.define(:change_annotations, :create_files)

      Run = Data.define(:generator, :candidates)
      private_constant :Run

      # @param buffer_table — the open buffers, read for the target `sig/` file when it is open.
      # @param project_context — the warm {ProjectContext}: its configuration, its generation, and its discovery tables.
      def initialize(buffer_table:, project_context:)
        @buffer_table = buffer_table
        @project_context = project_context
        @memo = {}
      end

      # @param path — the source file's path; `entry` its open buffer, already checked to be the version whose
      #   diagnostics were last published.
      # @param range — the request's LSP `Range`; every `def` on a line it touches is considered.
      # @return an Array of LSP `CodeAction`s, empty when none applies.
      def provide(path:, entry:, range:, client:)
        return [] unless client.change_annotations && path.end_with?(".rb")

        configuration = @project_context&.configuration
        return [] if configuration.nil? || configuration.effects_enabled?
        return [] unless on_disk?(path, entry.bytes)

        parse_result = Prism.parse(entry.bytes, filepath: path, version: configuration.target_ruby)
        return [] unless parse_result.errors.empty?

        defs = touched_defs(parse_result, range)
        return [] if defs.empty?

        run = generator_run(configuration, path, entry.bytes)
        defs.filter_map { |def_node| action_for(def_node, run, path, configuration, client) }
      end

      private

      # The buffer must be the file `rigor sig-gen` reads: the signature is generated from the file on disk.
      def on_disk?(path, bytes)
        File.binread(path) == bytes.b
      rescue SystemCallError
        false
      end

      def touched_defs(parse_result, range)
        first = range.dig(:start, :line)
        last = range.dig(:end, :line)
        return [] unless first.is_a?(Integer) && last.is_a?(Integer)

        comments = parse_result.comments.to_h { |comment| [comment.location.start_line, comment.location.slice] }
        found = []
        each_def(parse_result.value) do |node|
          next unless node.location.start_line - 1 <= last && node.location.end_line - 1 >= first
          next unless node.receiver.nil? || node.receiver.is_a?(Prism::SelfNode)
          next if node.receiver.nil? && node.name == :initialize
          next if annotated_inline?(node, comments)

          found << node
        end
        found
      end

      def each_def(node, &)
        yield node if node.is_a?(Prism::DefNode)
        node.compact_child_nodes.each { |child| each_def(child, &) }
      end

      def annotated_inline?(node, comments)
        line = node.location.start_line
        return true if comments[line]&.match?(INLINE_ANNOTATION)

        line -= 1
        while (text = comments[line])
          return true if text.match?(INLINE_ANNOTATION)

          line -= 1
        end
        false
      end

      # One generator run over the file, as `rigor sig-gen --write <file>` runs it, with the warm discovery tables in
      # place of a project walk. Memoised on the context's generation and the file's bytes.
      def generator_run(configuration, path, bytes)
        key = [@project_context.generation, configuration.object_id, path, Digest::SHA256.digest(bytes)]
        cached = @memo.delete(key)
        @memo[key] = cached || build_run(configuration, path)
        @memo.shift while @memo.size > MEMO_SIZE
        @memo[key]
      end

      def build_run(configuration, path)
        generator = SigGen::Generator.new(
          configuration: configuration, paths: [path], target_writer: writer(configuration),
          environment: ProjectEnvironment.build(configuration: configuration, source_files: [path]),
          project_tables: @project_context.project_tables_for(path)
        )
        Run.new(generator: generator, candidates: generator.run)
      end

      def writer(configuration)
        layout_index = SigGen::LayoutIndex.new(signature_paths: configuration.signature_paths)
        path_mapper = SigGen::PathMapper.new(configuration: configuration, layout_index: layout_index)
        SigGen::Writer.new(path_mapper: path_mapper, dry_run: true)
      end

      def action_for(def_node, run, path, configuration, client)
        candidate = candidate_for(def_node, run, path)
        return nil if candidate.nil?

        result = merge(candidate, run, configuration)
        return nil if result.nil?

        edit = workspace_edit(result, candidate, client)
        edit && { title: title(candidate, result.target_path), kind: KIND, edit: edit }
      end

      # The generator's candidate for this `def`, when it is a method nothing declares and the line sig-gen writes is
      # the inferred one alone.
      def candidate_for(def_node, run, path)
        slot = run.generator.definition_slots.dig(path, def_node.location.start_offset)
        return nil if slot.nil?

        class_name, kind, name = slot
        run.candidates.find do |candidate|
          candidate.class_name == class_name && candidate.kind == kind && candidate.method_name == name &&
            candidate.classification == SigGen::Classification::NEW_METHOD &&
            candidate.declared_annotations.empty? && candidate.annotations.empty?
        end
      end

      # The writer's dry-run merge of this one candidate into its target: the file it would create, or the file it
      # would update with only this method added. Nil when it would refuse the target, leave it unchanged, or change
      # anything else in it.
      def merge(candidate, run, configuration)
        candidate = with_own_shells(candidate)
        results = writer(configuration).write_all([candidate],
                                                  header_spelling: run.generator.method(:generic_header_spelling))
        result = results.find { |row| row.applied.any? { |applied| applied.equal?(candidate) } }
        return nil if result.nil? || !%i[created updated].include?(result.action)
        return nil unless result.replaced.empty? && result.repaired_headers.empty?

        result
      end

      # Every candidate of a file carries all the file's class shells (an empty `class Point < ::Struct[untyped]` for a
      # layout, a core subclass, a withheld base), so `--write` declares them wherever one of its methods lands. Writing
      # one method declares only the shells it needs: its class's ancestors, so its header resolves, and the classes
      # its line names, so its types do. Any other would declare a class the user did not ask about, and a declared
      # class with no members reads less precisely than an undeclared one.
      def with_own_shells(candidate)
        shells = candidate.class_shells
        return candidate if shells.empty?

        needed = ancestors(candidate) << candidate.class_name
        kept = shells.select { |shell| needed.include?(shell) || names?(candidate.rbs, shell) }
        kept.size == shells.size ? candidate : candidate.with_class_shells(kept)
      end

      def ancestors(candidate)
        superclasses = candidate.class_superclasses.transform_values do |token|
          token.sub(/\[.*\]\z/, "").delete_prefix("::")
        end
        found = []
        current = candidate.class_name
        while (parent = superclasses[current]) && !found.include?(parent)
          found << parent
          current = parent
        end
        found
      end

      def names?(line, class_name)
        line.to_s.match?(/(?<![\w:])#{Regexp.escape(class_name.split('::').last)}(?!\w)/)
      end

      def workspace_edit(result, candidate, client)
        target = result.target_path.expand_path.to_s
        uri = Uri.from_path(target)
        changes = result.action == :created ? create_changes(result, uri, client) : update_changes(result, target, uri)
        return nil if changes.nil?

        {
          documentChanges: changes,
          changeAnnotations: {
            ANNOTATION_ID => {
              label: "Write the inferred signature",
              needsConfirmation: true,
              description: candidate.rbs
            }
          }
        }
      end

      def create_changes(result, uri, client)
        return nil unless client.create_files && !open_buffer(result.target_path.expand_path.to_s)

        [
          { kind: "create", uri: uri, options: { overwrite: false, ignoreIfExists: false },
            annotationId: ANNOTATION_ID },
          { textDocument: { uri: uri, version: nil },
            edits: [annotated_edit({ line: 0, character: 0 }, result.content)] }
        ]
      end

      # The existing file as the client holds it must be the file the merge read; the edit is the merge's one insertion.
      def update_changes(result, target, uri)
        current = File.binread(target)
        buffer = open_buffer(target)
        return nil if buffer && buffer.bytes.b != current

        offset, inserted = insertion(current, result.content.b)
        return nil if offset.nil?

        inserted = inserted.gsub(/(?<!\r)\n/n, "\r\n") if crlf?(current)
        [{ textDocument: { uri: buffer ? buffer.uri : uri, version: buffer&.version },
           edits: [annotated_edit(position(current, offset), inserted.force_encoding(Encoding::UTF_8))] }]
      rescue SystemCallError
        nil
      end

      def open_buffer(target)
        @buffer_table.uris.each do |uri|
          path = Uri.to_path(uri)
          next if path.nil? || File.expand_path(path) != target

          return @buffer_table[uri]
        end
        nil
      end

      # `[byte offset, inserted bytes]` when `updated` is `current` with one run of bytes inserted, moved back to the
      # start of its line, else nil. Both are binary strings.
      def insertion(current, updated)
        return nil unless updated.bytesize > current.bytesize

        prefix = common_prefix(current, updated)
        suffix = common_suffix(current, updated, current.bytesize - prefix)
        return nil unless prefix + suffix == current.bytesize

        start = prefix.zero? ? 0 : (current.rindex("\n", prefix - 1) || -1) + 1
        [start, updated.byteslice(start, updated.bytesize - current.bytesize)]
      end

      def common_prefix(one, other)
        limit = [one.bytesize, other.bytesize].min
        index = 0
        index += 1 while index < limit && one.getbyte(index) == other.getbyte(index)
        index
      end

      def common_suffix(one, other, limit)
        index = 0
        index += 1 while index < limit && one.getbyte(-1 - index) == other.getbyte(-1 - index)
        index
      end

      def crlf?(bytes)
        first = bytes.index("\n")
        !first.nil? && first.positive? && bytes.getbyte(first - 1) == 0x0d
      end

      # The LSP position of byte `offset` in `bytes`: 0-based line, UTF-16 code units into it.
      def position(bytes, offset)
        before = bytes.byteslice(0, offset)
        line_start = (before.rindex("\n") || -1) + 1
        column = before.byteslice(line_start, offset - line_start).force_encoding(Encoding::UTF_8)
        { line: before.count("\n"), character: column.encode(Encoding::UTF_16LE).bytesize / 2 }
      end

      def annotated_edit(at, text)
        { range: { start: at, end: at }, newText: text, annotationId: ANNOTATION_ID }
      end

      def title(candidate, target)
        separator = candidate.kind == :singleton ? "." : "#"
        "Write the inferred signature of #{candidate.class_name}#{separator}#{candidate.method_name} " \
          "to #{relative(target)}"
      end

      def relative(target)
        target.expand_path.relative_path_from(Pathname(Dir.pwd).expand_path).to_s
      rescue ArgumentError
        target.to_s
      end
    end
  end
end
