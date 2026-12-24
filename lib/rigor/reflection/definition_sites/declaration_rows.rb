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

      # One declaration of a {Recorded} name in one file. `kind` is `:class`, `:module`, `:constant` or `:method`.
      # `line` is nil where no site is read, and `lineless` then says why: `:member`, a definer no `def` writes
      # (`attr_*`, `define_method`, `alias`, a `Struct` / `Data` member), or `:unread`, a file that does not yield
      # the node. It is nil where there is a line.
      Declaration = Data.define(:kind, :path, :line, :lineless) do
        def initialize(kind:, path:, line:, lineless: nil) = super
      end

      # The `table` of a method's {Recorded} name and the `kind` of its {Declaration}s.
      METHOD_ROW = :method

      # #4178 — every class and module some file declares, under the fold's names: the names {#header_sites} reads.
      def declared_names = declaring_classes { true }.map { |_path, _bundle, local| folded_name(local) }.uniq

      # #4178 — every constant some file writes (`NAME = …`, `||=`, a multiple assignment, an alias), under the name
      # the write spells with its lexical prefix, whatever it holds. A compact header the fold re-anchored moves the
      # names written under it, as it moves a class (#4192).
      def written_constant_names
        names = @bundles.values.flat_map { |bundle| (bundle[:constant_writes] || {}).keys }
        names.uniq.reject { |name| name.start_with?(Inference::ScopeIndexer::DYNAMIC_TARGET_PREFIX) }
             .map { |name| folded_name(name) }.uniq
      end

      # Every class, module, constant write and method the bundles record, one {Recorded} per name. The rows of a
      # write no name spells and of a top-level `def` are recorded under the walk's own keys, which no reader prints.
      def recorded
        found = {}
        record_types(found)
        record_methods(found)
        found.map { |(table, owner, name, side), files| Recorded.new(table, owner, name, side, files) }
      end

      # The declarations of `entry`, a {Recorded}, in every file that records it.
      # A file may be listed twice, and so may a row: a reader takes each row once.
      def declarations(entry)
        entry.files.flat_map do |path, bundle, local|
          case entry.table
          when :type then type_declarations(path, bundle, local)
          when :constant then constant_declarations(path, bundle, local)
          else method_declarations(path, bundle, local, entry.method_name, entry.side)
          end
        end
      end

      private

      def record(found, key, file)
        (found[key] ||= []) << file
      end

      def record_types(found)
        declaring_classes { true }.each do |path, bundle, local|
          record(found, [:type, folded_name(local), nil, nil], [path, bundle, local])
        end
        @bundles.each do |path, bundle|
          (bundle[:constant_writes] || {}).each_key do |local|
            record(found, [:constant, folded_name(local), nil, nil], [path, bundle, local])
          end
        end
      end

      def record_methods(found)
        @bundles.each do |path, bundle|
          method_records(bundle).each do |local, name, side|
            record(found, [METHOD_ROW, folded_name(local), name, side], [path, bundle, local])
          end
        end
      end

      def type_declarations(path, bundle, local)
        file = read(path, bundle)
        headers = file ? file.headers.filter_map { |declared, node| node if declared == local } : EMPTY
        return [unread(path, :constant)] if headers.empty?

        kind = @discovery.declared_module?(folded_name(local)) ? :module : :class
        headers.map { |node| Declaration.new(kind: kind, path: path, line: node.location.start_line) }
      end

      # A write that creates a class is listed by its header, so it is not listed again as a constant.
      def constant_declarations(path, bundle, local)
        file = read(path, bundle)
        return [unread(path, :constant)] if file.nil?

        headed = file.headers.filter_map { |declared, node| node if declared == local }
        file.constant_writes_of(local).reject { |node| headed.include?(node) }.map do |node|
          Declaration.new(kind: :constant, path: path, line: node.location.start_line)
        end
      end

      # A line for each `def` of the key in the file: those the site readers find, and those of its range rows,
      # which still stand where an `alias` has since taken the name, so the readers answer no `def` for it. None,
      # and the name is listed once without a line.
      def method_declarations(path, bundle, local, name, side)
        file = read(path, bundle)
        return [unread(path, METHOD_ROW)] if file.nil?

        sites, status = file_method_sites(path, bundle, local, name, side)
        lines = sites.map { |site| file.line_of(site.selection.first) } | rowed_lines(file, bundle, local, name, side)
        return lines.map { |line| Declaration.new(kind: METHOD_ROW, path: path, line: line) } unless lines.empty?

        # `:unrecoverable`, a handle whose `def` the strict read does not yield, is `:unread`. The handles and the
        # read come of the same bytes, so no input is known to reach it; it stays so that a failed read is never
        # reported as a name a call made.
        [Declaration.new(kind: METHOD_ROW, path: path, line: nil,
                         lineless: status == :member_reader ? :member : :unread)]
      end

      def rowed_lines(file, bundle, local, name, side)
        owned_rows(bundle, local, name, side).filter_map do |start, finish|
          file.def_at(start, finish)&.name_loc&.start_line
        end
      end

      def unread(path, kind) = Declaration.new(kind: kind, path: path, line: nil, lineless: :unread)
    end
  end
end
