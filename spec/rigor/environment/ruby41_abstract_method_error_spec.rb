# frozen_string_literal: true

require "tmpdir"

# Issue #4394 — Ruby 4.1's `AbstractMethodError` (`class AbstractMethodError < ScriptError`, Feature #18915).
#
# No rbs release through 4.3 declares it, so `data/core_overlay/errors.rbs` does on those lines, gated off
# where rbs 4.4 declares it upstream (`CoreOverlayTables::RBS_LINE_CORE_OVERLAYS`). Before the overlay the
# class read as `Dynamic[top]`: `AbstractMethodError.new` dumped `Dynamic[top]`, a mistyped call on it stayed
# silent, a `rescue ScriptError` arm did not shadow a later `rescue AbstractMethodError` arm, and a `sig/`
# referencing the class left it unresolved. `rigor sig-gen` already withholds `-> bot` proposals for
# `raise AbstractMethodError` bodies (`BotProposalGuard::ABSTRACT_ERROR`), so that half is pinned in
# `generator_bot_proposal_spec.rb`, not built here.
RSpec.describe "Ruby 4.1 AbstractMethodError overlay (#4394)" do
  let(:loader) { Rigor::Environment::RbsLoader.new(libraries: []) }

  # Whether the running rbs declares the class itself (`data/core_overlay/errors.rbs` stands down there).
  def upstream_declares?
    Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.4")
  end

  def declaring_files(method)
    method.defs.map { |d| d.member.location.buffer.name.to_s }.uniq
  end

  it "builds AbstractMethodError under ScriptError" do
    definition = loader.instance_definition("AbstractMethodError")
    expect(definition).not_to be_nil, "AbstractMethodError did not build"

    ancestors = definition.ancestors.ancestors.map { |ancestor| ancestor.name.to_s }
    expect(ancestors).to include("::ScriptError", "::Exception")

    singleton = loader.singleton_definition("AbstractMethodError")
    expect(singleton).not_to be_nil
    expect(singleton.methods[:new]).not_to be_nil
  end

  it "answers AbstractMethodError from the overlay on rbs < 4.4 and from rbs itself above" do
    env = Rigor::Environment::RbsLoader.build_env_for(libraries: [], signature_paths: [])
    entry = env.class_decls[RBS::TypeName.parse("::AbstractMethodError")]
    expect(entry).not_to be_nil, "AbstractMethodError is not declared"

    expected = if upstream_declares?
                 a_string_matching(%r{/rbs-[^/]+/core/})
               else
                 end_with("/data/core_overlay/errors.rbs")
               end
    # The class carries no members of its own; its superclass clause is what the overlay contributes.
    buffers = Rigor::Environment::RbsLoader.entry_declarations(entry).map do |decl|
      decl.location.buffer.name.to_s
    end
    expect(buffers).to contain_exactly(expected)
  end

  describe "a project sig/ that declares the class itself" do
    let(:sig_dir) { Dir.mktmpdir("rigor-abstract-method-error-") }

    after { FileUtils.remove_entry(sig_dir) }

    def loader_with(signature)
      File.write(File.join(sig_dir, "abstract.rbs"), signature)
      Rigor::Environment::RbsLoader.new(libraries: [], signature_paths: [sig_dir])
    end

    it "merges a polyfill that names the same superclass with no error" do
      definition = loader_with("class AbstractMethodError < ScriptError\nend\n")
                   .instance_definition("AbstractMethodError")
      expect(definition).not_to be_nil, "AbstractMethodError did not build"

      ancestors = definition.ancestors.ancestors.map { |ancestor| ancestor.name.to_s }
      expect(ancestors).to include("::ScriptError")
    end

    it "lends the overlay's superclass to a declaration that names none" do
      definition = loader_with("class AbstractMethodError\nend\n")
                   .instance_definition("AbstractMethodError")
      expect(definition).not_to be_nil, "AbstractMethodError did not build"

      ancestors = definition.ancestors.ancestors.map { |ancestor| ancestor.name.to_s }
      expect(ancestors).to include("::ScriptError")
    end

    # A polyfill that deliberately diverges from CRuby's hierarchy gets Rigor's standard contained
    # definition-build failure (the #777 bundled-wins precedent): the env build does not raise, the class
    # degrades, and the `rbs.coverage.definition-build-failed` row names both declarations.
    it "contains, rather than raises, a polyfill with a different superclass" do
      polyfill_loader = loader_with("class AbstractMethodError < StandardError\nend\n")
      expect(polyfill_loader.instance_definition("AbstractMethodError")).to be_nil

      failure = polyfill_loader.definition_build_failures.find { |row| row.first == "AbstractMethodError" }
      expect(failure).not_to be_nil, "no definition-build-failure row for AbstractMethodError"
      expect(failure[1]).to eq("RBS::SuperclassMismatchError")
      expected_overlay = if upstream_declares?
                           a_string_matching(%r{/rbs-[^/]+/core/errors\.rbs})
                         else
                           end_with("/data/core_overlay/errors.rbs")
                         end
      expect(failure[3].map(&:to_s)).to include(expected_overlay,
                                                end_with(File.join(sig_dir, "abstract.rbs")))
    end
  end

  describe "the analysed program", type: :runner do
    def dumps(result)
      result.diagnostics.filter_map do |d|
        d.message.delete_prefix("dump_type: ") if d.message.start_with?("dump_type")
      end
    end

    def errors(result)
      result.diagnostics.select(&:error?).map { |d| "#{d.qualified_rule}: #{d.message}" }
    end

    it "types the class and its instances nominally" do
      result = analyze(<<~RUBY)
        require "rigor/testing"
        include Rigor::Testing

        Rigor.dump_type(AbstractMethodError)
        Rigor.dump_type(AbstractMethodError.new)
      RUBY

      expect(dumps(result)).to eq(["singleton(AbstractMethodError)", "AbstractMethodError"])
      expect(errors(result)).to be_empty
    end

    it "reports a mistyped call on an instance" do
      result = analyze(<<~RUBY)
        AbstractMethodError.new.typo
        AbstractMethodError.new.message
      RUBY

      expect(errors(result)).to eq(
        ["call.undefined-method: undefined method `typo' for AbstractMethodError"]
      )
    end

    it "types a rescued AbstractMethodError nominally" do
      result = analyze(<<~RUBY)
        require "rigor/testing"
        include Rigor::Testing

        begin
          work
        rescue AbstractMethodError => e
          Rigor.dump_type(e)
        end
      RUBY

      expect(dumps(result)).to eq(["AbstractMethodError"])
    end

    it "shadows a later rescue AbstractMethodError under an earlier rescue ScriptError" do
      result = analyze(<<~RUBY)
        begin
          work
        rescue ScriptError
          1
        rescue AbstractMethodError
          2
        end
      RUBY

      shadowed = result.diagnostics.select { |d| d.rule == "flow.shadowed-rescue-clause" }
      expect(shadowed.size).to eq(1)
      expect(shadowed.first.message).to include("rescue AbstractMethodError")
      expect(shadowed.first.message).to include("rescue ScriptError")
    end

    it "resolves a sig/ reference to the class" do
      result = analyze(<<~RUBY, sig: { "shape.rbs" => <<~RBS })
        Shape.new.area.message
        Shape.new.area.nope
      RUBY
        class Shape
          def area: () -> AbstractMethodError
        end
      RBS

      expect(errors(result)).to eq(
        ["call.undefined-method: undefined method `nope' for AbstractMethodError"]
      )
    end
  end
end
