# frozen_string_literal: true

module Rigor
  module Plugin
    class RbsInline < Base
      module Readers
        class BuiltinReader
          # ADR-141 WD2–WD4 — turns `RBS::InlineParser`'s declarations (`RBS::AST::Ruby::*`) into the standard
          # `RBS::AST::*` nodes `RBS::Writer` renders, applying the WD3 guards on the way, so that no wrong fact reaches
          # the environment:
          #
          # 1. `class << self` (via {ScopeIndex#context}): a receiverless `def` becomes a singleton member and an
          #    `attr_*` a singleton attribute; `include`, constants, nested classes, `def self.x` inside it and anything
          #    inside `class << obj` are dropped, with a notice when an annotation was attached. A receiverless `def`
          #    upstream already declares `:singleton` is left alone, so the guard stands down by itself once upstream
          #    reads singleton classes.
          #
          #    So are a `def`, an `attr_*` and a mixin inside a block that runs with another `self` (`instance_eval`,
          #    `class_eval` on a receiver, `class_methods`, `refine`, `Class.new`; see {ScopeIndex#context}). A
          #    receiverless DSL block the list does not name (Grape's `helpers do`, ActiveSupport's
          #    `included do def self.x`) is still read as the class body, as the gem and the engine read it.
          #
          #    A `def obj.x` is not this guard's: upstream drops it with a diagnostic this reader treats as
          #    structural, so it surfaces only as an unused annotation.
          # 2. A constant with no annotation whose type upstream could not infer is not declared, rather than declared
          #    `untyped`. `X = Data.define(...)` and `X = Struct.new(...)` are declared as the class the gem reader
          #    synthesizes ({DataLike}): an annotation that names `X` would otherwise fail the build of its whole class
          #    with `RBS::NoTypeFoundError`, or bind to an unrelated `::X`.
          # 3. A doc-style (`# @rbs name: T`) parameter list upstream cannot represent renders `(?) -> R`.
          # 4. A trailing `#: T` on an endless `def`, which upstream does not read, gets a notice.
          # 6. Visibility is copied from {ScopeIndex}; a visibility call whose arguments it cannot resolve gets a notice.
          #
          # Guard 5 (a file using `@rbs generic`, `@rbs inherits` or `@rbs!`) reads none of the file's annotations; see
          # {BuiltinReader#call}. Such a file is converted with `skeleton: true`: its modules, the classes it can state
          # exactly and guard 2's `Data.define` / `Struct.new` classes, with no other member, so that a name another
          # file's annotation uses still resolves. A generic class, and a class whose superclass the code writes, are
          # left out with what they nest ({#skeleton_super}), unless an `@rbs inherits` tag names that superclass
          # (`# @rbs inherits Array[String]` above `class Names < Array`).
          #
          # A declaration or member class this does not know fails the file closed (ADR-32 WD6): {UnknownNode} reaches
          # {BuiltinReader#call}'s rescue, and the file contributes nothing.
          class Converter
            # Raised on an upstream node class the converter has no rule for.
            class UnknownNode < ::StandardError; end

            DECLARE_IN_RBS = "Declare it where it belongs in an `.rbs` file"
            INHERITS_TAG = /\A#\s*@rbs\s+inherits\s+(?!\s*:)(.+?)\s*\z/
            GENERIC_TAG = /\A#\s*@rbs\s+generic\s+(?!\s*:)(.+?)\s*\z/
            EMBEDDED_TAG = /\A#\s*@rbs!(.*)\z/
            CONTINUATION = /\A#(?:\s{2,}\S|\s*\z)/
            # A literal type prints by `#inspect`, which writes a character that is not ASCII as this escape where the
            # locale is not UTF-8. A backslash of the text itself is doubled, and a control character is under 80.
            ESCAPED_CHARACTER = /(?<!\\)(?:\\\\)*\\u(?:\{|00[89A-F]|0[1-9A-F]|[1-9A-F])/
            private_constant :DECLARE_IN_RBS, :INHERITS_TAG, :GENERIC_TAG, :EMBEDDED_TAG, :CONTINUATION,
                             :ESCAPED_CHARACTER

            # @param parsed — the `RBS::InlineParser::Result`.
            # @param scope_index — the {ScopeIndex} of the same Prism tree.
            # @param comments — the file's `Prism::Comment`s.
            # @param extrbs — the file's {ExtrbsLines}.
            # @param encoding — the file's own encoding when {Utf8Source} converted it, else nil. Required, so that no
            #   caller leaves a converted file unguarded.
            # @param skeleton — declare classes and modules only, for a file guard 5 stands down.
            # @param dropped_lines — the lines of the annotations upstream reported and dropped, which mark the member
            #   they stand on or above as not read ({#dropped_on?}).
            def initialize(parsed, scope_index, comments, extrbs, encoding:, skeleton: false, dropped_lines: Set.new)
              @skeleton = skeleton
              @parsed = parsed
              @index = scope_index
              @comments = comments
              @extrbs = extrbs
              @dropped_lines = dropped_lines
              @encoding = encoding
              @nesting = []
              @dropped = []
              @notices = []
              @annotated = false
            end

            attr_reader :notices

            # True when some member or declaration in the file carries an annotation the converter read (ADR-93 WD1's
            # presence gate), or a trailing `#:` the built-in reader cannot read.
            def annotated?
              @annotated
            end

            # The converted top-level declarations.
            def call
              declarations = @parsed.declarations.flat_map { |declaration| declaration(declaration) }
              declarations += embedded_names(nil, @parsed.declarations) if @skeleton
              @index.unresolved.each do |line, spelling|
                @notices << "`#{Rigor::Source::Utf8Text.of(spelling)}` on line #{line} names members the built-in inline-RBS reader cannot resolve, " \
                            "so their visibility was not read and they are declared as their section leaves them."
              end
              declarations
            end

            private

            def ruby_ast
              ::RBS::AST::Ruby
            end

            def declaration(declaration)
              case declaration
              when ruby_ast::Declarations::ClassDecl then class_declaration(declaration)
              when ruby_ast::Declarations::ModuleDecl then module_declaration(declaration)
              when ruby_ast::Declarations::ConstantDecl then constant_declaration(declaration)
              when ruby_ast::Declarations::ClassModuleAliasDecl then alias_declaration(declaration)
              else raise UnknownNode, "unsupported inline declaration #{declaration.class}"
              end
            end

            def class_declaration(declaration)
              return drop_declaration(declaration, "class #{declaration.class_name}") if singleton?(declaration.node)

              super_class = declaration.super_class&.then do |sup|
                @annotated = true if sup.type_annotation
                ::RBS::AST::Declarations::Class::Super.new(name: sup.type_name, args: sup.type_args, location: nil)
              end
              type_params = []
              opaque = false
              if @skeleton
                type_params = skeleton_type_params(declaration.node)
                super_class = skeleton_super(declaration.node, super_class)
                opaque = type_params.nil? || super_class == :uncertain
                super_class = nil if opaque
              end
              # A skeleton's superclass is one an `@rbs inherits` tag writes.
              if super_class && (@skeleton || declaration.super_class&.type_annotation) &&
                 foreign?(declaration.node, "class #{declaration.class_name}",
                          [super_class.name, *super_class.args], within: declaration.class_name)
                opaque = true
                super_class = nil
              end
              members, dropped = nested_members(declaration)
              [::RBS::AST::Declarations::Class.new(
                name: declaration.class_name, type_params: type_params || [], super_class: super_class,
                members: members, annotations: class_annotations(opaque || dropped == :mixin, dropped), location: nil, comment: nil
              )]
            end

            def module_declaration(declaration)
              return drop_declaration(declaration, "module #{declaration.module_name}") if singleton?(declaration.node)

              type_params = @skeleton ? skeleton_type_params(declaration.node) : []
              self_members = @skeleton ? [] : declaration.members.grep(ruby_ast::Members::ModuleSelfMember)
              opaque = type_params.nil?
              self_types = self_members.filter_map do |member|
                @annotated = true
                if foreign?(declaration.node, "module-self #{member.name}", [member.name, *member.args],
                            within: declaration.module_name)
                  opaque = true
                  next
                end

                ::RBS::AST::Declarations::Module::Self.new(name: member.name, args: member.args, location: nil)
              end
              members, dropped = nested_members(declaration)
              [::RBS::AST::Declarations::Module.new(
                name: declaration.module_name, type_params: type_params || [], self_types: self_types,
                members: members, annotations: class_annotations(opaque || dropped == :mixin, dropped), location: nil, comment: nil
              )]
            end

            # A stood-down file's classes and modules, and one whose member guard 1 dropped with its annotation, are
            # marked so `rigor sig-gen` writes nothing over what the author wrote; one whose header the reader
            # cannot state without a wrong fact is declared opaque.
            def class_annotations(opaque, dropped)
              strings = []
              strings << Synthesizer::OPAQUE_ANNOTATION if opaque
              strings << Synthesizer::ANNOTATION_NOT_READ_ANNOTATION if @skeleton || dropped
              strings.map { |string| ::RBS::AST::Annotation.new(string: string, location: nil) }
            end

            def constant_declaration(declaration)
              annotated = !declaration.type_annotation.nil?
              @annotated ||= annotated
              if singleton?(declaration.node)
                drop_notice(declaration.node, "constant #{declaration.constant_name}") if annotated
                return []
              end
              # Guard 2: upstream types every constant it cannot infer as `untyped`, `X = Data.define(:a)` included,
              # and an `untyped` constant blocks the class or type the name really stands for.
              if !annotated && declaration.type.is_a?(::RBS::Types::Bases::Any)
                return data_like_declaration(declaration)
              end
              return [] if @skeleton
              if annotated &&
                 foreign?(declaration.node, "constant #{declaration.constant_name}",
                          [declaration.constant_name, declaration.type], within: @nesting.last)
                return []
              end

              [::RBS::AST::Declarations::Constant.new(
                name: declaration.constant_name, type: declaration.type, location: nil, comment: nil, annotations: []
              )]
            end

            def alias_declaration(declaration)
              return [] if @skeleton

              @annotated = true
              if singleton?(declaration.node)
                drop_notice(declaration.node, "alias #{declaration.new_name}")
                return []
              end

              module_alias = !declaration.annotation.is_a?(ruby_ast::Annotations::ClassAliasAnnotation)
              names = [declaration.new_name, declaration.old_name]
              known = declared?(declaration.old_name)
              # Still declared, by name only when the file declares no such class: a class whose annotation names an
              # undeclared alias does not build, and neither does an alias of an undeclared class.
              if foreign?(declaration.node, "alias #{declaration.new_name}", known ? [] : names, within: names.join(" = "))
                return [opaque_module(declaration.new_name, [])] if module_alias

                return [opaque_class(declaration.new_name, [], not_read: true)]
              end

              klass = module_alias ? ::RBS::AST::Declarations::ModuleAlias : ::RBS::AST::Declarations::ClassAlias
              [klass.new(new_name: declaration.new_name, old_name: declaration.old_name, location: nil, comment: nil,
                         annotations: [])]
            end

            # True when a `class` or `module` of the file has the name `name` stands for where the converter is. One in a
            # `class <<` counts, and a class that a constant or another alias names does not.
            def declared?(name)
              @declared ||= ExtrbsComments.declared_names(@parsed.declarations)
              return @declared.include?(name.to_s.delete_prefix("::")) if name.absolute?

              [nil, *@nesting].any? { |scope| @declared.include?([scope, name].compact.join("::")) }
            end

            # {#members} with the declaration's absolute name pushed, for the names an `@extrbs` payload resolves.
            # Also answers whether guard 1 dropped an annotated member of the declaration itself ({#drop_notice}).
            def nested_members(declaration)
              @nesting.push(ExtrbsComments.declaration_name(declaration, @nesting))
              @dropped.push(false)
              members = members(declaration)
              members += embedded_names(declaration.node.location, declaration.members) if @skeleton
              [members, @dropped.last]
            ensure
              @nesting.pop
              @dropped.pop
            end

            def members(declaration)
              declaration.members.flat_map do |member|
                case member
                when ruby_ast::Declarations::Base then declaration(member)
                when ->(_) { @skeleton } then []
                when ruby_ast::Members::DefMember then def_member(member)
                when ruby_ast::Members::MixinMember then mixin_member(member)
                when ruby_ast::Members::AttributeMember then attribute_member(member)
                when ruby_ast::Members::InstanceVariableMember then ivar_member(member)
                when ruby_ast::Members::ModuleSelfMember then [] # read by {#module_declaration}
                else raise UnknownNode, "unsupported inline member #{member.class}"
                end
              end
            end

            def def_member(member)
              node = member.node
              trailing = !endless_trailing_assertion(node).nil?
              written = !member.method_type.empty?
              @annotated ||= written
              tagged = @extrbs.tagged(member).any?
              # An `@extrbs` line on a member guard 1 drops is an annotation dropped with it, and says so.
              kind = def_kind(member, written || tagged)
              return [] if kind.nil?

              return [] if foreign?(node, "def #{member.name}", [member.name], annotated: written || tagged || trailing)

              trailing_notice(node) if trailing
              extrbs = tagged ? @extrbs.apply(member, @nesting.dup, neighbour_return: trailing) : nil
              method_type = extrbs&.method_type || member.method_type
              annotations, overloads = provenance(member, method_type)
              annotations += extrbs.annotations if extrbs
              if (written || tagged) && foreign?(node, "def #{member.name}", [*names_in(method_type), *annotations],
                                                 within: @nesting.last)
                annotations = inferred_markers
                overloads = [untyped_overload]
              end
              annotations += [Synthesizer::ANNOTATION_NOT_READ_ANNOTATION] if trailing || dropped_on?(node)
              visibility = @index.visibility(node)
              [::RBS::AST::Members::MethodDefinition.new(
                name: member.name, kind: kind, overloads: overloads,
                annotations: annotations.map { |string| ::RBS::AST::Annotation.new(string: string, location: nil) },
                location: nil, comment: nil, overloading: member.overloading?,
                visibility: kind == :singleton_instance || visibility == :public ? nil : visibility_of(visibility)
              )]
            end

            # Guard 1 for a `def`, and `module_function`.
            def def_kind(member, written)
              node = member.node
              case @index.context(node)
              when :self
                # `def self.x` inside `class << self` defines a method on the singleton's singleton.
                return drop_member(node, "def self.#{member.name}", written) if node.receiver

                # Upstream attributes the body of `class << self` to the enclosing class; once it declares such a
                # `def` `:singleton` itself, this flip has nothing left to do.
                return :singleton
              when :other, :rebound
                return drop_member(node, "def #{member.name}", written)
              end
              return :singleton_instance if member.kind == :instance && @index.module_function?(node)

              member.kind
            end

            # RBS expresses `private` only; a `protected` member stays public, as RBS declares it.
            def visibility_of(visibility)
              visibility == :private ? :private : nil
            end

            # ADR-141 WD4 — provenance read off the upstream AST rather than through a stand-in type: what the author
            # wrote is a contract, what upstream defaulted is not.
            #
            # - No annotation at all: upstream's `(?) -> untyped`, marked inferred-return and inferred-signature.
            # - A doc-style annotation (`# @rbs name: T`, `# @rbs return: T`): inferred-return when no return was
            #   written, and inferred-signature too when no parameter type was either (a block type alone does not
            #   count, as on the gem path).
            # - A method type (`#: () -> T`, `# @rbs () -> T`): neither; a written `untyped` is a contract.
            #
            # `method_type` is the member's, or the one its `@extrbs` lines declared slots in ({ExtrbsLines}).
            def provenance(member, method_type)
              annotations = method_type.type_annotations
              case annotations
              when nil
                [inferred_markers, method_type.overloads]
              when ruby_ast::Members::MethodTypeAnnotation::DocStyle
                doc_style_provenance(member, method_type, annotations)
              else
                hoist_overload_annotations(method_type.overloads)
              end
            end

            def doc_style_provenance(member, method_type, doc)
              markers = []
              if doc.return_type_annotation.nil?
                markers << Synthesizer::INFERRED_RETURN_ANNOTATION
                markers << Synthesizer::INFERRED_SIGNATURE_ANNOTATION if parameters_defaulted?(doc)
              end
              overloads = method_type.overloads
              overloads = overloads.map { |overload| untyped_parameters(overload) } if unrepresentable?(member.node)
              [markers, overloads]
            end

            def parameters_defaulted?(doc)
              params = doc.required_positionals + doc.optional_positionals + doc.trailing_positionals +
                       doc.required_keywords.values + doc.optional_keywords.values +
                       [doc.rest_positionals, doc.rest_keywords]
              params.none?(ruby_ast::Annotations::Base)
            end

            # A single written overload's own `%a{…}` (`#: %a{pure} () -> T`) is a member annotation on the gem path
            # (issue #998), and Rigor reads member annotations; several overloads keep theirs per overload.
            def hoist_overload_annotations(overloads)
              return [[], overloads] unless overloads.size == 1 && overloads.first.annotations.any?

              overload = overloads.first
              [overload.annotations.map(&:string),
               [::RBS::AST::Members::MethodDefinition::Overload.new(method_type: overload.method_type, annotations: [])]]
            end

            # Guard 3: upstream's doc-style builder keeps only plain required parameters, so `def m((a, b), c)` and
            # `def m(...)` would render with a wrong arity.
            def unrepresentable?(node)
              params = node.parameters
              return false if params.nil?

              params.keyword_rest.is_a?(::Prism::ForwardingParameterNode) ||
                (params.requireds + params.posts).any? { |param| !param.is_a?(::Prism::RequiredParameterNode) }
            end

            def untyped_parameters(overload)
              method_type = overload.method_type
              function = ::RBS::Types::UntypedFunction.new(return_type: method_type.type.return_type)
              ::RBS::AST::Members::MethodDefinition::Overload.new(
                annotations: overload.annotations, method_type: method_type.update(type: function, block: nil)
              )
            end

            # Guard 4: the unread trailing `#:` of an endless `def`, or nil. It states the return for an `@extrbs` line beside it.
            def endless_trailing_assertion(node)
              return nil unless node.end_keyword_loc.nil? && node.equal_loc

              comment = @comments.find do |candidate|
                location = candidate.location
                location.start_line == node.location.end_line && location.start_offset >= node.location.end_offset
              end
              text = comment&.location&.slice.to_s
              return nil unless text.start_with?("#:") && !GemReader::RDOC_DIRECTIVE_COMMENT.match?(text)

              @annotated = true
              text
            end

            def trailing_notice(node)
              written = Rigor::Source::Utf8Text.of(endless_trailing_assertion(node).to_s.strip)
              @notices << "the trailing `#{written}` on line #{node.location.end_line} annotates an endless `def`, " \
                          "which the built-in inline-RBS reader does not read, so `#{Rigor::Source::Utf8Text.of(node.name.name)}` was declared without " \
                          "it. Write the type above the `def` (`#: () -> T`), or set `reader: rbs-inline` in the " \
                          "rbs-inline plugin's config."
            end

            def mixin_member(member)
              @annotated ||= !member.annotation.nil?
              if singleton?(member.node)
                drop_notice(member.node, "#{member.node.name} #{member.module_name}") if member.annotation
                return []
              end

              args = member.type_args
              if member.annotation && foreign?(member.node, "#{member.node.name} #{member.module_name}",
                                               [member.module_name, *args], within: @nesting.last)
                if foreign_text([member.module_name])
                  @dropped[-1] = :mixin
                  return []
                end
                args = args.map { ::RBS::Types::Bases::Any.new(location: nil) }
              end

              klass = case member
                      when ruby_ast::Members::IncludeMember then ::RBS::AST::Members::Include
                      when ruby_ast::Members::ExtendMember then ::RBS::AST::Members::Extend
                      when ruby_ast::Members::PrependMember then ::RBS::AST::Members::Prepend
                      else raise UnknownNode, "unsupported inline mixin #{member.class}"
                      end
              [klass.new(name: member.module_name, args: args, annotations: [], location: nil, comment: nil)]
            end

            def attribute_member(member)
              typed = !member.type.nil?
              @annotated ||= typed
              kind = case @index.context(member.node)
                     when :self then :singleton
                     when :other, :rebound
                       return drop_member(member.node, "#{member.node.name} #{member.names.join(', ')}", typed) || []
                     else :instance
                     end
              type = member.type
              names = member.names.reject do |name|
                foreign?(member.node, "#{member.node.name} #{name}", [name], annotated: typed)
              end
              if names.any? && typed && foreign?(member.node, "#{member.node.name} #{names.join(', ')}", [type],
                                                 within: @nesting.last)
                type = nil
              end
              annotations = type ? [] : inferred_markers
              annotations += [Synthesizer::ANNOTATION_NOT_READ_ANNOTATION] if dropped_on?(member.node)
              names.flat_map do |name|
                attribute_nodes(member, name, kind, type || ::RBS::Types::Bases::Any.new(location: nil),
                                annotations.map { |string| ::RBS::AST::Annotation.new(string: string, location: nil) })
              end
            end

            # One RBS attribute per name. An `attr_accessor` whose reader and writer differ in visibility
            # (`private :name=`) is split into the two halves RBS can mark separately.
            def attribute_nodes(member, name, kind, type, annotations)
              reader, writer = @index.attribute_visibility(member.node, name).map { |vis| visibility_of(vis) }
              build = lambda do |klass, visibility|
                klass.new(name: name, type: type, ivar_name: nil, kind: kind, annotations: annotations, location: nil,
                          comment: nil, visibility: visibility)
              end
              case member
              when ruby_ast::Members::AttrReaderMember then [build.call(::RBS::AST::Members::AttrReader, reader)]
              when ruby_ast::Members::AttrWriterMember then [build.call(::RBS::AST::Members::AttrWriter, writer)]
              when ruby_ast::Members::AttrAccessorMember
                if reader == writer
                  [build.call(::RBS::AST::Members::AttrAccessor, reader)]
                else
                  [build.call(::RBS::AST::Members::AttrReader, reader), build.call(::RBS::AST::Members::AttrWriter, writer)]
                end
              else raise UnknownNode, "unsupported inline attribute #{member.class}"
              end
            end

            def ivar_member(member)
              @annotated = true
              return [] if foreign?(member.annotation, "@rbs #{member.name}", [member.name, member.type],
                                    within: @nesting.last)

              [::RBS::AST::Members::InstanceVariable.new(name: member.name, type: member.type, location: nil, comment: nil)]
            end

            # True when a declaration of a converted file ({Utf8Source}) involves a name or a text that is not ASCII
            # (#4245), with a notice when an annotation is dropped for it. In the file it is another name than the UTF-8
            # one the declaration would have, so the annotation would bind to nothing, or to a class nothing is one of. A
            # `def` or an `attr_*` with such a name is left out, in silence with no annotation (`annotated: false`).
            #
            # With `within:`, the name of the class the annotation is on or in, an annotation that involves no such text
            # itself is reported when that name does: it is declared for a reader of the UTF-8 name, and the file's own
            # class does not read it.
            def foreign?(node, spelling, written, annotated: true, within: nil)
              return false if @encoding.nil?

              foreign = foreign_text(written)
              enclosing = foreign_text([within]) if foreign.nil?
              return !foreign.nil? if !annotated || (foreign.nil? && enclosing.nil?)

              @dropped[-1] ||= true unless @dropped.empty?
              result = foreign ? "was DROPPED" : "is not read in this file"
              @notices << "the annotation of `#{spelling}` on line #{node.location.start_line} #{result}: " \
                          "`#{foreign || enclosing}` is not ASCII, and the file is #{@encoding}, not UTF-8 as RBS is. " \
                          "Save the file as UTF-8 to have it read."
              !foreign.nil?
            end

            def foreign_text(written)
              written.compact.map(&:to_s).find { |text| !text.ascii_only? || text.match?(ESCAPED_CHARACTER) }
            end

            # The markers of a member no annotation types: the engine infers it from the source.
            def inferred_markers
              [Synthesizer::INFERRED_RETURN_ANNOTATION, Synthesizer::INFERRED_SIGNATURE_ANNOTATION]
            end

            # The `(?) -> untyped` of a method with no annotation.
            def untyped_overload
              untyped = ::RBS::Types::Bases::Any.new(location: nil)
              ::RBS::AST::Members::MethodDefinition::Overload.new(
                annotations: [],
                method_type: ::RBS::MethodType.new(type_params: [], block: nil, location: nil,
                                                   type: ::RBS::Types::UntypedFunction.new(return_type: untyped))
              )
            end

            # What binds by name in a method type: its types, its type parameters' bounds, its `%a{…}` payloads and its keywords. A positional parameter's name does not.
            def names_in(method_type)
              method_type.overloads.flat_map do |overload|
                payloads = overload.annotations.map(&:string)
                bounds = overload.method_type.type_params
                functions = [overload.method_type.type, overload.method_type.block&.type]
                functions.grep(::RBS::Types::Function).flat_map do |function|
                  function.required_keywords.keys + function.optional_keywords.keys
                end + overload.method_type.each_type.to_a + bounds + payloads
              end
            end

            def singleton?(node)
              !@index.context(node).nil?
            end

            # Drops a member guard 1 cannot place, with a notice when the author wrote an annotation on it. Returns nil,
            # so a caller computing a kind can `return` it.
            def drop_member(node, spelling, annotated)
              drop_notice(node, spelling) if annotated
              nil
            end

            def drop_declaration(declaration, spelling)
              drop_notice(declaration.node, spelling) if annotated_subtree?(declaration)
              []
            end

            # `def self.x` is the way out of `class << self` only. Out of `class << obj`, a nested singleton class or a
            # rebinding block inside one, the member is not the class's own singleton method, so `.rbs` is.
            def drop_notice(node, spelling)
              @annotated = true
              @dropped[-1] ||= true unless @dropped.empty?
              where, move = case @index.context(node)
                            when :self then ["`class << self`", "Move it out of the singleton class (`def self.x`)"]
                            when :rebound
                              ["a block that runs with another `self` (`instance_eval`, `class_eval` on a receiver, " \
                               "`class_methods`, `refine`, `Class.new`, …)", DECLARE_IN_RBS]
                            else
                              ["a `class << <expression>` body or a block that runs with another `self` inside a " \
                               "singleton class", DECLARE_IN_RBS]
                            end
              spelling = Rigor::Source::Utf8Text.of(spelling)
              @notices << "`#{spelling}` on line #{node.location.start_line} stands inside #{where}, which the built-in " \
                          "inline-RBS reader cannot attribute to the right receiver, so its annotation was not read. " \
                          "#{move}, or set `reader: rbs-inline` in the rbs-inline plugin's config."
            end

            def annotated_subtree?(declaration)
              declaration.members.any? do |member|
                case member
                when ruby_ast::Declarations::ClassDecl, ruby_ast::Declarations::ModuleDecl
                  annotated_subtree?(member)
                when ruby_ast::Members::DefMember then !member.method_type.empty?
                when ruby_ast::Members::AttributeMember then !member.type.nil?
                when ruby_ast::Members::MixinMember then !member.annotation.nil?
                when ruby_ast::Declarations::ConstantDecl then !member.type_annotation.nil?
                else true
                end
              end
            end

            # Guard 2 for `X = Data.define(...)` / `X = Struct.new(...)`: the class the gem reader synthesizes
            # ({DataLike}). Any other untyped constant names no type and is left out silently.
            def data_like_declaration(declaration)
              call = DataLike.call_of(declaration.node)
              return [] if call.nil?

              data_like = DataLike.new(call, @comments, ascii: !@encoding.nil?)
              return inexact_data_like(declaration, call) unless data_like.exact?

              class_declaration = data_like.declaration(declaration.constant_name)
              @annotated ||= data_like.annotated?
              @notices.concat(data_like.notices)
              if data_like.annotated? &&
                 foreign?(declaration.node, "#{declaration.constant_name} = #{call.receiver.name}.#{call.name}(…)",
                          [declaration.constant_name, *data_like.types], within: @nesting.last)
                return [opaque_class(declaration.constant_name, [], not_read: true)]
              end

              [class_declaration]
            end

            # A member list `DataLike` cannot read exactly (`Data.define(*FIELDS)`) is declared opaque: the gem's class
            # would claim a `new` that takes no argument, and leaving the name out fails the build of a class whose
            # annotation names it.
            def inexact_data_like(declaration, call)
              name = declaration.constant_name
              printed = Rigor::Source::Utf8Text.of(name.to_s)
              @notices << "`#{printed} = #{call.receiver.name}.#{call.name}(…)` on line " \
                          "#{declaration.node.location.start_line} does not name its members as literal symbols " \
                          "an `.rbs` file can hold, so " \
                          "the built-in inline-RBS reader declares `#{printed}` by name only, and its members and `new` " \
                          "read as untyped. Declare `#{printed}` in an `.rbs` file to type them."
              [opaque_class(name, [])]
            end

            def opaque_class(name, type_params, not_read: false)
              strings = [Synthesizer::OPAQUE_ANNOTATION]
              strings << Synthesizer::ANNOTATION_NOT_READ_ANNOTATION if not_read
              ::RBS::AST::Declarations::Class.new(
                name: name, type_params: type_params, super_class: nil, members: [], location: nil, comment: nil,
                annotations: strings.map { |string| ::RBS::AST::Annotation.new(string: string, location: nil) }
              )
            end

            def opaque_module(name, type_params)
              ::RBS::AST::Declarations::Module.new(
                name: name, type_params: type_params, self_types: [], members: [], location: nil, comment: nil,
                annotations: [Synthesizer::OPAQUE_ANNOTATION, Synthesizer::ANNOTATION_NOT_READ_ANNOTATION]
                             .map { |string| ::RBS::AST::Annotation.new(string: string, location: nil) }
              )
            end

            # A member, attribute or constant carrying, on its own line or in the comment block right above it, an
            # annotation upstream reported and dropped (`# @rbs override`, `#: (Integer -> String`).
            def dropped_on?(node)
              return false if @dropped_lines.empty?

              line = node.location.start_line
              return true if @dropped_lines.include?(line)

              own_line = own_line_comments
              line -= 1
              while own_line.include?(line)
                return true if @dropped_lines.include?(line)

                line -= 1
              end
              false
            end

            def own_line_comments
              @own_line_comments ||= @comments.filter_map do |comment|
                comment.location.start_line if comment.location.start_line_slice.strip.empty?
              end.to_set
            end

            # Guard 5's superclass for a skeleton class: none when the code writes none, the `@rbs inherits` tag's
            # when it names the class the code names, and `:uncertain` otherwise, which declares the class opaque. A
            # superclass the code writes with no tag is not stated: it may need type arguments only the tag gives
            # (`< Array`), or disagree with an `.rbs` declaration of the class.
            def skeleton_super(node, super_class)
              inherits = tags(node, INHERITS_TAG).first
              return super_class if inherits.nil? && super_class.nil?
              return :uncertain if inherits.nil?

              inherited_super(inherits, super_class) || :uncertain
            end

            # Guard 5's type parameters for a skeleton class or module: the ones its `@rbs generic` tags write, in
            # order (`[]` for none), so that `Box[Integer]` elsewhere names a class of the right arity; nil when a
            # tag does not parse as an RBS type parameter, or names what {#foreign?} drops, which declares the class
            # opaque.
            def skeleton_type_params(node)
              written = tags(node, GENERIC_TAG)
              return [] if written.empty?

              return nil if @encoding && !written.all?(&:ascii_only?)

              _, _, decls = ::RBS::Parser.parse_signature("class Generic[#{written.join(', ')}]\nend\n")
              decls.first.type_params
            rescue ::RBS::BaseError
              nil
            end

            # What each `pattern` tag in the comment block directly above `node` writes, top to bottom.
            def tags(node, pattern)
              by_line = @comments.to_h { |comment| [comment.location.start_line, comment.location.slice] }
              found = []
              line = node.location.start_line - 1
              while (text = by_line[line])
                match = pattern.match(text)
                found.unshift(match[1]) if match
                line -= 1
              end
              found
            end

            # Guard 5 for the names an `@rbs!` block declares (`# @rbs!` then `#   class Entry …`, `#   type state =
            # …`, `#   interface _Each …`), which the built-in parser does not read: each is declared by name, with its
            # written type parameters, as an opaque class or module, an empty interface, or an alias of `untyped`, so an
            # annotation elsewhere that names it resolves. `location` is the declaration whose body the block stands
            # in directly (nil for the top level), `nested` its nested declarations, whose own blocks are theirs.
            def embedded_names(location, nested)
              inner = nested.grep(ruby_ast::Declarations::ClassDecl) + nested.grep(ruby_ast::Declarations::ModuleDecl)
              embedded_blocks.flat_map do |line, text|
                next [] if location && !(location.start_line..location.end_line).cover?(line)
                if inner.any? { |decl| (decl.node.location.start_line..decl.node.location.end_line).cover?(line) }
                  next []
                end

                embedded_declarations(text)
              end
            end

            # `[line, RBS text]` per `@rbs!` block: the tag line's text after `@rbs!` and the own-line comment lines
            # directly below it, up to the next tag.
            def embedded_blocks
              @embedded_blocks ||= begin
                by_line = @comments.select { |comment| own_line_comments.include?(comment.location.start_line) }
                                   .to_h { |comment| [comment.location.start_line, comment.location.slice] }
                by_line.filter_map do |line, text|
                  head = EMBEDDED_TAG.match(text) or next
                  body = [head[1]]
                  following = line + 1
                  while (more = by_line[following]) && CONTINUATION.match?(more)
                    body << more.delete_prefix("#")
                    following += 1
                  end
                  [line, body.join("\n")]
                end
              end
            end

            def embedded_declarations(text)
              _, _, decls = ::RBS::Parser.parse_signature("module Embedded\n#{text}\nend\n")
              decls.first.members.filter_map { |decl| embedded_declaration(decl) }
            rescue ::RBS::BaseError
              []
            end

            def embedded_declaration(decl)
              case decl
              when ::RBS::AST::Declarations::Class then opaque_class(decl.name, decl.type_params, not_read: true)
              when ::RBS::AST::Declarations::Module then opaque_module(decl.name, decl.type_params)
              when ::RBS::AST::Declarations::Interface
                ::RBS::AST::Declarations::Interface.new(
                  name: decl.name, type_params: decl.type_params, members: [], annotations: [], location: nil,
                  comment: nil
                )
              when ::RBS::AST::Declarations::TypeAlias
                ::RBS::AST::Declarations::TypeAlias.new(
                  name: decl.name, type_params: decl.type_params, type: ::RBS::Types::Bases::Any.new(location: nil),
                  annotations: [], location: nil, comment: nil
                )
              end
            end

            # The superclass an `@rbs inherits` tag writes, when it names the class the code names; nil otherwise.
            def inherited_super(tag, super_class)
              return nil if super_class.nil?

              type = ::RBS::Parser.parse_type(tag)
              return nil unless type.is_a?(::RBS::Types::ClassInstance) && type.name == super_class.name

              ::RBS::AST::Declarations::Class::Super.new(name: type.name, args: type.args, location: nil)
            rescue ::RBS::BaseError
              nil
            end
          end
        end
      end
    end
  end
end
