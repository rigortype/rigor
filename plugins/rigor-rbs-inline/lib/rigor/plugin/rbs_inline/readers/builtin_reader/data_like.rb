# frozen_string_literal: true

module Rigor
  module Plugin
    class RbsInline < Base
      module Readers
        class BuiltinReader
          # ADR-141 WD3 guard 2 — `X = Data.define(...)` and `X = Struct.new(...)`, which upstream types `X: untyped`,
          # declared as the class the `rbs-inline` gem 0.14.0 synthesizes for them (`Writer#translate_data_assign_decl`
          # / `#translate_struct_assign_decl`), so both readers declare the same facts. Left undeclared, the name fails
          # the build of every class whose annotation names it (`RBS::NoTypeFoundError`), and with it every annotation
          # of that class; or it binds to an unrelated `::X`. An opaque class is not enough: `Data.new` is declared
          # `() -> bot`, so `X.new(a, b)` reads as a wrong arity, and a `Struct` setter on a value typed `X` reads as an
          # undefined method.
          #
          # Read as the gem reads them: each literal-symbol argument is a member, typed by a `#: T` comment on its line
          # (`untyped`, with both provenance markers, otherwise); `keyword_init:` and the
          # `%a{rbs-inline:readonly-attributes=true}` / `%a{rbs-inline:new-args=required}` annotations in the comment
          # block above shape a `Struct`. A member type that does not parse is `untyped`, as on the gem path, and
          # {#notices} says so.
          class DataLike
            CONSTRUCTORS = { Data: :define, Struct: :new }.freeze
            TYPE_ASSERTION = /\A#:\s*(.+?)\s*\z/
            READONLY = "rbs-inline:readonly-attributes=true"
            REQUIRED = "rbs-inline:new-args=required"
            private_constant :TYPE_ASSERTION, :READONLY, :REQUIRED

            # The `Data.define` / `Struct.new` call a constant write assigns, or nil.
            def self.call_of(write_node)
              value = write_node.value
              return nil unless value.is_a?(::Prism::CallNode) && value.receiver.is_a?(::Prism::ConstantReadNode)

              CONSTRUCTORS[value.receiver.name] == value.name ? value : nil
            end

            # @param call — {.call_of}'s answer.
            # @param write_node — the `Prism::ConstantWriteNode` that assigns it.
            # @param comments — the file's `Prism::Comment`s.
            def initialize(call, write_node, comments)
              @call = call
              @write_node = write_node
              @by_line = comments.to_h { |comment| [comment.location.start_line, comment.location.slice] }
              @notices = []
            end

            attr_reader :notices

            def constructor
              @call.receiver.name
            end

            def declaration(name)
              attributes = self.attributes
              members = data? ? data_members(attributes) : struct_members(attributes)
              ::RBS::AST::Declarations::Class.new(
                name: name, type_params: [], super_class: super_class(attributes), members: members,
                annotations: [], location: nil, comment: nil
              )
            end

            private

            def data?
              constructor == :Data
            end

            def arguments
              @call.arguments&.arguments || []
            end

            # `[[name, type or nil], ...]` for each literal-symbol argument.
            def attributes
              arguments.grep(::Prism::SymbolNode).filter_map do |arg|
                next if arg.value.nil?

                text = @by_line[arg.location.start_line]
                match = text && TYPE_ASSERTION.match(text)
                [arg.value.to_sym, match && member_type(match[1], arg)]
              end
            end

            def member_type(text, arg)
              ::RBS::Parser.parse_type(text)
            rescue ::RBS::BaseError => e
              @notices << "the member type `#{text}` on line #{arg.location.start_line} does not parse " \
                          "(#{e.message.to_s.lines.first.to_s.strip}), so `#{arg.value}` was declared `untyped`."
              nil
            end

            def super_class(attributes)
              args = []
              unless data?
                types = attributes.map { |_, type| type || untyped }.uniq
                args = [types.size == 1 ? types.first : ::RBS::Types::Union.new(types: types, location: nil)]
              end
              ::RBS::AST::Declarations::Class::Super.new(
                name: ::RBS::TypeName.new(name: constructor, namespace: ::RBS::Namespace.empty), args: args, location: nil
              )
            end

            def data_members(attributes)
              positional = attributes.map { |name, type| param(type, name) }
              keywords = attributes.to_h { |name, type| [name, param(type, nil)] }
              tuple = ::RBS::Types::Tuple.new(
                types: attributes.map { |name, _| ::RBS::Types::Literal.new(literal: name, location: nil) }, location: nil
              )
              [*attribute_members(attributes, ::RBS::AST::Members::AttrReader),
               new_method([function(required_positionals: positional), function(required_keywords: keywords)]),
               *%i[singleton instance].map { |kind| method(:members, kind, [function(return_type: tuple)]) }]
            end

            def struct_members(attributes)
              klass = annotated?(READONLY) ? ::RBS::AST::Members::AttrReader : ::RBS::AST::Members::AttrAccessor
              [*attribute_members(attributes, klass), new_method(struct_overloads(attributes))]
            end

            def struct_overloads(attributes)
              required = annotated?(REQUIRED)
              overloads = []
              if keyword_init != true
                params = attributes.map { |name, type| param(type, name) }
                overloads << function((required ? :required_positionals : :optional_positionals) => params)
              end
              if keyword_init != false
                keywords = attributes.to_h { |name, type| [name, param(type, nil)] }
                overloads << function((required ? :required_keywords : :optional_keywords) => keywords)
                if keyword_init == true
                  record = ::RBS::Types::Record.new(
                    all_fields: attributes.to_h { |name, type| [name, type || untyped] }, location: nil
                  )
                  overloads << function(required_positionals: [param(record, nil)])
                end
              end
              overloads
            end

            # `true` / `false` for a literal `keyword_init:`, nil when it is not written.
            def keyword_init
              arguments.grep(::Prism::KeywordHashNode).each do |hash|
                hash.elements.each do |assoc|
                  next unless assoc.is_a?(::Prism::AssocNode) && assoc.key.is_a?(::Prism::SymbolNode)
                  next unless assoc.key.value == "keyword_init"

                  return true if assoc.value.is_a?(::Prism::TrueNode)
                  return false if assoc.value.is_a?(::Prism::FalseNode)
                end
              end
              nil
            end

            # Whether the comment block directly above the constant carries the `rbs-inline:` class annotation.
            def annotated?(string)
              line = @write_node.location.start_line - 1
              while (text = @by_line[line])
                return true if text.include?(string)

                line -= 1
              end
              false
            end

            def attribute_members(attributes, klass)
              attributes.map do |name, type|
                markers = type ? [] : [Synthesizer::INFERRED_RETURN_ANNOTATION, Synthesizer::INFERRED_SIGNATURE_ANNOTATION]
                klass.new(
                  name: name, type: type || untyped, ivar_name: false, kind: :instance, location: nil, comment: nil,
                  annotations: markers.map { |string| ::RBS::AST::Annotation.new(string: string, location: nil) },
                  visibility: nil
                )
              end
            end

            def new_method(overloads)
              method(:new, :singleton, overloads)
            end

            def method(name, kind, functions)
              ::RBS::AST::Members::MethodDefinition.new(
                name: name, kind: kind, annotations: [], location: nil, comment: nil, overloading: false,
                visibility: nil,
                overloads: functions.map do |function|
                  ::RBS::AST::Members::MethodDefinition::Overload.new(
                    method_type: ::RBS::MethodType.new(type_params: [], type: function, block: nil, location: nil),
                    annotations: []
                  )
                end
              )
            end

            def function(return_type: ::RBS::Types::Bases::Instance.new(location: nil), **params)
              ::RBS::Types::Function.empty(return_type).update(**params)
            end

            def param(type, name)
              ::RBS::Types::Function::Param.new(type: type || untyped, name: name, location: nil)
            end

            def untyped
              ::RBS::Types::Bases::Any.new(location: nil)
            end
          end
        end
      end
    end
  end
end
