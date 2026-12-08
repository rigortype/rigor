# frozen_string_literal: true

require "rbs"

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

      # What a dropped source needs from the build: the built env, the definition builder over it, the other virtual
      # sources (for a winner the built env does not hold), and the dropped source's own buffer name.
      Lookup = Struct.new(:env, :builder, :owners, :name)

      # Which virtual sources declare a given class, module, constant, alias, interface or global name. Built on first
      # use, so a run with no collision never parses the other sources.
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

            InlineRbsDrops.declared_names(decls).uniq.each { |key| (index[key] ||= []) << name }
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
        builder ||= ::RBS::DefinitionBuilder.new(env: built) if built
        sources = virtual_rbs.sort_by(&:first)
        owners = Owners.new(sources)
        sources.filter_map do |name, content|
          next if content.nil? || content.empty? || present&.include?(name)

          decls, error = parse(content)
          if error
            [name, UNPARSEABLE, error]
          elsif present
            [name, COLLISION, collision_detail(decls, Lookup.new(built, builder, owners, name))]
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
        # The buffer name is internal; the position that follows it is in the rendered RBS.
        [nil, e.message.to_s.delete_prefix("#{PARSE_BUFFER_NAME}:").lines.first.to_s.strip]
      end

      # What a collision lost, and the source that holds the name. `losses` are labels such as `class M::N`,
      # `constant M::ITEM`, `method M#f` or `include Enumerable into M`, in declaration order; `winner` is the buffer
      # name of the first source that holds a lost declaration, or nil when none does.
      def collision_detail(decls, lookup)
        losses = []
        winners = []
        walk(decls, "", lookup, losses, winners)
        { losses: losses.freeze, winner: winners.compact.first }.freeze
      end

      # Every class, module, constant, alias, interface and global name a source declares, qualified by its namespace:
      # the key space {Owners} indexes, so a lost name can be traced to another inline source.
      def declared_names(nodes, prefix = "")
        nodes.flat_map do |node|
          key = declared_key(node, prefix)
          next [] unless key

          [key, *declared_names(nested_declarations(node), key)]
        end
      end

      def walk(nodes, prefix, lookup, losses, winners)
        nodes.each do |node|
          case node
          when ::RBS::AST::Declarations::Class, ::RBS::AST::Declarations::Module
            walk_type(node, prefix, lookup, losses, winners)
          when ::RBS::AST::Declarations::Constant
            full = qualify(prefix, node.name.name.to_s)
            walk_named(full, "constant #{full}", lookup.env.constant_decls[type_name(full)], lookup, losses, winners)
          when ::RBS::AST::Declarations::TypeAlias
            full = qualify(prefix, node.name.name.to_s)
            walk_named(full, "type #{full}", lookup.env.type_alias_decls[type_name(full)], lookup, losses, winners)
          when ::RBS::AST::Declarations::Interface
            full = qualify(prefix, node.name.name.to_s)
            walk_named(full, "interface #{full}", lookup.env.interface_decls[type_name(full)], lookup, losses,
                       winners)
          when ::RBS::AST::Declarations::Global
            walk_named(node.name.to_s, "global #{node.name}", lookup.env.global_decls[node.name], lookup, losses,
                       winners)
          end
        end
      end

      def walk_type(node, prefix, lookup, losses, winners)
        full = qualify(prefix, node.name.to_s)
        module_node = node.is_a?(::RBS::AST::Declarations::Module)
        entry = lookup.env.class_decls[type_name(full)]
        if entry.nil? || !kind_matches?(entry, module_node)
          # A class the environment does not hold as this kind loses its members with it, so they are not listed.
          env_buffer = entry ? buffer_name(entry.primary_decl) : constant_owner(lookup.env, full)
          record(losses, winners, "#{module_node ? 'module' : 'class'} #{full}",
                 env_buffer || other_owner(lookup, full))
        else
          walk_members(node, full, entry, lookup, losses, winners)
        end
        walk(nested_declarations(node), full, lookup, losses, winners)
      end

      # The members of a class the environment holds as the same kind: mixins and ivars by declaration, methods by
      # their built definitions.
      def walk_members(node, full, entry, lookup, losses, winners)
        winner = buffer_name(entry.primary_decl)
        node.members.each do |member|
          label = MIXIN_AND_IVAR_LABELS[member.class]
          next if label.nil? || declares_member?(entry, member)

          record(losses, winners, "#{label} #{member.name} in #{full}", winner)
        end
        walk_methods(node, full, entry, lookup, losses, winners)
      end

      # Methods are compared by the built definition, per side: each `def`, `attr_*` and `alias` name the source
      # declares is looked up in the instance (`#`) or singleton (`.`) definition the environment builds. A definition
      # that fails to build counts as a loss: the source's methods on that side cannot be shown to bind.
      def walk_methods(node, full, entry, lookup, losses, winners)
        declared = declared_methods(node.members)
        winner = buffer_name(entry.primary_decl)
        [[:instance, "#"], [:singleton, "."]].each do |side, separator|
          names = declared[side].uniq
          next if names.empty?

          definition = definition_for(lookup.builder, side, type_name(full))
          if definition.nil?
            record(losses, winners, "definitions of #{full} (#{side})", winner)
            next
          end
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

      def declared_key(node, prefix)
        case node
        when ::RBS::AST::Declarations::Class, ::RBS::AST::Declarations::Module
          qualify(prefix, node.name.to_s)
        when ::RBS::AST::Declarations::Constant, ::RBS::AST::Declarations::TypeAlias,
             ::RBS::AST::Declarations::Interface
          qualify(prefix, node.name.name.to_s)
        when ::RBS::AST::Declarations::Global
          node.name.to_s
        end
      end

      def nested_declarations(node)
        return [] unless node.is_a?(::RBS::AST::Declarations::Class) || node.is_a?(::RBS::AST::Declarations::Module)

        node.members.select do |member|
          [::RBS::AST::Declarations::Class, ::RBS::AST::Declarations::Module, ::RBS::AST::Declarations::Constant]
            .any? { |klass| member.is_a?(klass) }
        end
      end

      # The method names a class body declares, per side. A `self?.` member (or `module_function`) names both sides.
      def declared_methods(members)
        members.each_with_object({ instance: [], singleton: [] }) do |member, acc|
          names = method_member_names(member)
          next if names.empty?

          method_sides(member).each { |side| acc[side].concat(names) }
        end
      end

      def method_member_names(member)
        case member
        when ::RBS::AST::Members::MethodDefinition, ::RBS::AST::Members::AttrReader
          [member.name]
        when ::RBS::AST::Members::AttrWriter
          [:"#{member.name}="]
        when ::RBS::AST::Members::AttrAccessor
          [member.name, :"#{member.name}="]
        when ::RBS::AST::Members::Alias
          [member.new_name]
        else
          []
        end
      end

      def method_sides(member)
        case member.kind
        when :instance then [:instance]
        when :singleton then [:singleton]
        else [:instance, :singleton]
        end
      end

      def definition_for(builder, side, type)
        side == :instance ? builder.build_instance(type) : builder.build_singleton(type)
      rescue StandardError
        # A definition the built environment cannot produce is a loss (see {#walk_methods}).
        nil
      end

      # Whether the environment declares the same mixin or ivar, on any declaration of the class.
      def declares_member?(entry, member)
        entry.each_decl.any? do |decl|
          decl.members.any? { |candidate| candidate.class == member.class && candidate.name == member.name }
        end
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
        entry.primary_decl.is_a?(::RBS::AST::Declarations::Module) == module_node
      end

      def constant_owner(env, full)
        buffer_name(env.constant_decls[type_name(full)]&.decl)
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
    end
  end
end
