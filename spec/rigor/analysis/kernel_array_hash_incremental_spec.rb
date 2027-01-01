# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# Issue #4160 — `Array(x)` asks whether `x`'s class is below Hash. A superclass no file declares is a miss on the
# ancestry chain, which has to file the ADR-46 negative edge: a later file declaring it `< Hash` turns the answer.
# The oracle is a full `--no-cache` run of the same tree, driven through `IncrementalSession` as for #639.
RSpec.describe "Array() over a Hash subclass — incremental (#4160)" do
  def configuration(dir)
    Rigor::Configuration.new("paths" => [dir])
  end

  def shared_environment
    @shared_environment ||= Rigor::Environment.for_project
  end

  def session_for(dir)
    Rigor::Analysis::IncrementalSession.new(
      configuration: configuration(dir), paths: [dir], environment: shared_environment
    )
  end

  def types(diagnostics)
    diagnostics.select { |d| d.rule == "dump.type" }.map { |d| d.message.sub("dump_type: ", "") }.sort
  end

  def full_run(dir)
    runner = Rigor::Analysis::Runner.new(
      configuration: configuration(dir), cache_store: nil, environment: shared_environment
    )
    types(guarded_run(runner).diagnostics)
  end

  def write(dir, name, source)
    File.join(dir, name).tap { |path| File.write(path, source) }
  end

  # `a.rb` reads the answer directly, or through the return of a method another file holds.
  {
    "directly" => { "a.rb" => "Rigor.dump_type(Array(Leaf.new))\n" },
    "through another file's method" => {
      "a.rb" => "Rigor.dump_type(Maker.new.make)\n",
      "m.rb" => "class Maker\n  def make\n    Array(Leaf.new)\n  end\nend\n"
    }
  }.each do |label, files|
    it "re-checks a reader of the value #{label} when the missing superclass APPEARS and goes" do
      Dir.mktmpdir do |dir|
        reader = write(dir, "a.rb", files.fetch("a.rb"))
        files.except("a.rb").each { |name, source| write(dir, name, source) }
        write(dir, "c.rb", "class Leaf < Base\nend\n")

        session = session_for(dir)
        before = types(guarded_baseline(session))
        expect(before).to eq(full_run(dir))

        base = write(dir, "b.rb", "class Base < Hash\nend\n")
        recheck = guarded_recheck(session)
        expect(recheck.affected).to include(reader)
        expect(types(recheck.diagnostics)).to eq(["Array[Dynamic[top]]"])
        expect(full_run(dir)).to eq(["Array[Dynamic[top]]"])

        FileUtils.rm(base)
        recheck = guarded_recheck(session)
        expect(recheck.affected).to include(reader)
        expect(types(recheck.diagnostics)).to eq(before)
        expect(full_run(dir)).to eq(before)
      end
    end
  end

  it "does not re-check the reader when a file adds an UNRELATED class" do
    Dir.mktmpdir do |dir|
      reader = write(dir, "a.rb", "Rigor.dump_type(Array(Leaf.new))\n")
      write(dir, "c.rb", "class Leaf < Base\nend\n")

      session = session_for(dir)
      guarded_baseline(session)

      write(dir, "b.rb", "class Other < Hash\nend\n")
      expect(guarded_recheck(session).affected).not_to include(reader)
    end
  end
end
