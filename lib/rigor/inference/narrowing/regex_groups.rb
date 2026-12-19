# frozen_string_literal: true

module Rigor
  module Inference
    module Narrowing
      # Issue #3735 — what a successful match of a regex source sets: for each capture group, and for each group name,
      # whether every match sets it (`:required`), no match ever sets it (`:never`: inside a negative lookaround,
      # #1476), some match provably leaves it unset (`:optional`), or the engine cannot tell (absent from the
      # statuses, read as unknown); and how many groups the pattern numbers.
      #
      # {.analyze} parses the source with a small recursive descent that follows Onigmo's Ruby syntax for the forms it
      # knows and gives up on the rest: a source it cannot read for certain answers nil, and every caller then keeps
      # the RBS answer. It gives up on a stacked quantifier (`(a){2}?`), a bracket class holding a nested class other
      # than a POSIX bracket (`[[b](]`), a `(?#…)` comment holding a backslash or followed by a quantifier, an option
      # group that names `x` (`(?-x:…)`, `(?x)`), a subexpression call (`\g<1>`),
      # an unknown `(?` form, an unbalanced parenthesis, and a quantifier with nothing to repeat. In extended (`x`)
      # mode it drops unescaped whitespace and `#` comments outside a bracket class, as Onigmo does.
      #
      # The statuses are one-directional: `:optional` is said only where the walk sees a way to match without the
      # group, `:required` only where every way sets it, and `:never` only where the group sits inside a negative
      # lookaround, which never participates in the match; any doubt is unknown. So:
      #
      # - a `?`, `*` or `{0,…}` group is optional, unless its body may match the empty string (`(a*)?` sets the group
      #   to `""`), which is unknown;
      # - a group inside an alternation is optional, unless its branch may match the empty string (`(a*)|b` takes
      #   the first branch at every position), which is unknown;
      # - a group inside a negative lookaround is never set, whatever surrounds it; one inside an absence group
      #   (`(?~…)`) is unknown;
      # - a group inside a conditional group (`(?(1)yes|no)`) is optional: whichever branch holds it may not
      #   run. The condition itself captures nothing (#3742): a back-reference condition (`(?(1)`,
      #   `(?(\<name>)`, `(?('name')`) names an earlier group;
      # - a name is required when every match sets some group of that name (`(?<n>a)|(?<n>b)`), takes its one group's
      #   status when only one group carries it, and is unknown otherwise.
      #
      # A back-reference (`\1`, `\k<name>`, in any form) fails the match where its group is unset, so it can make a
      # group the structure reads as optional set on every match (`/(a)?b\1/` never matches without the group). A
      # pattern with one keeps its required groups and its count, and reports no optional group.
      #
      # An inline option group with no `:` body (`(?i)`) reaches to the end of its enclosing group and takes a later
      # `|` inside it (`/(x)(?i)y|z/` is `(x)(?i:y|z)`), which the walk does not follow. Such a pattern keeps only
      # its required groups, which that reading never adds to, and reports no optional group and no count.
      module RegexGroups
        Analysis = Data.define(:count, :statuses)

        Group = Data.define(:kind, :index, :name, :body)
        private_constant :Group

        # Raised inside the parse for a source it does not read.
        class Unreadable < StandardError; end
        private_constant :Unreadable

        STACKED_QUANTIFIER = /\+[?+]?[*{]|\+[?+][?+]|\}[*+?{]/
        EXTENDED_SPACE = [" ", "\t", "\n", "\r", "\f"].freeze
        ZERO_WIDTH_ESCAPES = "AzZbBGK123456789k"
        BACKREFERENCE_ESCAPES = "123456789k"
        QUANTIFIER_START = ["?", "*", "+", "{"].freeze
        INTERVAL = /\G\{(?:(\d+)(?:,\d*)?|,\d+)\}/
        OPTION_GROUP = /\G\?([imxadu]*(?:-[imxadu]*)?)([:)])/
        NAMED_GROUP = /\G\?(?:<([A-Za-z_]\w*)>|'([A-Za-z_]\w*)')/
        LOOKAROUND = { "?=" => :look, "?!" => :never, "?<=" => :look, "?<!" => :never, "?>" => :plain,
                       "?~" => :absence, "?:" => :plain }.freeze
        private_constant :STACKED_QUANTIFIER, :EXTENDED_SPACE, :ZERO_WIDTH_ESCAPES, :BACKREFERENCE_ESCAPES,
                         :QUANTIFIER_START, :INTERVAL, :OPTION_GROUP, :NAMED_GROUP, :LOOKAROUND

        module_function

        # The {Analysis} of `source`, or nil when the walk does not read it.
        def analyze(source, extended: false)
          return nil if STACKED_QUANTIFIER.match?(source)

          parser = Parser.new(source, extended, named: false)
          root = parser.parse
          if parser.groups.any?(&:name)
            parser = Parser.new(source, extended, named: true)
            root = parser.parse
          end
          statuses = {}
          group_statuses(root, :required, statuses)
          name_statuses(root, parser.groups, statuses)
          required = statuses.select { |_, status| status == :required }
          return Analysis.new(count: nil, statuses: required) if parser.scoped_options
          return Analysis.new(count: parser.count, statuses: required) if parser.backreference

          Analysis.new(count: parser.count, statuses: statuses)
        rescue Unreadable
          nil
        end

        # The 1-based indices of the groups every match of `analysis` sets.
        def required_indices(analysis)
          return Set.new if analysis.nil?

          analysis.statuses.filter_map { |key, status| key if key.is_a?(Integer) && status == :required }.to_set
        end

        # Whether `source` carries a back-reference escape outside a bracket class (`Parser#backreference`).
        # A back-reference fails the match where its group is unset, so `analyze` keeps only the required
        # statuses then; callers that fill in dropped names must not read them as may-be-unset (#4058).
        def backreference?(source, extended: false)
          parser = Parser.new(source, extended, named: false)
          parser.parse
          parser.backreference
        rescue Unreadable
          false
        end

        # Issue #1476 — the 1-based indices of the groups no match of `analysis` ever sets: inside a negative
        # lookaround, which never participates in the match. Their `$N` reads `nil` on the match edge.
        def never_indices(analysis)
          return Set.new if analysis.nil?

          analysis.statuses.filter_map { |key, status| key if key.is_a?(Integer) && status == :never }.to_set
        end

        # Records into `statuses` each numbered group's status under `context`, the status the enclosing structure
        # gives it (`:required`, `:optional`, `:never` or `:unknown`).
        def group_statuses(alternation, context, statuses)
          many = alternation.size > 1
          alternation.each do |sequence|
            branch = many ? branch_context(context, sequence) : context
            sequence.each do |atom, min|
              next unless atom.is_a?(Group)

              item = min.zero? ? quantified_context(branch, atom) : branch
              item = inner_context(item, atom.kind)
              statuses[atom.index] = item if atom.index && item != :unknown
              group_statuses(atom.body, item, statuses)
            end
          end
        end

        # The context the branch `sequence` of an alternation gives its groups. A `:never` context stays: a group
        # inside a negative lookaround is never set, whatever the alternation around it does.
        def branch_context(context, sequence)
          return context if %i[unknown never].include?(context)

          nullable_sequence?(sequence) && context == :required ? :unknown : :optional
        end

        # The context a group repeated zero or more times gets from its enclosing `context`.
        def quantified_context(context, group)
          return context unless context == :required

          nullable_group?(group) ? :unknown : :optional
        end

        # The context the body of a group of `kind` gets: a negative lookaround never sets its groups (#1476),
        # an absence group is not modelled, and a conditional group's branches may not run (#3742).
        def inner_context(context, kind)
          case kind
          when :never then :never
          when :absence then :unknown
          when :conditional then %i[unknown never].include?(context) ? context : :optional
          else context
          end
        end

        def name_statuses(root, groups, statuses)
          by_name = groups.select(&:name).group_by(&:name)
          required = required_names(root)
          by_name.each do |name, named|
            status = required.include?(name) ? :required : occurrence_status(named, statuses)
            statuses[name] = status if status
          end
        end

        # Issue #4055 — the status of a name no match guarantees: `:never` when every occurrence sits inside a
        # negative lookahead (#1476), `:optional` when every occurrence either never sets or may go unset, and
        # unknown when some occurrence is unmodelled. A single occurrence reads its own status.
        def occurrence_status(named, statuses)
          kinds = named.map { |group| statuses[group.index] }
          return :never if kinds.all?(:never)
          return :optional if kinds.all? { |kind| %i[never optional].include?(kind) }

          nil
        end

        # The names some group of which every match of `alternation` sets.
        def required_names(alternation)
          alternation.map do |sequence|
            sequence.each_with_object(Set.new) do |(atom, min), names|
              next unless atom.is_a?(Group) && min.positive? && %i[plain look].include?(atom.kind)

              names << atom.name if atom.name
              names.merge(required_names(atom.body))
            end
          end.reduce(:&)
        end

        def nullable_alternation?(alternation) = alternation.any? { |sequence| nullable_sequence?(sequence) }

        def nullable_sequence?(sequence)
          sequence.all? { |atom, min| min.zero? || atom == :zero || (atom.is_a?(Group) && nullable_group?(atom)) }
        end

        def nullable_group?(group) = group.kind != :plain || nullable_alternation?(group.body)

        # The recursive descent over one source. An alternation is an Array of sequences, a sequence an Array of
        # `[atom, min]` pairs, an atom `:char` (matches one character or more), `:zero` (may match the empty string:
        # an anchor or a back-reference) or a {Group}.
        class Parser
          attr_reader :groups, :scoped_options, :backreference

          # `named:` says the pattern has a named group, so that a plain `(…)` does not capture (#1471).
          def initialize(source, extended, named:)
            @source = source
            @extended = extended
            @pos = 0
            @groups = []
            @named = named
            @scoped_options = false
            @backreference = false
          end

          def count = @groups.count(&:index)

          def parse
            root = alternation
            raise Unreadable unless @pos == @source.length

            root
          end

          private

          def alternation
            branches = [sequence]
            while peek == "|"
              @pos += 1
              branches << sequence
            end
            branches
          end

          def sequence
            items = []
            loop do
              skip_insignificant
              chr = peek
              break if chr.nil? || chr == "|" || chr == ")"
              raise Unreadable if QUANTIFIER_START.include?(chr) && quantifier_at?

              item = atom
              next if item.nil?

              items << [item, quantifier]
            end
            items
          end

          # Skips extended-mode whitespace and comments, and `(?#…)` comments in either mode. A comment followed by a
          # quantifier is not read.
          def skip_insignificant
            commented = false
            loop do
              if @source[@pos, 3] == "(?#" || (@extended && peek == "#")
                skip_comment
                commented = true
              elsif @extended && EXTENDED_SPACE.include?(peek)
                @pos += 1
              else
                break
              end
            end
            raise Unreadable if commented && quantifier_at?
          end

          # Skips the `(?#…)` comment, or the extended-mode `#` comment to the end of the line, at the cursor.
          def skip_comment
            if peek == "#"
              newline = @source.index("\n", @pos)
              @pos = newline ? newline + 1 : @source.length
              return
            end
            close = @source.index(")", @pos)
            raise Unreadable if close.nil? || @source[@pos...close].include?("\\")

            @pos = close + 1
          end

          def atom
            chr = peek
            @pos += 1
            case chr
            when "(" then group
            when "[" then char_class
            when "\\" then escape
            when "^", "$" then :zero
            else :char
            end
          end

          # The minimum repetition count of the quantifier at the cursor, or 1 with none.
          def quantifier
            skip_insignificant if @extended
            min =
              case peek
              when "?", "*" then 0
              when "+" then 1
              when "{" then return interval || 1
              end
            return 1 if min.nil?

            @pos += 1
            suffix_and_stack
            min
          end

          # Consumes a lazy or possessive suffix after a quantifier. A further quantifier is not read: {#sequence}
          # finds it with nothing to repeat.
          def suffix_and_stack
            @pos += 1 if ["?", "+"].include?(peek)
            skip_insignificant
          end

          def quantifier_at?
            chr = peek
            return false unless QUANTIFIER_START.include?(chr)

            chr != "{" || INTERVAL.match?(@source, @pos)
          end

          # The minimum of the interval quantifier at the cursor, consumed with its suffix, or nil when the `{` is a
          # literal character.
          def interval
            match = INTERVAL.match(@source, @pos)
            return nil if match.nil?

            @pos = match.end(0)
            suffix_and_stack
            match[1].to_i
          end

          def escape
            chr = peek
            raise Unreadable if chr.nil? || chr == "g"

            @pos += 1
            @backreference ||= BACKREFERENCE_ESCAPES.include?(chr)
            ZERO_WIDTH_ESCAPES.include?(chr) ? :zero : :char
          end

          def char_class
            @pos += 1 if peek == "^"
            @pos += 1 if peek == "]"
            loop do
              chr = peek
              raise Unreadable if chr.nil?

              @pos += 1
              case chr
              when "]" then return :char
              when "\\" then @pos += 1
              when "[" then posix_bracket
              end
            end
          end

          def posix_bracket
            close = /\G:\^?[a-z]+:\]/.match(@source, @pos)
            raise Unreadable if close.nil?

            @pos = close.end(0)
          end

          def group
            kind, name = group_kind
            return nil if kind.nil?

            capturing = name || (kind == :capture && !@named)
            record = Group.new(kind: kind == :capture ? :plain : kind, index: capturing ? count + 1 : nil, name: name,
                               body: nil)
            slot = @groups.size
            @groups << record
            body = alternation
            raise Unreadable unless peek == ")"

            @pos += 1
            @groups[slot] = record.with(body: body)
          end

          # `[kind, name]` of the group whose `(` the cursor just passed, or nil for an inline option group with no
          # body, which is consumed whole.
          def group_kind
            return [:capture, nil] unless peek == "?"

            if @source[@pos, 2] == "?("
              conditional_group
              return [:conditional, nil]
            end
            if (named = NAMED_GROUP.match(@source, @pos))
              @pos = named.end(0)
              return [:capture, named[1] || named[2]]
            end
            LOOKAROUND.each do |prefix, kind|
              next unless @source[@pos, prefix.length] == prefix

              @pos += prefix.length
              return [kind, nil]
            end
            option_group
          end

          # Consumes a conditional group's condition, which captures nothing (#3742): a back-reference
          # condition (`(?(1)`, `(?(\<name>)`, `(?('name')`) is skipped whole. Any other condition
          # (a lookahead form, which Ruby itself rejects as an invalid conditional pattern) is unread.
          def conditional_group
            @pos += 2
            close = @source.index(")", @pos)
            raise Unreadable if close.nil?

            condition = @source[@pos...close]
            raise Unreadable unless condition.match?(/\A\d+\z|\A<[^<>]+>\z|\A'[^']+'\z/)

            @pos = close + 1
          end

          def option_group
            option = OPTION_GROUP.match(@source, @pos)
            raise Unreadable if option.nil? || option[1].include?("x") || option[1].empty?

            @pos = option.end(0)
            return [:plain, nil] if option[2] == ":"

            @scoped_options = true
            nil
          end

          def peek = @source[@pos]
        end
        private_constant :Parser
      end
    end
  end
end
