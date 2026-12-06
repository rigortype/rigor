# frozen_string_literal: true

module Rigor
  module Plugin
    class RbsInline < Base
      module ExtrbsComments
        # Splits the method-type form of an `@extrbs` line, `(T1, ?T2, name: T3) -> R`, into its slots. The gem's
        # tokenizer has already found the tag and the item; this reads only where each type position starts and
        # ends, because RBS's method-type parser rejects the refinement vocabulary the positions may hold.
        #
        # The supported shape is a parameter list of positionals (`T`, `T name`, `?T`) and keywords (`k: T`,
        # `?k: T`), then `->` and one return type. Anything it cannot read exactly returns `nil`, and the whole
        # line is reported as not read rather than half-applied: a splat, a block, a type-parameter list, an
        # overload `|`, a proc type (`^() -> void`, whose `->` and trailing word the split could misread), the
        # untyped `(?)` and the forwarding `(...)`.
        module MethodTypeText
          Shape = Data.define(:positionals, :keywords, :return_type)

          OPENERS = { "(" => ")", "[" => "]", "{" => "}" }.freeze
          KEYWORD = /\A\??(?<name>[a-z_][A-Za-z0-9_]*[?!]?):\s+(?<type>.+)\z/m
          NAMED_POSITIONAL = /\A(?<type>.+?)\s+(?<name>[a-z_][A-Za-z0-9_]*)\z/m
          private_constant :OPENERS, :KEYWORD, :NAMED_POSITIONAL

          module_function

          def split(text)
            text = text.strip
            return nil unless text.start_with?("(")

            close = closing_index(text, 0)
            return nil if close.nil?

            rest = text[(close + 1)..].strip
            return nil unless rest.start_with?("->")

            return_type = rest.delete_prefix("->").strip
            # A proc type in the return (`-> ^() -> void`) always carries a second `->`.
            return nil if return_type.empty? || return_type.include?("->")

            params(text[1...close], return_type)
          end

          def params(list, return_type)
            positionals = []
            keywords = {}
            parts = list.strip.empty? ? [] : top_level(list, separator: ",")
            parts.each do |part|
              part = part.strip
              return nil if part.delete_prefix("?").strip.empty? || part.start_with?("*", "&") || part == "..."
              return nil if part.include?("^")

              if (keyword = KEYWORD.match(part))
                keywords[keyword[:name].to_sym] = keyword[:type].strip
              else
                positionals << positional_type(part.delete_prefix("?").strip)
              end
            end
            Shape.new(positionals: positionals, keywords: keywords, return_type: return_type)
          end

          # The type of a positional, without a trailing parameter name (`non-empty-string s`).
          def positional_type(part)
            named = NAMED_POSITIONAL.match(part)
            named && !named[:type].strip.end_with?(",", "|", "&") ? named[:type].strip : part
          end

          # `text` split at `separator` where no bracket is open.
          def top_level(text, separator:)
            parts = [+""]
            depth = 0
            text.each_char do |char|
              depth += 1 if OPENERS.key?(char)
              depth -= 1 if OPENERS.value?(char)
              char == separator && depth.zero? ? parts << +"" : parts.last << char
            end
            parts
          end

          def closing_index(text, open_index)
            depth = 0
            text.each_char.with_index do |char, index|
              next if index < open_index

              depth += 1 if OPENERS.key?(char)
              depth -= 1 if OPENERS.value?(char)
              return index if depth.zero?
            end
            nil
          end
        end
      end
    end
  end
end
