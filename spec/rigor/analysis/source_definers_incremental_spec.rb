# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# ADR-140 WD1 (#3790, slice S2) — `Inference::SourceDefiners`: an interface parameter is proven not to take an argument
# only where the project's source cannot give the argument's class the method, and that proof picks the overload a block
# binds through. `on(str) { |v| }` below binds `v` to `String` while nothing gives a `String` a `to_int`, and binds
# nothing once some file may. A warm `--incremental` run must re-check the unchanged caller when that file appears and
# when it goes: the proof read no file, so each question files its ADR-46 edges whichever way it went.
#
# The oracle is a cold, cache-less run of the same tree; the driver is a fresh `IncrementalSession` per process.
RSpec.describe "source definers of an interface member across files (#2823)" do
  def dumps(list)
    list.select { |d| d.qualified_rule == "dump.type" }.map { |d| d.message.delete_prefix("dump_type: ") }
  end

  def cold_run(config)
    dumps(guarded_run(Rigor::Analysis::Runner.new(configuration: config, cache_store: nil)).diagnostics)
  end

  def process_run(config, roots, snapshot)
    fingerprint = Rigor::Cache::IncrementalSnapshot.fingerprint(configuration: config, roots: roots)
    session = Rigor::Analysis::IncrementalSession.new(configuration: config, paths: roots)
    diagnostics, = guarded_run_incremental(session, snapshot: snapshot, fingerprint: fingerprint)
    dumps(diagnostics)
  end

  def project
    Dir.mktmpdir do |tmp|
      lib = File.join(tmp, "lib")
      sig = File.join(tmp, "sig")
      [lib, sig].each { |dir| Dir.mkdir(dir) }
      File.write(File.join(sig, "pick.rbs"), <<~RBS)
        class Pick
          def on: (_ToInt) { (Integer) -> void } -> void
                | (String) { (String) -> void } -> void
          def str: () -> String
        end

        module Declared
          def to_int: () -> Integer
        end
      RBS
      File.write(File.join(lib, "a.rb"), "pk = Pick.new\npk.on(pk.str) { |v| Rigor.dump_type(v) }\n")
      config = Rigor::Configuration.new("paths" => [lib], "signature_paths" => [sig])
      yield lib, config, Rigor::Cache::IncrementalSnapshot.new(root: File.join(tmp, ".cache"))
    end
  end

  {
    "a def on the class" => "class String\n  def to_int = 1\nend\n",
    "a def on a subclass" => "class MyStr < String\n  def to_int = 1\nend\n",
    "a def in a module nothing here mixes in" => "module Ext\n  def to_int = 1\nend\n",
    "an alias" => "class String\n  alias to_int size\nend\n",
    "an attr_reader on a subclass" => "class MyStr < String\n  attr_reader :to_int\nend\n",
    "a literal define_method" => "class String\n  define_method(:to_int) { 1 }\nend\n",
    "a delegator macro" => "class MyStr < String\n  extend Forwardable\n  def_delegators :@n, :to_int\nend\n",
    "a class-body macro handed the name" => "class String\n  dsl_method :to_int\nend\n",
    "a computed define_method" => "class String\n  %w[a].each { |n| define_method(n) { 1 } }\nend\n",
    "a computed attr_reader on a subclass" => "class MyStr < String\n  attr_reader(*NAMES)\nend\n",
    "a class_eval" => "String.class_eval(File.read(\"x\"))\n",
    "a method_missing on the class" => "class String\n  def method_missing(*) = 1\nend\n",
    "a method_missing on an RBS ancestor" => "module Comparable\n  def method_missing(*) = 1\nend\n",
    "a mixin nothing declares, on the class" => "class String\n  include Elsewhere\nend\n",
    "a mixin nothing declares, from outside the body" => "String.include(Elsewhere)\n",
    "a mixin nothing declares, on a subclass" => "class MyStr < String\n  include Elsewhere\nend\n",
    "a mixin nothing declares, on a subclass of a subclass" =>
      "class MyStr < String\nend\nclass Deep < MyStr\n  include Elsewhere\nend\n",
    "a mixin nothing declares, on a class of unknown superclass" =>
      "class Odd < pick_a_class\n  include Elsewhere\nend\n",
    "a mixin nothing declares, on an ancestor" => "class Object\n  include Elsewhere\nend\n",
    "a top-level include of a module nothing declares" => "include Elsewhere\n",
    "a top-level include of a project module with computed methods" =>
      "module Conv\n  %w[a].each { |n| define_method(n) { 1 } }\nend\ninclude Conv\n",
    "a mixin into Object of a project module with computed methods" =>
      "module Conv\n  %w[a].each { |n| define_method(n) { 1 } }\nend\nclass Object\n  include Conv\nend\n",
    "a top-level include of a project module with a method_missing" =>
      "module Conv\n  def method_missing(*) = 1\nend\ninclude Conv\n",
    "a mixin of an unnamed module" => "class String\n  include(*MODS)\nend\n",
    "a mixin whose own mixins are unnamed" =>
      "module Ext\n  include(*MODS)\nend\nclass String\n  include Ext\nend\n",
    "a top-level include of a module RBS declares the member on" => "include Declared\n",
    "a mixin RBS declares the member on" => "class MyStr < String\n  include Declared\nend\n"
  }.each do |title, added_source|
    it "withholds the proof, and re-checks an unchanged caller, for #{title}" do
      project do |lib, config, snapshot|
        added = File.join(lib, "added.rb")
        expect(process_run(config, [lib], snapshot)).to eq(["String"])

        File.write(added, added_source)
        expect(cold_run(config)).to eq(["Dynamic[top]"])
        expect(process_run(config, [lib], snapshot)).to eq(["Dynamic[top]"])

        File.delete(added)
        expect(process_run(config, [lib], snapshot)).to eq(["String"])
      end
    end
  end

  it "re-checks an unchanged caller when a module included at the top level gains a surface nobody can list" do
    project do |lib, config, snapshot|
      conv = File.join(lib, "conv.rb")
      File.write(conv, "module Conv\n  def other = 1\nend\n")
      File.write(File.join(lib, "top.rb"), "include Conv\n")
      expect(process_run(config, [lib], snapshot)).to eq(["String"])

      File.write(conv, "module Conv\n  %w[a].each { |n| define_method(n) { 1 } }\nend\n")
      expect(cold_run(config)).to eq(["Dynamic[top]"])
      expect(process_run(config, [lib], snapshot)).to eq(["Dynamic[top]"])
    end
  end

  # The answer is computed once a run: `b.rb` asks what `a.rb` asked, so its edges come from the stored read set.
  it "re-checks every file that asked the same question, the one a stored answer served among them" do
    project do |lib, config, snapshot|
      File.write(File.join(lib, "b.rb"), "pk = Pick.new\npk.on(pk.str) { |v| Rigor.dump_type([v]) }\n")
      added = File.join(lib, "added.rb")
      expect(process_run(config, [lib], snapshot)).to contain_exactly("String", "[String]")

      File.write(added, "class MyStr < String\n  include Elsewhere\nend\n")
      expect(cold_run(config)).to contain_exactly("Dynamic[top]", "[Dynamic[top]]")
      expect(process_run(config, [lib], snapshot)).to contain_exactly("Dynamic[top]", "[Dynamic[top]]")

      File.delete(added)
      expect(process_run(config, [lib], snapshot)).to contain_exactly("String", "[String]")
    end
  end

  # The class row asks whether the source declares a stdlib name, so both the file that declares it and its removal
  # re-check the caller.
  it "re-checks an unchanged caller when the source declares a stdlib name, and when it stops" do
    Dir.mktmpdir do |tmp|
      lib = File.join(tmp, "lib")
      sig = File.join(tmp, "sig")
      [lib, sig].each { |dir| Dir.mkdir(dir) }
      File.write(File.join(sig, "pick.rbs"), <<~RBS)
        class Pick
          def log: (Logger) { (Integer) -> void } -> void | (untyped) { (String) -> void } -> void
        end
      RBS
      File.write(File.join(lib, "a.rb"), "Pick.new.log(IO.new(1)) { |v| Rigor.dump_type(v) }\n")
      config = Rigor::Configuration.new("paths" => [lib], "signature_paths" => [sig], "libraries" => ["logger"])
      snapshot = Rigor::Cache::IncrementalSnapshot.new(root: File.join(tmp, ".cache"))
      added = File.join(lib, "added.rb")
      expect(process_run(config, [lib], snapshot)).to eq(["String"])

      File.write(added, "class Logger < IO\nend\n")
      expect(cold_run(config)).to eq(["Dynamic[top]"])
      expect(process_run(config, [lib], snapshot)).to eq(["Dynamic[top]"])

      File.delete(added)
      expect(process_run(config, [lib], snapshot)).to eq(["String"])
    end
  end

  # ADR-129 WD1's key audit: a warm run's unchanged files hold their definitions as handles, which resolve through the
  # run's `DefNodeResolver` Frame. The memo does not key on it, so its computation asks only whether a def is there.
  it "keys a warm run's answer on the run's definition resolver, under the memo audit" do
    Rigor::Inference::MemoAudit.enable!
    project do |lib, config, snapshot|
      File.write(File.join(lib, "ext.rb"), "module Ext
  def method_missing(*) = 1
end
")
      subclass = File.join(lib, "s.rb")
      File.write(subclass, "class MyStr < String
end
")
      expect(process_run(config, [lib], snapshot)).to eq(["String"])

      File.write(subclass, "class MyStr < String
  include Ext
end
")
      expect(process_run(config, [lib], snapshot)).to eq(["Dynamic[top]"])
      expect(Rigor::Inference::MemoAudit.drain.map(&:message)).to eq([])
    end
  ensure
    Rigor::Inference::MemoAudit.drain
    Rigor::Inference::MemoAudit.disable!
  end

  {
    "a class beside the argument's" => "class Other < Integer\n  include Elsewhere\nend\n",
    "a mixin the project declares with no such member" =>
      "module Ext\n  def other = 1\nend\nclass String\n  include Ext\nend\n",
    "an undeclared mixin of a class built by a core constructor, which is no String (#1979)" =>
      "class Odd < Struct.new(:a)\n  include Elsewhere\nend\n",
    "a top-level include of a project module with no such member" => "module Ext\n  def other = 1\nend\ninclude Ext\n",
    "a def of another name" => "class String\n  def to_ints = 1\nend\n",
    "an undeclared mixin of a class that inherits Object alone" => "class Other < Object\n  include Elsewhere\nend\n",
    "an undeclared mixin of a class that inherits BasicObject" =>
      "class Other < BasicObject\n  include Elsewhere\nend\n"
  }.each do |title, added_source|
    it "keeps the proof beside #{title}" do
      project do |lib, config, _snapshot|
        File.write(File.join(lib, "added.rb"), added_source)
        expect(cold_run(config)).to eq(["String"])
      end
    end
  end
end
