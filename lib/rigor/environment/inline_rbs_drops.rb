# frozen_string_literal: true

require "rbs"
require_relative "guarded_definition_builder"
require_relative "inline_rbs_drops/members"

module Rigor
  class Environment
    # Issue #3811 — the inline-RBS (virtual) buffers the loader dropped, and why. A synthesizer's text is skipped whole
    # when it does not parse, and when it declares a name another signature source already declares; the rest of the
    # environment loads either way (ADR-5). Before this module the skip was silent: every annotation in the file
    # vanished with no diagnostic saying so.
    #
    # A collision is reported only when the dropped source LOSES something: a declaration it carried that the built
    # environment no longer provides. A loss is judged by the BUILT environment, not by how a member is spelled: a
    # method counts as declared when its built definition (instance or singleton) has that name, whichever member
    # declared it (`def`, `attr_*`, `alias`). A source that `sig/` mirrors therefore loses nothing and is not reported.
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

      # The labels of the members a class body carries that are not methods: mixins and instance variables.
      MIXIN_AND_IVAR_LABELS = {
        ::RBS::AST::Members::Include => "include",
        ::RBS::AST::Members::Extend => "extend",
        ::RBS::AST::Members::Prepend => "prepend",
        ::RBS::AST::Members::InstanceVariable => "ivar",
        ::RBS::AST::Members::ClassInstanceVariable => "class ivar",
        ::RBS::AST::Members::ClassVariable => "class variable"
      }.freeze

      # The labels of the top-level declarations that are not classes: constants, aliases, interfaces and globals.
      NAMED_LABELS = {
        ::RBS::AST::Declarations::Constant => "constant",
        ::RBS::AST::Declarations::TypeAlias => "type",
        ::RBS::AST::Declarations::Interface => "interface",
        ::RBS::AST::Declarations::Global => "global"
      }.freeze

      # What a dropped source needs from the build: the built env, the definition builder over it, the other virtual
      # sources (for a winner the built env does not hold), and the dropped source's own buffer name.
      Lookup = Struct.new(:env, :builder, :owners, :name) do
        def named(name)
          Lookup.new(env, builder, owners, name)
        end
      end

      # Which virtual sources declare a given name. Built on first use, so a run with no collision never parses the
      # other sources.
      class Owners
        def initialize(sources)
          @sources = sources
          @index = nil
        end

        # @return the buffer names of the other virtual sources that declare `key`, in name order.
        def other_than(key, except)
          (@index ||= build_index).fetch(key, []).reject { |name| name == except }
        end

        private

        def build_index
          @sources.each_with_object({}) do |(name, content), index|
            decls, error = InlineRbsDrops.parse(content)
            next if error

            Members.declared_names(decls).uniq.each { |key| (index[key] ||= []) << name }
          end
        end
      end

      module_function

      # @param built — the built RBS::Environment, or nil when the build failed as a whole. Without it only the
      #   unparseable drops are knowable: a collision needs the env to be absent from.
      # @param virtual_rbs — `[[name, content], ...]`, the loader's virtual buffers.
      # @param builder — the RBS::DefinitionBuilder over `built` (the loader's memoised one, so the definitions are the
      #   ones the run uses); nil builds one.
      # @return `[[name, reason, detail], ...]` sorted by name, empty when nothing was dropped. Includes collisions
      #   that lost nothing; {.reportable} filters those out.
      def derive(built, virtual_rbs, builder: nil)
        present = built&.buffers&.to_set(&:name)
        builder ||= GuardedDefinitionBuilder.new(env: built) if built
        sources = virtual_rbs.sort_by(&:first)
        context = Lookup.new(built, builder, Owners.new(sources), nil)
        sources.filter_map { |name, content| drop_of(name, content, present, context) }.freeze
      end

      # The drop a virtual source is, or nil when the source is kept or empty.
      def drop_of(name, content, present, context)
        return if content.nil? || content.empty? || present&.include?(name)

        decls, error = parse(content)
        return [name, UNPARSEABLE, error] if error
        return unless present

        [name, COLLISION, collision_detail(decls, context.named(name))]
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
        # The buffer name is internal; the position that follows it is in the rendered RBS.
        [nil, e.message.to_s.delete_prefix("#{PARSE_BUFFER_NAME}:").lines.first.to_s.strip]
      end

      # What a collision lost, and the source that holds the name. `losses` are labels such as `class M::N`,
      # `constant M::ITEM`, `method M#f` or `include Enumerable in M`, in declaration order; `winner` is the buffer name
      # of the first source that holds a lost declaration, or nil when none does.
      def collision_detail(decls, lookup)
        losses = []
        winners = []
        walk(decls, "", lookup, losses, winners)
        winner = winners.compact.first || colliding_owner(decls, lookup)
        { losses: losses.freeze, winner: winner }.freeze
      end

      # The inline source that owns a name this source declares and the environment already holds. It is named as the
      # winner when no lost declaration has an owner of its own: the collision is the duplicated name, not the loss.
      def colliding_owner(decls, lookup)
        Members.declared_names(decls).lazy.filter_map { |key| other_owner(lookup, key) }.first
      end

      def walk(nodes, prefix, lookup, losses, winners)
        nodes.each { |node| walk_node(node, prefix, lookup, losses, winners) }
      end

      def walk_node(node, prefix, lookup, losses, winners)
        case node
        when ::RBS::AST::Declarations::Class, ::RBS::AST::Declarations::Module
          walk_type(node, prefix, lookup, losses, winners)
        when *NAMED_LABELS.keys
          key = Members.declared_key(node, prefix)
          label = "#{NAMED_LABELS.fetch(node.class)} #{key}"
          walk_named(key, label, declared_in_env(lookup.env, node, key), lookup, losses, winners)
        end
      end

      def declared_in_env(env, node, key)
        case node
        when ::RBS::AST::Declarations::Constant then env.constant_decls[type_name(key)]
        when ::RBS::AST::Declarations::TypeAlias then env.type_alias_decls[type_name(key)]
        when ::RBS::AST::Declarations::Interface then env.interface_decls[type_name(key)]
        when ::RBS::AST::Declarations::Global then env.global_decls[node.name]
        end
      end

      def walk_type(node, prefix, lookup, losses, winners)
        full = Members.qualify(prefix, node.name.to_s)
        module_node = node.is_a?(::RBS::AST::Declarations::Module)
        entry = lookup.env.class_decls[type_name(full)]
        if entry.nil? || !kind_matches?(entry, module_node)
          # A class the environment does not hold as this kind loses its members with it, so they are not listed.
          env_buffer = entry ? buffer_name(Members.primary_decl(entry)) : constant_owner(lookup.env, full)
          record(losses, winners, "#{module_node ? 'module' : 'class'} #{full}",
                 env_buffer || other_owner(lookup, full))
        else
          walk_members(node, full, entry, lookup, losses, winners)
        end
        walk(Members.nested_declarations(node), full, lookup, losses, winners)
      end

      # The members of a class the environment holds as the same kind: mixins and ivars by declaration, methods by
      # their built definitions.
      def walk_members(node, full, entry, lookup, losses, winners)
        winner = buffer_name(Members.primary_decl(entry))
        node.members.each do |member|
          label = MIXIN_AND_IVAR_LABELS[member.class]
          next if label.nil? || Members.declares_member?(lookup.env, full, entry, member)

          record(losses, winners, "#{label} #{member.name} in #{full}", winner)
        end
        walk_methods(node, full, entry, lookup, losses, winners)
      end

      # Methods are compared by the built definition, per side: each `def`, `attr_*` and `alias` name the source
      # declares is looked up in the instance (`#`) or singleton (`.`) definition the environment builds. A definition
      # that fails to build is not a loss: the environment's own diagnostic names that failure, and no row is raised.
      def walk_methods(node, full, entry, lookup, losses, winners)
        declared = Members.declared_methods(node.members)
        winner = buffer_name(Members.primary_decl(entry))
        [[:instance, "#"], [:singleton, "."]].each do |side, separator|
          names = declared[side].uniq
          next if names.empty?

          definition = definition_for(lookup.builder, side, type_name(full))
          next if definition.nil?

          names.each do |name|
            next if definition.methods.key?(name)

            record(losses, winners, "method #{full}#{separator}#{name}", winner)
          end
        end
      end

      def walk_named(key, label, present, lookup, losses, winners)
        return if present

        record(losses, winners, label, other_owner(lookup, key))
      end

      def record(losses, winners, label, winner)
        losses << label
        winners << winner
      end

      # The buffer of the first OTHER virtual source that declares `key`: the inline winner a loss names when the built
      # environment does not hold the name.
      def other_owner(lookup, key)
        lookup.owners.other_than(key, lookup.name).first
      end

      def definition_for(builder, side, type)
        side == :instance ? builder.build_instance(type) : builder.build_singleton(type)
      rescue StandardError
        # A definition the built environment cannot produce is reported by the environment, not here (see
        # {#walk_methods}).
        nil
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

      # `method M#f, class M::N lost to sig/m.rbs`: the lost declarations, then the source that holds the name.
      def loss_text(detail)
        losses = detail[:losses]
        shown = losses.first(LOSS_LIST_LIMIT).join(", ")
        shown = "#{shown}, and #{losses.size - LOSS_LIST_LIMIT} more" if losses.size > LOSS_LIST_LIMIT
        winner = detail[:winner] ? display_source(detail[:winner]) : "another signature source"
        "#{shown} lost to #{winner}"
      end

      # A source a loss is held by: an inline buffer names its file and says so, a `.rbs` file is its own path.
      def display_source(name)
        return display_path(name) unless name.start_with?("virtual:")

        "#{display_path(source_path(name))} (inline)"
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

      def kind_matches?(entry, module_node)
        Members.primary_decl(entry).is_a?(::RBS::AST::Declarations::Module) == module_node
      end

      def constant_owner(env, full)
        buffer_name(env.constant_decls[type_name(full)]&.decl)
      end

      def type_name(full)
        ::RBS::TypeName.parse("::#{full}")
      end

      def buffer_name(decl)
        return nil unless decl&.location

        decl.location.buffer.name.to_s
      end
    end
  end
end
