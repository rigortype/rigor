# frozen_string_literal: true

require "rigor/source/node_children"
require "rigor/source/project_parse"

require "prism"

module Rigor
  module Plugin
    class Activerecord < Rigor::Plugin::Base
      # Walks a parsed `db/schema.rb` and produces a {SchemaTable}.
      # Recognises the `create_table` DSL Rails generates:
      #
      #   ActiveRecord::Schema[8.0].define(version: ...) do
      #     create_table "users", force: :cascade do |t|
      #       t.string  "name", null: false
      #       t.integer "age"
      #       t.datetime "created_at"
      #     end
      #
      #     create_table "posts" do |t|
      #       t.text "body"
      #       t.references "user", foreign_key: true   # adds user_id integer
      #     end
      #   end
      #
      # `t.references "x"` becomes an `x_id` integer column (foreign-key indices and constraints are
      # ignored — only the column shape matters for type inference); add a `polymorphic: true` option and
      # an `x_type` string column is emitted too. `t.timestamps` adds `created_at` and `updated_at`
      # datetime columns. `t.column "x", :type` is the generic column form. Any other `t.<method> "name"`
      # call is treated as a column whose type symbol is the method name — unknown types degrade to
      # `Object` per `SchemaTable.ruby_type_for` rather than being dropped. Only the structural calls in
      # {NON_COLUMN_METHODS} (indexes, constraints, foreign keys) are skipped.
      #
      # `create_table "x", primary_key: "name"` adds that column, typed from the `id:` option when the call is
      # read completely and untyped otherwise. `record.id` reads the primary key column's value, so the `id`
      # column takes the same type; a composite or unreadable `primary_key:` leaves it untyped. `id: false` or
      # `id: nil` removes it and adds neither.
      #
      # Designed for the Prism interpretation pattern from rigor-lisp-eval — recursive descent on the AST,
      # no eval.
      class SchemaParser
        TIMESTAMPS_COLUMNS = %w[created_at updated_at].freeze
        DEFAULT_PRIMARY_KEY_TYPE = :bigint
        UNKNOWN_PRIMARY_KEY_TYPE = :unknown

        # Structural `t.<method>` calls inside a `create_table` block that declare indexes / constraints
        # rather than columns. Everything NOT in this set that carries a literal column name is treated as
        # a column declaration so a real column is never silently dropped — a dropped column turns every
        # query against it into a false `unknown-column` diagnostic.
        NON_COLUMN_METHODS = %i[
          index check_constraint exclusion_constraint
          unique_constraint foreign_key primary_keys
        ].freeze

        # @param source — contents of `db/schema.rb`
        def self.parse(source)
          tree = Source::ProjectParse.parse(source).value
          new.parse(tree)
        end

        def parse(node)
          tables = {}
          collect_create_table_calls(node) do |call_node|
            table_name, columns = parse_create_table(call_node)
            tables[table_name] = columns if table_name
          end
          SchemaTable.new(tables.freeze)
        end

        private

        def collect_create_table_calls(node, &)
          return if node.nil?

          yield node if node.is_a?(Prism::CallNode) && node.name == :create_table && node.receiver.nil?

          node.rigor_each_child { |child| collect_create_table_calls(child, &) }
        end

        def parse_create_table(call_node)
          table_name = string_argument(call_node, 0)
          return [nil, nil] if table_name.nil?

          block_node = call_node.block
          columns = { "id" => implicit_id_column(call_node) }
          columns.delete("id") if id_disabled?(call_node)
          primary_key = named_primary_key_column(call_node)
          columns[primary_key.name] = primary_key if primary_key

          if block_node.is_a?(Prism::BlockNode) && block_node.body
            collect_column_calls(block_node.body) do |column_call|
              column = parse_column(column_call)
              if column.is_a?(Array)
                column.each { |c| columns[c.name] = c }
              elsif column
                columns[column.name] = column
              end
            end
          end

          [table_name, columns.freeze]
        end

        # `record.id` reads the primary key column's value, so the `id` reader takes the key's type — the
        # same shape the `id:` option gives the column `primary_key:` names or the implicit `id` column.
        # A composite `primary_key:` makes `id` an Array this parser does not type, and a `primary_key:`
        # it cannot read leaves `id` untyped as well.
        def implicit_id_column(call_node)
          unless single_primary_key?(call_node)
            return SchemaTable::Column.new(name: "id", type: UNKNOWN_PRIMARY_KEY_TYPE, ruby_type: "Object", not_null: true)
          end

          SchemaTable::Column.new(name: "id", **primary_key_shape(call_node))
        end

        # `primary_key:` names one key column when it is a String or Symbol literal; `nil` or `false` falls
        # back to the default `id` column the way `primary_key || ...` does in Rails.
        def single_primary_key?(call_node)
          primary_key = keyword_value(call_node, :primary_key)
          primary_key.nil? || primary_key.is_a?(Prism::NilNode) || primary_key.is_a?(Prism::FalseNode) ||
            !literal_name(primary_key).nil?
        end

        def id_disabled?(call_node)
          id = keyword_value(call_node, :id)
          (id.is_a?(Prism::FalseNode) || id.is_a?(Prism::NilNode)) && keywords_read?(call_keywords(call_node))
        end

        # `create_table "settings", primary_key: "name", id: { type: :string }` creates the column `name`
        # without the block declaring it, so the option is the only place the schema names it.
        def named_primary_key_column(call_node)
          return nil if id_disabled?(call_node)

          name = literal_name(keyword_value(call_node, :primary_key))
          return nil if name.nil?

          SchemaTable::Column.new(name: name, **primary_key_shape(call_node))
        end

        # The `id:` option describes the primary key column's type whether the key column is `id` itself or
        # the column `primary_key:` names. An unreadable call still yields a shape — the column stays
        # queryable, just untyped.
        def primary_key_shape(call_node)
          id = keyword_value(call_node, :id)
          options = id.is_a?(Prism::HashNode) ? id.elements : []
          array = keyword_in(options, :array).is_a?(Prism::TrueNode)
          unless primary_key_type_stated?(call_node, options)
            return { type: UNKNOWN_PRIMARY_KEY_TYPE, ruby_type: "Object", array: array, not_null: true }
          end

          type = primary_key_type(id, options)
          { type: type, ruby_type: primary_key_ruby_type(type), array: array, not_null: true }
        end

        # `id: :string` or `id: { type: :string, ... }`. `id: true` asks for the default key, as does an
        # `id:` hash that names no `type:`. A type this parser cannot read as a literal is left unknown
        # rather than assumed to be bigint.
        def primary_key_type(id, options)
          return DEFAULT_PRIMARY_KEY_TYPE if id.is_a?(Prism::TrueNode)

          declared = id.is_a?(Prism::HashNode) ? keyword_in(options, :type) : id
          return DEFAULT_PRIMARY_KEY_TYPE if declared.nil?

          literal_name(declared)&.to_sym || UNKNOWN_PRIMARY_KEY_TYPE
        end

        # The key is typed only from a call this parser reads completely. `as:` is excluded because the query
        # may define the column, and a non-literal `array:` because it decides the reader's shape.
        def primary_key_type_stated?(call_node, options)
          array = keyword_in(options, :array)
          keywords_read?(call_keywords(call_node)) && keywords_read?(options) &&
            keyword_value(call_node, :as).nil? &&
            (array.nil? || array.is_a?(Prism::TrueNode) || array.is_a?(Prism::FalseNode))
        end

        def call_keywords(call_node)
          call_node.arguments.arguments.grep(Prism::KeywordHashNode).flat_map(&:elements)
        end

        # Every element has a static Symbol key and no key repeats, so `keyword_in` sees what Ruby would pass.
        def keywords_read?(elements)
          keys = elements.map { |element| symbol_key(element.key) if element.is_a?(Prism::AssocNode) }
          keys.none?(&:nil?) && keys.uniq.size == keys.size
        end

        # A decimal key stays untyped, because its class depends on the scale: `Type::DecimalWithoutScale`
        # at scale 0, `Type::Decimal` otherwise.
        def primary_key_ruby_type(type)
          type == :decimal ? "Object" : SchemaTable.ruby_type_for(type)
        end

        # A `decimal` column's class follows its literal `scale:`. Any other type takes its SchemaTable mapping.
        # A call this parser does not read completely may still hold a different scale, so it reads untyped.
        def column_ruby_type(type, call_node)
          return SchemaTable.ruby_type_for(type) unless type == :decimal
          return "Object" unless keywords_read?(call_keywords(call_node))

          scale = keyword_value(call_node, :scale)
          SchemaTable.decimal_ruby_type(scale.is_a?(Prism::IntegerNode) ? scale.value : nil)
        end

        def literal_name(node)
          case node
          when Prism::StringNode, Prism::SymbolNode then node.unescaped
          end
        end

        def keyword_value(call_node, name)
          return nil if call_node.arguments.nil?

          call_node.arguments.arguments.each do |arg|
            next unless arg.is_a?(Prism::KeywordHashNode)

            value = keyword_in(arg.elements, name)
            return value if value
          end
          nil
        end

        def keyword_in(elements, name)
          elements.each do |pair|
            next unless pair.is_a?(Prism::AssocNode)

            return pair.value if symbol_key(pair.key) == name
          end
          nil
        end

        # Walks the block body collecting `t.<method>(...)` calls. It descends through nested constructs
        # (e.g. `if` branches) but does not recurse into a matched call.
        def collect_column_calls(node, &)
          return if node.nil?

          if node.is_a?(Prism::CallNode) && node.receiver.is_a?(Prism::LocalVariableReadNode)
            yield node
            return
          end

          node.rigor_each_child { |child| collect_column_calls(child, &) }
        end

        def parse_column(call_node)
          method = call_node.name
          case method
          when :references, :belongs_to
            parse_references_column(call_node)
          when :timestamps
            parse_timestamps
          when :column
            parse_generic_column(call_node)
          else
            # Structural DSL call (index / constraint / FK) — not a column.
            return nil if NON_COLUMN_METHODS.include?(method)

            # Any other `t.<method> "name"` is a column. The method name is the type symbol; unknown
            # types degrade to `Object` rather than dropping the column.
            parse_typed_column(method, call_node)
          end
        end

        def parse_typed_column(type, call_node)
          name = string_argument(call_node, 0)
          return nil if name.nil?

          SchemaTable::Column.new(
            name: name,
            type: type,
            ruby_type: column_ruby_type(type, call_node),
            array: keyword_true?(call_node, :array),
            not_null: null_false?(call_node)
          )
        end

        # `t.references "x"` adds an `x_id` integer column. `t.references "x", polymorphic: true`
        # additionally adds an `x_type` string column — without it every `where(x_type: ...)` on the
        # polymorphic owner surfaces as a false `unknown-column`.
        def parse_references_column(call_node)
          name = string_argument(call_node, 0)
          return nil if name.nil?

          columns = [
            SchemaTable::Column.new(name: "#{name}_id", type: :integer, ruby_type: "Integer", not_null: null_false?(call_node))
          ]
          if references_polymorphic?(call_node)
            columns << SchemaTable::Column.new(name: "#{name}_type", type: :string, ruby_type: "String",
                                               not_null: null_false?(call_node))
          end
          columns
        end

        def references_polymorphic?(call_node)
          keyword_true?(call_node, :polymorphic)
        end

        # Returns true iff `call_node` has a `name: true` keyword argument. Used to detect schema
        # modifiers like `t.bigint "status_ids", array: true` (Postgres array column) and `t.references
        # "x", polymorphic: true`.
        def keyword_true?(call_node, name)
          keyword_value(call_node, name).is_a?(Prism::TrueNode)
        end

        # `null: false` — the one spelling that proves a column non-nullable (#3322).
        def null_false?(call_node)
          keyword_value(call_node, :null).is_a?(Prism::FalseNode)
        end

        # `t.column "name", "type"` / `t.column "name", :type` — the explicit generic column form. The
        # type lives in the second argument; an absent type degrades to `:string`.
        def parse_generic_column(call_node)
          name = string_argument(call_node, 0)
          return nil if name.nil?

          type = string_argument(call_node, 1)
          type_sym = type ? type.to_sym : :string
          SchemaTable::Column.new(
            name: name,
            type: type_sym,
            ruby_type: column_ruby_type(type_sym, call_node),
            array: keyword_true?(call_node, :array),
            not_null: null_false?(call_node)
          )
        end

        def parse_timestamps
          TIMESTAMPS_COLUMNS.map do |name|
            SchemaTable::Column.new(name: name, type: :datetime, ruby_type: "Time")
          end
        end

        def string_argument(call_node, index)
          return nil if call_node.arguments.nil?

          literal_name(call_node.arguments.arguments[index])
        end

        def symbol_key(node)
          case node
          when Prism::SymbolNode then node.unescaped.to_sym
          end
        end
      end
    end
  end
end
