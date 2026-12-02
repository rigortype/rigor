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
      # - `ParseResult#encoding`, the encoding the parser settled on. It follows an encoding comment in any spelling,
      #   the Vim one (`# vim: set fileencoding=…`) included, which `magic_comments` does not list.
      # - For a source that starts with a byte-order mark, the text of each comment that starts on line 1 or 2, the
      #   only lines an encoding comment is honoured on. Behind the mark Prism reports UTF-8 whatever the comment
      #   says while the literals take the comment's encoding, so the encoding above does not tell two such files
      #   apart.
      # - The source up to the end of the last magic comment whose key is in {KEYS}. A prefix rather than the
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

        # The last line an encoding magic comment is honoured on.
        ENCODING_COMMENT_LAST_LINE = 2

        module_function

        # @param parsed [Prism::ParseResult]
        # @return [String] a hex digest; equal for two parses whose parse context is the same.
        def of(parsed)
          source = parsed.source.source
          digest = Digest::SHA256.new
          digest << parsed.encoding.name << "\x00"
          add_leading_comments(digest, parsed.comments) if byte_order_mark?(source)
          digest << "\x00"
          prefix_end = listed_prefix_end(parsed.magic_comments)
          digest << source.byteslice(0, prefix_end) if prefix_end.positive?
          digest.hexdigest
        end

        def byte_order_mark?(source)
          source.getbyte(0) == 0xEF && source.getbyte(1) == 0xBB && source.getbyte(2) == 0xBF
        end

        def add_leading_comments(digest, comments)
          comments.each do |comment|
            location = comment.location
            digest << location.slice << "\x00" if location.start_line <= ENCODING_COMMENT_LAST_LINE
          end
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
            next unless listed?(magic.key)

            offset = magic.value_loc.end_offset
            finish = offset if offset > finish
          end
          finish
        end

        def listed?(key)
          KEYS.include?(key.downcase.tr("-", "_"))
        end
      end
    end
  end
end
