# frozen_string_literal: true

module Rigor
  module Inference
    # Issue #3265 — a block's declared positional parameters by kind, each translated: the `required`, `optional`
    # and `trailing` lists, the `rest` element type (nil when the block declares no rest), and whether it declares a
    # keyword (`keywords`). {MethodDispatcher::RbsDispatch.block_param_types} answers `required + optional` alone,
    # which a block literal binds by position; a `for` index binds the values the block receives as one array,
    # keywords included as a Hash. ADR-116 WD14 (#3487, slice M3) moved it out of the RBS tier: it is the yield shape
    # every block-parameter source hands a binder.
    BlockSignature = Data.define(:required, :optional, :rest, :trailing, :keywords) do
      # Whether the block always receives exactly the required positionals.
      def fixed_arity? = optional.empty? && rest.nil? && trailing.empty?
    end

    # Issue #3533 — the `required + optional` list of a block type that is not {BlockSignature#fixed_arity?}: one
    # with an optional, rest or trailing positional, which is yielded between `fewest` and `most` values (`most` nil
    # with a rest) rather than as many as the list holds. It is that list and reads as one everywhere; only
    # {BlockParameterBinder} asks the interval, to bind a slot from the list only where every count in it lands
    # the same value there. A list that is not one of these states its own count.
    #
    # The list still names no rest or trailing type, so an index past the required ones may hold another
    # parameter's type than the value there has.
    #
    # Issue #3485 — `keywords` says the block type declares a keyword. A block literal or `for` index that takes
    # no keyword receives it as one more positional, a Hash after the positionals: `{ (?Integer, k: String) ->
    # void }` yielded `k: "x"` alone binds `|a|` to `{k: "x"}`. So every index from `fewest` on may hold that
    # Hash instead of the type the list names there ({#keyword_may_land?}).
    class VaryingBlockSupply < Array
      # Not `min` and `max`, which are `Array`'s own.
      attr_reader :fewest, :most, :keywords

      def initialize(types, fewest:, most:, keywords: false)
        super(types)
        @fewest = fewest
        @most = most
        @keywords = keywords
      end

      # Whether the keyword Hash may be the value at `index`: some count in the interval stops short of it.
      def keyword_may_land?(index) = keywords && index >= fewest

      # `types`, the `required + optional` list of the RBS `function`, as the supply it is: the list itself when
      # the function has no optional, rest or trailing positional, so the block is yielded exactly that many
      # values.
      def self.of(function, types)
        optional = function.optional_positionals.size
        return types if optional.zero? && function.rest_positionals.nil?

        # RBS has no trailing positional without an optional or a rest before it, so the test above covers it.
        mandatory = function.required_positionals.size + function.trailing_positionals.size
        most = function.rest_positionals ? nil : mandatory + optional
        keywords = !(function.required_keywords.empty? && function.optional_keywords.empty? &&
                     function.rest_keywords.nil?)
        new(types, fewest: mandatory, most: most, keywords: keywords)
      end

      # Whether two probe answers are one answer: equal, and yielded over the same interval, keywords or not.
      # `Array#==` alone reads a varying list as equal to the fixed list of the same types.
      def self.agree?(left, right)
        left == right && interval_of(left) == interval_of(right)
      end

      def self.interval_of(answer)
        answer.is_a?(self) ? [answer.fewest, answer.most, answer.keywords] : nil
      end
    end
  end
end
