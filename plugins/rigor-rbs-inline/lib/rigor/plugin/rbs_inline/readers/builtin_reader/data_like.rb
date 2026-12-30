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
          # (`untyped`, with both provenance markers, otherwise), and `keyword_init:` shapes a `Struct`'s `new`. A member
          # type that does not parse is `untyped`, as on the gem path, and {#notices} says so. The gem's own-line
          # `# @rbs %a{rbs-inline:readonly-attributes=true}` / `%a{rbs-inline:new-args=required}` are not read (the
          # reader reports an own-line `%a{…}` as gem-only grammar): every member keeps its writer and an optional
          # `new` parameter, which Ruby's `Struct` has either way.
          class DataLike
            CONSTRUCTORS = { Data: :define, Struct: :new }.freeze
            TYPE_ASSERTION = /\A#:\s*(.+?)\s*\z/
            # A name `new` can take as a keyword in RBS. Any character that is not ASCII is a letter there, as in Ruby.
            RBS_KEYWORD = /\A(?:[A-Za-z_]|[^\x00-\x7F])(?:\w|[^\x00-\x7F])*[?!]?\z/
            private_constant :TYPE_ASSERTION, :RBS_KEYWORD

            # The `Data.define` / `Struct.new` call a constant write assigns, or nil.
            def self.call_of(write_node)
              value = write_node.value
              return nil unless value.is_a?(::Prism::CallNode) && value.receiver.is_a?(::Prism::ConstantReadNode)

              CONSTRUCTORS[value.receiver.name] == value.name ? value : nil
            end

            # @param call — {.call_of}'s answer.
            # @param comments — the file's `Prism::Comment`s.
            def initialize(call, comments)
              @call = call
              @by_line = comments.to_h { |comment| [comment.location.start_line, comment.location.slice] }
              @notices = []
              @annotated = false
            end

            attr_reader :notices

            # True when a member carries a `#:` type, read or not (ADR-93 WD1's presence gate), after {#declaration}.
            def annotated?
              @annotated
            end

            def constructor
              @call.receiver.name
            end

            # True when every member argument is a literal symbol, so the declared readers and `new` are exact: for a
            # `Struct`, after an optional leading class-name `String` and before an optional literal `keyword_init:`,
            # and at least one. `Data.define(*FIELDS)`, `Data.define("a")` and `Struct.new("Name")` are not: the gem
            # declares them with a `new` that takes no argument, or a `Struct[]` RBS cannot parse.
            def exact?
              members = arguments.dup
              unless data?
                members.shift if members.first.is_a?(::Prism::StringNode)
                members.pop if members.last.is_a?(::Prism::KeywordHashNode) && literal_keyword_init?(members.last)
                return false if members.empty?
              end
              members.all? { |arg| member_name(arg) }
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

            # Nil for a name the generated RBS cannot hold: one no RBS keyword spells (`:"a b"`, `:a=`), which failed the
            # whole file (#4244), or one that is not UTF-8, on which the parser raises (#4233).
            def member_name(arg)
              name = arg.is_a?(::Prism::SymbolNode) ? Rigor::Source::Literals.symbol(arg) : nil
              return nil if name.nil?

              name if Rigor::Source::Utf8Text.utf8?(name.name) && RBS_KEYWORD.match?(name.name)
            end

            # `[[name, type or nil], ...]` for each literal-symbol argument.
            def attributes
              arguments.grep(::Prism::SymbolNode).filter_map do |arg|
                name = member_name(arg)
                next if name.nil?

                text = @by_line[arg.location.start_line]
                match = text && TYPE_ASSERTION.match(text)
                @annotated = true if match
                [name, match && member_type(match[1], arg)]
              end
            end

            def member_type(text, arg)
              ::RBS::Parser.parse_type(text)
            rescue ::RBS::BaseError => e
              @notices << "the member type `#{Rigor::Source::Utf8Text.of(text)}` on line #{arg.location.start_line} does not parse " \
                          "(#{e.message.to_s.lines.first.to_s.strip}), so `#{Rigor::Source::Utf8Text.of(arg.unescaped)}` was declared `untyped`."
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
               *constructor_methods([function(required_positionals: positional), function(required_keywords: keywords)]),
               *%i[singleton instance].map { |kind| method_definition(:members, kind, [function(return_type: tuple)]) }]
            end

            def struct_members(attributes)
              [*attribute_members(attributes, ::RBS::AST::Members::AttrAccessor),
               *constructor_methods(struct_overloads(attributes))]
            end

            def struct_overloads(attributes)
              overloads = []
              if keyword_init != true
                overloads << function(optional_positionals: attributes.map { |name, type| param(type, name) })
              end
              if keyword_init != false
                overloads << function(optional_keywords: attributes.to_h { |name, type| [name, param(type, nil)] })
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
                  next unless assoc.key.unescaped == "keyword_init"

                  return true if assoc.value.is_a?(::Prism::TrueNode)
                  return false if assoc.value.is_a?(::Prism::FalseNode)
                end
              end
              nil
            end

            # `keyword_init: true` / `false` and nothing else.
            def literal_keyword_init?(hash)
              hash.elements.size == 1 && (assoc = hash.elements.first).is_a?(::Prism::AssocNode) &&
                assoc.key.is_a?(::Prism::SymbolNode) && assoc.key.unescaped == "keyword_init" &&
                (assoc.value.is_a?(::Prism::TrueNode) || assoc.value.is_a?(::Prism::FalseNode))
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

            # `new`, and `[]`, which Ruby defines as the same method on every `Data` and `Struct` subclass (#4298). The
            # alias is marked as a signature no author wrote, so a `sig/` `self.[]` binds without a report.
            def constructor_methods(overloads)
              marker = ::RBS::AST::Annotation.new(string: Synthesizer::INFERRED_SIGNATURE_ANNOTATION, location: nil)
              [method_definition(:new, :singleton, overloads),
               ::RBS::AST::Members::Alias.new(
                 new_name: :[], old_name: :new, kind: :singleton, annotations: [marker], location: nil, comment: nil
               )]
            end

            def method_definition(name, kind, functions)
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
