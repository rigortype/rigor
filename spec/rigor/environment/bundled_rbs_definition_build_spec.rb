# frozen_string_literal: true

require "spec_helper"

# Drift guard for issue #299.
#
# A duplicate method declaration between Rigor's bundled RBS (`data/vendored_gem_sigs/`,
# `data/gem_overlay/`, `Environment::DEFAULT_LIBRARIES`) and the `rbs` gem's own signatures does NOT fail a
# run: `RBS::DefinitionBuilder` raises, Rigor fails soft, and the WHOLE class silently degrades to
# `Dynamic[top]` — real methods and typos alike stop being witnessed. Seven classes had been in that state
# unnoticed until the #296 warning surfaced them.
#
# So the invariant is pinned here rather than left to a warning nobody greps: every class the bundled RBS
# touches MUST have a buildable definition. A future `rbs` bump that re-collides fails the suite instead of
# silently costing precision.
RSpec.describe "bundled RBS definition builds" do
  # The full bundled environment: `DEFAULT_LIBRARIES` (which is where the `rbs` gem — and therefore its
  # `sig/shims/bundler.rbs` and `sig/shims/rubygems.rbs` — enters) plus every `data/vendored_gem_sigs/`
  # directory, plus the ADR-72 ActiveSupport overlay and the #2857 Addressable overlay. The overlays are
  # coverage-gated in production, so they are passed explicitly here to exercise the `Time` / `DateTime`
  # collisions too — and to prove each overlay file builds standalone, collection copy or not.
  let(:env) do
    Rigor::Environment::RbsLoader.build_env_for(
      libraries: Rigor::Environment::DEFAULT_LIBRARIES,
      signature_paths: Rigor::Environment::RbsLoader.gem_overlay_sig_paths(%w[activesupport addressable])
    )
  end

  let(:builder) { RBS::DefinitionBuilder.new(env: env) }

  # `[type name, whether the singleton side is the one that used to collide]`.
  instance_and_singleton = [
    "::Gem::Specification",
    "::Gem::Dependency",
    "::Gem::Requirement",
    "::Bundler::LockfileParser",
    "::Bundler::LazySpecification",
    "::Bundler::Definition",
    "::Bundler::Dependency",
    "::Time",
    "::DateTime",
    "::Nokogiri::CSS::Parser",
    "::Racc::Parser"
  ]

  instance_and_singleton.each do |name|
    it "builds the instance and singleton definition of #{name}" do
      type_name = RBS::TypeName.parse(name)

      expect(builder.build_instance(type_name)).not_to be_nil
      expect(builder.build_singleton(type_name)).not_to be_nil
    end
  end

  ["::Bundler", "::BigMath"].each do |name|
    it "builds the singleton definition of the #{name} module" do
      expect(builder.build_singleton(RBS::TypeName.parse(name))).not_to be_nil
    end
  end

  # The point of the exercise: the methods that were unreachable while the definitions failed to build.
  describe "the previously-degraded members" do
    it "resolves Gem::Specification#version and its writer" do
      definition = builder.build_instance(RBS::TypeName.parse("::Gem::Specification"))

      expect(definition.methods[:version]).not_to be_nil
      expect(definition.methods[:version=]).not_to be_nil
    end

    it "resolves Bundler.default_lockfile and Bundler.definition" do
      definition = builder.build_singleton(RBS::TypeName.parse("::Bundler"))

      expect(definition.methods[:default_lockfile]).not_to be_nil
      expect(definition.methods[:definition]).not_to be_nil
    end

    it "resolves Bundler::LockfileParser's one-argument constructor and #specs" do
      definition = builder.build_instance(RBS::TypeName.parse("::Bundler::LockfileParser"))
      arities = definition.methods[:initialize].method_types.map { |mt| mt.type.required_positionals.size }

      expect(arities).to include(1)
      expect(definition.methods[:specs]).not_to be_nil
    end

    it "resolves Time#utc? and DateTime#to_time from upstream rather than the ActiveSupport overlay" do
      expect(builder.build_instance(RBS::TypeName.parse("::Time")).methods[:utc?]).not_to be_nil
      expect(builder.build_instance(RBS::TypeName.parse("::DateTime")).methods[:to_time]).not_to be_nil
    end

    it "resolves Nokogiri::CSS::Parser's Racc::Parser superclass" do
      ancestors = builder.build_instance(RBS::TypeName.parse("::Nokogiri::CSS::Parser")).ancestors

      expect(ancestors.ancestors.map { |a| a.name.to_s }).to include("::Racc::Parser")
    end

    # The library-gated supplements (`RbsLoader::LIBRARY_SUPPLEMENT_VENDORED_DIRS` /
    # `LIBRARY_SUPPLEMENT_CORE_OVERLAYS`) must still LAND in the full environment — the gate exists to skip
    # them in narrow environments, never to silently drop their methods from a normal run.
    it "resolves CGI#params via the vendored QueryExtension mixin" do
      definition = builder.build_instance(RBS::TypeName.parse("::CGI"))

      expect(definition.methods[:params]).not_to be_nil
    end

    it "resolves Prism::ParseResult's Result superclass and the supplemental methods" do
      definition = builder.build_instance(RBS::TypeName.parse("::Prism::ParseResult"))

      expect(definition.ancestors.ancestors.map { |a| a.name.to_s }).to include("::Prism::Result")
      expect(definition.methods[:mark_newlines!]).not_to be_nil
      # Prism 2.0 removed `attach_comments!` (comments attach during parsing) and ships the rest of the
      # supplement in its own RBS, so the supplement loads on the 1.x line only.
      if Gem::Version.new(Prism::VERSION) < Gem::Version.new("2.0")
        expect(definition.methods[:attach_comments!]).not_to be_nil
      else
        expect(definition.methods[:attach_comments!]).to be_nil
      end
    end

    it "resolves Prism::StringQuery's singleton predicates on either Prism line" do
      definition = builder.build_singleton(RBS::TypeName.parse("::Prism::StringQuery"))

      expect(definition.methods.keys).to include(:local?, :constant?, :method_name?)
    end

    it "resolves StringScanner#[] with the named-capture (Symbol) overload" do
      definition = builder.build_instance(RBS::TypeName.parse("::StringScanner"))
      accepted = definition.methods[:[]].method_types.flat_map do |mt|
        mt.type.required_positionals.map do |p|
          p.type.to_s
        end
      end

      expect(accepted.join(" | ")).to include("Symbol")
    end

    # Neither degraded nor gated: `core_overlay/string_io.rbs` loads unconditionally (see "narrow environments"
    # below), and its mixin must land in the full environment all the same.
    it "resolves StringIO's Enumerable mixin" do
      definition = builder.build_instance(RBS::TypeName.parse("::StringIO"))

      expect(definition.ancestors.ancestors.map { |a| a.name.to_s }).to include("::Enumerable")
      expect(definition.methods[:detect]).not_to be_nil
    end
  end

  # An exhaustive sweep: no class or module anywhere in the bundled environment may fail to build. This is
  # what actually catches the NEXT collision, wherever it lands.
  it "builds every class and module declared in the bundled environment" do
    expect(definition_build_failures(env)).to be_empty
  end

  # Issue #3954 (review Minor 2) — the raw-builder sweep above cannot see a post-build rejection: on
  # the lazy-builder line (RBS 4.3+) `reject_unresolved_definition` degrades a class whose member type
  # no declaration provides AFTER the builder succeeds. Driving every class through the loader pins
  # the production view: no recorded definition-build failure anywhere in the bundled environment.
  it "records no definition-build failure through the loader over the bundled environment" do
    loader = Rigor::Environment::RbsLoader.new(
      libraries: Rigor::Environment::DEFAULT_LIBRARIES,
      signature_paths: Rigor::Environment::RbsLoader.gem_overlay_sig_paths(%w[activesupport addressable])
    )

    env.class_decls.each_key do |name|
      loader.instance_definition(name.to_s)
      loader.singleton_definition(name.to_s)
    end

    expect(loader.definition_build_failures).to be_empty
  end

  # Issue #299's narrow-environment tail. The bundled supplements that re-open a stdlib library's classes
  # (a mixin for `CGI`, a superclass for `Prism::ParseResult`, `| ...` overload continuations for
  # `StringScanner` / `Resolv`) are library-gated in `RbsLoader.build_env_for`: an environment built
  # WITHOUT the gating library must skip the supplement outright rather than load a declaration that
  # fails at definition-build time and silently degrades the whole class to `Dynamic[top]`.
  describe "narrow environments" do
    def narrow_env(libraries)
      Rigor::Environment::RbsLoader.build_env_for(libraries: libraries, signature_paths: [])
    end

    it "builds every class and module in a core-only environment, with the gated supplements absent" do
      env = narrow_env([])

      expect(definition_build_failures(env)).to be_empty
      # Absent outright — not present-but-broken. Each of these names exists ONLY via its gated supplement
      # once the supplying library is out of the environment.
      %w[::CGI ::Prism::ParseResult ::StringScanner ::Resolv].each do |name|
        expect(env.class_decls).not_to have_key(RBS::TypeName.parse(name))
      end
      # The unconditional core overlay still applies: `Pathname#expand_path`'s base is rbs CORE, so the
      # widened `| ...` overload is safe — and wanted — even here.
      pathname = RBS::DefinitionBuilder.new(env: env).build_instance(RBS::TypeName.parse("::Pathname"))
      accepted = pathname.methods[:expand_path].method_types.flat_map do |mt|
        mt.type.optional_positionals.map { |p| p.type.to_s }
      end

      expect(accepted.join(" | ")).to include("Pathname")
    end

    it "loads a gated overlay as soon as its own library is present, without dragging the others in" do
      env = narrow_env(["strscan"])

      expect(definition_build_failures(env)).to be_empty
      expect(env.class_decls).to have_key(RBS::TypeName.parse("::StringScanner"))
      expect(env.class_decls).not_to have_key(RBS::TypeName.parse("::Resolv"))
    end

    # Why `core_overlay/string_io.rbs` is NOT gated: rbs declares `StringIO` in every environment built with a
    # core root — in core before 3.7, and from 3.7 on by adding the `stringio` library itself — so its
    # `Enumerable` mixin must apply even when no library names it. The overlay would declare a bare `StringIO`
    # on its own, so it is upstream's `#each` that proves the premise; if a future rbs stops loading it, this
    # fails, and the overlay belongs in `LIBRARY_SUPPLEMENT_CORE_OVERLAYS` instead.
    it "declares StringIO, with its Enumerable mixin, in an environment that names no library" do
      definition = RBS::DefinitionBuilder.new(env: narrow_env([])).build_instance(RBS::TypeName.parse("::StringIO"))

      expect(definition.methods[:each]&.defined_in&.to_s).to eq("::StringIO")
      expect(definition.ancestors.ancestors.map { |a| a.name.to_s }).to include("::Enumerable")
    end
  end

  def definition_build_failures(env)
    builder = RBS::DefinitionBuilder.new(env: env)
    env.class_decls.each_key.with_object([]) do |name, acc|
      builder.build_instance(name)
      builder.build_singleton(name)
    rescue StandardError => e
      acc << "#{name}: #{e.class}: #{e.message.lines.first.to_s.strip}"
    end
  end

  # Issue #1700 — `data/vendored_gem_sigs/prime/` is gated on a `require "prime"` in the project's source, so the
  # environment above never loads it; this one activates it the way such a run does.
  describe "the require-gated prime signatures" do
    let(:prime_env) do
      Rigor::Environment::RbsLoader.build_env_for(
        libraries: Rigor::Environment::DEFAULT_LIBRARIES + [Rigor::Environment::RequiredFeatures.token("prime")],
        signature_paths: []
      )
    end

    let(:prime_builder) { RBS::DefinitionBuilder.new(env: prime_env) }

    ["::Prime", "::Prime::PseudoPrimeGenerator", "::Prime::EratosthenesGenerator", "::Integer"].each do |name|
      it "builds the instance and singleton definition of #{name}" do
        type_name = RBS::TypeName.parse(name)

        expect(prime_builder.build_instance(type_name)).not_to be_nil
        expect(prime_builder.build_singleton(type_name)).not_to be_nil
      end
    end

    it "resolves Integer#prime_division and Prime.each" do
      expect(prime_builder.build_instance(RBS::TypeName.parse("::Integer")).methods[:prime_division]).not_to be_nil
      expect(prime_builder.build_singleton(RBS::TypeName.parse("::Prime")).methods[:each]).not_to be_nil
    end

    it "is absent from an environment no require activated" do
      expect(env.class_decls.key?(RBS::TypeName.parse("::Prime"))).to be(false)
    end
  end
end
