# frozen_string_literal: true

require "prism"
require_relative "../analysis/parse_error_filter"

require_relative "shape_walk/rbs_inline"
require_relative "shape_walk/tables"

module Rigor
  module References
    # ADR-136 WD1 tier 1: one Prism walk over one Ruby file, naming the syntactic shape of each place the file spells
    # a name, and the verdict where syntax alone decides it.
    #
    # The walk claims byte ranges; it does not count. {OccurrenceScan} sets its claims against {BoundaryScan}'s
    # independent matches, so a spelling no arm claims becomes a `mention.unclassified` row instead of disappearing
    # (WD6 byte coverage). Each arm is one entry of {Tables::ARMS}; the node-kind closure spec fails on a Prism node
    # kind with a name-bearing field that is in neither {Tables::ARMS} nor {Tables::IRRELEVANT}.
    #
    # Verdicts at this tier:
    # - nil: a definition or call of the name (`def`, a call, an attribute or compound write, a call target, a `super`
    #   row). Tier 2 (R3) types it; the walk does not.
    # - `:other_name`: a spelling of another name that shares the stem: a local, parameter, instance, class or global
    #   variable, a constant, or a method name with a different `?`/`!`/`=` suffix.
    # - `:inert`: syntax (a keyword, a delimiter, a heredoc tag), a prose word in a string, regexp or command
    #   string, and a comment word with no code shape.
    # - `:unresolved` with a WD4 reason: a symbol, label or `&:` operand, a string naming the name or holding it in a
    #   code shape, a word of a string handed to a string evaluator, a code-shaped comment word, a word after
    #   `__END__`, and every match of a file Prism could not parse.
    class ShapeWalk
      # One claim: the byte range of the spelling (the whole token, sigil and suffix included), its shape, its
      # tier-1 verdict and, for an unresolved claim, the reason code.
      Claim = Data.define(:range, :shape, :verdict, :reason)

      # Words as the walk reads them inside a literal or a comment. Deliberately its own expression, not
      # {BoundaryScan}'s: WD6 needs two readings that share no code.
      WORD = /[[:alnum:]_\x80-\xff]+/n

      # The claims, each once. Two nodes can share one syntax token (a `def` with a `rescue` and the implicit
      # `begin` inside it both hold the `end`); the same claim twice is one claim, and two different claims on one
      # token are kept apart for {OccurrenceScan} to read as unclassified.
      def claims = @claims.uniq

      # @param source — the file's bytes.
      # @param name — the method name the ledger is about, a Symbol or a String.
      # @param stem — its stem, as {BoundaryScan.stem} gives it.
      # @param arms — the arm table; the mutant-arm spec passes one with an arm removed.
      def initialize(source, name:, stem:, ruby_version: nil, arms: Tables::ARMS)
        @source = source.b
        @name = name.to_sym
        @stem = stem.b
        @arms = arms
        @claims = []
        @defs = []
        parse(ruby_version)
      end

      # True when Prism reported a syntax error; every match of the file is then `mention.unparsed`.
      def unparsed? = @unparsed

      # The `super` keywords inside a `def` of the name: calls of the name that spell no bytes of it (WD3). Their
      # ranges cover the keyword, so they never cover a match.
      attr_reader :super_claims

      private

      def parse(ruby_version)
        options = ruby_version ? { version: ruby_version } : {}
        result = Prism.parse(@source, **options)
        @super_claims = []
        @unparsed = !Analysis::ParseErrorFilter.clean?(result, ruby_version)
        return if @unparsed

        @rbs_comments = RbsInline.declaration_offsets(@source, result.comments)
        visit(result.value, nil, false)
        result.comments.each { |comment| send(@arms[:comment], comment.location) } if @arms.key?(:comment)
        send(@arms[:data], result.data_loc) if result.data_loc && @arms.key?(:data)
      end

      def visit(node, parent, code)
        arm = @arms[node.class]
        skip = arm ? send(arm, node, parent, code) : nil
        claim_syntax(node, arm)
        @defs.push(node.name) if node.is_a?(Prism::DefNode)
        child_code = code_context(node, code)
        node.compact_child_nodes.each do |child|
          next if skip&.any? { |skipped| skipped.equal?(child) }

          visit(child, node, child_code&.any? { |coded| coded.equal?(child) } || false)
        end
      ensure
        @defs.pop if node.is_a?(Prism::DefNode)
      end

      # The children of a string-evaluator call that are its code arguments, or of an interpolation inside one.
      def code_context(node, code)
        case node
        when Prism::CallNode
          [node.arguments].compact if Tables.code_consumer?(node)
        when Prism::ArgumentsNode, Prism::InterpolatedStringNode, Prism::InterpolatedXStringNode
          node.compact_child_nodes if code
        end
      end

      # Every location field of the node other than the content fields an arm reads is syntax: a keyword, an
      # operator, a delimiter, a heredoc tag. A word in one is inert.
      def claim_syntax(node, arm)
        Tables.syntax_location_fields(node.class).each do |field|
          location = node.public_send(field)
          claim_words(location, :syntax, :inert, nil) if location
        end
        claim_words(node.location, :syntax, :inert, nil) if arm == :keyword_arm
      end

      # --- Arms. Each returns the children the walk must not visit, or nil. -------------------------------------

      def keyword_arm(_node, _parent, _code) = nil

      def call_arm(node, _parent, _code)
        shape = node.attribute_write? ? :attr_write : :call
        claim_name(node.message_loc, shape, [node.name])
        nil
      end

      def compound_call_arm(node, _parent, _code)
        claim_name(node.message_loc, :compound_write, [node.read_name, node.write_name])
        nil
      end

      def call_target_arm(node, _parent, _code)
        claim_name(node.message_loc, :call_target, [node.name])
        nil
      end

      def def_arm(node, _parent, _code)
        claim_name(node.name_loc, :def, [node.name])
        nil
      end

      # `super` and zsuper spell no name; the enclosing `def`'s is implied (WD6 name-implicit closure). One inside a
      # block inside the `def` is kept as well: inside `define_method` it calls another name, and a row the walk
      # over-reports is resolved by tier 2, where a missing one is a silent miss.
      def super_arm(node, _parent, _code)
        return nil unless @defs.last == @name

        keyword = node.is_a?(Prism::SuperNode) ? node.keyword_loc : node.location
        start = keyword.start_offset
        @super_claims << Claim.new(range: start...(start + 5), shape: :super, verdict: nil, reason: nil)
        nil
      end

      def variable_arm(node, _parent, _code)
        location = node.respond_to?(:name_loc) ? node.name_loc : node.location
        return nil unless location

        claim_other_name(location, Tables::VARIABLE_SHAPES.fetch(node.class))
        nil
      end

      def string_arm(node, parent, code)
        location = node.content_loc
        return nil unless location

        if code
          claim_words(location, :string_eval, :unresolved, "mention.string-eval")
        elsif parent.is_a?(Prism::InterpolatedSymbolNode)
          claim_words(location, :symbol, :unresolved, "pattern.constructs-name")
        else
          claim_string(location)
        end
        nil
      end

      def prose_arm(node, _parent, _code)
        claim_words(node.content_loc, Tables::PROSE_SHAPES.fetch(node.class), :inert, nil)
        nil
      end

      def symbol_arm(node, parent, _code)
        location = node.value_loc
        return nil unless location

        shape =
          if parent.is_a?(Prism::BlockArgumentNode) then :to_proc
          elsif parent.is_a?(Prism::AssocNode) && parent.value.is_a?(Prism::ImplicitNode) then :shorthand
          elsif node.closing_loc&.slice == ":" then :label
          else
            :symbol
          end
        reason = shape == :to_proc ? "mention.to-proc" : "mention.symbol"
        claim_whole_or_words(location, shape, reason)
        nil
      end

      # `{x:}` and `f(x:)`: the key symbol spells the bytes, and the implicit value node reads them again. The key's
      # claim (`:shorthand`) is the one row; the value is not visited.
      def implicit_arm(node, _parent, _code) = [node.value]

      # --- Claims ------------------------------------------------------------------------------------------------

      def claim_name(location, shape, spelled)
        return unless location

        word_at(location) do |range, word|
          verdict = spelled.include?(@name) ? nil : :other_name
          @claims << Claim.new(range: range, shape: shape, verdict: verdict, reason: nil) if word == @stem
        end
      end

      def claim_other_name(location, shape)
        word_at(location) do |range, word|
          @claims << Claim.new(range: range, shape: shape, verdict: :other_name, reason: nil) if word == @stem
        end
      end

      # The token at `location`: its leading sigils and trailing suffix are part of the claimed range, and the
      # identifier between them is compared with the stem.
      def word_at(location)
        text = @source.byteslice(location.start_offset, location.length)
        return unless text.include?(@stem)

        core = text.sub(/\A(?:@@|@|\$-?)/n, "").sub(/[?!=:]\z/n, "")
        yield location.start_offset...location.end_offset, core
      end

      # A string literal: its whole value naming the name, or a word in it after `.`, `#` or `:`, is
      # `mention.string`; a whole value naming a sibling (`"foo?"` for `foo`) is another name; any other word is prose.
      def claim_string(location)
        whole = whole_value(location)
        return claim_whole(location, :string, "mention.string", whole) if whole

        each_word(location) do |range, before, _after|
          @claims << if ".#:".include?(before)
                       Claim.new(range: range, shape: :string, verdict: :unresolved, reason: "mention.string")
                     else
                       Claim.new(range: range, shape: :string_word, verdict: :inert, reason: nil)
                     end
        end
      end

      def claim_whole_or_words(location, shape, reason)
        whole = whole_value(location)
        return claim_whole(location, shape, reason, whole) if whole

        claim_words(location, shape, :unresolved, reason)
      end

      def claim_whole(location, shape, reason, whole)
        range = location.start_offset...location.end_offset
        @claims << if whole == @name.to_s.b
                     Claim.new(range: range, shape: shape, verdict: :unresolved, reason: reason)
                   else
                     Claim.new(range: range, shape: shape, verdict: :other_name, reason: nil)
                   end
      end

      # The literal's bytes when they are the stem with at most one suffix, else nil.
      def whole_value(location)
        text = @source.byteslice(location.start_offset, location.length)
        if text == @stem || (text.bytesize == @stem.bytesize + 1 && text.start_with?(@stem) && "?!=".include?(text[-1]))
          text
        end
      end

      # Text after `__END__` is read by `DATA`, so nothing proves it is not code.
      def claim_data_arm(location)
        claim_words(location, :data, :unresolved, "mention.unparsed")
      end

      # An rbs-inline declaration comment is a signature Rigor reads: its words are `:rbs_comment` rows for tier 2,
      # as a `.rbs` file's are. In any other comment, a word after `.` or `#`, or before `(`, is code-shaped.
      def claim_comment_arm(location)
        return claim_words(location, :rbs_comment, nil, nil) if @rbs_comments.key?(location.start_offset)

        each_word(location) do |range, before, after|
          code = before == "." || after == "(" || (before == "#" && !leading_hash?(location, range.begin))
          @claims << if code
                       Claim.new(range: range, shape: :comment, verdict: :unresolved, reason: "mention.comment-code")
                     else
                       Claim.new(range: range, shape: :comment, verdict: :inert, reason: nil)
                     end
        end
      end

      # The `#` that opens a comment, or a run of them (`## foo`), is not a code shape.
      def leading_hash?(location, offset)
        @source.byteslice(location.start_offset, offset - location.start_offset).match?(/\A#+\z/n)
      end

      def claim_words(location, shape, verdict, reason)
        each_word(location) do |range, _before, _after|
          @claims << Claim.new(range: range, shape: shape, verdict: verdict, reason: reason)
        end
      end

      # Yields each word of the span equal to the stem, with the bytes just before and after it (empty at an edge of
      # the file).
      def each_word(location)
        start = location.start_offset
        text = @source.byteslice(start, location.length)
        return unless text.include?(@stem)

        text.scan(WORD) do
          match = Regexp.last_match
          next unless match[0] == @stem

          from = start + match.begin(0)
          to = from + @stem.bytesize
          yield from...to, (from.zero? ? "" : @source.byteslice(from - 1, 1)), @source.byteslice(to, 1).to_s
        end
      end
    end
  end
end
