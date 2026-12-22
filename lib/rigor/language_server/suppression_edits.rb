# frozen_string_literal: true

require "prism"
require_relative "../analysis/parse_error_filter"

require_relative "../analysis/check_rules"
require_relative "line_index"

module Rigor
  module LanguageServer
    # Issue #2728 — the text edits behind the "suppress on this line" and "suppress in this file" code actions,
    # computed on one buffer's text. Each edit writes a marker `Analysis::CheckRules::Suppression` honours, and only
    # where adding a comment cannot change what the program does. The contract, including the exact text inserted, is
    # `docs/internal-spec/language-server.md` § "Code actions".
    #
    # Lines and columns are 0-based LSP positions; `character` counts UTF-16 code units. Every offset below is a byte
    # offset into the buffer, as Prism reports them.
    class SuppressionEdits
      LINE_MARKER = "# rigor:disable"
      FILE_MARKER = "# rigor:disable-file"

      # The tokens a line may end on for a comment appended there to be read as a comment: the newline Prism ends a
      # statement with, or the one it skips inside an open expression (after `foo(a,`). A newline inside a string,
      # heredoc body, `%w` list or `=begin` block, and a `\`-continued line, end on no such token.
      LINE_END_TOKENS = %i[NEWLINE IGNORED_NEWLINE].freeze

      # @param source — the buffer's text.
      # @param version — the Ruby version Prism parses for (the project's `target_ruby`); nil for Prism's default.
      def initialize(source, version: nil)
        @source = source.b
        @version = version
        options = version ? { version: version } : {}
        @result = Prism.parse_lex(source, **options)
        @line_starts = compute_line_starts
        @line_index = LineIndex.new(@source)
        # A client that keeps a UTF-8 BOM holds it as U+FEFF at the start of its text, and the BOM must stay first.
        @bom = @source.start_with?(LineIndex::UTF8_BOM) ? LineIndex::UTF8_BOM.bytesize : 0
      end

      # @param line — the 0-based line the diagnostic is reported on.
      # @return the LSP `TextEdit` that suppresses `rule` on `line`, or nil when none may be offered there: the buffer
      #   has a syntax error; the line is inside a literal or a heredoc body, ends inside one, is `\`-continued, or
      #   lies at or after `__END__`; it carries a comment that is not a `# rigor:disable` marker; or its marker
      #   already lists `rule`.
      def line_edit(line:, rule:)
        return nil unless usable?(rule) && line.between?(0, @line_starts.size - 1)
        return nil if after_end_marker?(line)

        comment = comment_on(line)
        return extend_marker(comment, :line, rule) if comment

        append_marker(line, rule)
      end

      # @return the LSP `TextEdit` that suppresses `rule` in the whole file, or nil when the buffer has a syntax error
      #   or its `# rigor:disable-file` marker already lists `rule`.
      def file_edit(rule:)
        return nil unless usable?(rule)

        existing = @result.comments.find do |comment|
          comment.is_a?(Prism::InlineComment) && Analysis::CheckRules::Suppression.match_marker(comment)&.first == :file
        end
        return extend_marker(existing, :file, rule) if existing

        insert_file_marker(rule)
      end

      private

      def usable?(rule)
        Analysis::ParseErrorFilter.clean?(@result, @version) && rule.is_a?(String) && rule.match?(/\A[\w.-]+\z/)
      end

      def after_end_marker?(line)
        data = @result.data_loc
        !data.nil? && line + 1 >= data.start_line
      end

      # The comment on `line`, if any. A `=begin` block covering it counts, so its lines are declined.
      def comment_on(line)
        lineno = line + 1
        @result.comments.find do |comment|
          loc = comment.location
          next true if loc.start_line == lineno

          comment.is_a?(Prism::EmbDocComment) && (loc.start_line..loc.end_line).cover?(lineno)
        end
      end

      # Adds `rule` to the rule list of the marker `comment` already is, after its last token: `, rule` when the list
      # is comma-separated, ` rule` otherwise. Declines a comment that is not a marker of `kind`, one whose text is not
      # valid in its encoding (its offsets could not be trusted), and one that already lists `rule`.
      def extend_marker(comment, kind, rule)
        return nil unless comment.is_a?(Prism::InlineComment) && comment.location.slice.valid_encoding?

        found, match = Analysis::CheckRules::Suppression.match_marker(comment)
        return nil unless found == kind

        rules = match[:rules]
        return nil if Analysis::CheckRules::Suppression.marker_tokens(rules).include?(rule)

        rules_start = match.byteoffset(:rules).first
        offset = comment.location.start_offset + rules_start + rules.rstrip.bytesize
        separator = rules.include?(",") ? ", " : " "
        text_edit(offset, "#{separator}#{rule}")
      end

      # Appends `  # rigor:disable rule` at the end of a line that carries no comment, when the line ends on a newline
      # Prism reads as one (or is the buffer's last line, with no newline after it).
      def append_marker(line, rule)
        offset = line_end(line)
        return nil unless offset == @source.bytesize || line_end_token?(offset)
        return nil if offset == @line_starts[line] # an empty line has nothing to suppress

        before = @source.byteslice(offset - 1, 1)
        prefix = [" ", "\t"].include?(before) ? "" : "  "
        text_edit(offset, "#{prefix}#{LINE_MARKER} #{rule}")
      end

      # A new `# rigor:disable-file rule` line, after the shebang and the magic comments that open the file, so an
      # encoding comment stays where Ruby reads it.
      def insert_file_marker(rule)
        line = leading_header_lines
        marker = "#{FILE_MARKER} #{rule}"
        if line < @line_starts.size
          # On line 0 the marker goes after a BOM, at (0, 1) in UTF-16, so the BOM stays first.
          text_edit(line_start(line), "#{marker}#{eol}")
        else
          # The header is the whole file and its last line has no newline: the marker goes on a new last line.
          text_edit(@source.bytesize, "#{eol}#{marker}")
        end
      end

      # How many lines, from the top, are the shebang and then magic comments (`# frozen_string_literal: true`,
      # `# encoding: …`, `# -*- coding: … -*-`, `# typed: …`), one per whole-comment line.
      def leading_header_lines
        magic_lines = @result.magic_comments.to_set { |magic| magic.key_loc.start_line }
        line = 0
        line += 1 if line_text(0).start_with?("#!")
        line += 1 while line < @line_starts.size && magic_lines.include?(line + 1) && whole_comment_line?(line)
        line
      end

      def whole_comment_line?(line) = line_text(line).lstrip.start_with?("#")

      def line_end_token?(offset)
        @line_end_offsets ||= @result.value.last.filter_map do |token, _state|
          token.location.start_offset if LINE_END_TOKENS.include?(token.type)
        end.to_set
        @line_end_offsets.include?(offset)
      end

      def compute_line_starts
        starts = [0]
        @source.each_byte.with_index { |byte, index| starts << (index + 1) if byte == 0x0a }
        # A buffer ending in a newline has an empty last line after it; it is a line the file marker may go on.
        starts
      end

      # The byte offset where `line`'s text ends: before its `\n` or `\r\n`, or at the end of the buffer.
      def line_end(line)
        next_start = @line_starts[line + 1]
        return @source.bytesize if next_start.nil?

        stop = next_start - 1
        stop -= 1 if stop > @line_starts[line] && @source.getbyte(stop - 1) == 0x0d
        stop
      end

      # The byte offset where `line`'s text starts: after a leading BOM on line 0.
      def line_start(line) = line.zero? ? @bom : @line_starts[line]

      def line_text(line)
        @source.byteslice(line_start(line), line_end(line) - line_start(line)) || ""
      end

      def eol
        first = @source.index("\n")
        first&.positive? && @source.getbyte(first - 1) == 0x0d ? "\r\n" : "\n"
      end

      def text_edit(offset, new_text)
        position = @line_index.position(offset)
        { range: { start: position, end: position }, newText: new_text }
      end

      def point(line, character)
        position = { line: line, character: character }
        { start: position, end: position }
      end
    end
  end
end
