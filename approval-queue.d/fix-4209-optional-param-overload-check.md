# A `T?` parameter is judged by `T` on bundled signatures too, and overlays repair the ones stricter than CRuby

- **PR:** [#4242](https://github.com/rigortype/rigor/pull/4242)
- **Issue:** [#4209](https://github.com/rigortype/rigor/issues/4209)
- **Class:** open-choice
- **Precedent:** none — sets one
- **Decided:** 2026-12-25

## Background

#4209 asks that a multi-overload `T?` parameter be checked as `T`. That reaches core and stdlib signatures rbs
declares more narrowly than CRuby accepts, so correct calls such as `Tempfile.create("x", Pathname("/tmp"))` would
have been reported. The one-overload check already judges those signatures this way, and its remedy has been an
overlay ([#4189](https://github.com/rigortype/rigor/issues/4189),
[#4194](https://github.com/rigortype/rigor/pull/4194)).

## Options and trade-offs

- Judge `T?` by `T` everywhere and repair the narrow signatures with `data/core_overlay/` arms. The two paths agree;
  the overlays have to be kept until rbs declares the shapes.
- Limit the check to project signatures, as [#3597](https://github.com/rigortype/rigor/issues/3597) does for
  interfaces. No overlay, and a core method with several overloads keeps the hole for good.

## Decision

The first. A corpus diff over six code bases added no diagnostic, and the audit of the default environment found the
narrow positions to be few enough to overlay.

## To undo

Remove the `RBS::Types::Optional` arm of `rbs_type_accepts_arg?` in `argument_type.rb` and its specs. The overlays
(`socket.rbs`, `tempfile.rbs`, `net_http.rbs`, the `extract` arms in `uri.rbs`, `uri_rfc3986_extract.rbs`, and their rows in
`rbs_loader.rb`) are correct on their own and can stay.
