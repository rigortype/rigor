# frozen_string_literal: true

require "digest"

module Rigor
  module Inference
    module ScopeIndexer
      # ADR-134 slice F3, issue #3537 — the part of a file's parse that no `def` slice and no declaration holds: what
      # its magic comments make of the code below them. `# encoding: binary` in place of `# encoding: utf-8` leaves
      # every def's bytes and line alone and changes the encoding of each string literal in them, so a comparable
      # built from the slice alone calls the two files' defs equal.
      #
      # {.of} is one digest per parse. It enters every def fingerprint ({.def_fingerprint}) and the file's
      # {DeclarationSignature}, so an edit that moves it changes each `[path, symbol]` pair of the file and makes the
      # file declaration-unstable.
      #
      # What it reads is what Prism reports for the parse, never a second scan of the text for magic comments:
      #
      # - `ParseResult#encoding`, the encoding the parser settled on. It follows an honoured encoding comment in any
      #   spelling, the Vim one (`# vim: set fileencoding=…`) included, which `magic_comments` does not list.
      # - For a source that starts with a byte-order mark, the source through the end of line 2. A quirk of Prism
      #   before 2.2.0 makes this necessary: behind the mark `ParseResult#encoding` is UTF-8 whatever an encoding
      #   comment says, while the string literals still take the comment's encoding, so the encoding above does not
      #   tell two such files apart. An encoding comment is honoured only on line 1 with nothing but whitespace ahead
      #   of it, or on line 2 under a shebang, and in spellings `magic_comments` does not list
      #   (`# foo coding: binary bar`); the bytes of the two lines hold the text, the line and what precedes it, where
      #   the comments' text alone does not.
      # - The source up to the end of the last listed magic comment ({.listed?}). A prefix rather than the
      #   `[key, value]` pairs because whether a comment is honoured depends on what precedes it
      #   (`frozen_string_literal` only before the first token, `shareable_constant_value` only alone on its line and
      #   for the constant writes below it), and the prefix holds all of that. In a file whose magic comments are its
      #   leading lines the prefix is those lines; a listed comment further down makes every edit above it move the
      #   context, which re-checks the file's dependents and is never a wrong answer.
      #
      # `warn_indent` is left out: it adds a parse warning to the file itself, which is re-analysed whenever its bytes
      # change, and nothing another file reads.
      module ParseContext
        # The magic-comment keys that change how Prism parses the code below them or how Rigor types the file, in
        # the spelling {.listed?} normalises to (Ruby reads keys case-insensitively and takes `-` for `_`).
        # `rbs_inline` is the RBS::Inline switch the `rigor-rbs-inline` plugin reads.
        KEYS = %w[encoding coding frozen_string_literal shareable_constant_value rbs_inline].freeze

        # The keys of {KEYS} that are honoured on the first two lines only. Further down such a comment is prose (a
        # doc comment's `#   encoding: utf-8`), and counting it would make every edit above it move the context.
        ENCODING_KEYS = %w[encoding coding].freeze

        # The last line an encoding magic comment is honoured on.
        ENCODING_COMMENT_LAST_LINE = 2

        module_function

        # The context of one parse (a `Prism::ParseResult`): a hex digest, equal for two parses whose parse context
        # is the same.
        def of(parsed)
          source = parsed.source
          bytes = source.source
          prefix_end = listed_prefix_end(parsed.magic_comments)
          prefix_end = [prefix_end, leading_lines_end(source)].max if byte_order_mark?(bytes)
          digest = Digest::SHA256.new
          digest << parsed.encoding.name << "\x00"
          digest << bytes.byteslice(0, prefix_end) if prefix_end.positive?
          digest.hexdigest
        end

        def byte_order_mark?(bytes)
          bytes.getbyte(0) == 0xEF && bytes.getbyte(1) == 0xBB && bytes.getbyte(2) == 0xBF
        end

        # Byte offset just past line {ENCODING_COMMENT_LAST_LINE}: the start of the line after it, or the end of a
        # shorter source.
        def leading_lines_end(source)
          source.offsets[ENCODING_COMMENT_LAST_LINE] || source.source.bytesize
        end

        # The fingerprint a def slot compares: the def's source slice under its file's parse `context` ({.of}; nil
        # for a path no parse recorded one for, which is one more context value).
        def def_fingerprint(node, context)
          Digest::SHA256.hexdigest("#{context}\x00#{node.location.slice}")
        end

        # Byte offset just past the last listed magic comment, 0 when the parse has none.
        def listed_prefix_end(magic_comments)
          finish = 0
          magic_comments.each do |magic|
            next unless listed?(magic.key, magic.key_loc.start_line)

            offset = magic.value_loc.end_offset
            finish = offset if offset > finish
          end
          finish
        end

        # Whether a magic comment with `key`, starting on `line`, counts toward the prefix: a key of {KEYS}, and for
        # an encoding key only on the lines one is honoured on (`ParseResult#encoding` already tells an honoured
        # one's value apart).
        def listed?(key, line)
          normalised = key.downcase.tr("-", "_")
          return false unless KEYS.include?(normalised)

          line <= ENCODING_COMMENT_LAST_LINE || !ENCODING_KEYS.include?(normalised)
        end
      end
    end
  end
end
