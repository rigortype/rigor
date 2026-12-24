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
      yield utf8(document)
    end
    private_class_method :encode

    # A copy of nested Hashes and Arrays with every String and Symbol in it, keys included, as UTF-8 text.
    def utf8(value)
      case value
      when Hash then value.to_h { |key, item| [utf8(key), utf8(item)] }
      when Array then value.map { |item| utf8(item) }
      when Symbol then Source::Utf8Text.of(value.name)
      when String then Source::Utf8Text.of(value)
      else value
      end
    end
    private_class_method :utf8
  end
end
