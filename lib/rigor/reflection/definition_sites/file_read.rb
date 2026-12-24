# frozen_string_literal: true

require "digest"
require "prism"

require_relative "../../source/node_children"
require_relative "../../inference/declaration_walk"
require_relative "../../inference/scope_indexer"
require_relative "../../source/project_parse"
require_relative "../../source/symbol_name"

module Rigor
  module Reflection
    class DefinitionSites
      # One declaring file as {DefinitionSites} reads it: the bytes in hand, their own SHA-256, and one parse of
      # them. {.load} answers nil unless that digest is the bundle's, so every node here was parsed from the bytes
      # the fold's rows were measured in.
      #
      # Nothing here reads a project-wide table: the file's own bundle and its own parse are the only inputs.
      class FileRead
        CONCERN_BLOCKS = %i[included prepended class_methods].freeze
        CONCERN_PATH = %w[ActiveSupport Concern].freeze
        # What a constant write's value may not hold for the concern-shape test to read the write as inert: each
        # can run code against the module (`X = define_method(:greet) { }`, `X = (def greet; end)`).
        ACTIVE_NODES = [Prism::SelfNode, Prism::DefNode, Prism::ClassNode, Prism::ModuleNode,
                        Prism::SingletonClassNode, Prism::SuperNode, Prism::ForwardingSuperNode,
                        Prism::YieldNode].freeze
        ATTR_CALLS = %i[attr attr_reader attr_writer attr_accessor].freeze
        DYNAMIC_CONSTANT_CALLS = %i[const_set autoload].freeze
        private_constant :CONCERN_BLOCKS, :CONCERN_PATH, :ACTIVE_NODES, :ATTR_CALLS, :DYNAMIC_CONSTANT_CALLS

        # The `class` / `module` headers of a file under the names the declaration walk keys their bodies by, and the
        # constant writes that create a class or module (`K = Class.new`, `S = Struct.new(:a)`).
        class HeaderCollector
          include Inference::DeclarationWalk::Collector

          attr_reader :headers

          def initialize
            @headers = []
          end

          def on_declaration(node, _context, body_context)
            name = body_context.prefix.join("::")
            @headers << [name, node].freeze unless name.empty?
            Inference::DeclarationWalk::DESCEND
          end

          def on_constant_write(node, context)
            rules = Inference::DeclarationWalk::Rules
            rvalue = rules.meta_new_rvalue(node)
            if rvalue && rules.meta_new_constant_rvalue?(rvalue)
              prefix = rules.meta_new_child_prefix(node, context.prefix, context.self_owner)
              @headers << [prefix.join("::"), node].freeze if prefix && !prefix.empty?
            end
            Inference::DeclarationWalk::DESCEND
          end
        end
        private_constant :HeaderCollector

        # Where `self` and `Module.nesting` change in a file, from the declaration walk's own contexts: one row
        # `[start, finish, nesting, side]` per `class` / `module` body and per `def`. `nesting` is the walk's chain
        # there (nil below a header that renders no name), read under the variants the def-nesting table is
        # recorded with, so a `def`'s row is the chain the typer reads for its body. `side` is `:instance` in a
        # receiverless `def` outside `class <<`, `:singleton` in a class body, a `def self.x` and a `def` of a
        # `class <<` body, and nil for a `def` on any other receiver.
        class PlaceCollector
          include Inference::DeclarationWalk::Collector

          VARIANTS = Inference::ScopeIndexer::DefNestingsCollector::VARIANTS

          attr_reader :places

          def initialize
            @places = []
          end

          def on_declaration(node, _context, body_context)
            body = node.body
            note(body.location, body_context.nesting, :singleton) if body
            Inference::DeclarationWalk::DESCEND
          end

          def on_def(node, context)
            receiver = node.receiver
            side = :instance if receiver.nil? && !context.singleton_cref
            side ||= :singleton if receiver.nil? || receiver.is_a?(Prism::SelfNode)
            note(node.location, context.nesting, side)
            Inference::DeclarationWalk::DESCEND
          end

          private

          def note(location, nesting, side)
            @places << [location.start_offset, location.end_offset, nesting, side].freeze
          end
        end
        private_constant :PlaceCollector

        attr_reader :path, :digest

        # @param bytes — the bytes to read `path` as: the open buffer's, or the file's on disk.
        # @return the read, or nil when `bytes` is nil or is not the content `digest` was taken from.
        def self.load(path, digest, bytes)
          return nil if bytes.nil?

          own = Digest::SHA256.hexdigest(bytes)
          own == digest ? new(path, own, bytes) : nil
        end

        def initialize(path, digest, bytes)
          @path = path
          @digest = digest
          @parsed = Source::ProjectParse.parse(bytes, filepath: path)
          @context = Inference::ScopeIndexer::ParseContext.of(@parsed)
          @defs_by_id = {}
          @defs_by_range = {}
          @placed = {}.compare_by_identity
          @nested = {}.compare_by_identity
          @object_defs = {}.compare_by_identity
          @dynamic_constants = []
          @attrs = Hash.new { |table, header| table[header] = [] }.compare_by_identity
          index(@parsed.value, nil, nil)
        end

        # The `def` a handle row `[node_id, name, fingerprint, nesting]` names, or nil. The node must carry the
        # row's name, source fingerprint and lexical nesting; there is no fallback by name.
        def strict_def(row)
          node_id, name, fingerprint, nesting = row
          node = @defs_by_id[node_id]
          return nil unless node && node.name.to_s == name
          return nil unless Inference::ScopeIndexer::ParseContext.def_fingerprint(node, @context) == fingerprint

          nestings[node] == nesting ? node : nil
        end

        # The `def` whose source range is exactly `[start, finish)`, or nil (a range row over a method-name literal).
        def def_at(start, finish) = @defs_by_range[[start, finish]]

        # Whether `node` is a direct statement of an `included`, `prepended` or `class_methods` block that is
        # itself a direct statement of a module body holding `extend ActiveSupport::Concern`: the one block whose
        # `def`s land on a class the tables can name (an includer of the module, or its `ClassMethods`).
        def concern_block_def?(node) = @placed.key?(node)

        # The side of the includer a concern block's `def` lands on: `:singleton` for a `def` of a `class_methods`
        # block and for a `def self.x` of an `included` or `prepended` one, else `:instance`. Nil for any other
        # `def`.
        def concern_block_side(node) = @placed[node]

        # The name the file's rows give the class or module whose method table a nested `def` writes: a
        # receiverless `def` written in another `def`, with nothing but `def`s between it and a `class` / `module`
        # body, defines an instance method of that class when the outer `def` runs. Nil for any other `def`: one
        # below a block, a lambda or a `class <<`, where the tree does not say whose method table is written.
        def nested_def_owner(node)
          header = @nested[node]
          header && headers.find { |_declared, declaring| declaring.equal?(header) }&.fetch(0)
        end

        # Whether `node` is a receiverless `def` written as a direct statement of a `class << expr` body for an
        # `expr` other than `self`: a singleton method of that object.
        def object_singleton_def?(node) = @object_defs.key?(node)

        # Whether a call in the file gives a constant of this name by a literal: `const_set(:X, …)` or
        # `autoload :X, …`, on any receiver. No table records which namespace it lands in.
        def dynamic_constant?(name) = @dynamic_constants.include?(name.to_sym)

        # Whether an `attr`, `attr_reader`, `attr_writer` or `attr_accessor` call names `base` by a literal, in a
        # body of the class or module the file's rows call `owner`, or where no body places it (a call with a
        # receiver, at the top level, or below a `class <<`, a `def` or a block of any class). By name only: it
        # does not tell a reader from a writer.
        def attr_declared?(owner, base)
          return true if @attrs[nil].include?(base)

          headers.any? { |declared, node| declared == owner && @attrs[node].include?(base) }
        end

        # `[nesting, side]` of the innermost `class` / `module` body or `def` that holds byte `offset`
        # ({PlaceCollector}), `[[], :singleton]` at the top level. The rows are in the walk's order, outermost
        # first, so of two rows of one range (a body that is one `def`) the later one is the inner.
        def place_at(offset)
          holding = declaration_tables.fetch(2).select { |start, finish, *| offset.between?(start, finish) }
          _start, _finish, nesting, side = holding.reverse.min_by { |start, finish, *| finish - start }
          holding.empty? ? [EMPTY, :singleton] : [nesting, side]
        end

        # The 1-based line of byte `offset` of the read bytes.
        def line_of(offset) = @parsed.source.line(offset)

        # The nodes that write the constant the file's rows call `name`, under the names the publication census
        # files them by, in source order: a write, an operator write or a multiple-assignment target.
        def constant_writes_of(name)
          constant_positions.fetch(name, EMPTY)
        end

        # `[[qualified name, node], ...]` in source order: a `Prism::ClassNode`, a `Prism::ModuleNode`, or the
        # constant write that creates the class.
        def headers = declaration_tables.first

        # Whether every direct statement of `header`'s body is one the concern-shape test admits (a constant write
        # of an inert value, a nested declaration, `extend ActiveSupport::Concern`, an `included` / `prepended` /
        # `class_methods` block). Any other statement, and a body that is not a plain statement list, answers
        # false.
        def concern_statements?(header)
          statements = body_statements(header)
          return false if statements.nil?

          own = header.constant_path.respond_to?(:name) ? header.constant_path.name : nil
          statements.all? do |statement|
            nested_declaration?(statement) || concern_extend?(statement) || concern_block?(statement) ||
              inert_constant_write?(statement, own)
          end
        end

        # Whether `header`'s body holds `extend ActiveSupport::Concern` as a direct statement.
        def concern_extend_in?(header) = (body_statements(header) || EMPTY).any? { |node| concern_extend?(node) }

        private

        EMPTY = [].freeze
        private_constant :EMPTY

        def nestings = declaration_tables.fetch(1)

        def constant_positions
          @constant_positions ||= {}.tap do |positions|
            Inference::ScopeIndexer::ConstantTables.constant_write_census(@parsed.value, positions: positions)
          end
        end

        # One declaration walk for the three tables: the headers, the `Module.nesting` each `def` is written
        # under, from the collector the bundle's handle rows were recorded with, and the places.
        def declaration_tables
          @declaration_tables ||= begin
            headers = HeaderCollector.new
            nestings = Inference::ScopeIndexer::DefNestingsCollector.new
            places = PlaceCollector.new
            Inference::DeclarationWalk.run(@parsed.value, [headers, nestings, places],
                                           Inference::DeclarationWalk::Context.root(nesting: EMPTY))
            [headers.headers.freeze, nestings.table, places.places.freeze].freeze
          end
        end

        # `body` is the `class` / `module` node whose direct body the walk is in, nil once a `class <<`, a `def` or
        # a block stands between. `lexical` is that node kept through `def`s: a `def` met below one writes the
        # method table of `lexical` ({#nested_def_owner}; a `def` of the body itself has a row of its own and is
        # never asked).
        def index(node, body, lexical)
          case node
          when Prism::DefNode
            note_def(node, lexical)
            body = nil
          when Prism::ModuleNode, Prism::ClassNode
            place_block_defs(node) if node.is_a?(Prism::ModuleNode)
            body = lexical = node
          when Prism::SingletonClassNode, Prism::BlockNode, Prism::LambdaNode
            note_object_defs(node)
            body = lexical = nil
          when Prism::CallNode then note_call(node, body)
          end
          node.rigor_each_child { |child| index(child, body, lexical) }
        end

        def note_object_defs(node)
          return unless node.is_a?(Prism::SingletonClassNode) && !node.expression.is_a?(Prism::SelfNode)

          statements = node.body.is_a?(Prism::StatementsNode) ? node.body.body : EMPTY
          statements.each do |statement|
            @object_defs[statement] = true if statement.is_a?(Prism::DefNode) && statement.receiver.nil?
          end
        end

        def note_def(node, lexical)
          @defs_by_id[node.node_id] = node
          @defs_by_range[[node.location.start_offset, node.location.end_offset].freeze] = node
          @nested[node] = lexical if lexical && node.receiver.nil?
        end

        def note_call(call, body)
          note_attr(call, body)
          return unless DYNAMIC_CONSTANT_CALLS.include?(call.name)

          name = call.arguments&.arguments&.fetch(0, nil)
          return unless name.is_a?(Prism::SymbolNode) || name.is_a?(Prism::StringNode)

          constant = Source::SymbolName.of(name.unescaped)
          @dynamic_constants << constant if constant
        end

        def note_attr(call, body)
          return unless ATTR_CALLS.include?(call.name)

          names = (call.arguments&.arguments || EMPTY).filter_map do |argument|
            literal = argument.is_a?(Prism::SymbolNode) || argument.is_a?(Prism::StringNode)
            Source::SymbolName.of(argument.unescaped) if literal
          end
          @attrs[call.receiver.nil? ? body : nil].concat(names)
        end

        def place_block_defs(header)
          return unless concern_extend_in?(header)

          body_statements(header).each do |statement|
            next unless concern_block?(statement)

            singleton = statement.name == :class_methods
            block_statements(statement.block).each do |node|
              @placed[node] = singleton || node.receiver ? :singleton : :instance if node.is_a?(Prism::DefNode)
            end
          end
        end

        # The direct statements of a header's body: `[]` for no body, nil for a body with a `rescue` or `ensure`.
        def body_statements(header)
          body = header.body
          return EMPTY if body.nil?

          body.is_a?(Prism::StatementsNode) ? body.body : nil
        end

        def block_statements(block)
          body = block.body
          body.is_a?(Prism::StatementsNode) ? body.body : EMPTY
        end

        def nested_declaration?(node) = node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)

        def concern_extend?(node)
          return false unless receiverless_call?(node, :extend) && node.block.nil?

          arguments = node.arguments&.arguments || EMPTY
          arguments.size == 1 && constant_segments(arguments.first) == CONCERN_PATH
        end

        def concern_block?(node)
          node.is_a?(Prism::CallNode) && node.receiver.nil? && CONCERN_BLOCKS.include?(node.name) &&
            node.arguments.nil? && node.block.is_a?(Prism::BlockNode)
        end

        def receiverless_call?(node, name) = node.is_a?(Prism::CallNode) && node.receiver.nil? && node.name == name

        # `["ActiveSupport", "Concern"]` for `ActiveSupport::Concern` and `::ActiveSupport::Concern`, else nil.
        def constant_segments(node)
          case node
          when Prism::ConstantReadNode then [node.name.to_s]
          when Prism::ConstantPathNode
            return nil if node.name.nil?
            return [node.name.to_s] if node.parent.nil?

            parent = constant_segments(node.parent)
            parent && (parent + [node.name.to_s])
          end
        end

        def inert_constant_write?(node, own_name)
          node.is_a?(Prism::ConstantWriteNode) && inert?(node.value, own_name)
        end

        # A value that calls nothing on the module: no `self`, no receiverless call, no definition, and no
        # constant spelled as the module's own name.
        def inert?(node, own_name)
          return false if ACTIVE_NODES.any? { |klass| node.is_a?(klass) }
          return false if node.is_a?(Prism::CallNode) && node.receiver.nil?
          return false if own_name && node.respond_to?(:name) && node.name == own_name &&
                          (node.is_a?(Prism::ConstantReadNode) || node.is_a?(Prism::ConstantPathNode))

          inert = true
          node.rigor_each_child { |child| inert &&= inert?(child, own_name) }
          inert
        end
      end
    end
  end
end
