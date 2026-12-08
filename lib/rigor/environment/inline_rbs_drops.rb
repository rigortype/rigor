# frozen_string_literal: true

require "rbs"

module Rigor
  class Environment
    # Issue #3811 — the inline-RBS (virtual) buffers the loader dropped, and why. A synthesizer's text is skipped whole
    # when it does not parse, and when it declares a name another signature source already declares; the rest of the
    # environment loads either way (ADR-5). Before this module the skip was silent: every annotation in the file
    # vanished with no diagnostic saying so.
    #
    # A collision is reported only when the dropped source LOSES something: a declaration it carried (a class or
    # module, a constant, or a method member) that the environment built without it no longer declares. A source that
    # `sig/` mirrors declaration for declaration (the RBS::Inline layout) loses nothing and is not reported.
    #
    # Derived from the loader's INPUTS (the virtual buffers) and the BUILT environment, never recorded during the
    # build, so a cache HIT — where no build runs — reports the same drops. The same reasoning as
    # {RbsLoader#virtual_rbs_collision_quarantined}, which is a view of {#derive}.
    module InlineRbsDrops
      # Why a buffer was dropped: its text does not parse (`detail` is the RBS error's first line, a position in the RBS
      # rendered from the named file), or it parses but is absent from the built environment (`detail` is a
      # {#collision_detail} hash naming what was lost and the source that holds the name).
      UNPARSEABLE = :unparseable
      COLLISION = :collision
      # How many lost declarations a row names before it counts the rest.
      LOSS_LIST_LIMIT = 3

      PARSE_BUFFER_NAME = "(rigor: inline check)"

      module_function

      # @param built — the built RBS::Environment, or nil when the build failed as a whole. Without it only the
      #   unparseable drops are knowable: a collision needs the env to be absent from.
      # @param virtual_rbs — `[[name, content], ...]`, the loader's virtual buffers.
      # @return `[[name, reason, detail], ...]` sorted by name, empty when nothing was dropped. Includes collisions
      #   that lost nothing; {.reportable} filters those out.
      def derive(built, virtual_rbs)
        present = built&.buffers&.to_set(&:name)
        virtual_rbs.sort_by(&:first).filter_map do |name, content|
          next if content.nil? || content.empty? || present&.include?(name)

          decls, error = parse(content)
          if error
            [name, UNPARSEABLE, error]
          elsif present
            [name, COLLISION, collision_detail(decls, built)]
          end
        end.freeze
      end

      # The drops a run reports: every unparseable one, and each collision that lost a declaration.
      def reportable(dropped)
        dropped.reject { |_name, reason, detail| reason == COLLISION && detail[:losses].empty? }.freeze
      end

      # @return `[decls, nil]` for text that parses, `[nil, first_error_line]` for text that does not.
      def parse(content)
        return [nil, "the text is not valid UTF-8"] unless content.valid_encoding?

        _buffer, _directives, decls = ::RBS::Parser.parse_signature(::RBS::Buffer.new(name: PARSE_BUFFER_NAME,
                                                                                      content: content))
        [decls, nil]
      rescue ::RBS::BaseError => e
        [nil, e.message.to_s.lines.first.to_s.strip]
      end

      # What a collision lost, and the source that holds the name. `losses` are labels such as `class M::N`,
      # `constant M::ITEM` or `method M.f`, in declaration order; `winner` is the buffer name of the first source
      # that declares a lost class or constant, or nil when none does.
      def collision_detail(decls, built)
        losses = []
        winners = []
        walk(decls, "", built, losses, winners)
        { losses: losses.freeze, winner: winners.compact.first }.freeze
      end

      # Walks the dropped source's declarations and records each one the built environment does not still declare.
      def walk(nodes, prefix, env, losses, winners)
        nodes.each do |node|
          case node
          when ::RBS::AST::Declarations::Class, ::RBS::AST::Declarations::Module
            walk_type(node, prefix, env, losses, winners)
          when ::RBS::AST::Declarations::Constant
            walk_constant(node, prefix, env, losses, winners)
          end
        end
      end

      def walk_type(node, prefix, env, losses, winners)
        full = qualify(prefix, node.name.to_s)
        module_node = node.is_a?(::RBS::AST::Declarations::Module)
        entry = env.class_decls[type_name(full)]
        if entry.nil? || !kind_matches?(entry, module_node)
          # A class the environment does not hold as this kind loses its members with it, so they are not listed.
          losses << "#{module_node ? 'module' : 'class'} #{full}"
          winners << (entry ? buffer_name(entry.primary_decl) : constant_owner(env, full))
        else
          walk_methods(node, full, entry, losses, winners)
        end
        walk(node.members.select { |member| nested_declaration?(member) }, full, env, losses, winners)
      end

      def walk_methods(node, full, entry, losses, winners)
        node.members.each do |member|
          next unless member.is_a?(::RBS::AST::Members::MethodDefinition)
          next if method_declared?(entry, member)

          losses << "method #{full}#{separator(member.kind)}#{member.name}"
          winners << buffer_name(entry.primary_decl)
        end
      end

      def nested_declaration?(member)
        [::RBS::AST::Declarations::Class, ::RBS::AST::Declarations::Module, ::RBS::AST::Declarations::Constant]
          .any? { |klass| member.is_a?(klass) }
      end

      # The buffer of a constant the environment declares under a class's name: a `class M` lost to `M: untyped`.
      def constant_owner(env, full)
        buffer_name(env.constant_decls[type_name(full)]&.decl)
      end

      def walk_constant(node, prefix, env, losses, winners)
        full = qualify(prefix, node.name.name.to_s)
        entry = env.constant_decls[type_name(full)]
        return if entry

        losses << "constant #{full}"
        winners << nil
      end

      def kind_matches?(entry, module_node)
        entry.primary_decl.is_a?(::RBS::AST::Declarations::Module) == module_node
      end

      def method_declared?(entry, member)
        entry.each_decl.any? do |decl|
          decl.members.any? do |candidate|
            candidate.is_a?(::RBS::AST::Members::MethodDefinition) &&
              candidate.name == member.name && candidate.kind == member.kind
          end
        end
      end

      def separator(kind)
        kind == :instance ? "#" : "."
      end

      def qualify(prefix, name)
        [prefix, name.delete_prefix("::")].reject(&:empty?).join("::")
      end

      def type_name(full)
        ::RBS::TypeName.parse("::#{full}")
      end

      def buffer_name(decl)
        return nil unless decl&.location

        decl.location.buffer.name.to_s
      end

      # The virtual buffer's source file, from its `virtual:<plugin-id>:<path>` name.
      def source_path(name)
        name.to_s.split(":", 3).last
      end

      # A path as the project shows it: relative to the working directory when it lies under it, as
      # {Analysis::Runner::DiagnosticAggregator#relative_signature_path} does.
      def display_path(path)
        root = "#{Dir.pwd}#{File::SEPARATOR}"
        path.start_with?(root) ? path.delete_prefix(root) : path
      end

      # A source a loss is held by: an inline buffer names its file and says so, a `.rbs` file is its own path.
      def display_source(name)
        return display_path(name) unless name.start_with?("virtual:")

        "#{display_path(source_path(name))} (inline)"
      end

      # One line per dropped file, for the stderr banner. `limit` bounds the list.
      def describe(dropped, limit:)
        listed = dropped.first(limit).map { |name, reason, detail| "    - #{line_for(name, reason, detail)}" }
        listed << "    … and #{dropped.size - limit} more" if dropped.size > limit
        listed.join("\n")
      end

      def line_for(name, reason, detail)
        path = display_path(source_path(name))
        if reason == UNPARSEABLE
          "#{path}: the RBS rendered from its annotations does not parse (the position is in that rendered " \
            "RBS): #{detail}"
        else
          "#{path}: #{loss_text(detail)}"
        end
      end

      # `method M.f, class M::N lost to sig/m.rbs`: the lost declarations, then the source that holds the name.
      def loss_text(detail)
        losses = detail[:losses]
        shown = losses.first(LOSS_LIST_LIMIT).join(", ")
        shown = "#{shown}, and #{losses.size - LOSS_LIST_LIMIT} more" if losses.size > LOSS_LIST_LIMIT
        winner = detail[:winner] ? display_source(detail[:winner]) : "another signature source"
        "#{shown} lost to #{winner}"
      end
    end
  end
end
