# frozen_string_literal: true

require "fileutils"
require "open3"
require "tmpdir"

require "rigor/references/corpus"

# Issue #3566 (ADR-136 WD1) — which files the occurrence scan reads, and as what.
RSpec.describe Rigor::References::Corpus do
  let(:root) { Dir.mktmpdir("rigor-references-corpus") }

  after { FileUtils.rm_rf(root) }

  def write(rel, content = "x\n")
    path = File.join(root, rel)
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, content)
  end

  def git(*args)
    _out, err, status = Open3.capture3("git", "-C", root, *args)
    raise "git #{args.join(' ')} failed: #{err}" unless status.success?
  end

  def corpus = described_class.new(root)

  describe "#kind" do
    it "reads a file as Ruby by extension, by basename and by a ruby shebang" do
      kinds = {
        "lib/a.rb" => "", "tasks/b.rake" => "", "config.ru" => "", "x.gemspec" => "", "Rakefile" => "",
        "Gemfile" => "", ".irbrc" => "", "exe/report" => "#!/usr/bin/env ruby\n", "bin/tool" => "#!/usr/bin/ruby -w\n"
      }.to_h { |rel, bytes| [rel, corpus.kind(rel, bytes)] }

      expect(kinds.values).to all(eq(:ruby))
    end

    it "reads `.rbi`, a lowercase `rakefile` and every Ruby shebang spelling as Ruby" do
      shebangs = ["#! ruby\n", "#!ruby\n", "#!/usr/bin/env -S ruby -w\n", "#!/usr/bin/env ruby3.4\n",
                  "#!/usr/bin/env jruby\n", "#!/opt/bin/truffleruby\n"]
      kinds = [corpus.kind("rbi/a.rbi", ""), corpus.kind("rakefile", "")] +
              shebangs.map { |line| corpus.kind("bin/tool", line) }

      expect(kinds).to all(eq(:ruby))
      expect(corpus.kind("bin/tool", "#!/usr/bin/env rubyx\n")).to eq(:text)
      expect(corpus.kind("bin/tool", "#!/bin/sh\nruby \"x = foo\"\n")).to eq(:text)
    end

    # The shebang is tested on the first line alone, without copying or splitting the rest of the file (#4068 review).
    it "tests only the first line for a shebang, whatever its ending, bytes or encoding" do
      expect(corpus.kind("bin/bare", "#!/usr/bin/env ruby")).to eq(:ruby)
      expect(corpus.kind("bin/crlf", "#!/usr/bin/env ruby\r\nputs 1\r\n")).to eq(:ruby)
      expect(corpus.kind("bin/flags", "#!/usr/bin/env -S ruby -w\n")).to eq(:ruby)
      expect(corpus.kind("bin/long", "#!/usr/bin/env ruby#{' ' * 580}\n")).to eq(:ruby)
      expect(corpus.kind("bin/bom", "\xEF\xBB\xBF#!/usr/bin/env ruby\n")).to eq(:text)
      expect(corpus.kind("bin/second", "#!/bin/sh\n# ruby\n")).to eq(:text)
      expect(corpus.kind("bin/empty", "")).to eq(:text)
      expect(corpus.kind("bin/invalid", "#!/usr/bin/env ruby \xFF\n".dup.force_encoding(Encoding::UTF_8))).to eq(:ruby)
      expect(corpus.kind("notes/invalid", "plain \xFF text\n".dup.force_encoding(Encoding::UTF_8))).to eq(:text)
    end

    it "reads a Ruby file with a raw NUL byte as Ruby, not as binary: it loads" do
      expect([corpus.kind("lib/a.rb", "X = \"a\x00b\"\n"), corpus.kind("exe/t", "#!/usr/bin/env ruby\n\x00")])
        .to eq(%i[ruby ruby])
    end

    it "reads `.rbs` as RBS, templates as templates and Rigor's config files apart" do
      expect(%w[sig/a.rbs app/v.html.erb app/v.haml .rigor-effects.yml].map { |rel| corpus.kind(rel, "") })
        .to eq(%i[rbs template template rigor_config])
    end

    it "reads any other text file, a shell script included, as text" do
      kinds = %w[README.md config/app.ini script/install].map { |rel| corpus.kind(rel, "#!/bin/sh\n") }

      expect(kinds).to all(eq(:text))
    end

    it "answers nil for a binary file: a NUL byte in its first 8000 bytes" do
      expect([corpus.kind("a.png", "PNG\x00rest"), corpus.kind("a.txt", "#{'x' * 8000}\x00")]).to eq([nil, :text])
    end
  end

  describe "#paths with a path that is not valid UTF-8" do
    it "lists it as undecodable instead of failing the scan, on the walk and on the git listing alike" do
      write("lib/a.rb")
      bad = "lib/caf\xE9.rb".dup.force_encoding(Encoding::UTF_8)
      walked = corpus
      allow(walked).to receive_messages(git_paths: nil, walked_paths: ["lib/a.rb", bad])
      listed = corpus
      allow(listed).to receive(:git_paths).and_return(["lib/a.rb", bad])

      expect([walked, listed].map { |c| [c.paths, c.undecodable] })
        .to all(eq([%w[lib/a.rb], ["lib/caf\xE9.rb".b]]))
    end
  end

  describe "#paths outside a git work tree" do
    it "lists every regular file, dotfiles included, and leaves out the vendor trees" do
      %w[lib/a.rb .env Rakefile vendor/bundle/g.rb node_modules/m.js tmp/t.rb coverage/c.txt].each { |rel| write(rel) }

      expect(corpus.paths).to eq(%w[.env Rakefile lib/a.rb])
    end

    it "leaves out a symlink, which would read a file twice or one outside the root" do
      write("lib/a.rb")
      File.symlink(File.join(root, "lib/a.rb"), File.join(root, "lib/link.rb"))

      expect(corpus.paths).to eq(%w[lib/a.rb])
    end
  end

  describe "#paths inside a git work tree" do
    before do
      git("init", "-q")
      write(".gitignore", "/log/\n*.secret\n")
      write("lib/a.rb")
      write("log/development.log")
      write("keys.secret")
      write("untracked.rb")
      write(".git/info/exclude", "excluded_locally.txt\n")
      write("excluded_locally.txt")
      git("add", ".gitignore", "lib/a.rb")
    end

    it "lists tracked and untracked files and leaves out what git ignores" do
      expect(corpus.paths).to eq(%w[.gitignore lib/a.rb untracked.rb])
    end

    it "leaves out the checkout's submodules" do
      write(".gitmodules", "[submodule \"ext\"]\n  path = ext\n")
      write("ext/inner.rb")

      expect(corpus.paths).not_to include("ext/inner.rb")
    end

    it "walks the directory when the root is itself ignored by the work tree around it" do
      write("log/nested/inner.rb")

      expect(described_class.new(File.join(root, "log")).paths).to eq(%w[development.log nested/inner.rb])
    end
  end
end
