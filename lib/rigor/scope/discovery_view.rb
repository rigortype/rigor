# frozen_string_literal: true

module Rigor
  class Scope
    # ADR-134 WD2, slice S2 — the recording view over one cross-file table of a {DiscoveryIndex}, in **logging
    # mode**: it files a row for every read and seals nothing.
    #
    # A row is `(member, key)` or `(member, key, inner)` (WD1): the member's name and the table's own key objects.
    # It carries no path and no line, and a lookup of an absent key files the same row as a hit: in a table of
    # nested tables that is `(member, key, PRESENT)`, which the view tells from the table's own entries (see
    # {#child}). Three sentinels stand where a reader observes something other than one entry: {PRESENT} (a bucket's
    # presence), {EMPTY} (the table's emptiness) and {ALL} (every entry under the prefix).
    #
    # The view is not a `Hash` or a `Set`. Its own methods are the **pinned surface** ({ROW_RULES}), and each names
    # the row it files, hit or miss; a `fetch` that raises has filed its row first. Every other message reaches
    # {#method_missing}, which answers what the table answers and files the read as *unpinned*: `(member, ALL)` with
    # the method's name and the reader's site. That is the difference from a sealed view, which would raise there. The
    # unpinned reads of a run are the audit's inventory of scans (`Rigor::ReadAudit`, measurement O3).
    #
    # A view is built only while the audit is on (`Rigor::ReadAudit.view`); a default run never loads a reader
    # through one.
    class DiscoveryView < BasicObject
      # A bucket's presence, read apart from its entries: `table[key]` where the value is a nested table.
      PRESENT = :"<present>"
      # The table's emptiness (`empty?`), which a reader branches on without naming a key.
      EMPTY = :"<empty>"
      # Every entry under the prefix: a whole-table read `(member, ALL)`, a bucket's enumeration `(member, key, ALL)`.
      ALL = :*

      # The pinned surface: each public method of the view and the row it files. `:point` is `(member, key)`, or
      # `(member, key, PRESENT)` where the value is a nested table and the reader got a child view to read it
      # through; `:empty` is `(member, EMPTY)`; `:scan` is `(member, ALL)` under a site the caller names.
      ROW_RULES = {
        :[] => :point, fetch: :point, key?: :point, include?: :point, dig: :point, empty?: :empty, scan: :scan
      }.freeze

      # The messages that read no entry: an identity or a class test of the table itself. They are answered without
      # a row. `==`, `!=`, `equal?`, `hash` and `eql?` are identity (ADR-134 WD2), so a view is a valid key of an
      # identity-keyed memo and two views never compare by content.
      META = %i[nil? is_a? kind_of? instance_of? class frozen? respond_to? object_id].freeze

      # `keep` is whatever must live as long as the view does (the audit's own table of a table's views).
      def initialize(member, table, audit, keep = nil)
        @member = member
        @table = table
        @audit = audit
        @keep = keep
        @children = nil
        @nested = nil
      end

      # The table itself. For the audit and the fold only: a read through it files nothing.
      def __table__ = @table

      def __member__ = @member

      def [](key)
        value = @table[key]
        child(key, value)
      end

      # A miss is filed before the table's own `fetch` runs: with no default that raises, and the reader that
      # rescues the `KeyError` has still branched on the key's absence.
      def fetch(key, *default, &)
        return child(key, @table[key]) if @table.key?(key)

        child(key, nil)
        @table.fetch(key, *default, &)
      end

      def key?(key)
        @audit.file(@member, key, presence)
        @table.key?(key)
      end

      def include?(key)
        @audit.file(@member, key, presence)
        @table.include?(key)
      end

      def dig(key, *rest)
        value = child(key, @table[key])
        rest.empty? || value.nil? ? value : value.dig(*rest)
      end

      def empty?
        @audit.file(@member, EMPTY, nil)
        @table.empty?
      end

      # The sanctioned whole-table read: every entry, under a site the reader names. A sealed view offers no other
      # enumeration.
      def scan(site)
        @audit.file_scan(@member, ALL, :scan, site)
        @table
      end

      def hash = __id__.hash

      def eql?(other) = equal?(other)

      META.each do |name|
        define_method(name) { |*args| @table.__send__(name, *args) }
      end

      def respond_to_missing?(name, include_private = false) = @table.respond_to?(name, include_private)

      # Logging mode: an unpinned message is answered by the table and filed as a whole-table read.
      def method_missing(name, ...)
        return super unless @table.respond_to?(name)

        @audit.file_scan(@member, ALL, name, nil)
        @table.__send__(name, ...)
      end

      private

      # Files the row of a keyed read and answers its value: a nested table as a {Bucket}, anything else as it is.
      # An absent key files the row a hit would: `(member, key, PRESENT)` in a table of nested tables.
      def child(key, value)
        unless nested?(value)
          @audit.file(@member, key, value.nil? ? presence : nil)
          return value
        end

        @audit.file(@member, key, PRESENT)
        held = (@children ||= {})[key]
        return held if held && held.__table__.equal?(value)

        @children[key] = Bucket.new(@member, key, value, @audit)
      end

      def nested?(value) = ::Hash === value || ::Set === value # rubocop:disable Style/CaseEquality -- no is_a? here

      # The inner key of a row that reads a key's presence and no value: {PRESENT} when the table's entries are
      # nested tables, nil otherwise. The table's first entry says which, since a member's entries are of one shape;
      # an empty Hash has none to say, and files `(member, key)`. A Set's entries are its keys.
      def presence
        nested = @nested
        if nested.nil?
          return nil unless ::Hash === @table && !@table.empty? # rubocop:disable Style/CaseEquality

          @nested = nested = nested?(@table.each_value.first)
        end
        nested ? PRESENT : nil
      end

      # The view of one nested table: `discovered_methods["Foo"]`. A keyed read files `(member, key, inner)`; any
      # other message enumerates the bucket and files `(member, key, ALL)`, which is a pinned row and needs no site.
      class Bucket < BasicObject
        ROW_RULES = { :[] => :point, fetch: :point, key?: :point, include?: :point, dig: :point }.freeze

        def initialize(member, key, table, audit)
          @member = member
          @key = key
          @table = table
          @audit = audit
        end

        def __table__ = @table

        def [](inner)
          @audit.file(@member, @key, inner)
          @table[inner]
        end

        def fetch(inner, ...)
          @audit.file(@member, @key, inner)
          @table.fetch(inner, ...)
        end

        def key?(inner)
          @audit.file(@member, @key, inner)
          @table.key?(inner)
        end

        def include?(inner)
          @audit.file(@member, @key, inner)
          @table.include?(inner)
        end

        def dig(inner, *rest)
          @audit.file(@member, @key, inner)
          @table.dig(inner, *rest)
        end

        def hash = __id__.hash

        def eql?(other) = equal?(other)

        META.each do |name|
          define_method(name) { |*args| @table.__send__(name, *args) }
        end

        def respond_to_missing?(name, include_private = false) = @table.respond_to?(name, include_private)

        def method_missing(name, ...)
          return super unless @table.respond_to?(name)

          @audit.file(@member, @key, ALL)
          @table.__send__(name, ...)
        end
      end
    end
  end
end
