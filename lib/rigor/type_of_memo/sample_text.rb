# frozen_string_literal: true

module Rigor
  module TypeOfMemo
    # A value in a mismatch sample, as at most 160 characters of text.
    #
    # Never `Kernel#inspect`, which renders every instance variable before the cut: a scope reaches the environment,
    # whose rendering grows with each RBS declaration loaded (16 MB after one core class), and a sample of an entry
    # that records a scope took five minutes in a spec worker that had loaded many. A plain object renders as its
    # class; an Array, a Hash, a Set, a Struct or a Data renders its first four members the same way, and an ellipsis
    # when it has more.
    module SampleText
      LIMIT = 160

      module_function

      def call(value)
        render(value)[0, LIMIT]
      rescue StandardError => e
        "<describe failed: #{e.class}>"
      end

      def render(value)
        return "ABSENT" if TypingState::ABSENT.equal?(value)
        return value.describe(:short).to_s if value.respond_to?(:describe)
        return "[#{elements(value) { render(it) }}]" if value.is_a?(Array)
        return "Set[#{elements(value.to_a) { render(it) }}]" if value.is_a?(Set)
        return "{#{elements(value.to_a) { |k, v| "#{render(k)} => #{render(v)}" }}}" if value.is_a?(Hash)
        return "#<#{value.class} #{elements(value.to_h.to_a) { |k, v| "#{k}=#{render(v)}" }}>" if record?(value)
        return "#<#{value.class}>" if value.method(:inspect).owner == Kernel

        value.inspect
      end

      # A Struct's or a Data's own `inspect` renders its members with theirs, a scope's included.
      def record?(value) = value.is_a?(Struct) || value.is_a?(Data)

      def elements(list, &)
        "#{list.first(4).map(&).join(', ')}#{', …' if list.size > 4}"
      end
    end
  end
end
