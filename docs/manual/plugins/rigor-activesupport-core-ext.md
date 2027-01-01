# rigor-activesupport-core-ext

An opt-in **RBS bundle** (plus `ActiveSupport::Duration` typing) for the
ActiveSupport `core_ext` methods Rails code uses most (`Time.current`, `3.days`,
`Array.wrap`, `"x".squish`, `obj.blank?`). It emits no diagnostics and exists to
suppress `call.undefined-method` false positives.

Activate it under `plugins:` (bundled in `rigortype`):

```yaml
plugins:
  - rigor-activesupport-core-ext
```

> **You may not need this plugin.** Rigor auto-loads a bundled core-ext RBS
> overlay whenever `activesupport` is in `Gemfile.lock` without shipped RBS
> ([ADR-72](../../adr/72-gemfile-lock-gated-rbs-overlays.md)). Load this plugin
> for the **fuller surface** (when loaded, the auto overlay stands down).

If `rbs collection install` also provides `activesupport`, Rigor tries the
plugin's signatures first and falls back to the collection's. Your own `sig/`
or inline RBS takes precedence and stands the plugin's matching methods down
with one `rbs.coverage.plugin-signature-stood-down` info row.

## What it covers

Roughly the top ~40 selectors and close neighbours:

- **Object:** `#blank?`, `#present?`, `#presence`, `#presence_in`, `#try`,
  `#try!`, `#acts_like?`, `#deep_dup`, `#with`, `#with_options`, `#html_safe?`,
  `Kernel#class_eval` (+ `NilClass` / `TrueClass` / `FalseClass`).
- **Integer / Float / BigDecimal:** Duration (`#days`, `#hours`, …) and Bytes
  (`#megabytes`, …) multipliers; `#to_fs` / `#to_formatted_s`.
- **String / Symbol:** inflections (`#underscore`, `#camelize`, `#classify`,
  `#constantize`, `#pluralize`, …), `#squish`, `#truncate`, `#html_safe`,
  `#starts_with?` / `#ends_with?` (also `Symbol`), `#in_time_zone`.
- **Time / Date / DateTime:** `.current`, `.zone`, `#yesterday`, `#tomorrow`,
  `#beginning_of_*` / `#end_of_*`, `#ago`, `#since` (`Time` carries its full
  Rails instance surface; see below).
- **Array:** `.wrap`, `#to_sentence`, `#in_groups_of`, `#second` … `#fifth`,
  `#compact_blank`, `#exclude?`.
- **Hash:** `#symbolize_keys` / `#stringify_keys` / `#to_options` (+ deep/bang),
  `#deep_merge`, `#reverse_merge` / `#with_defaults` (+ bang),
  `#with_indifferent_access`, `#except!`, `#extract!`. `#symbolize_keys` /
  `#to_options` map `String`/`Symbol` keys to `Symbol` and other keys to
  `untyped` (`Hash[String, Integer]` → `Hash[Symbol, Integer]`,
  `Hash[Integer, Integer]` → `Hash[untyped, Integer]`).
- **Range / Enumerable:** `#overlaps?`, `#to_fs` / `#to_formatted_s`;
  `#index_by`, `#index_with`, `#pluck`, `#exclude?`.

```ruby
3.days           # without the bundle: call.undefined-method Integer#days
"  x  ".squish   # without the bundle: call.undefined-method String#squish
Time.current     # without the bundle: call.undefined-method Time.current
```

## Durations are typed

Numeric multipliers (`1.day`, `2.5.hours`, only on proven numeric receivers) type
as `ActiveSupport::Duration`:

```ruby
1.day                     # ActiveSupport::Duration
Time.current - 30.minutes # Time
2 * 1.day                 # ActiveSupport::Duration
1.day + 1.hour            # ActiveSupport::Duration
Date.today - 1.week       # Date | Time
```

`ActiveSupport::Duration` has a **partial** signature for reader methods
(`#to_i`, `#in_seconds`, `#to_f`, `#in_minutes` … `#in_years`, `#iso8601`,
`#parts`) and is listed under `open_receivers:` so `method_missing`-forwarded
calls resolve without false `call.undefined-method` errors while keeping the
receiver concrete for `rigor coverage --protection`. (`#ago` / `#since` / etc.
on `Duration` are not yet typed.)

## The Rails `Time` instance surface is declared, not sampled

Because `Time` is a closed core class, omitted methods would cause false
`call.undefined-method` errors. The bundle declares the Rails `Time` surface
exhaustively (predicates `#past?`/`#today?`/…, `#days_ago`/`#months_since`/…,
`#all_week`/…, `#to_fs`/`#formatted_offset`/`#rfc3339`, `#in_time_zone` as
`untyped`, and singletons `.days_in_month`, `.use_zone`, `.find_zone`, etc.),
excluding only 12 `:nodoc:` internal alias-chain methods (`plus_with_duration`,
etc.).

```ruby
Time.current.to_fs(:db)             # String
Time.current.days_ago(3).all_week   # Range[Time]
Time.current.in_time_zone("Hawaii") # untyped
Time.current.definitely_not_here    # call.undefined-method
```

`ActiveSupport::TimeWithZone` is modelled as a subclass of `Time` (returned by
`Time.current` and `1.hour.ago`):

```ruby
Time.current.time_zone       # untyped
Time.current.comparable_time # Time
Time.current.to_fs(:db)      # String (inherited from Time)
Time.now.time_zone           # call.undefined-method
```

`Date` and `DateTime` do not yet carry this full instance surface.

## `ActiveSupport::Concern` resolves

`ActiveSupport::Concern` and its `included`, `prepended`, and `class_methods`
hooks resolve while keeping other methods lenient.

## No diagnostics, no config

The plugin emits no diagnostics and has no configuration options.

## Limitations

- **Conservative return types:** `#try` / `#try!` return `untyped`. `#html_safe`
  returns `String`, or `ActiveSupport::SafeBuffer` where one of your signatures
  (`sig/`, inline RBS, a gem's or another plugin's) declares that class under `String`.
- **`duration / x` is not typed** (`1.day / 2` vs `1.day / 1.hour` depends on
  the operand).
- **`duration + Time` is not typed** (`30.minutes + Time.now` raises at runtime;
  `Time.now + 30.minutes` is `Time`).
- **Project-private monkey-patches** are not covered; use `pre_eval:`
  ([ADR-17](../../adr/17-monkey-patch-pre-evaluation.md)).
- **Top ~40 selectors** outside `Time` (not exhaustive across all of
  ActiveSupport).

## Plugin internals

See the [plugin's README](../../../plugins/rigor-activesupport-core-ext/README.md),
[`examples/`](../../../examples/README.md), and
[`rigor-plugin-author`](../08-skills.md).
