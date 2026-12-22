# rigor-actionpack

Checks controller-side Action Pack code across four areas by consuming facts
from other Rails plugins (ADR-9):

- **Route-helper calls** — `redirect_to user_path(@user)` against `:helper_table`
  from [`rigor-rails-routes`](rigor-rails-routes.md).
- **Filter chains** — `before_action :name` against defined controller/parent methods.
- **Render targets** — `render :show` / `render partial:` against templates under
  `view_search_paths`.
- **Strong parameters** — `params.require(:user).permit(:name, …)` keys against
  model columns via `:model_index` from [`rigor-activerecord`](rigor-activerecord.md).

Both upstream dependencies are `optional` — omitting a producer degrades that
area to a no-op. Activate bundled in `rigortype`:

```yaml
plugins:
  - rigor-rails-routes   # publishes :helper_table  (optional)
  - rigor-activerecord   # publishes :model_index   (optional)
  - rigor-actionpack
```

## What it checks

| Rule | Severity | Fires when |
| --- | --- | --- |
| `plugin.actionpack.helper-call` | info | a `*_path` / `*_url` call resolved against the helper table |
| `plugin.actionpack.unknown-helper` | error | helper name is missing from the table (with did-you-mean) |
| `plugin.actionpack.wrong-helper-arity` | error | positional-arg count ≠ recorded arity |
| `plugin.actionpack.filter-call` | info | filter reference (`before_action :name`, …) resolved to a defined method |
| `plugin.actionpack.unknown-filter-method` | error | filter reference names a method not defined on controller or parent (with did-you-mean) |
| `plugin.actionpack.render-target` | info | explicit `render :symbol` / `"string"` / `partial:` resolved to a view template |
| `plugin.actionpack.missing-template` | error | explicit `render` resolved to a missing path under `view_search_paths` |
| `plugin.actionpack.permit-call` | info | `params.require(:m).permit(:key, …)` resolved to a known model |
| `plugin.actionpack.unknown-permit-key` | error | literal `permit(:key)` is a near-miss (edit distance ≤ 2) of a real column (with did-you-mean); unrelated virtual attributes do not fire |

The plugin also marks `ActionController::Base` and `ActionController::API` as
per-invocation classes ([ADR-125](../../adr/125-per-invocation-classes.md)), with
callback macros (`before_action`, etc.) and `helper_method` listed as non-action
macros. Consequently, `def.ivar-write-mismatch` stays silent across separate
actions, while still reporting divergences involving `initialize`,
private/protected helpers, same-action writes, same-file callback/`helper_method`
targets, concerns, and `ActionController::Metal`. Public methods named only by
cross-file/concern macros, `rescue_from`/`layout` handlers, lambda callbacks, or
actions calling other actions stay silent.

Filter and render resolution honours nested-module controller qualification
(`Admin::WidgetsController` → `admin/widgets/…`) and silences unseen
gem-shipped parent classes.

## Configuration

```yaml
plugins:
  - gem: rigor-actionpack
    config:
      controller_search_paths: ["app/controllers"]  # default
      view_search_paths: ["app/views"]               # default
      view_type_checks: false                        # default
```

## What it types

Inside a controller, `params`, `request`, `session`, `flash`, and `cookies` type
as their Action Pack classes:

```ruby
request.post?          # bool (also get?, put?, patch?, delete?, xhr?, ssl?, …)
flash.now              # ActionDispatch::Flash::FlashNow
flash.keep             # ActionDispatch::Flash::FlashHash
flash[:notice] = "hi"  # "hi"
```

Rigor ships **no signature** for these classes on purpose: receivers become
concrete (counted by `rigor coverage --protection`) while method surfaces stay
lenient so `request.headers` and `flash.now[:alert] = x` do not cause false
`call.undefined-method` errors. Predicates type as `bool` (`true | false`), so
conditions never fold to a constant. `request.format` stays untyped because
`Mime::NullType` answers `nil?` with `true` while being a real object.

## Framework constants resolve

The bundled signature declares the `ActionController` namespace and common
rescued errors (`ParameterMissing`, `UnpermittedParameters`, `RoutingError`,
`BadRequest`, `UnknownFormat`, `InvalidAuthenticityToken`, …) so
`rescue ActionController::ParameterMissing => e` types `e`. `ActionController::Base`,
`ActionController::API`, `ActionController::Parameters`, and `ActionDispatch`
readers remain undeclared to keep controller and `params` surfaces lenient.

## ERB templates as effect units

Every `app/views/**/*.erb` is compiled to Ruby (using Erubi from your bundle, or
stdlib `ERB`; [ADR-90](../../adr/90-target-library-resolution-from-project-bundle.md))
and analysed as an **effect unit** keyed `view:users/show.html` (handler dropped).
Line numbers map to the template line (column is always 1):

```
$ rigor effects
view:users/_card.html: [nondeterministic.time] ≤ [io.db.write] …?
view:users/show.html:  []                       ≤ [io.db.read]  …?
```

- **`self`** is an open `ActionView::Base` so helpers (`link_to`, `form_with`,
  `t`, `ApplicationHelper`, route helpers) stay lenient.
- **`@ivars`** are seeded from controller actions (implicit and explicit
  renders) only for unconditional, single-record, non-nil assignments
  (`User.find(id)`, `Model.new` — not `find_by`, multi-id `find`, or conditional
  paths/callbacks). Partials inherit assigns from their own directory.
- **`call.*` findings** are off in templates by default (set
  `view_type_checks: true` to enable); `flow.*` reports normally.

### Locals come from the render site

Render sites bind partial locals across all spellings:

```erb
<%= render partial: "card", locals: { user: @user } %>
<%= render "card", user: @user %>          <%# view trailing hash IS locals %>
<%= render partial: "card", collection: @users, as: :row %>
<%= render partial: "card", object: @user %>
```

`collection:` binds `row`, `row_counter`, and `row_iteration`; controller
trailing hashes (`render :show, status: :ok`) are options and bind nothing.
Multiple render sites union local names (agreeing types propagate; others become
`Dynamic`), and `<%# locals: (...) %>` wins when present. A partial's own
`defined?(size)` / `local_assigns[:size]` / `local_assigns.key?(:size)` also
binds `size` (skipping names defined in `app/helpers`).

### The controller → template edge

Controller actions include effects from rendered templates and nested partials
(`rigor effects explain` prints the path). Implicit renders are skipped when the
action answers itself (`redirect_to`, `head`, `send_data`, `send_file`).

Partials resolve in the rendering template's format, with Action View's `.js.erb`
→ `.html.erb` fallback when `.js.erb` is absent (stopping if a non-ERB handler
such as `.js.haml` or unparseable `.js.erb` exists; Haml/Slim/Jbuilder/Builder/Rabl
are claimed solely to detect presence). `template-not-analysed` taint stays on
computed targets (`render params[:view]`), missing partials, or non-ERB
templates; `render json:` / `plain:` are left alone.

### Holding views to an effect budget

Views can carry `effects.envelopes:` rules like any class, but envelopes only
judge **proven** effects (such as `puts` or `Time.now`), never plugin-declared
(`≤`) labels like `io.db.read` on `User.find`. Use `rigor effects check` with
`.rigor-effects.yml` to catch declared-lane drift (`view:users/show.html ≤+ io.db.read`).
See [Effect labels](../19-effect-labels.md#what-a-bound-can-and-cannot-see).

## Limitations

- **Controller layouts are not edged.** Explicit `render layout:` inside a view
  reaches the layout unit, but a controller's implicit/declared layout is not
  attributed to the action. `yield` in a layout types as `String`.
- **Unsaved render sites are not read in the editor.** Partial locals come from
  saved files on disk.
- **ERB only, under `app/views`.** `template_globs:` does not consult
  `view_search_paths:`. Haml, Slim, and Jbuilder are not compiled.
- **Implicit-self helpers only.** Explicit receivers
  (`Rails.application.routes.url_helpers.x_path`) pass through.
- **Path-based controller filter.** All files under `controller_search_paths`
  are scanned regardless of class hierarchy.
- **Coverage follows upstream facts.** `rigor-rails-routes` and
  `rigor-activerecord` widen what this plugin checks.
- **`params[:key]`, `flash[:key]`, and `session[:key]`:** `params` and builder
  methods (`permit`, `slice`, `merge`, `except`, `compact_blank`, `deep_dup`, …)
  type as `ActionController::Parameters`. `require` / `expect` return
  `Dynamic[ActionController::Parameters]` (chainable into `.permit`), and
  subscript reads return `Dynamic[ActionController::Parameters | nil]` so
  `params[:user][:name]` works without folding `if params[:q]`; downstream
  non-chain calls (`params[:q].to_s`) and `dig`/`fetch`/block-less `select`
  read `Dynamic[top]` / untyped. `flash[:key]` and `session[:key]` stay untyped
  for the same reason.

## Plugin internals

See the [plugin's README](../../../plugins/rigor-actionpack/README.md) for fact
contracts and demos, [`examples/`](../../../examples/README.md), and the
[`rigor-plugin-author`](../08-skills.md) skill.
