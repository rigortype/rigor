# frozen_string_literal: true

# Issue #4393 — Ruby 4.1 adds `offset:` keyword support to `Array#index`, `Array#find_index`, and `Array#rindex`
# (Feature #17056). `data/core_overlay/array_index_offset.rbs` prepends `?offset: int` arms on rbs < 4.4 (4.4.0
# declares them upstream), and `ShapeDispatch` declines `Prism::KeywordHashNode` arguments on Tuple receivers.
#
# Lives under `spec/rigor/environment` so CI's RBS compatibility matrix (RBS 3.x and 4.x) runs it.
require "spec_helper"

RSpec.describe "Array#index / #find_index / #rindex offset: keyword (#4393)" do
  let(:upstream_line) { Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.4") }

  describe "the RBS definition" do
    let(:loader) { Rigor::Environment::RbsLoader.new(libraries: []) }

    it "builds Array with ?offset: int on value, block, and enumerator arms for find_index, index, and rindex" do
      array_def = loader.instance_definition("Array")
      expect(array_def).not_to be_nil

      %i[find_index index rindex].each do |name|
        method = array_def.methods[name]
        expect(method).not_to be_nil
        offset_arms = method.method_types.select do |mt|
          mt.type.optional_keywords.key?(:offset)
        end
        expect(offset_arms.size).to eq(3)
        expect(offset_arms.map { |mt| mt.type.optional_keywords[:offset].type.to_s }).to all(eq("::int"))
        expect(method.method_types.size).to eq(upstream_line ? 3 : 6)
      end
    end

    it "loads array_index_offset.rbs only on rbs < 4.4" do
      env = Rigor::Environment::RbsLoader.build_env_for(libraries: [], signature_paths: [])
      buffers = env.class_decls.each_value.flat_map do |entry|
        Rigor::Environment::RbsLoader.entry_declarations(entry).map { |decl| decl.location.buffer.name.to_s }
      end
      loaded = buffers.grep(%r{/data/core_overlay/}).to_set { |name| File.basename(name) }

      if upstream_line
        expect(loaded).not_to include("array_index_offset.rbs")
      else
        expect(loaded).to include("array_index_offset.rbs")
      end
    end
  end

  describe "inference", type: :runner do
    def analyze_with_testing(source)
      analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source}))
    end

    def dumped_types(result)
      result.diagnostics.filter_map do |diagnostic|
        diagnostic.message.delete_prefix("dump_type: ") if diagnostic.message.start_with?("dump_type")
      end
    end

    def error_diagnostics(result)
      result.diagnostics.select { |d| d.severity == :error }.map { |d| [d.line, d.qualified_rule] }
    end

    it "types Tuple#index(offset:) / #rindex(offset:) as Enumerator without call.undefined-method" do
      result = analyze_with_testing(<<~RUBY)
        a = [:a, :b, :c, :a]
        dump_type(a.index(offset: 1))
        dump_type(a.rindex(offset: 2))
        a.index(offset: 1).each { |i| dump_type(i); i }
        a.rindex(offset: 2).each { |i| dump_type(i); i }
      RUBY

      expect(error_diagnostics(result)).to be_empty
      expect(dumped_types(result)).to eq(
        [
          "Enumerator[:a | :b | :c, Integer?]",
          "Enumerator[:a | :b | :c, Integer?]",
          ":a | :b | :c",
          ":a | :b | :c"
        ]
      )
    end

    it "does not fold [{ offset: 1 }].index(offset: 1) to 0 while still folding [{ offset: 1 }].index({ offset: 1 })" do
      result = analyze_with_testing(<<~RUBY)
        dump_type([{ offset: 1 }].index(offset: 1))
        dump_type([{ offset: 1 }].index({ offset: 1 }))
        dump_type([{ offset: 1 }].rindex(offset: 1))
        dump_type([{ offset: 1 }].rindex({ offset: 1 }))
      RUBY

      expect(error_diagnostics(result)).to be_empty
      expect(dumped_types(result)).to eq(
        [
          "Enumerator[{ offset: 1 }, Integer?]",
          "0",
          "Enumerator[{ offset: 1 }, Integer?]",
          "0"
        ]
      )
    end

    it "types Array[String] offset: enumerator as Enumerator[String, Integer?] and block param as String" do
      result = analyze_with_testing(<<~RUBY)
        b = ENV.fetch("X", "a,b").split(",")
        dump_type(b.index(offset: 1))
        dump_type(b.find_index(offset: 1))
        dump_type(b.rindex(offset: 1))
        dump_type(b.index("a", offset: 1))
        dump_type(b.rindex("a", offset: 1))
        b.index(offset: 1) { |x| dump_type(x); x == "a" }
        b.find_index(offset: 1) { |x| dump_type(x); x == "a" }
        b.rindex(offset: 1) { |x| dump_type(x); x == "a" }
      RUBY

      expect(error_diagnostics(result)).to be_empty
      expect(dumped_types(result)).to eq(
        [
          "Enumerator[String, Integer?]",
          "Enumerator[String, Integer?]",
          "Enumerator[String, Integer?]",
          "Integer?",
          "Integer?",
          "String",
          "String",
          "String"
        ]
      )
    end

    it "keeps Tuple scalar fold and undefined-method error controls working" do
      result = analyze_with_testing(<<~RUBY)
        dump_type([:a, :b, :a].index(:b))
        dump_type([:a, :b, :a].rindex(:a))
        b = ENV.fetch("X", "a,b").split(",")
        b.index(offset: 1).no_such_enumerator_method
        b.no_such_array_method(offset: 1)
      RUBY

      expect(dumped_types(result)).to eq(%w[1 2])
      expect(error_diagnostics(result)).to eq(
        [
          [6, "call.undefined-method"],
          [7, "call.undefined-method"]
        ]
      )
    end
  end
end
