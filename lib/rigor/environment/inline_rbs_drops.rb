# frozen_string_literal: true

require "rbs"

module Rigor
  class Environment
    # Issue #3811 — the inline-RBS (virtual) buffers the loader dropped, and why. A synthesizer's text that does not
    # parse is skipped whole, and so is one that declares a name another signature source already declares (the
    # explicit `.rbs` wins); the rest of the environment loads either way (ADR-5). Before this module the skip was
    # silent: every annotation in the file vanished with no diagnostic saying so.
    #
    # Derived from the loader's INPUTS (the virtual buffers) and the BUILT environment, never recorded during the
    # build, so a cache HIT — where no build runs — reports the same drops. The same reasoning as
    # {RbsLoader#virtual_rbs_collision_quarantined}, which is now a view of {#derive}.
    module InlineRbsDrops
      # Why a buffer was dropped: its text does not parse (`detail` is the RBS error's first line), or it parses but
      # is absent from the built environment (`detail` is nil; a collision with another source).
      UNPARSEABLE = :unparseable
      COLLISION = :collision

      module_function

      # @param built — the built RBS::Environment, or nil when the build failed as a whole. Without it only the
      #   unparseable drops are knowable: a collision needs the env to be absent from.
      # @param virtual_rbs — `[[name, content], ...]`, the loader's virtual buffers.
      # @return `[[name, reason, detail], ...]` sorted by name, empty when nothing was dropped.
      def derive(built, virtual_rbs)
        present = built&.buffers&.to_set(&:name)
        virtual_rbs.sort_by(&:first).filter_map do |name, content|
          next if content.nil? || content.empty? || present&.include?(name)

          detail = parse_failure(content)
          if detail
            [name, UNPARSEABLE, detail]
          elsif present
            [name, COLLISION, nil]
          end
        end.freeze
      end

      # The first line of the RBS error `content` raises, or nil when it parses. Invalid UTF-8 is refused before the
      # parser sees it: on some rbs releases the lexer can hang on it, and the rescue below cannot catch a hang.
      def parse_failure(content)
        return "the text is not valid UTF-8" unless content.valid_encoding?

        ::RBS::Parser.parse_signature(::RBS::Buffer.new(name: "(rigor: inline check)", content: content))
        nil
      rescue ::RBS::BaseError => e
        e.message.to_s.lines.first.to_s.strip
      end

      # The virtual buffer's source file, from its `virtual:<plugin-id>:<path>` name.
      def source_path(name)
        name.to_s.split(":", 3).last
      end

      # One line per dropped file, for the stderr banner and the diagnostic. `limit` bounds the list.
      def describe(dropped, limit:)
        listed = dropped.first(limit).map { |name, reason, detail| "    - #{line_for(name, reason, detail)}" }
        listed << "    … and #{dropped.size - limit} more" if dropped.size > limit
        listed.join("\n")
      end

      def line_for(name, reason, detail)
        path = source_path(name)
        if reason == UNPARSEABLE
          "#{path}: the RBS rendered from its annotations does not parse: #{detail}"
        else
          "#{path}: declares a name another signature source already declares"
        end
      end
    end
  end
end
