# rigor-activerecord

Types ActiveRecord finder and relation calls against `db/schema.rb` and
discovered model classes — without loading `active_record`.

It ships bundled in `rigortype`. Activate it under `plugins:`:

```yaml
plugins:
  - rigor-activerecord
```

## What it checks

```text
demo.rb:18:1: info: `User.find` returns User (table: `users`) [plugin.activerecord.model-call]
demo.rb:21:1: info: `User.where` (:admin) on table `users` [plugin.activerecord.model-call]

errors_demo.rb:12:1: error: `User.where(emial: ...)` references unknown column `emial` on table `users` (did you mean `:email`?) [plugin.activerecord.unknown-column]
errors_demo.rb:24:1: error: `User.find` expects at least 1 argument, got 0 [plugin.activerecord.wrong-arity]
```

| Diagnostic | Severity | Rule |
| --- | --- | --- |
| Recognised `Model.find` / `Model.find_by` / `Model.where` call | `:info` | `plugin.activerecord.model-call` |
| `Model.find_by(unknown: ...)` / `Model.where(unknown: ...)` | `:error` | `plugin.activerecord.unknown-column` |
| `Model.find` with 0 args and no block (unless model defines `self.find`) | `:error` | `plugin.activerecord.wrong-arity` |
| No schema source (`db/schema.rb` or `db/structure.sql`) — reduced mode | `:info` | `plugin.activerecord.load-error` |
| Unreadable or unparseable schema source | `:warning` | `plugin.activerecord.load-error` |

Did-you-mean suggestions use `DidYouMean` against the table's columns. Models
defining `self.find` own its arity (suppressing `wrong-arity` and notes on
multi-id/block forms; in the editor, same-file `self.find` is not yet seen).

## Configuration

```yaml
plugins:
  - gem: rigor-activerecord
    config:
      schema_file: "db/schema.rb"                                  # default
      structure_sql_file: "db/structure.sql"                       # default fallback
      model_search_paths: ["app/models"]                           # default
      model_base_classes: ["ApplicationRecord", "ActiveRecord::Base"]  # default
```

## What it infers

- **Finders:** `User.find(1)` → `User` (single arg stays `User` even for
  `User.find([1, 2])` so `params[:id]` keeps the model type); `User.find(1, 2)`
  → `Array[User]`; `User.find_by(...)` → `User | nil`; `User.find_by!(...)` →
  `User`; `find { |u| ... }` → `User | nil` (block param typed on relations,
  untyped on the class). Same rules apply on relations/associations.
- **Columns and associations:** `user.name` → column type (typed without `nil`
  so `user.email.downcase` stays quiet, while nullable columns still do not fold
  `.present?`/`.nil?` checks); `user.admin?` → `bool`; `post.user` → target
  model.
- **Relations and scopes:** `where`, `all`, `order`, `has_many` /
  `has_and_belongs_to_many`, and declared `scope`s return
  `ActiveRecord::Relation[Model]`, preserving element types across chains and
  `each`.
- **Concerns:** `scope` and `belongs_to` / `has_one` / `has_many` /
  `has_and_belongs_to_many` inside a concern's `included do ... end` block
  propagate along `include` edges (including via `ApplicationRecord`). Scopes in
  `class_methods`, `def self.included`, or directly in a base class are not
  folded. Models keep their own association if redeclared.
- **`table_name`:** `User.table_name` is an exact string only when declared as
  a literal `self.table_name = "people"` (on the class or STI ancestor with no
  computed override); otherwise it stays `String`. `User.quoted_table_name` is
  always `String`. Namespaced models (`Blog::Post`) drop the namespace (`posts`)
  and apply literal `table_name_prefix` / `table_name_suffix` from the enclosing
  namespace (`def self.table_name_prefix`, `mattr_accessor`, not `mattr_writer`);
  if the prefix/suffix is computed or conflicting, column/association checks
  stand down rather than guessing.

If `rbs collection install` also declares `ActiveRecord::Relation` (without a
type parameter), the plugin's `ActiveRecord::Relation[Elem]` stands down
(`rbs.coverage.plugin-signature-stood-down`), keeping relation call-site types
while delegating relation methods to the collection.

### The names a macro defines

The plugin records method *names* (without return types) for
`delegate` (with `prefix:`, in models or concerns), Paperclip's
`has_attached_file`, Active Storage's `has_one_attached` / `has_many_attached`,
and `enum` predicates (with `prefix:`/`suffix:`, respecting
`instance_methods: false`). Consumers like
[`rigor-active-model-serializers`](rigor-active-model-serializers.md) use this
surface; non-literal macro arguments are skipped.

## Framework constants resolve

Bundled signatures declare `ActiveRecordError` and rescued subclasses
(`RecordNotFound`, `RecordInvalid`, `RecordNotSaved`, `StatementInvalid`,
`RecordNotUnique`, `StaleObjectError`, …), `ActiveModel`, and `Arel` with open
surfaces. `ActiveRecord::Base` is left undeclared so models stay open.

## Roots for `rigor unused`

```ruby
class Recipe < ApplicationRecord
  belongs_to :user                              # ActiveRecord loads User
  has_many :comments, as: :commentable          # ... and Comment
  has_many :tags, through: :taggings            # no root of its own unless class_name:/source_type:
  belongs_to :owner, polymorphic: true          # no single target: no root
end
```

The plugin publishes association targets as `:reachability_roots` for
[`rigor unused`](../02-cli-reference.md#rigor-unused) (resolving literal
`class_name:` or singularized/camelized names nested, in enclosing namespaces, or
top-level; merging literal `with_options` blocks, which also control `optional:`
nilability and `polymorphic:`/`class_name:` reader types). Non-literal options,
`through:` without `class_name:`/`source_type:`, `anonymous_class:`, and
custom inflections are skipped. Roots are flat and work in reduced mode too.

## Limitations

- **Direct-superclass match only:** `class Admin < User` requires adding `User`
  to `model_base_classes`.
- **Nested models:** models nested inside another *non-abstract* model stand
  down (`Post::Comment` has spliced table names); models inside an abstract
  parent (`self.abstract_class = true` / `primary_abstract_class`) resolve
  normally.
- **External `table_name_prefix`/`suffix` and engines:** declarations outside
  `model_search_paths` (e.g. `isolate_namespace`) cause affected models to stand
  down safely.
- **PostgreSQL `db/structure.sql`:** parsed as fallback (PostgreSQL DDL only;
  unmapped types like enums/`tsvector`/`ltree` become `Object`; non-`public`
  partitions are skipped).
- **Reduced mode (no schema):** table names, finders, scopes, and associations
  still work; column reads/validation stand down with one `:info` diagnostic on
  `.rigor.yml` (re-baseline if migrating from older positions; pass `--no-cache`
  after adding a schema).
- **Shared relation signature:** `user.posts` and `Post.where(...)` share
  `ActiveRecord::Relation[Post]`, so `CollectionProxy`-only arguments are
  accepted on all relations.
- **Column reads only:** setters (`name=`) and dirty-tracking (`name_changed?`)
  are not typed.
- **Custom inflections:** `config/initializers/inflections.rb` is not read; use
  `self.table_name`.

## Plugin internals

Implements `Plugin::Base#declared_members` (ADR-113 WD4) for `rigor lens`
(`Dynamic[top]` for column readers, concrete types elsewhere). See the
[plugin's README](../../../plugins/rigor-activerecord/README.md),
[`examples/`](../../../examples/README.md), and
[`rigor-plugin-author`](../08-skills.md).
