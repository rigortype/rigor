# frozen_string_literal: true

require "prism"
require_relative "../analysis/parse_error_filter"

require_relative "uri"
require_relative "buffer_resolution"
require_relative "line_index"
require_relative "../environment"
require_relative "../reflection"
require_relative "../scope"
require_relative "../source/node_locator"
require_relative "../source/node_children"
require_relative "../inference/scope_indexer"
require_relative "../type/nominal"
require_relative "../type/singleton"
require_relative "../type/constant"
require_relative "../type/union"
require_relative "../type/intersection"
require_relative "../type/refined"
require_relative "../type/difference"
require_relative "../type/tuple"
require_relative "../type/hash_shape"
require_relative "../source/project_parse"

module Rigor
  module LanguageServer
    # Answers `textDocument/completion` requests. Provides method completion for `obj.|` (known-type receiver
    # → RBS-known methods), constant-path completion, hash-key completion, Union / Intersection / Refined /
    # Shape receiver handling, and parse-recovery fallback for malformed buffers (sentinel injection).
    #
    # LSP `CompletionItemKind` values used:
    # - 2 = Method, 5 = Field, 7 = Class, 9 = Module, 21 = Constant.
    class CompletionProvider # rubocop:disable Metrics/ClassLength
      include BufferResolution

      KIND_METHOD   = 2
      KIND_FIELD    = 5
      KIND_CLASS    = 7
      KIND_MODULE   = 9
      KIND_CONSTANT = 21

      def initialize(buffer_table:, project_context:)
        @buffer_table = buffer_table
        @project_context = project_context
      end

      # @return LSP completion items, or nil
      #   when the cursor isn't at a position the provider can
      #   enumerate completions for. Returning nil maps to
      #   `result: null` per the LSP spec — clients treat it as
      #   "no completions available," distinct from `[]` which
      #   means "we tried and got nothing".
      def provide(uri:, line:, character:, trigger_character: nil)
        _ = trigger_character # Trigger info accepted but not routed.
        path, entry = buffer_for(uri)
        return nil if entry.nil?

        # The request counts `character` in UTF-16 code units; everything below counts bytes (#2795).
        character = LineIndex.new(entry.bytes).byte_column(line, character)

        # Slice B4 — parse recovery. The common mid-edit buffer (`obj.` / `Foo::`) doesn't parse cleanly; try
        # inserting a sentinel name at the cursor before falling through.
        bytes_to_parse, locate_at = parse_attempt_bytes(entry.bytes, line, character)
        # The buffer as it stands is read through the position-index cache; a sentinel splice is not the buffer.
        buffer = entry if bytes_to_parse.equal?(entry.bytes)
        parse_result = parse(path, bytes_to_parse, buffer)
        return nil unless clean_parse?(parse_result)

        # Rigor's NodeLocator uses 1-based line / column; LSP uses 0-based.
        node = locate_node(source: bytes_to_parse, root: parse_result.value,
                           line: locate_at[0] + 1, character: locate_at[1] + 1)
        return nil if node.nil?

        query = ScopeQuery.new(path: path, bytes: bytes_to_parse, index: nil, buffer: buffer)
        case node
        when Prism::CallNode
          # `hash[:|` patches to `hash[:KEY_SENTINEL]`, an index access call whose argument is the sentinel
          # symbol; NodeLocator at the sentinel returns the inner CallNode for `[]`. Hash-key completion wins
          # when the call is an index access on a HashShape carrier; otherwise fall through to method
          # completion.
          hash_key_completion_for(node, parse_result.value, query) ||
            method_completion_for(node, parse_result.value, query)
        when Prism::SymbolNode
          # The sentinel symbol's NodeLocator hit; walk up via the AST to find the enclosing `[]` call.
          hash_key_completion_for_symbol(node, parse_result.value, query)
        when Prism::ConstantPathNode
          constant_path_completion_for(node)
        end
      end

      private

      # Slice B4 — parse recovery. Returns `[bytes, [line, character]]`: the source to feed Prism plus the
      # cursor position the caller should locate against. When the original buffer parses cleanly we return it
      # verbatim; when it doesn't AND the cursor sits at a mid-edit `.` / `::` trigger, we splice a sentinel
      # identifier into the source so Prism's AST captures the receiver / parent constant cleanly.
      #
      # The sentinel is a syntactically-unique identifier the NodeLocator can find without ambiguity. We
      # choose lower / upper case based on whether the trigger was `.` (method name — lowercase identifier) or
      # `::` (constant path — uppercase identifier). Sentinels need to be parseable as their target shape:
      # method sentinel is a lower-snake identifier; constant sentinel MUST start with an uppercase letter
      # (Ruby constants reject `_`-leading names — `Process::__Foo` parses as a method call, not a constant
      # path).
      SENTINEL_METHOD   = "__rigor_lsp_sentinel__"
      SENTINEL_CONSTANT = "RigorLspSentinelXyz"
      SENTINEL_HASH_KEY = "__rigor_lsp_key__"
      private_constant :SENTINEL_METHOD, :SENTINEL_CONSTANT, :SENTINEL_HASH_KEY

      def parse(path, bytes, buffer)
        return @project_context.parse_for(path, buffer) if buffer

        Prism.parse(bytes, filepath: path, version: @project_context.configuration.target_ruby)
      end

      def parse_attempt_bytes(original_bytes, line, character)
        # Cheap probe: try original first. Most editor sessions call completion in mid-keystroke where parse
        # fails, but some land on a clean buffer (e.g. the trigger fires right after the user picked an item).
        if Analysis::ParseErrorFilter.clean?(Source::ProjectParse.parse(original_bytes))
          [original_bytes, [line, character]]
        else
          patch_with_sentinel(original_bytes, line, character)
        end
      end

      def patch_with_sentinel(original_bytes, line, character)
        lines = original_bytes.lines
        return [original_bytes, [line, character]] if line >= lines.size

        target = lines[line]
        prefix = target.byteslice(0, character) || ""
        suffix_offset = [character, target.bytesize].min
        suffix = target.byteslice(suffix_offset, target.bytesize - suffix_offset) || ""

        sentinel = sentinel_for_prefix(prefix)
        return [original_bytes, [line, character]] if sentinel.nil?

        lines[line] = "#{prefix}#{sentinel}#{suffix}"
        # The cursor stays at the same column — Prism's AST now has a node whose name occupies [character,
        # character + sentinel.size). NodeLocator at that column returns the enclosing call / path.
        [lines.join, [line, character]]
      end

      def sentinel_for_prefix(prefix)
        # Strip trailing whitespace before checking for the trigger character; users often type the dot then
        # a space mid-edit.
        stripped = prefix.rstrip
        # `[:` covers `hash[:|` symbol-key access — splice both the key name AND the closing `]` so Prism gets
        # a complete index expression. The closing bracket is part of the sentinel string for this case (vs
        # the bare identifier sentinels for `.` / `::`).
        return "#{SENTINEL_HASH_KEY}]" if stripped.end_with?("[:")
        return SENTINEL_METHOD if stripped.end_with?(".")
        return SENTINEL_CONSTANT if stripped.end_with?("::")

        nil
      end

      def method_completion_for(call_node, root, query)
        receiver_node = call_node.receiver
        return nil if receiver_node.nil? # implicit-self — slice-3 territory of completion

        with_scope_index(root, query) do |index|
          receiver_scope = index[receiver_node]
          receiver_type = receiver_scope.type_of(receiver_node)
          method_completions(receiver_type, receiver_scope)
        end
      end

      # Slice D1 — `hash[:|` hash-key completion. Triggers when the cursor is on the synthetic key inside a
      # `[]` call AND the receiver's inferred type is a `Type::HashShape`. Returns nil for any other receiver
      # carrier so the dispatcher falls through to method completion (which still surfaces Hash's methods for
      # genuine method calls on a hash receiver).
      def hash_key_completion_for(call_node, root, query)
        return nil unless call_node.name == :[]

        receiver_node = call_node.receiver
        return nil if receiver_node.nil?

        with_scope_index(root, query) do |index|
          receiver_type = index[receiver_node].type_of(receiver_node)
          hash_key_items(receiver_type) if receiver_type.is_a?(Type::HashShape)
        end
      end

      # When NodeLocator returns the sentinel SymbolNode directly (rather than the enclosing CallNode), walk
      # up the AST for the smallest `[]` call containing the symbol's location. Re-walks the root once; cheap
      # for LSP-sized buffers.
      def hash_key_completion_for_symbol(symbol_node, root, query)
        call_node = enclosing_index_call(root, symbol_node)
        return nil if call_node.nil?

        hash_key_completion_for(call_node, root, query)
      end

      def enclosing_index_call(root, symbol_node)
        symbol_offset = symbol_node.location.start_offset
        result = nil
        walk = lambda do |n|
          next unless n.is_a?(Prism::Node)

          if n.is_a?(Prism::CallNode) && n.name == :[] && n.location &&
             n.location.start_offset <= symbol_offset && symbol_offset <= n.location.end_offset
            result = n
          end
          n.rigor_each_child(&walk)
        end
        walk.call(root)
        result
      end

      def hash_key_items(hash_shape)
        hash_shape.pairs.keys.map do |key|
          label = key.inspect # `:foo` for symbols, `"bar"` for strings
          {
            label: label,
            kind: KIND_FIELD,
            detail: "key of HashShape",
            insertText: label,
            filterText: label,
            sortText: "0_#{label}"
          }
        end
      end

      # Slice B2 — `Foo::|` constant-path completion. The cursor sits on a `ConstantPathNode` whose `parent`
      # resolves to a class / module FQN; we enumerate every known class whose name is an immediate child of
      # that parent. A parent-less path (`::|`, completing a top-level constant) is not supported and yields
      # nil; a leading `::` on the parent (`::Foo::|`) is ignored.
      def constant_path_completion_for(const_path_node)
        parent_fqn = parent_fqn_of(const_path_node)
        return nil if parent_fqn.nil?

        scope = Scope.empty(environment: @project_context.environment) # reads only the environment
        children = enumerate_constant_children(parent_fqn, scope)
        return nil if children.empty?

        children.map { |child| constant_completion_item(parent_fqn, child) }
      end

      def parent_fqn_of(const_path_node)
        # ConstantPathNode#parent is the LHS of the `::`. For `Foo::Bar` it's the ConstantReadNode for `Foo`;
        # for `Foo::Bar::Baz` it's a ConstantPathNode. We render either to the `::`-joined FQN string.
        parent = const_path_node.parent
        return nil if parent.nil?

        qualified_name_of(parent)
      end

      def qualified_name_of(node)
        case node
        when Prism::ConstantReadNode
          node.name.to_s
        when Prism::ConstantPathNode
          parent = qualified_name_of(node.parent) if node.parent
          parent.nil? ? node.name.to_s : "#{parent}::#{node.name}"
        end
      end

      # Walks `RbsLoader#known_class_names_set` for entries whose FQN is `parent_fqn::<one segment>` — the
      # immediate children. Deeper descendants are filtered out so the popup shows only the next-level
      # constants the user can directly write. `known_class_names_set` is private on RbsLoader per the
      # type-system's internal API discipline; the LSP layer is a trusted internal consumer and `send` is the
      # documented escape hatch (same pattern as `Type::Refined#canonical_name` in slice A4).
      def enumerate_constant_children(parent_fqn, scope)
        loader = scope.environment.rbs_loader
        return [] if loader.nil?

        names = loader.send(:known_class_names_set)
        # RBS canonical names carry a leading `::` (so the table holds `::Process::Status` etc.), hence the
        # `::`-prefixed match key.
        prefix = "::#{parent_fqn}::"
        names.filter_map do |fqn|
          next nil unless fqn.start_with?(prefix)

          tail = fqn.delete_prefix(prefix)
          # Only immediate children — no `::` in the tail.
          next nil if tail.empty? || tail.include?("::")

          tail
        end.uniq.sort
      end

      def constant_completion_item(parent_fqn, child_name)
        {
          label: child_name,
          kind: KIND_CLASS, # heuristic; slice-7 follow-up may distinguish Module / Constant
          detail: "#{parent_fqn}::#{child_name}",
          insertText: child_name,
          filterText: child_name,
          sortText: "0_#{child_name}"
        }
      end

      # The (path, bytes) a scope query is seeded from: the bytes the parse saw, sentinel splice included. `buffer`
      # is the buffer entry when the bytes are the buffer's own, and its index then comes from the position-index
      # cache. For a splice `index` memoises the request's scope index, so a `hash[...]` request that falls through
      # from hash-key to method completion builds it once.
      ScopeQuery = Struct.new(:path, :bytes, :index, :buffer)
      private_constant :ScopeQuery

      def seeded_scope(query)
        @project_context.seeded_scope_for(path: query.path, bytes: query.bytes)
      end

      def locate_node(source:, root:, line:, character:)
        Source::NodeLocator.at_position(source: source, root: root, line: line, column: character)
      rescue Source::NodeLocator::OutOfRangeError
        nil
      end

      def with_scope_index(root, query)
        buffer = query.buffer
        return @project_context.with_scope_index(query.path, buffer) { |position| yield position.index } if buffer

        yield(query.index ||= Inference::ScopeIndexer.index(root, default_scope: seeded_scope(query)))
      end

      # Returns the LSP completion items for every public method callable on the receiver.
      # Slice B3 extends the slice-B1 floor with:
      # - `Type::Refined` / `Type::Difference` — enumerate the underlying nominal (refinement narrows the
      #   value set, not the method set).
      # - `Type::Tuple` / `Type::HashShape` — enumerate the nominal ancestor (`Array` / `Hash`);
      #   element-type-aware completion is queued.
      # - `Type::Union` — intersection of methods on each member (only methods guaranteed to dispatch on every
      #   union case). Conservative default per design doc § "Union receiver completion".
      # - `Type::Intersection` — union of methods on each member (anything callable on at least one member).
      def method_completions(receiver_type, scope)
        method_set, kind = enumerate_method_set(receiver_type, scope)
        return nil if method_set.nil? || method_set.empty?

        method_set.filter_map do |name, method|
          next nil unless method.public?

          completion_item(name: name, method: method, kind: kind)
        end
      end

      # Returns the receiver's method table with its dispatch kind (`:instance` or `:singleton`). Composite
      # carriers (Union / Intersection / Refined / shape carriers) reduce to instance-method enumeration; the
      # receiver-class label that lands in each CompletionItem's `detail` still comes from each method's own
      # `defs.first.implemented_in`, so the rendered prefix stays accurate per-method.
      def enumerate_method_set(receiver_type, scope)
        case receiver_type
        when Type::Singleton
          [Reflection.singleton_definition(receiver_type.class_name, scope: scope)&.methods, :singleton]
        when Type::Union
          [intersect_member_methods(receiver_type.members, scope), :instance]
        when Type::Intersection
          [union_member_methods(receiver_type.members, scope), :instance]
        when Type::Refined, Type::Difference
          enumerate_method_set(receiver_type.base, scope)
        when Type::Tuple
          [Reflection.instance_definition("Array", scope: scope)&.methods, :instance]
        when Type::HashShape
          [Reflection.instance_definition("Hash", scope: scope)&.methods, :instance]
        else
          class_name = nominal_class_name(receiver_type)
          return [nil, nil] if class_name.nil?

          [Reflection.instance_definition(class_name, scope: scope)&.methods, :instance]
        end
      end

      # Union receiver — keep only methods present in EVERY member's set. Conservative semantically (every
      # method returned is callable on every member) and prevents `obj.upcase` from appearing on a
      # `String | Integer` union where only one side answers `upcase`.
      def intersect_member_methods(members, scope)
        member_sets = members.filter_map { |m| enumerate_method_set(m, scope).first }
        return nil if member_sets.empty?

        common_names = member_sets.map(&:keys).reduce(:&)
        member_sets.first.slice(*common_names)
      end

      # Intersection receiver — accumulate every method declared on ANY member. A value of type `A & B` is
      # callable through both interfaces; the completion popup MAY show either's methods.
      def union_member_methods(members, scope)
        members.filter_map { |m| enumerate_method_set(m, scope).first }.reduce({}, :merge)
      end

      def nominal_class_name(type)
        case type
        when Type::Nominal then type.class_name
        when Type::Constant then type.value.class.name
        end
      end

      def completion_item(name:, method:, kind:)
        label = name.to_s
        method_type = method.method_types.first
        signature = method_type ? method_type.to_s : "(unknown)"
        sep = kind == :singleton ? "." : "#"
        receiver_name = method.defs.first&.implemented_in.to_s
        detail = receiver_name.empty? ? signature : "#{receiver_name}#{sep}#{label}: #{signature}"

        {
          label: label,
          kind: KIND_METHOD,
          detail: detail,
          insertText: label,
          filterText: label,
          # Every method gets the same `1_` rank; owner-proximity ranking (own-class before inherited, using
          # `defs.first.implemented_in`) described in the design doc § "sortText" is not implemented.
          sortText: "1_#{label}"
        }
      end
    end
  end
end
