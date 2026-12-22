# frozen_string_literal: true

require "prism"
require_relative "../analysis/parse_error_filter"

require_relative "../reflection/local_binding"
require_relative "local_rename/tree"
require_relative "local_rename/isomorphism"

module Rigor
  module LanguageServer
    # Issue #3565 (#2730 R1, ADR-136) — renames one local variable, parameter or block parameter of one buffer, or
    # refuses with the reasons of `docs/internal-spec/language-server.md` § "Rename". It reads Prism and
    # {Reflection::LocalBinding} alone: no discovery fold, no typing, no LSP type. Offsets are bytes.
    #
    # A rename is offered only when every spelling of the local is an occurrence the binding walk classified, nothing
    # in the local's scope can read a local by a name the source does not fix, and the edited buffer parses to the
    # original tree with the name substituted at the edit sites. Anything else is a {Refusal}.
    class LocalRename
      # One reason a rename is refused: its code, a sentence for the user, and the byte ranges that caused it.
      Reason = Data.define(:code, :message, :sites)
      Refusal = Data.define(:reasons)
      # The name under the cursor that a rename would start from.
      Target = Data.define(:name, :start_offset, :end_offset)
      # Replace the bytes `start_offset...end_offset` with `text`; an insertion has an empty range.
      Edit = Data.define(:start_offset, :end_offset, :text)
      # The edits of an offered rename, in source order, and the buffer they produce.
      Plan = Data.define(:edits, :text)

      # Every code this class refuses with: the closed list of the internal spec's local table.
      CODES = %w[
        local.unparsed local.implicit local.anonymous-parameter local.reflective local.keyword-parameter
        local.named-capture local.new-name-invalid local.new-name-taken local.would-shadow-call local.unclassified
        local.rebinds local.warning-change target.method
      ].freeze

      ANONYMOUS_NAMES = %i[* ** & ...].freeze
      KEYWORD_KINDS = %i[keyword_required keyword_optional].freeze
      # Valid local names this class does not rename to: `it` is the implicit block parameter in a block without
      # parameters.
      RESERVED_NEW_NAMES = %w[it].freeze

      private_constant :ANONYMOUS_NAMES, :KEYWORD_KINDS, :RESERVED_NEW_NAMES

      # @param source — the buffer's text; read as bytes.
      # @param version — the Ruby version Prism parses for; nil for Prism's default.
      def initialize(source, version: nil)
        @source = source.b
        @version = version
        @options = version ? { version: version } : {}
        @parse_result = Prism.parse(@source, **@options)
      end

      # What a rename at byte `offset` would rename.
      # @return a {Target}, a {Refusal}, or nil when no local and no method name is under `offset`.
      def prepare(offset)
        resolved = resolve(offset)
        return resolved unless resolved.is_a?(Array)

        binding, occurrence = resolved
        reasons = standing_reasons(binding)
        return Refusal.new(reasons: reasons) unless reasons.empty?

        Target.new(name: binding.name.to_s, start_offset: occurrence.start_offset, end_offset: occurrence.end_offset)
      end

      # The edits that rename the local at byte `offset` to `new_name`.
      # @return a {Plan} (with no edits when `new_name` is the current name), a {Refusal}, or nil when no local and
      #   no method name is under `offset`.
      def rename(offset, new_name)
        resolved = resolve(offset)
        return resolved unless resolved.is_a?(Array)

        binding, = resolved
        reasons = standing_reasons(binding)
        return Refusal.new(reasons: reasons) unless reasons.empty?
        return Plan.new(edits: [], text: @source) if new_name.to_s.b == binding.name.to_s.b

        return Refusal.new(reasons: [invalid_name(new_name)]) unless valid_local_name?(new_name)

        warning = warning_reason(binding, new_name)
        return Refusal.new(reasons: [warning]) if warning

        plan(binding, new_name.to_s.b)
      end

      private

      LocalBinding = Reflection::LocalBinding
      private_constant :LocalBinding

      def root = @parse_result.value

      def tree = @tree ||= Tree.new(root)

      # `[binding, occurrence]` for the local under `offset`, a {Refusal} for a target that is never renamed, or nil.
      def resolve(offset)
        return refuse("local.unparsed", "the buffer has a syntax error") unless clean?(@parse_result)

        binding = LocalBinding.at(root, offset)
        return method_target(offset) if binding.nil?

        if binding == :implicit_local
          return refuse("local.implicit", "an implicit block parameter (`it`, `_1`) has no declaration to rename")
        end

        occurrence = occurrence_at(binding, offset)
        if ANONYMOUS_NAMES.include?(binding.name)
          return refuse("local.anonymous-parameter", "an anonymous parameter has no name to rename",
                        [[occurrence.start_offset, occurrence.end_offset]])
        end

        [binding, occurrence]
      end

      def occurrence_at(binding, offset)
        occurrences = binding.occurrences.reject(&:approximate)
        occurrences.find { |occ| occ.start_offset <= offset && offset < occ.end_offset } ||
          occurrences.find { |occ| occ.end_offset == offset }
      end

      def method_target(offset)
        site = tree.method_name_at(offset)
        return nil if site.nil?

        refuse("target.method", "method rename is not available yet", [site])
      end

      # The reasons that hold whatever the new name is.
      def standing_reasons(binding)
        [reflective_reason(binding), keyword_reason(binding), named_capture_reason(binding),
         unclassified_reason(binding)].compact
      end

      def reflective_reason(binding)
        return nil unless binding.reflective?

        Reason.new(code: "local.reflective", sites: binding.reflective_sites,
                   message: "the scope of `#{binding.name}` can read or write a local by name " \
                            "(`binding`, `eval`, `local_variable_get`, …)")
      end

      def keyword_reason(binding)
        return nil unless KEYWORD_KINDS.include?(binding.kind)

        declaration = binding.declaration
        Reason.new(code: "local.keyword-parameter", sites: [[declaration.start_offset, declaration.end_offset]],
                   message: "`#{binding.name}` is a keyword parameter: its name is what callers pass")
      end

      def named_capture_reason(binding)
        sites = binding.occurrences.select { |occ| occ.approximate || tree.named_capture?(occ.node) }
                       .map { |occ| [occ.start_offset, occ.end_offset] }
        return nil if sites.empty?

        Reason.new(code: "local.named-capture", sites: sites,
                   message: "`#{binding.name}` is assigned by a regexp named capture: its name is the group's")
      end

      # ADR-136's criterion: every spelling has a positive classification. The binding walk's occurrences are checked
      # against a second reading of Prism's own `depth` and `locals`, and a disagreement refuses.
      def unclassified_reason(binding)
        sites = tree.unclassified_sites(binding)
        return nil if sites.empty?

        Reason.new(code: "local.unclassified", sites: sites,
                   message: "a spelling of `#{binding.name}` is not classified")
      end

      def symbol(name) = name.to_s.b.force_encoding(Encoding::UTF_8).to_sym

      def invalid_name(new_name)
        Reason.new(code: "local.new-name-invalid", sites: [],
                   message: "#{new_name.to_s.scrub.inspect} is not a name a local variable can have")
      end

      # A local nothing reads is silent under `ruby -w` only while its name starts with `_`: dropping the underscore
      # adds an "assigned but unused variable" warning and adding it removes one. Either way the warnings change, so
      # both directions refuse, which also keeps every offered rename undoable.
      def warning_reason(binding, new_name)
        return nil if binding.name.start_with?("_") == new_name.start_with?("_")
        return nil if binding.occurrences.any? { |occ| occ.role == :read }

        declaration = binding.declaration || binding.occurrences.first
        Reason.new(code: "local.warning-change", sites: [[declaration.start_offset, declaration.end_offset]],
                   message: "nothing reads `#{binding.name}`; adding or dropping its leading underscore changes " \
                            "whether Ruby warns that it is unused")
      end

      # Asked of the parser: `<name> = nil` is one statement, a local-variable write whose name is the whole text. A
      # keyword, a constant, a numbered parameter and a method-shaped name (`x?`) are not, and neither is any text
      # that is more than one identifier: the name the parser reads would not be the text.
      def valid_local_name?(new_name)
        return false unless new_name.is_a?(String)

        text = new_name.b.force_encoding(Encoding::UTF_8)
        return false unless text.valid_encoding? && !RESERVED_NEW_NAMES.include?(text)

        result = Prism.parse("#{text} = nil", **@options)
        statements = result.value.statements.body
        result.errors.empty? && statements.size == 1 && statements.first.is_a?(Prism::LocalVariableWriteNode) &&
          statements.first.name == text.to_sym
      end

      # The other bindings of `name` whose scope is this binding's, encloses it, or is nested in it: the ones a
      # rename to `name` could merge with, shadow, or be shadowed by.
      def related_bindings(binding, name)
        return [] if name == binding.name

        LocalBinding.index(root).select do |other|
          other.name == name && (tree.sees?(binding.scope_node, other.scope_node) ||
                                 tree.sees?(other.scope_node, binding.scope_node))
        end
      end

      def taken_reason(binding, name, others)
        return nil if others.empty?

        sites = others.map do |other|
          first = other.declaration || other.occurrences.first
          [first.start_offset, first.end_offset]
        end
        Reason.new(code: "local.new-name-taken", sites: sites,
                   message: "`#{name}` is already a local variable where `#{binding.name}` is visible")
      end

      # A receiverless call of the new name in the local's scope: once a local has that name, Ruby may read it as
      # the local.
      def shadow_reason(binding, name)
        sites = tree.bare_calls(binding.scope_node, name)
        return nil if sites.empty?

        Reason.new(code: "local.would-shadow-call", sites: sites,
                   message: "`#{name}` is called as a method in the scope of `#{binding.name}`; " \
                            "a local of that name would be read instead")
      end

      # The edit is offered only when the edited buffer re-parses to the original tree with the name substituted
      # (ADR-136 WD9 gate 4). A local of the new name in the same, an enclosing or a nested scope, and a method call
      # of the new name, refuse exactly when the re-parse shows a name now resolves differently, and are then the
      # reasons named. Shadowing that changes nothing is offered, so a rename can be undone by renaming back.
      def plan(binding, new_name)
        edits = binding.occurrences.map { |occ| edit_for(occ, new_name) }
        text = apply(edits)
        return Plan.new(edits: edits, text: text) if isomorphic?(binding, new_name, text)

        name = symbol(new_name)
        reasons = [taken_reason(binding, name, related_bindings(binding, name)), shadow_reason(binding, name)].compact
        reasons.empty? ? rebinds(binding) : Refusal.new(reasons: reasons)
      end

      # A shorthand `x:` (a hash, keyword arguments, a hash pattern) keeps its key and gains the new name as its
      # value; every other occurrence replaces the name.
      def edit_for(occurrence, new_name)
        if occurrence.shorthand
          key_end = tree.shorthand_key_end(occurrence.node)
          return Edit.new(start_offset: key_end, end_offset: key_end, text: " #{new_name}")
        end

        Edit.new(start_offset: occurrence.start_offset, end_offset: occurrence.end_offset, text: new_name)
      end

      def apply(edits)
        text = +"".b
        cursor = 0
        edits.each do |edit|
          text << @source.byteslice(cursor...edit.start_offset) << edit.text
          cursor = edit.end_offset
        end
        text << @source.byteslice(cursor..)
      end

      def clean?(result) = Analysis::ParseErrorFilter.clean?(result, @version)

      def isomorphic?(binding, new_name, text)
        reparsed = Prism.parse(text, **@options)
        return false unless clean?(reparsed)

        Isomorphism.new(binding, new_name.dup.force_encoding(Encoding::UTF_8).to_sym).same?(root, reparsed.value)
      end

      def rebinds(binding)
        refuse("local.rebinds", "renaming `#{binding.name}` would change what the code means")
      end

      def refuse(code, message, sites = [])
        Refusal.new(reasons: [Reason.new(code: code, message: message, sites: sites)])
      end
    end
  end
end
