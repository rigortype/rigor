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
      class Row
        attr_reader :owner, :selector, :side, :facets

        def initialize(owner:, selector:, side:, facets:)
          @owner = owner
          @selector = selector
          @side = side
          @facets = facets
          freeze
        end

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
          @ancestry = build_ancestry(Hash(raw["ancestry"]))
          @rows = {
            instance: build_rows(Hash(raw["rows"]), :instance),
            singleton: build_rows(Hash(raw["singleton_rows"]), :singleton)
          }.freeze
          @projections = Hash(raw["projections"]).to_h { |name, spec| [String(name).to_sym, Hash(spec)] }.freeze
          @positions = Hash(raw["positions"]).freeze
          @samples = Hash(raw["samples"]).freeze
          @generated = Hash(raw["generated"]).freeze
          @cache = {}
          freeze_projections
          freeze
        end

        # The row `klass` answers `selector` with on `side`: its own, or the nearest one of its core ancestry.
        def row(klass, selector, side: :instance)
          table = rows.fetch(side)
          name = selector.to_sym
          lineage(klass).each do |owner|
            found = table.dig(owner, name)
            return found if found.is_a?(Row)
          end
          nil
        end

        # The modules `klass`'s rows are looked up through, nearest first.
        def lineage(klass)
          found = ancestry.fetch(klass, nil)
          found.is_a?(Array) ? found : [klass]
        end

        # The selectors `klass` has a row for on `side`, its ancestry's included.
        def selectors(klass, side: :instance)
          table = rows.fetch(side)
          lineage(klass).flat_map { |owner| table.fetch(owner, {}).keys }.uniq
        end

        # The frozen value the projection `name` answers ({ObjectEffects.projection}).
        def projection(name)
          @cache.fetch(name.to_sym)
        end

        private

        def build_ancestry(raw)
          raw.to_h { |klass, lineage| [String(klass), Array(lineage).map { |owner| String(owner) }.freeze] }.freeze
        end

        def build_rows(raw, side)
          raw.to_h do |owner, selectors|
            built = Hash(selectors).to_h do |selector, facets|
              name = String(selector).to_sym
              [name, Row.new(owner: String(owner), selector: name, side:, facets: Hash(facets).freeze)]
            end
            [String(owner), built.freeze]
          end.freeze
        end

        # Every projection is computed once, at load: the seams read them as constants.
        def freeze_projections
          projections.each { |name, spec| @cache[name] = Projection.new(self, spec).value }
          @cache.freeze
        end
      end

      # One (sub-)projection's query, read from its spec once: the classes it asks (`of:`), the side, `own:`, its
      # curated `names:`, its `except:` and `plus:` rows, and its `where:`, `not:` and `only:` facets.
      class Query
        WRITES = %w[adds removes reorders rewrites replaces reconfigures].freeze

        attr_reader :classes, :side, :own, :names, :except, :plus, :where, :exclude, :only

        def initialize(spec)
          @classes = strings(spec["of"])
          @side = String(spec.fetch("side", "instance")).to_sym
          @own = spec["own"] == true
          @names = spec.key?("names") ? symbols(spec["names"]) : nil
          @except = symbols(Hash(spec["except"]).keys)
          @plus = symbols(Hash(spec["plus"]).keys)
          @where = facets(spec["where"])
          @exclude = facets(spec["not"])
          @only = facets(spec["only"])
          freeze
        end

        # Whether `row` satisfies `where:` (each facet shares a value), `not:` (no facet shares one) and `only:`
        # (every value of each facet is among those given; a silent facet fails).
        def holds?(row)
          return false unless where.all? { |facet, values| row.values(facet).intersect?(values) }
          return false if exclude.any? { |facet, values| row.values(facet).intersect?(values) }

          only.all? { |facet, values| only_values?(row.values(facet), values) } ? true : false
        end

        # The selectors the query answers on `table`, in order: its curated `names:`, or the rows of its classes
        # that match it, with the `except:` rows removed and the `plus:` rows added.
        def selectors(table)
          curated = names
          return curated if curated.is_a?(Array)

          found = []
          classes.each do |klass|
            found.concat(table.selectors(klass, side:).select { |selector| matches?(table, klass, selector) })
          end
          found.uniq - except + plus
        end

        def matches?(table, klass, selector)
          row = table.row(klass, selector, side:)
          return false if row.nil?
          return false if own && row.owner != klass

          holds?(row)
        end

        private

        # Whether `have` is a stated facet whose every value is among `allowed`.
        def only_values?(have, allowed) = !have.empty? && (have - allowed).empty?

        def strings(raw) = Array(raw).map { |item| String(item) }

        def symbols(raw) = strings(raw).map(&:to_sym)

        # `writes` stands for every receiver kind but `reads`.
        def facets(raw)
          Hash(raw).to_h do |facet, values|
            [String(facet), Array(values).flat_map { |value| value == "writes" ? WRITES : [value] }]
          end
        end
      end

      # One projection's value, evaluated against a {Table}.
      class Projection
        def initialize(table, spec)
          @table = table
          @spec = spec
          @query = Query.new(spec)
        end

        def value
          case shape
          when "set" then @query.selectors(@table).to_set.freeze
          when "array" then @query.selectors(@table).freeze
          when "by_class" then by_class { |query| query.selectors(@table) }
          when "by_class_set" then by_class { |query| query.selectors(@table).to_set.freeze }
          when "groups" then groups
          when "indexed" then indexed
          when "by_class_indexed" then by_class_indexed
          when "arities" then arities
          else raise Error, "unknown projection shape #{shape.inspect}"
          end
        end

        private

        def shape = String(@spec.fetch("shape", "set"))

        # `{ "Array" => value, … }` over `of:`, each class its own sub-query (`side:` and `names:` may be keyed by
        # class).
        def by_class
          @query.classes.to_h { |klass| [klass, yield(Query.new(class_spec(klass))).freeze] }.freeze
        end

        def class_spec(klass)
          spec = @spec.merge("of" => [klass])
          sides = @spec["side"]
          spec = spec.merge("side" => sides.fetch(klass)) if sides.is_a?(Hash)
          names = @spec["names"]
          spec = spec.merge("names" => names.fetch(klass, [])) if names.is_a?(Hash)
          spec
        end

        # `{ group => Set }`, each group a sub-query that inherits the projection's `of:` and side, or the union of its
        # `sources:`, each a sub-query of its own.
        def groups
          Hash(@spec["groups"]).to_h do |group, sub|
            [String(group).to_sym, group_selectors(Hash(sub)).to_set.freeze]
          end.freeze
        end

        def group_selectors(sub)
          base = @spec.slice("of", "side").merge(sub.except("sources"))
          Array(sub["sources"] || [{}]).flat_map { |source| Query.new(base.merge(Hash(source))).selectors(@table) }
        end

        # `{ selector => [index, …] }`: the argument positions each matching row's result may be.
        def indexed
          answer = Hash.new { |hash, key| hash[key] = [] }
          Array(@spec["sources"] || [@spec]).each do |source|
            query = Query.new(@spec.slice("where", "not", "only", "own").merge(Hash(source)))
            query.selectors(@table).each do |selector|
              query.classes.each { |klass| answer[selector] |= argument_indices(klass, selector, query.side) }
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
          by_class do |query|
            klass = query.classes.first
            map = Hash(@table.positions.fetch(klass))
            query.selectors(@table).to_h do |selector|
              row = @table.row(klass, selector) or raise Error, "no row for #{klass}##{selector}"
              [selector, row.values("parts").map { |part| map.fetch(part) }.sort.freeze]
            end.freeze
          end
        end

        # `{ selector => Range }`: the argument counts under which each row's result is one part of the receiver.
        def arities
          @query.selectors(@table).to_h do |selector|
            arity = @query.classes.filter_map { |klass| @table.row(klass, selector)&.facets&.fetch("part_arity", nil) }
            raise Error, "no part_arity for #{selector}" if arity.empty?

            [selector, ObjectEffects.parse_arity(String(arity.first))]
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

      # Whether `row` satisfies the `where:`, `not:` and `only:` of a projection's spec ({Query#holds?}).
      def satisfies?(row, spec) = Query.new(spec).holds?(row)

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
