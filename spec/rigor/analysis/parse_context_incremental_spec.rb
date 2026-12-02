# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

# ADR-134 slice F3, issue #3537 — a magic comment lies outside every `def` slice and every declaration, and changes
# what the code below it parses to. The def-slot comparable and the declaration signature both carry the file's
# `ScopeIndexer::ParseContext`, so an edit to one moves every `[path, symbol]` pair of the file and makes the file
# declaration-unstable. The oracle of each tree is a full run of it.
RSpec.describe "a file's parse context — incremental (#3537)" do
  def configuration(dir) = Rigor::Configuration.new("paths" => [dir])

  def shared_environment = (@shared_environment ||= Rigor::Environment.for_project)

  def session_for(dir, workers: 0)
    Rigor::Analysis::IncrementalSession.new(configuration: configuration(dir), paths: [dir],
                                            environment: shared_environment, workers: workers)
  end

  def sorted(diagnostics)
    diagnostics.map(&:to_h).sort_by { |hash| [hash["path"], hash["line"], hash["column"], hash["rule"]] }
  end

  def full_run(dir)
    runner = Rigor::Analysis::Runner.new(configuration: configuration(dir), cache_store: nil,
                                         environment: shared_environment)
    guarded_run(runner).diagnostics
  end

  def dumps(diagnostics) = diagnostics.select { |d| d.rule == "dump.type" }.sort_by(&:line).map(&:message)

  def write_reader(dir, *expressions)
    body = expressions.map { |expression| "    Rigor::Testing.dump_type(#{expression})\n" }.join
    File.write(File.join(dir, "user.rb"), "class User\n  def run\n#{body}  end\nend\n")
    File.join(dir, "user.rb")
  end

  def write_lib(dir, source) = File.binwrite(File.join(dir, "lib.rb"), source)

  def edit(dir, before, after, reads, workers: 0)
    write_lib(dir, before)
    user = write_reader(dir, *reads)
    session = session_for(dir, workers: workers)
    baseline = guarded_baseline(session)
    write_lib(dir, after)
    [user, baseline, guarded_recheck(session), session]
  end

  sep = "class Lib\n  def self.sep\n    \"\\xFF\"\n  end\nend\n"

  # Each row's reader holds an answer the edit moves, so a warm run that kept the reader would show the old one.
  {
    "the issue's `# encoding:` comment" => ["# encoding: utf-8\n#{sep}", "# encoding: binary\n#{sep}"],
    "an Emacs `coding` comment" => ["# -*- coding: utf-8 -*-\n#{sep}", "# -*- coding: binary -*-\n#{sep}"],
    "a Vim `fileencoding` comment" => ["# vim: set fileencoding=utf-8 :\n#{sep}",
                                       "# vim: set fileencoding=binary :\n#{sep}"],
    "a Vim `fileencoding` comment behind a byte-order mark" =>
      ["\xEF\xBB\xBF# vim: set fileencoding=utf-8 :\n#{sep}".b,
       "\xEF\xBB\xBF# vim: set fileencoding=binary :\n#{sep}".b],
    # Behind the mark, one comment text that Prism honours in the second source and not in the first.
    "a Vim comment behind a byte-order mark that moves from line 2 to line 1" =>
      ["\xEF\xBB\xBF\n# vim: set fileencoding=binary :\n#{sep}".b,
       "\xEF\xBB\xBF# vim: set fileencoding=binary :\n\n#{sep}".b],
    "a Vim comment behind a byte-order mark and code, then behind spaces" =>
      ["\xEF\xBB\xBFx = 1 # vim: set fileencoding=binary :\n#{sep}".b,
       "\xEF\xBB\xBF      # vim: set fileencoding=binary :\n#{sep}".b],
    "a `coding` inside other words behind a byte-order mark that moves from line 2 to line 1" =>
      ["\xEF\xBB\xBF\n# foo coding: binary bar\n#{sep}".b, "\xEF\xBB\xBF# foo coding: binary bar\n\n#{sep}".b]
  }.each do |label, (before, after)|
    [0, 2].each do |workers|
      it "answers as a full run after an edit to #{label} (workers: #{workers})" do
        skip "fork is unavailable on this platform" if workers.positive? && !Process.respond_to?(:fork)
        Dir.mktmpdir do |dir|
          user, baseline, recheck, = edit(dir, before, after, ["Lib.sep.valid_encoding?"], workers: workers)

          expect(recheck.changed.to_a).to eq([File.join(dir, "lib.rb")])
          expect(recheck.affected).to include(user)
          expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
          expect(dumps(baseline)).to contain_exactly(a_string_including("false"))
          expect(dumps(recheck.diagnostics)).to contain_exactly(a_string_including("true"))
        end
      end
    end
  end

  # ADR-134's row for a literal no def slice covers. A guard: the published-constant diff already re-checks the
  # reader of a Symbol whose encoding moved, so this holds without the parse context too.
  it "answers as a full run when the literal the comment re-encodes is a published constant (guard)" do
    Dir.mktmpdir do |dir|
      body = "class Lib\n  NAME = :\"\\xE3\\x81\\x82\"\nend\n"
      user, baseline, recheck, = edit(dir, "# encoding: utf-8\n#{body}", "# encoding: binary\n#{body}",
                                      ["Lib::NAME.length"])

      expect(recheck.affected).to include(user)
      expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      expect(dumps(baseline)).to contain_exactly(a_string_including("1"))
      expect(dumps(recheck.diagnostics)).to contain_exactly(a_string_including("3"))
    end
  end

  # Rigor types neither frozenness nor shareability off these comments today, so no reader's answer moves and the
  # rows pin the mechanism: the reader is re-checked, which is what keeps a later typing of them from going stale.
  {
    "`frozen_string_literal` turned off" =>
      ["# frozen_string_literal: true\nclass Lib\n  def self.s = \"a\"\nend\n",
       "# frozen_string_literal: false\nclass Lib\n  def self.s = \"a\"\nend\n", "Lib.s.frozen?"],
    "`shareable_constant_value` turned on" =>
      ["# shareable_constant_value: none\nclass Lib\n  LIST = [1]\n  def self.s = LIST\nend\n",
       "# shareable_constant_value: literal\nclass Lib\n  LIST = [1]\n  def self.s = LIST\nend\n", "Lib.s.frozen?"],
    "the `rbs_inline` switch" =>
      ["# rbs_inline: enabled\nclass Lib\n  def self.s = 1\nend\n",
       "# rbs_inline: disabled\nclass Lib\n  def self.s = 1\nend\n", "Lib.s"]
  }.each do |label, (before, after, read)|
    it "re-checks the reader of a def after #{label}, and answers as a full run" do
      Dir.mktmpdir do |dir|
        user, _baseline, recheck, = edit(dir, before, after, [read])

        expect(recheck.affected).to include(user)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end
  end

  it "keeps the reader when a comment below the magic comments changes" do
    Dir.mktmpdir do |dir|
      head = "# frozen_string_literal: true\n# encoding: utf-8\n\n"
      sep = "class Lib\n  def self.sep\n    \"\\xFF\"\n  end\nend\n"
      user, _baseline, recheck, = edit(dir, "#{head}# one\n#{sep}", "#{head}# two\n#{sep}", ["Lib.sep.valid_encoding?"])

      expect(recheck.changed.to_a).to eq([File.join(dir, "lib.rb")])
      expect(recheck.reused).to include(user)
      expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
    end
  end

  [0, 2].each do |workers|
    it "keeps the reader when a comment changes above a `coding` comment below line 2 (workers: #{workers})" do
      skip "fork is unavailable on this platform" if workers.positive? && !Process.respond_to?(:fork)
      Dir.mktmpdir do |dir|
        head = "# frozen_string_literal: true\n"
        body = "class Lib\n  def self.sep\n    \"\\xFF\"\n  end\nend\n"
        tail = "# coding: utf-8\n"
        user, _baseline, recheck, = edit(dir, "#{head}# one\n#{body}#{tail}", "#{head}# two\n#{body}#{tail}",
                                         ["Lib.sep.valid_encoding?"], workers: workers)

        expect(recheck.changed.to_a).to eq([File.join(dir, "lib.rb")])
        expect(recheck.reused).to include(user)
        expect(sorted(recheck.diagnostics)).to eq(sorted(full_run(dir)))
      end
    end
  end

  describe "the comparables the edit moves" do
    def state(session, dir)
      lib = File.join(dir, "lib.rb")
      { fingerprints: session.instance_variable_get(:@symbol_fingerprints).fetch(lib),
        signature: session.instance_variable_get(:@seed_bundles).fetch(lib).fetch(:declaration_signature) }
    end

    it "moves every def fingerprint of the file and its declaration signature" do
      Dir.mktmpdir do |dir|
        source = "class Lib\n  def self.sep = 1\n  def each = 2\nend\n"
        write_lib(dir, "# encoding: utf-8\n#{source}")
        write_reader(dir, "Lib.sep")
        session = session_for(dir)
        guarded_baseline(session)
        before = state(session, dir)
        pairs = nil
        allow(Rigor::Analysis::Incremental).to receive(:changed_symbol_pairs).and_wrap_original do |original, *args|
          pairs = original.call(*args)
        end

        write_lib(dir, "# encoding: binary\n#{source}")
        guarded_recheck(session)
        after = state(session, dir)

        expect(before.fetch(:fingerprints).keys).to contain_exactly("Lib.sep", "Lib#each")
        expect(pairs).to contain_exactly([File.join(dir, "lib.rb"), "Lib.sep"], [File.join(dir, "lib.rb"), "Lib#each"])
        expect(after.fetch(:fingerprints).values).to all(satisfy { |digest|
          !before.fetch(:fingerprints).value?(digest)
        })
        expect(after.fetch(:signature)).not_to eq(before.fetch(:signature))
      end
    end

    # The three places a def fingerprint is taken have to agree, or an unchanged def reads as a changed pair: the
    # runner over live nodes, the seed bundle's rows, and the recheck's scan of a changed file.
    it "takes one fingerprint for a def in the runner, in the seed bundle and in the recheck's scan" do
      Dir.mktmpdir do |dir|
        lib = File.join(dir, "lib.rb")
        write_lib(dir, "# encoding: binary\nclass Lib\n  def self.sep = 1\n  def each = 2\nend\n")
        index = Rigor::Inference::ScopeIndexer.discovered_project_index_for_paths([lib]).fetch(:def_index)
        context = index.fetch(:parse_contexts).fetch(lib)
        expected = {
          "Lib.sep" => Rigor::Inference::ScopeIndexer::ParseContext
                       .def_fingerprint(index.dig(:singleton_def_nodes, "Lib", :sep), context),
          "Lib#each" => Rigor::Inference::ScopeIndexer::ParseContext
                        .def_fingerprint(index.dig(:def_nodes, "Lib", :each), context)
        }
        runner = Rigor::Analysis::Runner.new(configuration: configuration(dir), cache_store: nil,
                                             environment: shared_environment)
        guarded_run(runner)
        session = session_for(dir)
        guarded_baseline(session)
        bundle = session.instance_variable_get(:@seed_bundles).fetch(lib)
        scan = Rigor::Inference::ScopeIndexer.scan_summary_for_paths([lib]).fetch(:def_index)

        expect(context).to eq(Rigor::Inference::ScopeIndexer::ParseContext.of(Prism.parse_file(lib)))
        expect(runner.symbol_fingerprints.fetch(lib)).to eq(expected)
        expect(session.send(:symbol_fingerprints_from_index, scan).fetch(lib)).to eq(expected)
        expect(bundle.dig(:singleton_def_nodes, "Lib", :sep)[2]).to eq(expected.fetch("Lib.sep"))
        expect(bundle.dig(:def_nodes, "Lib", :each)[2]).to eq(expected.fetch("Lib#each"))
      end
    end
  end
end
