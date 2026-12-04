# frozen_string_literal: true

module Rigor
  module Reflection
    # {DefinitionSites#ownerless}' read: the range rows of every file that hold a name with no side, sorted into
    # concern-block definitions, the other `def`s, and the rows that are no `def`.
    class DefinitionSites
      private

      def read_ownerless(name)
        found = { block_definitions: [], unattributed: [], placements: [], member_rows: false, unread: [] }
        @bundles.each do |path, bundle|
          rows = range_rows(bundle).select { |row| row[2] == name && row[3].nil? }
          next if rows.empty?

          file = read(path, bundle)
          next found[:unread] << path if file.nil?

          rows.each { |row| file_ownerless(found, file, bundle, row, name) }
        end
        Ownerless.new(**found.transform_values { |value| value.is_a?(Array) ? value.freeze : value })
      end

      def file_ownerless(found, file, bundle, row, name)
        node = file.def_at(row[0], row[1])
        return found[:member_rows] = true if node.nil?

        owners = file.concern_block_def?(node) ? handle_owners(file, bundle, node, name) : EMPTY
        return unattributed(found, file, node) if owners.empty?

        found[:block_definitions] << BlockDefinition.new(owners: owners, site: def_site(file, node, :block_def),
                                                         side: file.concern_block_side(node))
      end

      def unattributed(found, file, node)
        site = def_site(file, node, :unattributed_def)
        found[:unattributed] << site
        owner = file.nested_def_owner(node)
        side = file.concern_block_side(node)
        return if owner.nil? && side.nil?

        found[:placements] << Placement.new(site: site, owner: owner && folded_name(owner), side: side)
      end
    end
  end
end
