# frozen_string_literal: true

require "json"
require_relative "source/utf8_text"

module Rigor
  # JSON for a document that carries names or messages taken from source files (#4222).
  #
  # `JSON` refuses text that is not UTF-8, so one such name would lose the whole document. A refused document is
  # rendered again from its {Source::Utf8Text} copy; every other document is rendered as `JSON` renders it.
  module JsonText
    module_function

    def generate(document)
      encode(document) { |value| JSON.generate(value) }
    end

    def pretty(document)
      encode(document) { |value| JSON.pretty_generate(value) }
    end

    def encode(document)
      yield document
    rescue JSON::GeneratorError, EncodingError
      yield Source::Utf8Text.deep(document)
    end
    private_class_method :encode
  end
end
