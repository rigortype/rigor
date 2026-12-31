# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# Issue #2851 — a union of class objects is reported only where the project binds none of the classes' names. A warm
# `IncrementalSession` must agree with a cold run of the same tree while another file starts and stops binding one.
# Line 2 of `use.rb` writes a union of names no step binds, so that every step compares a non-empty list; a computed
# `const_set` may bind any name, so it silences both.
RSpec.describe "call.argument-type-mismatch for a union of class objects — incremental" do
  def configuration(dir)
    Rigor::Configuration.new("paths" => [File.join(dir, "app")], "signature_paths" => [File.join(dir, "sig")])
  end

  def mismatches(diagnostics)
    diagnostics.select { |d| d.rule == "call.argument-type-mismatch" }.map { |d| [File.basename(d.path), d.line] }.sort
  end

  def full_run(dir)
    runner = Rigor::Analysis::Runner.new(configuration: configuration(dir), cache_store: nil)
    mismatches(guarded_run(runner, [File.join(dir, "app")]).diagnostics)
  end

  def write_project(dir)
    FileUtils.mkdir_p([File.join(dir, "app"), File.join(dir, "sig")])
    File.write(File.join(dir, "sig", "a.rbs"), <<~RBS)
      class Q
        def io: (singleton(IO)) -> void | (singleton(Integer)) -> void
        def rat: (singleton(Rational)) -> void | (singleton(Complex)) -> void
      end
    RBS
    File.write(File.join(dir, "app", "use.rb"), <<~RUBY)
      def u(flag) = Q.new.io(flag ? String : Symbol)
      def v(flag) = Q.new.rat(flag ? Hash : Range)
    RUBY
    File.write(File.join(dir, "app", "other.rb"), "X = 1\n")
  end

  def expect_agreement(session, dir, rows)
    expect([mismatches(guarded_recheck(session).diagnostics), full_run(dir)]).to eq([rows] * 2)
  end

  { "a nested class" => "module App; class String < IO; end; end\n",
    "a class in a singleton class body" => "class C; class << self; class String < IO; end; end; end\n",
    "a constant write" => "module App; String = IO; end\n",
    "a `const_set` of a computed name" => "Object.const_set(ENV['X'], IO)\n",
    "a `remove_const`" => "class Object; remove_const :String; end\n",
    "a `const_set`" => "Object.const_set(:String, IO)\n",
    "a write of a parameter's name" => "module App; IO = String; end\n" }.each do |form, source|
    it "agrees with a cold run as another file starts and stops writing #{form}" do
      Dir.mktmpdir do |dir|
        write_project(dir)
        session = Rigor::Analysis::IncrementalSession.new(configuration: configuration(dir),
                                                          paths: [File.join(dir, "app")])
        both = [["use.rb", 1], ["use.rb", 2]]
        bound = form.include?("computed") ? [] : [["use.rb", 2]]
        expect(mismatches(guarded_baseline(session))).to eq(both)

        other = File.join(dir, "app", "other.rb")
        added = File.join(dir, "app", "added.rb")
        File.write(other, source)
        expect_agreement(session, dir, bound)
        File.write(other, "X = 1\n")
        expect_agreement(session, dir, both)
        File.write(added, source)
        expect_agreement(session, dir, bound)
        File.delete(added)
        expect_agreement(session, dir, both)
      end
    end
  end
end
