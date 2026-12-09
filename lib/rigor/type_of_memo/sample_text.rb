# frozen_string_literal: true

module Rigor
  module TypeOfMemo
    # A value in a mismatch sample, as at most 160 characters of text.
    #
    # Never `Kernel#inspect`, which renders every instance variable before the cut: a scope reaches the environment,
    # whose rendering grows with each RBS declaration loaded (16 MB after one core class), and a sample of an entry
    # that records a scope took five minutes in a spec worker that had loaded many. A plain object renders as its
    # class, and a container its first elements the same way.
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
        return "[#{value.first(4).map { render(it) }.join(', ')}#{', …' if value.size > 4}]" if value.is_a?(Array)
        return "{#{value.first(4).map { |k, v| "#{render(k)} => #{render(v)}" }.join(', ')}}" if value.is_a?(Hash)
        return "#<#{value.class}>" if value.method(:inspect).owner == Kernel

        value.inspect
      end
    end
  end
end
