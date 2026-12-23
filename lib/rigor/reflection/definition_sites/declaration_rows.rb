# frozen_string_literal: true

module Rigor
  module Reflection
    # #4180 — every declaration the bundles record, for a reader that searches by name (`rigor symbols`). It is the
    # same bundles and the same strict reads the site readers use; nothing is typed.
    class DefinitionSites
      # A name some file records: `table` is `:type` (a class or module), `:constant` (a constant write) or
      # `:method`; `owner` is the fold's name of the class, module or constant; `method_name` and `side` are set for
      # `:method` alone. `files` are the `[path, bundle, the owner's name in that file's rows]` that record it.
      Recorded = Data.define(:table, :owner, :method_name, :side, :files)

      # One declaration of a {Recorded} name in one file. `line` is nil where no site is read: a member definer
      # (`attr_*`, `define_method`, `alias`, a `Struct` / `Data` member), or a file that does not yield the node.
      # `kind` is `:class`, `:module`, `:constant` or `:method`.
      Declaration = Data.define(:kind, :path, :line)

      # The `table` of a method's {Recorded} name and the `kind` of its {Declaration}s.
      METHOD_ROW = :method

      # Every class, module, constant write and method the bundles record, one {Recorded} per name. The rows of a
      # write no name spells and of a top-level `def` are recorded under the walk's own keys, which no reader prints.
      def recorded
        found = {}
        @bundles.each do |path, bundle|
          record_types(found, path, bundle)
          record_methods(found, path, bundle)
        end
        found.map { |(table, owner, name, side), files| Recorded.new(table, owner, name, side, files.uniq) }
      end

      # The declarations of `entry`, a {Recorded}, in every file that records it.
      def declarations(entry)
        entry.files.flat_map do |path, bundle, local|
          case entry.table
          when :type then type_declarations(path, bundle, local)
          when :constant then constant_declarations(path, bundle, local)
          else method_declarations(path, bundle, local, entry.method_name, entry.side)
          end
        end.uniq
      end

      private

      def record(found, key, file)
        (found[key] ||= []) << file
      end

      def record_types(found, path, bundle)
        (bundle[:classes]&.keys || EMPTY).each do |local|
          record(found, [:type, folded_name(local), nil, nil], [path, bundle, local])
        end
        (bundle[:constant_writes] || {}).each_key do |local|
          record(found, [:constant, folded_name(local), nil, nil], [path, bundle, local])
        end
      end

      # The names of the existence table and the handles: a `module_function` copy is in the handles alone.
      def record_methods(found, path, bundle)
        record_existence(found, path, bundle)
        SIDE_KINDS.each_key do |side|
          handle_table(bundle, side).each do |local, names|
            names.each_key { |name| record_method(found, path, bundle, local, name, side) }
          end
        end
      end

      def record_existence(found, path, bundle)
        (bundle[:methods] || {}).each do |local, names|
          names.each do |name, kind|
            SIDE_KINDS.each do |side, kinds|
              record_method(found, path, bundle, local, name, side) if kinds.include?(kind)
            end
          end
        end
      end

      def record_method(found, path, bundle, local, name, side)
        record(found, [METHOD_ROW, folded_name(local), name, side], [path, bundle, local])
      end

      def type_declarations(path, bundle, local)
        file = read(path, bundle)
        headers = file ? file.headers.filter_map { |declared, node| node if declared == local } : EMPTY
        return [Declaration.new(kind: :constant, path: path, line: nil)] if headers.empty?

        kind = type_kind(bundle, local)
        headers.map { |node| Declaration.new(kind: kind, path: path, line: header_line(node)) }
      end

      # The fold marks a module in the file's envelope table; a `class` header, or a class built by a write, is not.
      def type_kind(bundle, local)
        marked = bundle[:parameter_envelopes]&.[](local)&.key?(Scope::DiscoveryIndex::ENVELOPE_MODULE_MARK)
        marked ? :module : :class
      end

      # A write that creates a class is listed by its header, so it is not listed again as a constant.
      def constant_declarations(path, bundle, local)
        file = read(path, bundle)
        return [Declaration.new(kind: :constant, path: path, line: nil)] if file.nil?

        headed = file.headers.filter_map { |declared, node| node if declared == local }
        file.constant_writes_of(local).reject { |node| headed.include?(node) }.map do |node|
          Declaration.new(kind: :constant, path: path, line: header_line(node))
        end
      end

      # The line of the name a header or a constant write spells.
      def header_line(node)
        return node.constant_path.location.start_line if node.respond_to?(:constant_path)
        return node.name_loc.start_line if node.respond_to?(:name_loc)

        (node.respond_to?(:target) ? node.target : node).location.start_line
      end

      # Every `def` of the key in the file: the range rows' and the handle's. None, and the name is a member
      # definer's, listed once without a line.
      def method_declarations(path, bundle, local, name, side)
        file = read(path, bundle)
        nodes = file ? def_nodes_of(file, bundle, local, name, side) : EMPTY
        return [Declaration.new(kind: METHOD_ROW, path: path, line: nil)] if nodes.empty?

        nodes.map { |node| Declaration.new(kind: METHOD_ROW, path: path, line: node.name_loc.start_line) }
      end

      def def_nodes_of(file, bundle, local, name, side)
        nodes = owned_rows(bundle, local, name, side).filter_map { |start, finish| file.def_at(start, finish) }
        row = handle_table(bundle, side).dig(local, name)
        held = row && row[1] == name.to_s && file.strict_def(row)
        held && nodes.none? { |node| node.equal?(held) } ? nodes + [held] : nodes
      end
    end
  end
end
