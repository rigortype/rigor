# frozen_string_literal: true

require_relative "../reflection/definition_sites"
require_relative "target"

module Rigor
  module Navigation
    # `rigor symbols QUERY` (ADR-142 WD1): the declarations whose name, as the symbol grammar writes it, contains
    # the query, case-insensitively. It reads the discovery fold's bundles and parses the files that declare a match;
    # it types nothing. A name that the grammar or the symbol resolver would not take back unchanged is not listed.
    module Symbols
      # One printed row. `kind` is `:class`, `:module`, `:constant` or `:method`; `side` is `:instance` or
      # `:singleton` for a method and nil otherwise; `line` is nil where no line is read, and `lineless` then says
      # why ({Reflection::DefinitionSites::Declaration}).
      Row = Data.define(:kind, :name, :side, :path, :line, :lineless)

      # What the search printed: `rows` are those of the page, `page` the cut ({Page}).
      Result = Data.define(:query, :rows, :page)

      # `listed` is every matching row; `printed` those on the page.
      Page = Data.define(:limit, :offset, :listed, :printed)

      DEFAULT_LIMIT = 200
      SEPARATORS = { instance: "#", singleton: ".", nil => "" }.freeze
      private_constant :SEPARATORS

      module_function

      # @param sites — a {Reflection::DefinitionSites} over the disk fold.
      # @param path_of — turns a path the fold read into the one printed.
      def search(sites, query, path_of:, limit: nil, offset: 0)
        rows = rows_of(sites, query, path_of)
        limit ||= DEFAULT_LIMIT
        printed = rows.drop(offset).first(limit)
        Result.new(query: query, rows: printed,
                   page: Page.new(limit: limit, offset: offset, listed: rows.size, printed: printed.size))
      end

      def rows_of(sites, query, path_of)
        recorded = sites.recorded
        names = recorded.reject { |entry| entry.table == Reflection::DefinitionSites::METHOD_ROW }.to_set(&:owner)
        needle = query.downcase
        rows = recorded.flat_map do |entry|
          name = printed_name(entry, names)
          next [] unless name&.downcase&.include?(needle)

          sites.declarations(entry).map do |found|
            Row.new(kind: found.kind, name: name, side: entry.side, path: path_of.call(found.path), line: found.line,
                    lineless: found.lineless)
          end
        end
        rows.uniq.sort_by { |row| order(row, needle) }
      end

      # The name of `entry` where the grammar reads it back as this class, method and side and the resolver matches
      # it exactly, else nil: a name the grammar cannot spell (`define_method("a b")`, an anonymous class), one in
      # another encoding than UTF-8, a method of a name no project file declares.
      def printed_name(entry, names)
        owner = entry.owner
        method_name = entry.method_name&.to_s
        return unless names.include?(owner) && [owner, method_name].all? { |part| utf8?(part) }

        name = "#{owner}#{SEPARATORS.fetch(entry.side)}#{method_name}"
        name if reads_back?(name, entry)
      end

      def utf8?(part) = part.nil? || (part.valid_encoding? && (part.encoding == Encoding::UTF_8 || part.ascii_only?))

      def reads_back?(name, entry)
        target = Target.parse(name)
        target.is_a?(Target::Named) &&
          [target.class_name, target.method_name, target.side] == [entry.owner, entry.method_name&.to_s, entry.side]
      rescue Target::Error
        false
      end

      # Names equal to the query first, then by name, kind, path and line.
      def order(row, needle)
        [row.name.downcase == needle ? 0 : 1, row.name, row.kind, row.path, row.line.to_i]
      end

      private_class_method :rows_of, :printed_name, :utf8?, :reads_back?, :order
    end
  end
end
