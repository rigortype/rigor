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
require_relative "../type/refined"
require_relative "../type/difference"
require_relative "../type/tuple"
require_relative "../type/hash_shape"
require_relative "../source/project_parse"

module Rigor
  module LanguageServer
    # Answers `textDocument/signatureHelp` requests. When the user types `(` inside a method call
    # (`obj.foo(|`) editors fire `signatureHelp` to show the method's parameter signature inline. The provider
    # parses the buffer, locates the enclosing `CallNode`, infers the receiver's type, and returns the
    # method's overloads as `SignatureInformation` entries (each carries the RBS comment as `documentation`
    # when there is one).
    #
    # - Sentinel patching for `obj.foo(|` so Prism's parse succeeds (mirrors `CompletionProvider`'s slice B4
    #   pattern).
    # - `activeSignature` is always the first overload; `activeParameter` is the comma count before the cursor
    #   (the same index for every overload).
    # - Calls without an explicit receiver (implicit `self`) get no signature help.
    class SignatureHelpProvider
      include BufferResolution

      ARG_SENTINEL = "__rigor_lsp_arg_sentinel__"
      private_constant :ARG_SENTINEL

      def initialize(buffer_table:, project_context:)
        @buffer_table = buffer_table
        @project_context = project_context
      end

      # @return LSP `SignatureHelp` payload or nil
      #   when the cursor isn't inside a resolvable method call.
      def provide(uri:, line:, character:, context: nil)
        _ = context # Trigger info accepted but not routed in v1.
        path, entry = buffer_for(uri)
        return nil if entry.nil?

        # The request counts `character` in UTF-16 code units; everything below counts bytes (#2795).
        character = LineIndex.new(entry.bytes).byte_column(line, character)

        bytes, locate_at = parse_attempt_bytes(entry.bytes, line, character)
        # The buffer as it stands is read through the position-index cache; a sentinel splice is not the buffer.
        entry = nil unless bytes.equal?(entry.bytes)
        parse_result = if entry
                         @project_context.parse_for(path, entry)
                       else
                         Prism.parse(bytes, filepath: path, version: @project_context.configuration.target_ruby)
                       end
        return nil unless clean_parse?(parse_result)

        cursor_offset = byte_offset_for(bytes, locate_at[0], locate_at[1])
        return nil if cursor_offset.nil?

        call_node = enclosing_call_for_offset(parse_result.value, cursor_offset)
        return nil if call_node.nil?

        with_scope_index(parse_result.value, path, bytes, entry) do |scope_index|
          build_signature(call_node, scope_index, bytes, locate_at[0], locate_at[1])
        end
      end

      private

      def parse_attempt_bytes(original_bytes, line, character)
        parsed = Source::ProjectParse.parse(original_bytes)
        return [original_bytes, [line, character]] if Analysis::ParseErrorFilter.clean?(parsed)

        patch_with_arg_sentinel(original_bytes, line, character)
      end

      # Mid-edit buffer at `obj.foo(|` or `obj.foo(1,|`: truncate everything from the cursor onwards and append
      # `SENTINEL)` so the call is syntactically complete. The truncation is aggressive — signatureHelp only
      # cares about the enclosing call's signature; downstream content (closing parens, subsequent statements)
      # is irrelevant.
      def patch_with_arg_sentinel(original_bytes, line, character)
        prefix_offset = byte_offset_for(original_bytes, line, character)
        return [original_bytes, [line, character]] if prefix_offset.nil?

        prefix = original_bytes.byteslice(0, prefix_offset)
        stripped = prefix.rstrip
        return [original_bytes, [line, character]] unless stripped.end_with?("(") || stripped.end_with?(",")

        patched = "#{prefix}#{ARG_SENTINEL})\n"
        [patched, [line, character]]
      end

      # Walks the AST for the smallest CallNode whose `arguments` location encloses the cursor offset. Prism
      # doesn't expose parent pointers, so NodeLocator's leaf-returning shape isn't enough; we re-walk. For
      # LSP usage this is cheap — the buffer is parsed once per request.
      def enclosing_call_for_offset(root, cursor_offset)
        result = nil
        walk = lambda do |n|
          next unless n.is_a?(Prism::Node)

          if n.is_a?(Prism::CallNode) && n.arguments && offset_in?(n.arguments.location, cursor_offset)
            result = n # Innermost-wins because we keep walking children.
          end
          n.rigor_each_child(&walk)
        end
        walk.call(root)
        result
      end

      def offset_in?(location, offset)
        offset.between?(location.start_offset, location.end_offset)
      end

      def build_signature(call_node, scope_index, bytes, line, character)
        receiver_node = call_node.receiver
        return nil if receiver_node.nil?

        receiver_type = scope_index[receiver_node].type_of(receiver_node)
        definition = lookup_method(receiver_type, call_node.name, scope_index[receiver_node])
        return nil if definition.nil? || definition.method_types.empty?

        active_param = active_parameter_index(call_node, bytes, line, character)
        doc = rbs_documentation(definition)
        signatures = definition.method_types.map do |method_type|
          info = {
            label: "#{call_node.name}#{method_type}",
            parameters: parameter_information(method_type)
          }
          info[:documentation] = { kind: "markdown", value: doc } if doc
          info
        end
        {
          signatures: signatures,
          # `activeSignature` is the index editors highlight by default. It is the first overload uniformly;
          # the argument shape is not matched against the overloads.
          activeSignature: 0,
          activeParameter: active_param
        }
      end

      # Builds the LSP `ParameterInformation[]` for a method type's parameter list. Each entry's `label` is a
      # STRING form (e.g. `"::int width"`, `"?::string pad_string"`); LSP's offset-tuple form
      # (`[start, end]`) for in-signature highlighting is queued. Order matches `activeParameter`'s index
      # expectation: required positionals, then optionals, then rest, then trailing, then required keywords,
      # then optional keywords, then rest keywords.
      def parameter_information(method_type) # rubocop:disable Metrics/AbcSize
        func = method_type.type
        return [] unless func.respond_to?(:required_positionals)

        params = func.required_positionals.map { |p| { label: format_param(p) } }
        func.optional_positionals.each { |p| params << { label: "?#{format_param(p)}" } }
        params << { label: "*#{format_param(func.rest_positionals)}" } if func.rest_positionals
        func.trailing_positionals.each { |p| params << { label: format_param(p) } }
        func.required_keywords.each { |name, p| params << { label: "#{name}: #{format_param(p)}" } }
        func.optional_keywords.each { |name, p| params << { label: "?#{name}: #{format_param(p)}" } }
        params << { label: "**#{format_param(func.rest_keywords)}" } if func.rest_keywords
        params
      end

      def format_param(param)
        param.name ? "#{param.type} #{param.name}" : param.type.to_s
      end

      # Identical contract to HoverRenderer#rbs_documentation — surfaces the method's RBS comment text or nil.
      # Kept inline rather than extracted to a shared mixin because the two call sites are small and the shape
      # may diverge (signatureHelp might want per-parameter docs split out; hover wants the full paragraph).
      def rbs_documentation(definition)
        comments = definition.respond_to?(:comments) ? definition.comments : nil
        return nil if comments.nil? || comments.empty?

        text = comments.map(&:string).join("\n\n").strip
        text.empty? ? nil : text
      end

      def lookup_method(receiver_type, method_name, scope)
        case receiver_type
        when Type::Singleton
          Reflection.singleton_method_definition(receiver_type.class_name, method_name, scope: scope)
        when Type::Refined, Type::Difference
          lookup_method(receiver_type.base, method_name, scope)
        else
          class_name = nominal_class_name(receiver_type)
          return nil if class_name.nil?

          Reflection.instance_method_definition(class_name, method_name, scope: scope)
        end
      end

      # Mirrors CompletionProvider's receiver-type mapping. Tuple → Array, HashShape → Hash, Refined /
      # Difference unwrap to their base (handled in `lookup_method` above for clarity).
      def nominal_class_name(type)
        case type
        when Type::Nominal then type.class_name
        when Type::Constant then type.value.class.name
        when Type::Tuple then "Array"
        when Type::HashShape then "Hash"
        end
      end

      # Yields the scope index of the parsed bytes: the cached one for the buffer as it stands (`entry`), a fresh
      # one for a sentinel splice.
      def with_scope_index(root, path, bytes, entry)
        return @project_context.with_scope_index(path, entry) { |position| yield position.index } if entry

        scope = @project_context.seeded_scope_for(path: path, bytes: bytes)
        yield Inference::ScopeIndexer.index(root, default_scope: scope)
      end

      # Counts commas in the buffer between the call's opening `(` and the cursor position. Cursor on the
      # first argument → 0; after one comma → 1; etc. Bounded by the call's arguments location so commas in
      # nested expressions don't bleed in.
      def active_parameter_index(call_node, bytes, line, character)
        return 0 if call_node.arguments.nil?

        cursor_offset = byte_offset_for(bytes, line, character)
        args_loc = call_node.arguments.location
        return 0 if args_loc.nil? || cursor_offset.nil?

        scan_start = args_loc.start_offset
        scan_end = [cursor_offset, args_loc.end_offset].min
        return 0 if scan_end <= scan_start

        bytes.byteslice(scan_start, scan_end - scan_start).count(",")
      end

      def byte_offset_for(bytes, line, character)
        offset = 0
        bytes.each_line.with_index do |line_bytes, idx|
          return offset + character if idx == line

          offset += line_bytes.bytesize
        end
        nil
      end
    end
  end
end
