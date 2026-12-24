# frozen_string_literal: true

module Rigor
  module SigGen
    # The classifications a candidate method falls into after the generator has compared the inferred return
    # type — or, for a member declared inline, the inline declaration (ADR-112 WD4) — against the project's
    # existing RBS.
    #
    # The strings are the diagnostic-family identifiers ADR-14 reserves under `sig.*`; the MVP carries them as
    # plain symbols on the method candidate and renders the matching identifier in JSON / text output. They are
    # added to the diagnostic family hierarchy in `docs/type-specification/diagnostic-policy.md` even though
    # slice 1 does not yet emit them as diagnostics.
    module Classification
      NEW_FILE = :new_file
      NEW_METHOD = :new_method
      TIGHTER_RETURN = :tighter_return
      EQUIVALENT = :equivalent
      SKIPPED = :skipped
      # ADR-112 WD4 — a member declared inline by `# @rbs` / `#:` whose `sig/` declaration disagrees with it,
      # under `--overwrite`: the whole `sig/` member is replaced by the inline line. Produced only when the run
      # asked for `--overwrite`; without it the same member is refused (`sig.skipped.inline-differs`), because
      # neither side is presumed right and a slot-by-slot mix of two declarations need not be a declaration.
      INLINE_OVERWRITE = :inline_overwrite

      # The classifications that actually produce a line in a generated `sig/`. Consulted by the renderer,
      # the writer and the generator's own post-passes; it lived as a private constant in the first two,
      # which is one fork too many for a list this load-bearing.
      EMITTABLE = [NEW_FILE, NEW_METHOD, TIGHTER_RETURN, INLINE_OVERWRITE].freeze

      DIAGNOSTIC_IDS = {
        NEW_FILE => "sig.generated.new-file",
        NEW_METHOD => "sig.generated.new-method",
        TIGHTER_RETURN => "sig.generated.tighter-return",
        INLINE_OVERWRITE => "sig.generated.inline-overwrite"
      }.freeze

      SKIP_DIAGNOSTIC_IDS = {
        complex_shape: "sig.skipped.complex-shape",
        user_authored: "sig.skipped.user-authored",
        untyped_return: "sig.skipped.untyped-return",
        # The generator rendered a line `rbs` itself rejects. Skipping the method keeps sig-gen useful on a
        # project with one pathological def, where failing the command outright would deny the user every other
        # signature; the count is reported so the defect is not silent. See {SigGen::RbsValidity}.
        unrenderable_rbs: "sig.skipped.unrenderable-rbs",
        # #4222 — the method's, class's or superclass's name is not UTF-8 text (a file in another encoding), and an
        # `.rbs` file is.
        non_utf8_name: "sig.skipped.non-utf8-name",
        # Issue #735 — the class's superclass chain does not terminate in a class the RBS environment knows,
        # so emitting the declaration would collapse the class on the next run rather than type it.
        unresolvable_superclass: "sig.skipped.unresolvable-superclass",
        # Issue #744 — a project subclass overrides this method and its override is NOT emitted, so the
        # declaration would be inherited by a subclass it does not describe.
        overridden_by_unsigned_subclass: "sig.skipped.overridden-by-unsigned-subclass",
        # #3029 — the inferred return is `bot` and the analysed code overrides the method (a subclass, signed or
        # not, or a class or module that includes it), so `bot` describes only the base body the overrides replace.
        overridden_bot: "sig.skipped.overridden-bot",
        # #3029 — the inferred return is `bot` from an abstract-style raise (`NotImplementedError`, "please
        # implement"), with no override in the analysed code. Implementations may live outside it.
        abstract_method: "sig.skipped.abstract-method",
        # #3029 — the inferred return is `bot` and the body calls an overridden or abstract method, directly or
        # through self-dispatch, so the `bot` may be only that method's base body.
        template_method: "sig.skipped.template-method",
        # ADR-112 WD4 — `sig_gen.inline_declared: skip` is set and the inline reader declares this member, so
        # a `sig/` copy would be a second declaration of it for a Steep that reads the inline annotations too.
        inline_declared: "sig.skipped.inline-declared",
        # ADR-112 WD4 — the member's class, or one it is nested in, is generic by an inline declaration (`# @rbs
        # generic T`) and `sig/` does not declare it yet. sig-gen writes no class type parameters, and a header
        # without them fails the class's definition build.
        inline_generic_class: "sig.skipped.inline-generic-class",
        # ADR-141 WD3 — the inline reader dropped an annotation the author wrote on the member, or on its class
        # (a file the built-in reader stood down), so what sig-gen would infer is not what the author wrote.
        inline_not_read: "sig.skipped.inline-not-read",
        # ADR-141 (#2542) — the member names something a wildcard `# @rbs use` of its file may import, and this run
        # does not read the whole project, so which class the name means is unknown and the short name would mean
        # another one in `sig/`; or a `rigor:v1:` payload under a `use` quotes a literal.
        inline_import_unresolved: "sig.skipped.inline-import-unresolved",
        # #2436 — the member's class, or one it is nested in, is declared generic by loaded RBS with a parameter
        # that has a bound or a default, and `sig/` does not declare it. A header copied from that declaration
        # could resolve the bound differently, and one without parameters fails the class's definition build.
        generic_reopening: "sig.skipped.generic-reopening",
        # ADR-112 WD4 — the member is declared inline and in `sig/`, and the two disagree. A refusal, not a
        # skip: `--write` and `--check` exit 1 until a person reconciles them or passes `--overwrite`.
        inline_differs: "sig.skipped.inline-differs",
        # #1676 — a plain top-level `def` defines a private `Object` method and has no class to write a
        # declaration under, so it is reported rather than silently dropped. Whether to emit it stays open.
        top_level_def: "sig.skipped.top-level-def",
        # #1968 — a bare `public` / `private` / `protected` that may not run (in control flow or a block) sits
        # between a bare `module_function` and the def, so whether the def is a module function is unknown.
        uncertain_module_function: "sig.skipped.uncertain-module-function",
        # #3035 — the def lives in a file Ruby loads only under a `RUBY_ENGINE` / `RUBY_PLATFORM` /
        # `defined?(…)` require guard, and the proposal would either duplicate a method another file
        # provides or read `bot` off a raising stub the current platform never loads.
        platform_guarded: "sig.skipped.platform-guarded"
      }.freeze
    end
  end
end
