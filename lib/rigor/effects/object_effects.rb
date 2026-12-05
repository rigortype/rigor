# frozen_string_literal: true

require "yaml"

module Rigor
  module Effects
    # ADR-135 WD3 — the object-effects table: what a core method does to its receiver, what its result is, what it
    # does with its arguments and when its block runs, one row per (class, selector). The data is
    # `data/effects/object_effects.yml`, hand-audited and checked by the oracles of
    # `spec/rigor/effects/object_effects_oracle_spec.rb`; the contract is `docs/internal-spec/effect-summaries.md`
    # § "The object-effects table".
    #
    # **Engine-free.** This file requires nothing of Rigor's, so the inference seams and the effect catalogue can load
    # it before anything else, and it never opens a second file: not the effect catalogue, not `data/builtins`
    # (ADR-103 WD3 stands).
    #
    # Every legacy selector list of the mutation seams is a *projection* of the table ({.projection}): a named query
    # in the data file's `projections:` that answers the list the seam reads. A projection is exact (the selectors
    # whose row matches its query, less the `except:` rows and with the `plus:` rows, each a legacy divergence with
    # its reason) or curated (`names:`, a list whose miss costs only precision, each name a row its query must hold
    # for, `violations:` excepted). The table loads once, when this file is required.
    module ObjectEffects
      DATA_PATH = File.expand_path("../../../data/effects/object_effects.yml", __dir__).freeze

      class Error < StandardError
      end

      # One row, resolved: the module that owns it, its selector, the side (`:instance` or `:singleton`) and its
      # facets, `{ "facet" => [values] }`.
      Row = Data.define(:owner, :selector, :side, :facets) do
        # The row's values for `facet`, always an Array (`[]` when the row is silent on it).
        def values(facet)
          value = facets[facet]
          case value
          when nil then []
          when Hash then value.values
          when Array then value
          else [value]
          end
        end
      end

      # The parsed table: rows by owner, the core ancestry each class's rows are looked up through, and the
      # projections.
      class Table
        attr_reader :rows, :ancestry, :projections, :positions, :samples, :generated

        def initialize(raw)
          @ancestry = (raw["ancestry"] || {}).transform_values(&:freeze).freeze
          @rows = {
            instance: build_rows(raw["rows"] || {}, :instance),
            singleton: build_rows(raw["singleton_rows"] || {}, :singleton)
          }.freeze
          @projections = (raw["projections"] || {}).transform_keys(&:to_sym).freeze
          @positions = (raw["positions"] || {}).freeze
          @samples = (raw["samples"] || {}).freeze
          @generated = (raw["generated"] || {}).freeze
          @cache = {}
          freeze_projections
          freeze
        end

        # The row `klass` answers `selector` with on `side`: its own, or the nearest one of its core ancestry.
        def row(klass, selector, side: :instance)
          table = rows.fetch(side)
          lineage(klass).each do |owner|
            found = table.dig(owner, selector.to_sym)
            return found if found
          end
          nil
        end

        # The modules `klass`'s rows are looked up through, nearest first.
        def lineage(klass) = ancestry.fetch(klass, [klass])

        # The selectors `klass` has a row for on `side`, its ancestry's included.
        def selectors(klass, side: :instance)
          table = rows.fetch(side)
          lineage(klass).flat_map { |owner| (table[owner] || {}).keys }.uniq
        end

        # The frozen value the projection `name` answers ({ObjectEffects.projection}).
        def projection(name)
          @cache.fetch(name.to_sym)
        end

        private

        def build_rows(raw, side)
          raw.to_h do |owner, selectors|
            built = (selectors || {}).to_h do |selector, facets|
              [selector.to_sym, Row.new(owner:, selector: selector.to_sym, side:, facets: (facets || {}).freeze)]
            end
            [owner, built.freeze]
          end.freeze
        end

        # Every projection is computed once, at load: the seams read them as constants.
        def freeze_projections
          projections.each_key { |name| @cache[name] = Projection.new(self, projections.fetch(name)).value }
          @cache.freeze
        end
      end

      # One projection's query, evaluated against a {Table}.
      class Projection
        WRITES = %w[adds removes reorders rewrites replaces reconfigures].freeze

        def initialize(table, spec)
          @table = table
          @spec = spec
        end

        def value
          case shape
          when "set" then names_of(@spec).to_set.freeze
          when "array" then names_of(@spec).freeze
          when "by_class" then by_class { |spec| names_of(spec) }
          when "by_class_set" then by_class { |spec| names_of(spec).to_set.freeze }
          when "groups" then groups
          when "indexed" then indexed
          when "by_class_indexed" then by_class_indexed
          when "arities" then arities
          else raise Error, "unknown projection shape #{shape.inspect}"
          end
        end

        private

        def shape = @spec.fetch("shape", "set")

        def classes(spec = @spec) = Array(spec.fetch("of"))

        # The selectors a (sub-)projection answers, in order: curated `names:`, or the query's answer with the
        # `except:` rows removed and the `plus:` rows added.
        def names_of(spec)
          return Array(spec["names"]).map(&:to_sym) if spec.key?("names")

          found = classes(spec).flat_map do |klass|
            @table.selectors(klass, side: side(spec)).select { |selector| matches?(spec, klass, selector) }
          end.uniq
          found - Array(spec["except"]&.keys).map(&:to_sym) + Array(spec["plus"]&.keys).map(&:to_sym)
        end

        def side(spec) = spec.fetch("side", "instance").to_sym

        def matches?(spec, klass, selector)
          row = @table.row(klass, selector, side: side(spec))
          return false if row.nil?
          return false if spec["own"] && row.owner != klass

          ObjectEffects.satisfies?(row, spec)
        end

        # `{ "Array" => value, … }` over `of:`, each class its own sub-query (`names:` may be keyed by class).
        def by_class
          classes.to_h do |klass|
            sub = @spec.merge("of" => [klass])
            sub = sub.merge("side" => @spec["side"].fetch(klass)) if @spec["side"].is_a?(Hash)
            sub = sub.merge("names" => @spec["names"].fetch(klass, [])) if @spec["names"].is_a?(Hash)
            [klass, yield(sub).freeze]
          end.freeze
        end

        # `{ group => Set }`, each group a sub-query that inherits the projection's `of:` and side.
        def groups
          @spec.fetch("groups").to_h do |group, sub|
            [group.to_sym, names_of(@spec.slice("of", "side").merge(sub)).to_set.freeze]
          end.freeze
        end

        # `{ selector => [index, …] }`: the argument positions each matching row's result may be.
        def indexed
          sources = Array(@spec["sources"] || [@spec])
          answer = Hash.new { |hash, key| hash[key] = [] }
          sources.each do |source|
            sub = @spec.slice("where", "not", "only", "own").merge(source)
            names_of(sub).each do |selector|
              classes(sub).each { |klass| answer[selector] |= argument_indices(klass, selector, side(sub)) }
            end
          end
          answer.transform_values { |indices| indices.sort.freeze }.to_h.freeze
        end

        def argument_indices(klass, selector, side)
          row = @table.row(klass, selector, side:)
          return [] unless row

          row.values("result").filter_map { |value| value.to_s[/\Aarg(\d+)\z/, 1]&.to_i }
        end

        # `{ "Array" => { selector => [type-argument position, …] } }`: the positions of the parts each row writes.
        def by_class_indexed
          by_class do |sub|
            klass = sub.fetch("of").first
            map = @table.positions.fetch(klass)
            names_of(sub).to_h do |selector|
              parts = @table.row(klass, selector).values("parts")
              [selector, parts.map { |part| map.fetch(part) }.sort.freeze]
            end.freeze
          end
        end

        # `{ selector => Range }`: the argument counts under which each row's result is one part of the receiver.
        def arities
          names_of(@spec).to_h do |selector|
            arity = classes.filter_map { |klass| @table.row(klass, selector)&.facets&.fetch("part_arity", nil) }.first
            raise Error, "no part_arity for #{selector}" if arity.nil?

            [selector, ObjectEffects.parse_arity(arity.to_s)]
          end.freeze
        end
      end

      module_function

      # The table in `path`, shareable across Ractors like every constant under `Rigor` (#1064).
      def load_file(path)
        raw = YAML.safe_load_file(path)
        raise Error, "#{path} is not an object-effects table" unless raw.is_a?(Hash)

        Ractor.make_shareable(Table.new(Ractor.make_shareable(raw)))
      end

      # Whether `row` satisfies a query's `where:` (each facet shares a value), `not:` (no facet shares one) and
      # `only:` (every value of each facet is among those given; a silent facet fails).
      def satisfies?(row, query)
        (query["where"] || {}).all? { |facet, values| row.values(facet).intersect?(expand(values)) } &&
          (query["not"] || {}).none? { |facet, values| row.values(facet).intersect?(expand(values)) } &&
          (query["only"] || {}).all? do |facet, values|
            have = row.values(facet)
            !have.empty? && (have - expand(values)).empty?
          end
      end

      # `writes` stands for every receiver kind but `reads`.
      def expand(values) = Array(values).flat_map { |value| value == "writes" ? Projection::WRITES : [value] }

      # `"1"`, `"0..0"`, `"1.."`, `"1..2"` as a Range.
      def parse_arity(text)
        low, dots, high = text.partition("..")
        return (Integer(low)..Integer(low)) if dots.empty?

        high.empty? ? (Integer(low)..) : (Integer(low)..Integer(high))
      end

      TABLE = load_file(DATA_PATH)

      # The frozen value the projection `name` answers, whatever its shape.
      def projection(name) = TABLE.projection(name)

      # The readers a legacy constant is defined with, one per shape, so the constant is typed as the collection its
      # seam reads. Each answers the projection `name` itself, and raises when its shape is another.
      def selector_set(name)
        value = shaped(name, "set")
        value.is_a?(Set) ? value : raise(Error, "the projection #{name} is no Set")
      end

      def selector_list(name)
        value = shaped(name, "array")
        value.is_a?(Array) ? value : raise(Error, "the projection #{name} is no Array")
      end

      def sets_by_class(name) = keyed(name, "by_class_set")
      def lists_by_class(name) = keyed(name, "by_class")
      def selector_groups(name) = keyed(name, "groups")
      def indices_by_selector(name) = keyed(name, "indexed")
      def indices_by_class(name) = keyed(name, "by_class_indexed")
      def arities_by_selector(name) = keyed(name, "arities")

      def keyed(name, shape)
        value = shaped(name, shape)
        value.is_a?(Hash) ? value : raise(Error, "the projection #{name} is no Hash")
      end

      def shaped(name, shape)
        actual = TABLE.projections.fetch(name).fetch("shape", "set")
        raise Error, "the projection #{name} is a #{actual}, not a #{shape}" unless actual == shape

        TABLE.projection(name)
      end
      private_class_method :keyed, :shaped

      # The row `klass` answers `selector` with, through its core ancestry; `nil` when the table has none.
      def row(klass, selector, side: :instance) = TABLE.row(klass, selector, side:)

      # The rule for a generated method of `kind` (`attr_reader`, `struct_member_reader`, `delegator`, …): a method
      # the project generates has no body to read, so it takes a rule rather than an empty row.
      def generated(kind) = TABLE.generated.fetch(kind.to_s)
    end
  end
end
