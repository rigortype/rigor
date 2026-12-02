# frozen_string_literal: true

require "prism"

require_relative "local_binding/reflective_spelling"

module Rigor
  module Reflection
    # Issue #3561 (#143 S1) — one local variable, parameter or block parameter of a parsed file, as Prism scopes it:
    # the scope that owns it, its declaration, and every occurrence of it in source order. It reads the Prism tree
    # alone: no discovery fold, no typing.
    #
    # A binding is a name in one local scope: a program, a `def`, a `class` / `module` / `class << x` body, a block or
    # a lambda. Prism resolves each read and write to its scope by `depth` (how many block or lambda scopes up), so
    # a block parameter shadows an outer local, a write in a block to an outer local is an occurrence of the outer
    # binding, and a `def` or `class` body sees nothing outside it. The declaration is the binding's declaring
    # occurrence (a parameter, a block-local `|;x|`, a write, an operator write, an assignment target) with the
    # smallest offset. That is source order by design: it is the order Ruby's parser reads a scope in, except that
    # the parser reads a heredoc body's interpolation before the code that follows the heredoc's opener on its line
    # (in `foo(<<~A, y)` whose body holds `#{y = 2}`, the argument `y` already reads the local).
    #
    # A regexp named capture (`/(?<x>.)/ =~ s`) declares `x` at the name inside the regexp. Prism gives the name's
    # location only for a regexp with no escape; otherwise the name is found in the regexp's text, and when that text
    # does not hold `(?<x>` or `(?'x'` exactly once the occurrence is the whole regexp, marked `approximate`.
    #
    # The implicit block parameters are not bindings: the implicit `it` (an `ItLocalVariableReadNode`, by node type,
    # never by name) and the numbered parameters `_1`..`_9` answer `:implicit_local` from {.at}. An `it` that reads
    # an ordinary local named `it` is an ordinary read.
    #
    # `...` and an anonymous `*`, `**` or `&` parameter are bindings with the names `:"..."`, `:*`, `:**` and `:&`;
    # an occurrence of `...` as an argument is an occurrence of the `...` parameter. An anonymous `*`, `**` or `&`
    # argument is not resolved (it shares its node with patterns and multiple assignment), so it is no occurrence.
    #
    # Shared with local rename (#2730 R1, ADR-136): {.index} answers every binding of a tree, {#occurrences} every
    # spelling of one, with its role and how many block scopes below the owning scope it stands, and
    # {#reflective?} whether the owning scope's text may read or write locals by name.
    class LocalBinding
      # One spelling of a binding. `start_offset` / `end_offset` are the byte range of the name alone; `node` is the
      # Prism node it was read from, whose location is the whole construct (`x = 1`, `o: 1`). `role` is one of
      # `:parameter`, `:block_local`, `:write`, `:operator_write`, `:target`, `:read`, `:forwarding`. `depth` is the
      # number of block or lambda scopes between the occurrence and the owning scope: 0 in the scope itself.
      # `shorthand` is true for a name that is also a hash key: `f(x:)` reads `x`, `in {a:}` targets `a`.
      # `approximate` is true when the range is not the name: a named capture whose name the regexp's text does not
      # locate, whose range is the whole regexp. {.at} never matches an approximate occurrence under a cursor.
      Occurrence = Data.define(:node, :role, :start_offset, :end_offset, :depth, :shorthand, :approximate) do
        def initialize(shorthand: false, approximate: false, **) = super

        def declaring? = DECLARING_ROLES.include?(role)
      end

      # The roles that can introduce a binding. A read never does.
      DECLARING_ROLES = %i[parameter block_local write operator_write target].freeze

      # The parameter node types, mapped to the kind {#kind} reports for a binding they declare.
      PARAMETER_KINDS = {
        Prism::RequiredParameterNode => :required,
        Prism::OptionalParameterNode => :optional,
        Prism::RestParameterNode => :rest,
        Prism::RequiredKeywordParameterNode => :keyword_required,
        Prism::OptionalKeywordParameterNode => :keyword_optional,
        Prism::KeywordRestParameterNode => :keyword_rest,
        Prism::BlockParameterNode => :block,
        Prism::ForwardingParameterNode => :forwarding
      }.freeze

      # Calls that may read or write a local by name, or run code that does. Matched by method name whatever the
      # receiver, so a `Proc#binding` call marks the scope too. {ReflectiveSpelling} holds the whole rule.
      REFLECTIVE_CALLS = ReflectiveSpelling::CALLS

      # Calls that run a string of code in the caller's binding: as a call, reflective only with an argument.
      CODE_EVALUATORS = ReflectiveSpelling::CODE_EVALUATORS

      # Calls that define a method from a block: a `super` in the block is a call of the method they name.
      BLOCK_DEFINERS = %i[define_method define_singleton_method].freeze
      private_constant :BLOCK_DEFINERS

      # Not seen: a binding that leaves the scope (a proc's `.binding` passed to a method that reads it), a reflective
      # name the source does not spell as a literal (`send(name)`), and a reader of local names in another file
      # (`NameError#local_variables`, a `TracePoint` or `ERB` set up elsewhere).

      # The scopes a local cannot be seen across. A block or lambda scope can see its enclosing scope's locals.
      HARD_SCOPES = [Prism::ProgramNode, Prism::DefNode, Prism::ClassNode, Prism::ModuleNode,
                     Prism::SingletonClassNode].freeze
      private_constant :HARD_SCOPES

      NUMBERED_PARAMETER = /\A_[1-9]\z/
      private_constant :NUMBERED_PARAMETER

      ANONYMOUS_NAMES = %i[... * ** &].freeze
      private_constant :ANONYMOUS_NAMES

      attr_reader :name, :scope_node

      # Every binding of the tree under `root`, in the order their first occurrence was met.
      def self.index(root) = Walker.new.walk(root)

      # What the name under byte `offset` of the tree under `root` refers to: a {LocalBinding}, `:implicit_local` for
      # the implicit `it` or a numbered parameter, or nil when no local, parameter or block parameter is under it.
      # An offset at the end of an identifier addresses that name, as a cursor right after a word does; the anonymous
      # `*`, `**`, `&` and `...` are addressed only from inside.
      def self.at(root, offset)
        walker = Walker.new
        bindings = walker.walk(root)
        name_at(bindings, walker.implicit) { |start, finish, _| start <= offset && offset < finish } ||
          name_at(bindings, walker.implicit) { |_start, finish, identifier| identifier && finish == offset }
      end

      def self.name_at(bindings, implicit)
        return :implicit_local if implicit.any? { |range| yield(range.begin, range.end, true) }

        bindings.find do |binding|
          identifier = !ANONYMOUS_NAMES.include?(binding.name)
          binding.occurrences.any? do |occ|
            !occ.approximate && yield(occ.start_offset, occ.end_offset, identifier)
          end
        end
      end
      private_class_method :name_at

      def initialize(name:, scope_node:)
        @name = name
        @scope_node = scope_node
        @occurrences = []
        @reflective = false
        @reflective_sites = []
      end

      # Every occurrence, in source order.
      def occurrences = @occurrences.sort_by(&:start_offset)

      # The occurrence that declares the binding, or nil when none does (no occurrence declares; Ruby has no such
      # binding).
      def declaration = occurrences.find(&:declaring?)

      # The parameter kind (see {PARAMETER_KINDS}) when the declaration is a parameter, `:block_local` for `|;x|`,
      # else `:local`.
      def kind
        declared = declaration
        return :local if declared.nil?
        return :block_local if declared.role == :block_local

        PARAMETER_KINDS.fetch(declared.node.class, :local)
      end

      # True when the binding's locals may be read or written by a name no occurrence spells. That holds when the
      # owning scope, or a block or lambda inside it,
      # - calls a {REFLECTIVE_CALLS} name, or a {CODE_EVALUATORS} name with an argument, on any receiver;
      # - holds a literal symbol or string naming either (`send(:eval, …)`, `method(:binding)`, `&:local_variables`);
      # - calls `super` inside a `def`, or a `define_method` block, of such a name: the inherited method runs in
      #   that frame.
      #
      # It also holds for the program scope's locals when the file names `TOPLEVEL_BINDING` or `ERB`, and for every
      # local of a file that names `TracePoint`, `DebugInspector`, `set_trace_func`, `binding_of_caller` or
      # `of_caller`, or that aliases a reflective method.
      def reflective? = @reflective

      # The byte ranges of the spellings {#reflective?} holds for, in source order; empty when it does not hold.
      def reflective_sites = @reflective_sites.uniq.sort

      # @api private — the walker's writers.
      def add(occurrence) = @occurrences << occurrence

      # @api private
      def mark_reflective!(sites = [])
        @reflective_sites.concat(sites)
        @reflective = true
      end

      # One pass over a tree: each scope's bindings, the implicit parameter ranges, and the scopes that call a
      # reflective method.
      class Walker
        # The byte ranges of the implicit `it` and the numbered parameters.
        attr_reader :implicit

        Frame = Struct.new(:node, :bindings, :sites, :hard)
        private_constant :Frame

        def initialize
          @bindings = []
          @frames = []
          @implicit = []
          @shorthand = false
          @file_sites = []
          @block_methods = {}.compare_by_identity
        end

        def walk(root)
          visit(root)
          @bindings.each { |binding| binding.mark_reflective!(@file_sites) } unless @file_sites.empty?
          @bindings
        end

        private

        def visit(node)
          case node
          when nil then nil
          when Prism::ProgramNode, Prism::BlockNode, Prism::LambdaNode
            scoped(node) { visit_all(node.compact_child_nodes) }
          when Prism::DefNode, Prism::ClassNode, Prism::ModuleNode, Prism::SingletonClassNode
            visit_body_scope(node)
          when Prism::ImplicitNode then shorthand { visit(node.value) }
          when Prism::MatchWriteNode
            visit(node.call)
            node.targets.each { |target| named_capture(target, node.call.receiver) }
          else
            record(node)
            visit_all(node.compact_child_nodes)
          end
        end

        # A scope whose header parts (a def's receiver, a class's path and superclass, the `class << x` expression)
        # are read in the enclosing scope.
        def visit_body_scope(node)
          case node
          when Prism::DefNode
            visit(node.receiver)
            scoped(node) { visit_all([node.parameters, node.body]) }
          when Prism::ClassNode
            visit_all([node.constant_path, node.superclass])
            scoped(node) { visit(node.body) }
          when Prism::ModuleNode
            visit(node.constant_path)
            scoped(node) { visit(node.body) }
          else
            visit(node.expression)
            scoped(node) { visit(node.body) }
          end
        end

        def visit_all(nodes) = nodes.each { |child| visit(child) }

        def shorthand
          @shorthand = true
          yield
        ensure
          @shorthand = false
        end

        # A regexp named capture. Prism locates the name only in a regexp with no escape; otherwise the target's
        # location is the whole regexp, and the name is looked up in the regexp's text.
        def named_capture(target, regexp)
          location = target.location
          return by_depth(target, :target, location.start_offset) if location.slice == target.name.to_s

          starts = capture_name_starts(regexp.content_loc, target.name.to_s)
          return by_depth(target, :target, starts.first) if starts.size == 1

          frame = @frames[-1 - target.depth]
          add(frame, target.name, target, :target, location.start_offset, location.end_offset, target.depth,
              approximate: true)
        end

        # The byte offsets of `name` in each `(?<name>` and `(?'name'` of a regexp's text.
        def capture_name_starts(content, name)
          text = content.slice
          ["(?<#{name}>", "(?'#{name}'"].flat_map do |opener|
            found = []
            at = text.byteindex(opener)
            while at
              found << (content.start_offset + at + 3)
              at = text.byteindex(opener, at + 1)
            end
            found
          end
        end

        def scoped(node)
          @frames << Frame.new(node, {}, [], HARD_SCOPES.include?(node.class))
          yield
          frame = @frames.pop
          frame.bindings.each_value { |binding| binding.mark_reflective!(frame.sites) } unless frame.sites.empty?
        end

        def record(node)
          case node
          when Prism::LocalVariableReadNode then read(node)
          when Prism::ItLocalVariableReadNode then @implicit << span(node.location.start_offset, 2)
          when Prism::LocalVariableWriteNode then by_depth(node, :write, node.name_loc.start_offset)
          when Prism::LocalVariableOrWriteNode, Prism::LocalVariableAndWriteNode,
               Prism::LocalVariableOperatorWriteNode
            by_depth(node, :operator_write, node.name_loc.start_offset)
          when Prism::LocalVariableTargetNode then by_depth(node, :target, node.location.start_offset)
          when Prism::BlockLocalVariableNode then declare(node, node.name, :block_local, node.location.start_offset)
          when *PARAMETER_KINDS.keys then parameter(node)
          when Prism::ForwardingArgumentsNode then forwarding(node)
          when Prism::SuperNode, Prism::ForwardingSuperNode then reflective_super(node)
          else reflective(node)
          end
        end

        def read(node)
          if NUMBERED_PARAMETER.match?(node.name)
            @implicit << span(node.location.start_offset, node.name.to_s.bytesize)
          else
            by_depth(node, :read, node.location.start_offset)
          end
        end

        # A parameter: named, or one of the anonymous `*`, `**`, `&` and `...`, whose occurrence is the whole node.
        def parameter(node)
          name = node.respond_to?(:name) ? node.name : nil
          if name.nil?
            location = node.location
            add(current, anonymous_name(node), node, :parameter, location.start_offset, location.end_offset, 0)
          else
            start = node.respond_to?(:name_loc) ? node.name_loc.start_offset : node.location.start_offset
            declare(node, name, :parameter, start)
          end
        end

        def anonymous_name(node)
          case node
          when Prism::ForwardingParameterNode then :"..."
          when Prism::RestParameterNode then :*
          when Prism::KeywordRestParameterNode then :**
          else :&
          end
        end

        # A `...` argument belongs to the nearest scope that declares `...`.
        def forwarding(node)
          depth = @frames.reverse_each.find_index { |frame| frame.bindings.key?(:"...") }
          return if depth.nil?

          location = node.location
          add(@frames[-1 - depth], :"...", node, :forwarding, location.start_offset, location.end_offset, depth)
        end

        def declare(node, name, role, start)
          add(current, name, node, role, start, start + name.to_s.bytesize, 0)
        end

        def by_depth(node, role, start)
          frame = @frames[-1 - node.depth]
          return if frame.nil?

          add(frame, node.name, node, role, start, start + node.name.to_s.bytesize, node.depth)
        end

        def add(frame, name, node, role, start, finish, depth, approximate: false) # rubocop:disable Metrics/ParameterLists
          binding = frame.bindings[name] ||= LocalBinding.new(name: name, scope_node: frame.node).tap do |created|
            @bindings << created
          end
          binding.add(Occurrence.new(node: node, role: role, start_offset: start, end_offset: finish, depth: depth,
                                     shorthand: @shorthand, approximate: approximate))
        end

        def reflective(node)
          block_method(node) if node.is_a?(Prism::CallNode)
          reach, site = ReflectiveSpelling.of(node)
          case reach
          when :scope then mark_reflective(site)
          when :program then @frames.first.sites << site
          when :file then @file_sites << site
          end
        end

        # `define_method(:eval) { … }`: the block is the body of a method of that name.
        def block_method(node)
          block = node.block
          name = node.arguments&.arguments&.first
          return unless BLOCK_DEFINERS.include?(node.name) && block.is_a?(Prism::BlockNode)
          return unless name.is_a?(Prism::SymbolNode) || name.is_a?(Prism::StringNode)

          @block_methods[block] = name.unescaped
        end

        # `super` calls the inherited method of the enclosing method's name, in this frame: inside `def eval`, it is
        # `Kernel#eval` reading this scope's locals.
        def reflective_super(node)
          name = enclosing_method_name
          return if name.nil? || !ReflectiveSpelling.method_name?(name)

          start = node.location.start_offset
          mark_reflective([start, start + "super".bytesize])
        end

        def enclosing_method_name
          @frames.reverse_each do |frame|
            return frame.node.name if frame.node.is_a?(Prism::DefNode)
            return @block_methods[frame.node] if @block_methods.key?(frame.node)
            return nil if frame.hard
          end
          nil
        end

        # A reflective spelling marks every scope from the current one out to the nearest hard scope: a block's
        # `binding` sees the locals of the scopes around it.
        def mark_reflective(site)
          @frames.reverse_each do |frame|
            frame.sites << site
            break if frame.hard
          end
        end

        def current = @frames.last

        def span(start, length) = (start...(start + length))
      end
    end
  end
end
