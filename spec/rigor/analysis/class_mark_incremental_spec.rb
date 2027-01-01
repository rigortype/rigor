# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# Issue #1833 — a file that adds or drops only a class mark (`Scope::DiscoveryIndex`'s object-extended or refined mark)
# declares nothing a consumer read, so before the `mark:<last segment>` key a warm recheck served the consumer's old
# report. The oracle is a full `--no-cache` run of the same tree, as in `possible_definer_incremental_spec.rb`.
RSpec.describe "class marks — incremental" do
  def configuration(dir) = Rigor::Configuration.new("paths" => [dir])

  def shared_environment = (@shared_environment ||= Rigor::Environment.for_project)

  def session_for(dir)
    Rigor::Analysis::IncrementalSession.new(configuration: configuration(dir), paths: [dir],
                                            environment: shared_environment)
  end

  def rules = %w[call.wrong-arity call.undefined-method]

  def diagnostics(list)
    list.select { |d| rules.include?(d.rule) }.map { |d| [File.basename(d.path), d.line] }.sort
  end

  def full_run(dir)
    runner = Rigor::Analysis::Runner.new(configuration: configuration(dir), cache_store: nil,
                                         environment: shared_environment)
    diagnostics(guarded_run(runner).diagnostics)
  end

  # `edits` maps a file name to its new source, or to nil to delete it.
  def warm_and_cold(files, edits)
    Dir.mktmpdir do |dir|
      files.each { |name, source| File.write(File.join(dir, name), source) }
      session = session_for(dir)
      baseline = diagnostics(guarded_baseline(session))
      edits.each do |name, source|
        path = File.join(dir, name)
        source.nil? ? File.delete(path) : File.write(path, source)
      end
      [baseline, diagnostics(guarded_recheck(session).diagnostics), full_run(dir)]
    end
  end

  shared_examples "a mark-only file" do |reported_without_mark:|
    it "re-checks the consumer when the file appears" do
      baseline, warm, cold = warm_and_cold(base, "mark.rb" => mark)

      expect(baseline).to eq(reported_without_mark)
      expect(cold).to eq([])
      expect(warm).to eq(cold)
    end

    it "re-checks the consumer when the file goes" do
      baseline, warm, cold = warm_and_cold(base.merge("mark.rb" => mark), "mark.rb" => nil)

      expect(baseline).to eq([])
      expect(cold).to eq(reported_without_mark)
      expect(warm).to eq(cold)
    end
  end

  # `SourceArity#object_extension_may_shadow?` reads every bucket for an object-extended module defining the name.
  describe "an extend in a method body" do
    let(:base) do
      { "own.rb" => "module Helper\n  def center(a, b, c) = 1\nend\nclass Own\n  def center(a) = a\nend\n",
        "use.rb" => "Own.new.center(1, 2, 3)\n" }
    end
    let(:mark) { "def go(o) = o.extend(Helper)\n" }

    it_behaves_like "a mark-only file", reported_without_mark: [["use.rb", 1]]
  end

  # `UndefinedMethod.library_module_of_same_name?` asks whether the project opens the stdlib's `Find` as a class.
  describe "a class named like a library module" do
    let(:base) { { "use.rb" => "Find.new\n" } }
    let(:mark) { "class Find\nend\n" }

    it_behaves_like "a mark-only file", reported_without_mark: [["use.rb", 1]]

    it "re-checks the consumer when the class becomes a module" do
      baseline, warm, cold = warm_and_cold(base.merge("mark.rb" => mark), "mark.rb" => "module Find\nend\n")

      expect([baseline, warm, cold]).to eq([[], [["use.rb", 1]], [["use.rb", 1]]])
    end
  end

  # The refinement own-definer proof (`RefinedDispatch::OwnMethod#object_prepended?`).
  describe "a singleton prepend on an object" do
    let(:base) do
      { "rc.rb" => "module RC; refine(Comparable) { def ljust(a, b, c) = :cmp }; end\n",
        "use.rb" => "using RC\n\"x\".ljust(1, 2, 3)\n" }
    end
    let(:mark) { "Object.new.singleton_class.prepend(Comparable)\n" }

    it_behaves_like "a mark-only file", reported_without_mark: [["use.rb", 2]]
  end

  # `ResolutionChain::Relevance` keeps `MyS`'s chain undischarged while `String` carries the refined mark, so `size`
  # types `Dynamic[top]`; a cold run without the `refine` answers `Integer`, which has no `zzz`.
  describe "a refined mark vanishing" do
    let(:files) do
      { "a.rb" => "class MyS < String; end\n",
        "r.rb" => "module R\n  refine(String) { def foo = 1 }\nend\n",
        "use.rb" => "MyS.new(\"a\").size.zzz\n" }
    end

    it "re-checks the consumer when the refine goes" do
      baseline, warm, cold = warm_and_cold(files, "r.rb" => "module R\nend\n")

      expect(baseline).to eq([])
      expect(cold).to eq([["use.rb", 1]])
      expect(warm).to eq(cold)
    end

    it "re-checks the consumer when the refine comes back" do
      baseline, warm, cold = warm_and_cold(files.merge("r.rb" => "module R\nend\n"), files)

      expect(baseline).to eq([["use.rb", 1]])
      expect(cold).to eq([])
      expect(warm).to eq(cold)
    end
  end

  describe "a mark added to a file that declares something else" do
    let(:files) do
      { "rc.rb" => "module RC; refine(Comparable) { def ljust(a, b, c) = :cmp }; end\n",
        "other.rb" => "class Other; end\n",
        "use.rb" => "using RC\n\"x\".ljust(1, 2, 3)\n" }
    end
    let(:marked) { "class Other; end\nObject.new.singleton_class.prepend(Comparable)\n" }

    it "re-checks the consumer when the mark is added" do
      baseline, warm, cold = warm_and_cold(files, "other.rb" => marked)

      expect(baseline).to eq([["use.rb", 2]])
      expect(cold).to eq([])
      expect(warm).to eq(cold)
    end

    it "re-checks the consumer when the mark is taken out" do
      baseline, warm, cold = warm_and_cold(files.merge("other.rb" => marked), files)

      expect(baseline).to eq([])
      expect(cold).to eq([["use.rb", 2]])
      expect(warm).to eq(cold)
    end
  end

  # Guards: these marks come with a `singleton_class_sources` or `class_sources` entry for the marked class, so the
  # class-declaration diff already fired `class:<last segment>` for them before issue #1833.
  describe "marks that also declare the class" do
    describe "a send of define_method" do
      let(:base) do
        { "own.rb" => "class Own\n  def center(a) = a\nend\n", "use.rb" => "Own.new.center(1, 2, 3)\n" }
      end
      let(:mark) { "Own.send(:define_method, :zz) { }\n" }

      it_behaves_like "a mark-only file", reported_without_mark: [["use.rb", 1]]
    end

    describe "a remove_method on a core class under a refinement" do
      let(:base) do
        { "ro.rb" => "module RO; refine(Object) { def center(a, b, c) = 1 }; end\n",
          "use.rb" => "using RO\n\"x\".center(1, 2, 3)\n" }
      end
      let(:mark) { "String.remove_method(:center)\n" }

      it_behaves_like "a mark-only file", reported_without_mark: [["use.rb", 2]]
    end
  end

  # Issue #2901 — a class-macro call filed on a class by a file that does not declare it (`Mac.class_eval { … }`):
  # `call.undefined-method` reads the body-call entry, which diffs as a class mark.
  describe "a class-macro call written in another file's class_eval" do
    def configuration(dir) = Rigor::Configuration.new("paths" => [dir], "signature_paths" => [dir])
    def shared_environment = nil

    let(:base) do
      { "mac.rb" => "class Mac\n  def self.my_attr(*n) = n.each { |x| define_method(x) { x } }\nend\n",
        "mac.rbs" => "class Mac\nend\n", "use.rb" => "Mac.new.foo\n" }
    end
    let(:mark) { "Mac.class_eval { my_attr :foo }\n" }

    it_behaves_like "a mark-only file", reported_without_mark: [["use.rb", 1]]
  end

  # Issue #2975 — definers in a file of their own: a computed-definer macro patched onto `Module`, one a
  # `singleton_class.class_eval` body defines, and a literal `Other.define_method(:x)` from a file that does not
  # declare `Other`.
  describe "a further class macro or literal definer in another file" do
    def configuration(dir) = Rigor::Configuration.new("paths" => [dir], "signature_paths" => [dir])
    def shared_environment = nil

    def definer = "n.each { |x| define_method(x) { x } }"

    describe "a macro patched onto Module" do
      let(:base) do
        { "mp.rb" => "class Mp\n  my_mod_attr :foo\nend\n", "mp.rbs" => "class Mp\nend\n", "use.rb" => "Mp.new.foo\n" }
      end
      let(:mark) { "class Module\n  def my_mod_attr(*n) = #{definer}\nend\n" }

      it_behaves_like "a mark-only file", reported_without_mark: [["use.rb", 1]]
    end

    describe "a macro a singleton_class.class_eval body defines" do
      let(:base) do
        { "sc.rb" => "class Sc\n  my_sc :foo\nend\n", "sc.rbs" => "class Sc\nend\n", "use.rb" => "Sc.new.foo\n" }
      end
      let(:mark) { "class Sc\n  singleton_class.class_eval { def my_sc(*n) = #{definer} }\nend\n" }

      it_behaves_like "a mark-only file", reported_without_mark: [["use.rb", 1]]
    end

    describe "an included hook that extends the includer with a macro module" do
      let(:base) do
        { "cn.rb" => "module Cn\n  module ClassMethods\n    def my_c(*n) = #{definer}\n  end\nend\n",
          "cn.rbs" => "module Cn\nend\n", "cu.rb" => "class Cu\n  include Cn\n  my_c :foo\nend\n",
          "cu.rbs" => "class Cu\nend\n", "use.rb" => "Cu.new.foo\n" }
      end
      let(:mark) { "module Cn\n  def self.included(base) = base.extend(ClassMethods)\nend\n" }

      it_behaves_like "a mark-only file", reported_without_mark: [["use.rb", 1]]
    end

    # Issue #2986 — guard: the mark file adds only a hook-body-call entry (the base file's concern already records the
    # hook-extend entry, which the reopening's `extend` records again unchanged). The entry is not a diffed class mark:
    # it is only ever filed on the module whose own body the file opens, so the class edge on that module re-checks
    # the consumer, and this row passes without it.
    describe "a concern's included block that calls a class_methods macro" do
      let(:base) do
        { "cn.rb" => "module Cn2\n  extend ActiveSupport::Concern\n  class_methods do\n    " \
                     "def my_c(*n) = #{definer}\n  end\nend\n",
          "cn.rbs" => "module Cn2\nend\n", "cu.rb" => "class Cu2\n  include Cn2\nend\n",
          "cu.rbs" => "class Cu2\nend\n", "use.rb" => "Cu2.new.foo\n" }
      end
      let(:mark) { "module Cn2\n  extend ActiveSupport::Concern\n  included do\n    my_c :foo\n  end\nend\n" }

      it_behaves_like "a mark-only file", reported_without_mark: [["use.rb", 1]]
    end

    # Issue #2992 — the module the hook extends with is declared empty in a file of its own, so it is no project class
    # until that file's edit gives it the macro; the includer's call must be re-checked on that edit.
    describe "a hook-extend target whose own file gains the macro" do
      {
        "a concern's const_get(:ClassMethods)" => "module Cn3\n  extend ActiveSupport::Concern\n  def own = 1\nend\n",
        "a self.included hook" => "module Cn3\n  def self.included(base) = base.extend(ClassMethods)\nend\n"
      }.each do |label, hook|
        it "re-checks the includer's call for #{label}" do
          files = { "cn.rb" => hook, "cm.rb" => "module ClassMethods\nend\n",
                    "cn.rbs" => "module Cn3\nend\nmodule ClassMethods\nend\n",
                    "cu.rb" => "class Cu3\n  include Cn3\n  my_c :foo\nend\n", "cu.rbs" => "class Cu3\nend\n",
                    "use.rb" => "Cu3.new.foo\n" }
          macro = "module ClassMethods\n  def my_c(*n) = #{definer}\nend\n"
          baseline, warm, cold = warm_and_cold(files, "cm.rb" => macro)

          expect(baseline).to eq([["use.rb", 1]])
          expect(cold).to eq([])
          expect(warm).to eq(cold)
        end
      end
    end

    describe "a literal define_method on a constant receiver" do
      let(:base) { { "ot.rb" => "class Ot\nend\n", "ot.rbs" => "class Ot\nend\n", "use.rb" => "Ot.new.foo\n" } }
      let(:mark) { "class OtHost\n  Ot.define_method(:foo) { 1 }\nend\n" }

      it_behaves_like "a mark-only file", reported_without_mark: [["use.rb", 1]]
    end
  end

  # Issue #1833 — a dynamic mark on a NAMESPACE CANDIDATE of the superclass written in a `class Sub < Foo` header.
  # Inside `module N`, the walker records `module N; Foo.send(:define_method, …); end` on BOTH `N::Foo` and `Foo`,
  # and the `:arity` resolver resolves `Foo` to `N::Foo` first because its bucket now `declares_surface?`. `N::Foo`
  # has no declaring file, so the chain truncates and `SourceArity` stays silent. The silent verdict recorded no
  # `mark:<last segment>` edge, so a warm run after the mark file vanished kept its old answer.
  describe "a dynamic mark on a namespace candidate of a header's superclass" do
    let(:base) do
      { "foo.rb" => "class Foo\n  def run(a) = a\nend\n",
        "n.rb" => "module N\n  class Sub < Foo\n  end\nend\n",
        "use.rb" => "N::Sub.new.run(1, 2)\n" }
    end
    let(:mark) { "module N\n  Foo.send(:define_method, :zz) { }\nend\n" }

    it_behaves_like "a mark-only file", reported_without_mark: [["use.rb", 1]]
  end

  # The same flip through a mixin level: `include Foo` inside `module N` resolves to the mark-only `N::Foo`.
  describe "a removed-name mark on a namespace candidate of an included module" do
    let(:base) do
      { "foo.rb" => "module Foo\n  def run(a) = a\nend\n",
        "n.rb" => "module N\n  class Sub\n    include Foo\n  end\nend\n",
        "use.rb" => "N::Sub.new.run(1, 2)\n" }
    end
    let(:mark) { "module N\n  Foo.remove_method(:zz)\nend\n" }

    it_behaves_like "a mark-only file", reported_without_mark: [["use.rb", 1]]
  end
end
