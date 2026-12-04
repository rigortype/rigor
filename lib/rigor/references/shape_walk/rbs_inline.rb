# frozen_string_literal: true

module Rigor
  module References
    class ShapeWalk
      # Which comments of a file are rbs-inline declarations (ADR-93, ADR-94). Rigor reads them as signatures, so a
      # word in one is a declaration of the name, not prose: `#: () -> Integer`, `# @rbs name: String`,
      # `# @rbs return: Integer`, and a `# @rbs!` line with the more-indented comment lines that follow it.
      module RbsInline
        # `#:` with nothing between the hash and the colon.
        METHOD_TYPE = /\A#:/n
        # `# @rbs`, `# @rbs!` and `# @rbs name: T`, after any run of spaces.
        ANNOTATION = /\A#\s*@rbs\b/n
        # The `@rbs!` line that opens an embedded block, and the indent of its `@rbs!`.
        BLOCK_OPENER = /\A#(\s*)@rbs!/n

        module_function

        # The start offsets of the declaration comments among `comments` (Prism comments of `source`, in order).
        def declaration_offsets(source, comments)
          offsets = {}
          block = nil # [indent of `@rbs!`, line of the last comment in the block]
          comments.each do |comment|
            location = comment.location
            text = source.byteslice(location.start_offset, location.length)
            line = location.start_line
            block = nil unless block && line == block[1] + 1 && indent(text) > block[0]
            next unless block || METHOD_TYPE.match?(text) || ANNOTATION.match?(text)

            offsets[location.start_offset] = true
            opener = BLOCK_OPENER.match(text)
            block = opener ? [opener[1].to_s.bytesize, line] : block && [block[0], line]
          end
          offsets
        end

        # Spaces and tabs between the `#` and the comment's first other byte.
        def indent(text) = text[1..].to_s[/\A[ \t]*/n].to_s.bytesize
      end
    end
  end
end
