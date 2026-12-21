# frozen_string_literal: true

require "spec_helper"
require "prism"
require "rigor/inference/scope_indexer"

# ADR-134 slice F3, issue #3537 — `ScopeIndexer::ParseContext.of` is one digest of what a file's magic comments make
# of the code below them. The digest is opaque, so each row is a pair of sources and says whether the two contexts
# differ. A row whose edit changes what Prism parses carries that as its control: the two parses disagree about the
# literal the row names, so a context that stayed equal would call two different files the same.
RSpec.describe Rigor::Inference::ScopeIndexer::ParseContext do
  def context(source) = described_class.of(Prism.parse(source.b))

  def first_string(source)
    found = nil
    visit = lambda do |node|
      found ||= node if node.is_a?(Prism::StringNode)
      node.compact_child_nodes.each(&visit)
    end
    visit.call(Prism.parse(source.b).value)
    found
  end

  def literal_encoding(source) = first_string(source).unescaped.encoding

  def literal_frozen?(source) = first_string(source).frozen?

  def shareable?(source) = Prism.parse(source.b).value.statements.body.grep(Prism::ShareableConstantNode).any?

  bom = "\xEF\xBB\xBF".b
  literal = "X = \"\\xFF\"\n"

  describe ".of" do
    {
      "the issue's edit, `# encoding:`" => ["# encoding: utf-8\n#{literal}", "# encoding: binary\n#{literal}"],
      "the Emacs spelling" => ["# -*- coding: utf-8 -*-\n#{literal}", "# -*- coding: binary -*-\n#{literal}"],
      "the Vim spelling, which Prism lists under no magic comment" =>
        ["# vim: set fileencoding=utf-8 :\n#{literal}", "# vim: set fileencoding=binary :\n#{literal}"],
      "an upper-case key" => ["# ENCODING: UTF-8\n#{literal}", "# ENCODING: BINARY\n#{literal}"],
      "a comment on line 2 under a shebang" =>
        ["#!/usr/bin/env ruby\n# coding: utf-8\n#{literal}", "#!/usr/bin/env ruby\n# coding: binary\n#{literal}"],
      "a comment that moves from line 3 to the line under the shebang" =>
        ["#!/usr/bin/env ruby\n\n# coding: binary\n#{literal}", "#!/usr/bin/env ruby\n# coding: binary\n\n#{literal}"],
      "the Vim spelling behind a byte-order mark, where the parse's encoding stays UTF-8" =>
        ["#{bom}# vim: set fileencoding=utf-8 :\n#{literal}", "#{bom}# vim: set fileencoding=binary :\n#{literal}"],
      # Behind the mark, the same comment text honoured in one source and not in the other.
      "behind a byte-order mark, a Vim comment that moves from line 2 to line 1" =>
        ["#{bom}\n# vim: set fileencoding=binary :\n#{literal}",
         "#{bom}# vim: set fileencoding=binary :\n\n#{literal}"],
      "behind a byte-order mark, a Vim comment behind code, then behind spaces of the same width" =>
        ["#{bom}x = 1 # vim: set fileencoding=binary :\n#{literal}",
         "#{bom}      # vim: set fileencoding=binary :\n#{literal}"],
      "behind a byte-order mark, a `coding` inside other words that moves from line 2 to line 1" =>
        ["#{bom}\n# foo coding: binary bar\n#{literal}", "#{bom}# foo coding: binary bar\n\n#{literal}"]
    }.each do |label, (before, after)|
      it "moves when the literals' encoding does: #{label}" do
        expect(literal_encoding(before)).not_to eq(literal_encoding(after))
        expect(context(before)).not_to eq(context(after))
      end
    end

    # Prism 2.2.0 reports the comment's encoding behind the mark too (its CHANGELOG: `Result#encoding` "now
    # return[s] binary for a binary source that contains UTF-8 characters"), so from there the row is a second
    # witness rather than the only one; it stays for the 1.x line and 2.0-2.1.
    it "reads the line-1 comment for the byte-order-mark row, since Prism before 2.2 reports one encoding for both" do
      before = "\xEF\xBB\xBF# vim: set fileencoding=utf-8 :\nX = 1\n"
      after = "\xEF\xBB\xBF# vim: set fileencoding=binary :\nX = 1\n"

      if Gem::Version.new(Prism::VERSION) < Gem::Version.new("2.2")
        expect(Prism.parse(before.b).encoding).to eq(Prism.parse(after.b).encoding)
      else
        expect(Prism.parse(before.b).encoding).not_to eq(Prism.parse(after.b).encoding)
      end
      expect(Prism.parse(after.b).magic_comments).to be_empty
    end

    {
      "the value" => ["# frozen_string_literal: true\nX = \"a\"\n", "# frozen_string_literal: false\nX = \"a\"\n"],
      "the comment added" => ["#\nX = \"a\"\n", "# frozen_string_literal: true\nX = \"a\"\n"],
      "the dashed, upper-case spelling" => ["# Frozen-String-Literal: true\nX = \"a\"\n",
                                            "# Frozen-String-Literal: false\nX = \"a\"\n"],
      "a token ahead of the comment commented out, at one length" =>
        ["foo;\n# frozen_string_literal: true\nX = \"a\"\n", "#foo;\n# frozen_string_literal: true\nX = \"a\"\n"]
    }.each do |label, (before, after)|
      it "moves when `frozen_string_literal` freezes other literals: #{label}" do
        expect(literal_frozen?(before)).not_to eq(literal_frozen?(after))
        expect(context(before)).not_to eq(context(after))
      end
    end

    {
      "the value" => ["# shareable_constant_value: none\nX = [1]\n", "# shareable_constant_value: literal\nX = [1]\n"],
      "the comment alone on its line, then behind code at the same offset" =>
        ["  # shareable_constant_value: literal\nX = [1]\n", "1 # shareable_constant_value: literal\nX = [1]\n"]
    }.each do |label, (before, after)|
      it "moves when `shareable_constant_value` wraps other constant writes: #{label}" do
        expect(shareable?(before)).not_to eq(shareable?(after))
        expect(context(before)).not_to eq(context(after))
      end
    end

    it "moves when a `shareable_constant_value` comment below the first line changes which writes it covers" do
      before = "X = [1]\n# shareable_constant_value: literal\nY = [2]\n"
      after = "Y = [2]\n# shareable_constant_value: literal\nX = [1]\n"
      wrapped = ->(source) { Prism.parse(source).value.statements.body.grep(Prism::ShareableConstantNode).map { |n| n.write.name } }

      expect(wrapped.call(before)).to eq([:Y])
      expect(wrapped.call(after)).to eq([:X])
      expect(context(before)).not_to eq(context(after))
    end

    it "moves when the `rbs_inline` switch does, on the first line or below it" do
      expect(context("# rbs_inline: enabled\nX = 1\n")).not_to eq(context("# rbs_inline: disabled\nX = 1\n"))
      expect(context("X = 1\n# rbs_inline: enabled\n")).not_to eq(context("X = 1\n# rbs_inline: disabled\n"))
      expect(context("X = 1\n# rbs_inline: enabled\n")).not_to eq(context("X = 1\n#\n"))
    end

    it "is the same for two parses that differ below the last listed magic comment and below line 2" do
      head = "# frozen_string_literal: true\n\n"

      expect(context("#{head}# one\ndef m = 1\n")).to eq(context("#{head}# two\ndef m = 2\n"))
      expect(context("X = 1\n\n# typed: true\n")).to eq(context("X = 1\n\n# typed: false\n"))
      expect(context("X = 1\n\n# warn_indent: true\n")).to eq(context("X = 1\n\n# warn_indent: false\n"))
      expect(context("def m = 1\n")).to eq(context("def m = 2\n"))
      # A comment on line 1 that is no magic comment: read only behind a byte-order mark.
      expect(context("# one\nX = 1\n")).to eq(context("# two\nX = 1\n"))
      # Behind the mark only the two lines an encoding comment is honoured on are read.
      expect(context("\xEF\xBB\xBF#\n#\n# one\nX = 1\n")).to eq(context("\xEF\xBB\xBF#\n#\n# two\nX = 1\n"))
      expect(context("\xEF\xBB\xBF#\n# one\nX = 1\n")).not_to eq(context("\xEF\xBB\xBF#\n# two\nX = 1\n"))
    end

    # An encoding comment is honoured on the first two lines only; further down it is prose, and the parse's
    # encoding already tells an honoured one's value apart.
    it "counts an `encoding` or `coding` comment toward the prefix on lines 1 and 2 only" do
      head = "# frozen_string_literal: true\n"

      expect(context("#{head}# one\nX = 1\n# coding: utf-8\n")).to eq(context("#{head}# two\nX = 2\n# coding: utf-8\n"))
      expect(context("#{head}X = 1\n#   encoding: utf-8\n")).to eq(context("#{head}X = 2\n#   encoding: utf-8\n"))
      expect(%w[encoding coding].map { |key| [described_class.listed?(key, 2), described_class.listed?(key, 3)] })
        .to eq([[true, false], [true, false]])
      expect(described_class.listed?("frozen_string_literal", 3)).to be(true)
      # The other keys keep the whole prefix: an edit above a `shareable_constant_value` comment moves the context.
      expect(context("X = 1\n# shareable_constant_value: literal\n"))
        .not_to eq(context("X = 2\n# shareable_constant_value: literal\n"))
    end

    it "lists a key in any case, with `-` for `_`, and no other" do
      listed = %w[encoding Coding FROZEN-STRING-LITERAL shareable_constant_value rbs_inline]
      unlisted = %w[warn_indent typed vim steep]

      expect(listed.select { |key| described_class.listed?(key, 1) }).to eq(listed)
      expect(unlisted.select { |key| described_class.listed?(key, 1) }).to eq([])
    end
  end

  describe ".def_fingerprint" do
    def def_node(source) = Prism.parse(source).value.statements.body.first

    it "differs for one slice under two contexts, and for two slices under one" do
      node = def_node("def m = 1")

      expect(described_class.def_fingerprint(node,
                                             "a")).to eq(described_class.def_fingerprint(def_node("def m = 1"), "a"))
      expect(described_class.def_fingerprint(node, "a")).not_to eq(described_class.def_fingerprint(node, "b"))
      expect(described_class.def_fingerprint(node,
                                             "a")).not_to eq(described_class.def_fingerprint(def_node("def m = 2"),
                                                                                             "a"))
      expect(described_class.def_fingerprint(node, nil)).not_to eq(described_class.def_fingerprint(node, "a"))
    end
  end
end
