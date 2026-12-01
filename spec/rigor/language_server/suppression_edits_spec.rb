# frozen_string_literal: true

require "prism"
require "rigor/language_server"

# Issue #2728 — the text the suppression code actions insert, and where they decline. Each edit is applied with the
# server's own UTF-16 splice (`IncrementalSync`) and read back with the suppression engine's own comment parser, so
# "honoured" here is what `rigor check` reads. The full check round trip is in `code_action_provider_spec.rb`.
RSpec.describe Rigor::LanguageServer::SuppressionEdits do
  let(:rule) { "call.undefined-method" }

  def apply(text, edit) = Rigor::LanguageServer::IncrementalSync.apply(text, edit.merge(text: edit[:newText]))

  # [line suppressions by 1-based line, file suppressions] as the engine reads `text`.
  def suppressions(text)
    Rigor::Analysis::CheckRules::Suppression.parse_suppression_comments(Prism.parse(text).comments)
  end

  def line_suppressed?(text, line, rule) = suppressions(text).first.fetch(line + 1, Set.new).include?(rule)
  def file_suppressed?(text, rule) = suppressions(text).last.include?(rule)

  def line_edit(text, line, rule = self.rule) = described_class.new(text).line_edit(line: line, rule: rule)
  def file_edit(text, rule = self.rule) = described_class.new(text).file_edit(rule: rule)

  describe "#line_edit" do
    it "appends ` # rigor:disable <rule>` to a line with no comment" do
      text = "x = 1.foo\ny = 2\n"
      edited = apply(text, line_edit(text, 0))

      expect(edited).to eq("x = 1.foo  # rigor:disable call.undefined-method\ny = 2\n")
      expect(line_suppressed?(edited, 0, rule)).to be(true)
    end

    it "adds no second space after trailing whitespace" do
      expect(apply("x.foo \n", line_edit("x.foo \n", 0))).to eq("x.foo # rigor:disable call.undefined-method\n")
    end

    it "keeps a CRLF line ending after the marker" do
      text = "x.foo\r\ny\r\n"
      edited = apply(text, line_edit(text, 0))

      expect(edited).to eq("x.foo  # rigor:disable call.undefined-method\r\ny\r\n")
      expect(line_suppressed?(edited, 0, rule)).to be(true)
    end

    it "appends to a last line with no trailing newline" do
      expect(apply("y\nx.foo", line_edit("y\nx.foo", 1))).to eq("y\nx.foo  # rigor:disable call.undefined-method")
    end

    it "counts the insertion column in UTF-16 code units past multibyte text" do
      text = "x = \"é😀\".foo\n"
      edit = line_edit(text, 0)

      # x, space, =, space, ", é (1 unit), 😀 (a surrogate pair: 2 units), ", ., f, o, o.
      expect(edit.dig(:range, :start)).to eq(line: 0, character: 13)
      expect(apply(text, edit)).to eq("x = \"é😀\".foo  # rigor:disable call.undefined-method\n")
    end

    # Review of #3499 — the edit is on the buffer the client sent, so a BOM in it is the client's U+FEFF, one unit.
    # VS Code strips the BOM from its text and never sends one.
    it "counts a BOM the client's buffer holds as one unit on line 0" do
      text = "\uFEFFx = \"é\".foo\n"
      edit = line_edit(text, 0)

      # Byte 15 (BOM 3, `x = "é".foo` 12) is unit 12 (U+FEFF 1, then 11).
      expect(edit.dig(:range, :start)).to eq(line: 0, character: 12)
      expect(apply(text, edit)).to eq("\uFEFFx = \"é\".foo  # rigor:disable call.undefined-method\n")
    end

    it "adds the rule to the line's existing marker instead of a second marker, space-separated" do
      text = "x.foo # rigor:disable call.wrong-arity\n"
      edited = apply(text, line_edit(text, 0))

      expect(edited).to eq("x.foo # rigor:disable call.wrong-arity call.undefined-method\n")
      expect(line_suppressed?(edited, 0, rule)).to be(true)
      expect(line_suppressed?(edited, 0, "call.wrong-arity")).to be(true)
    end

    it "adds the rule after the last token of a comma-separated list, before a trailing remark" do
      text = "x.foo # rigor:disable call.wrong-arity, flow.dead-assignment # legacy API\n"
      edited = apply(text, line_edit(text, 0))

      expect(edited)
        .to eq("x.foo # rigor:disable call.wrong-arity, flow.dead-assignment, call.undefined-method # legacy API\n")
      expect(line_suppressed?(edited, 0, rule)).to be(true)
    end

    it "extends a whole-line marker on the diagnostic's line (a `suppression.*` row points at its comment)" do
      text = "# rigor:disable call.undefined-metod\n"
      edited = apply(text, line_edit(text, 0, "suppression.unknown-rule"))

      expect(edited).to eq("# rigor:disable call.undefined-metod suppression.unknown-rule\n")
      expect(line_suppressed?(edited, 0, "suppression.unknown-rule")).to be(true)
    end

    it "declines a rule the line's marker already lists" do
      expect(line_edit("x.foo # rigor:disable call.wrong-arity, call.undefined-method\n", 0)).to be_nil
    end

    it "spells a plugin's qualified id as given, which the plugin filter honours" do
      text = "validates :x\n"
      edited = apply(text, line_edit(text, 0, "plugin.rails.unknown-column"))

      expect(edited).to eq("validates :x  # rigor:disable plugin.rails.unknown-column\n")
      expect(line_suppressed?(edited, 0, "plugin.rails.unknown-column")).to be(true)
    end

    # A trailing comment is one comment to the end of the line, and a marker is honoured only as the first thing in a
    # comment: `foo # note # rigor:disable r` suppresses nothing. Putting the marker before the note would move the
    # note out of first place, which other readers of the line care about (`#:` rbs-inline annotations, which Rigor
    # itself reads, `# rubocop:` directives). So the line action is not offered there; the file action is.
    it "declines a line that already ends in a comment that is not a Rigor line marker" do
      ["x.foo # note\n", "attr_reader :x #: Integer\n", "x.foo # rigor:disable-file flow\n",
       "x.foo # rigor:disable-next-line call\n"].each do |text|
        expect(line_edit(text, 0)).to be_nil, text
        expect(file_edit(text)).not_to be_nil, text
      end
      expect(line_suppressed?("x.foo # note # rigor:disable #{rule}\n", 0, rule)).to be(false)
    end

    it "declines a line inside a heredoc body, but not the heredoc's opening line" do
      text = "y = <<~A\n  body\nA\n"

      expect(line_edit(text, 1)).to be_nil
      expect(line_edit(text, 2)).to be_nil
      expect(apply(text, line_edit(text, 0))).to eq("y = <<~A  # rigor:disable call.undefined-method\n  body\nA\n")
    end

    it "declines a line that ends inside a multi-line string, regexp or %w literal" do
      ["z = \"a\nb\"\n", "z = /a\nb/\n", "z = %w[a\nb]\n", "z = %i[a\nb]\n", "z = :\"a\nb\"\n",
       "z = 'a\nb'.foo\n"].each do |text|
        expect(line_edit(text, 0)).to be_nil, text
      end
      # The literal's last line ends outside it.
      expect(line_edit("z = 'a\nb'.foo\n", 1)).not_to be_nil
    end

    it "declines a `\\`-continued line, a `=begin` block and anything from `__END__` on" do
      expect(line_edit("foo \\\n  bar\n", 0)).to be_nil
      expect(line_edit("=begin\nx.foo\n=end\n", 1)).to be_nil
      expect(line_edit("x\n__END__\nfoo\n", 1)).to be_nil
      expect(line_edit("x\n__END__\nfoo\n", 2)).to be_nil
      # At the end of a buffer with no trailing newline the line-end test passes, so these two need their own guards:
      # `__END__  # …` is no longer `__END__`, and text after `=end` is inside the block comment.
      expect(line_edit("x\n__END__\nfoo", 2)).to be_nil
      expect(line_edit("x\n__END__", 1)).to be_nil
      expect(line_edit("=begin\nx\n=end", 2)).to be_nil
    end

    it "accepts a line ending inside an open argument list" do
      text = "foo(a,\n  b)\n"
      edited = apply(text, line_edit(text, 0))

      expect(edited).to eq("foo(a,  # rigor:disable call.undefined-method\n  b)\n")
      expect(Prism.parse(edited).errors).to be_empty
    end

    it "declines an empty line" do
      expect(line_edit("x\n\ny\n", 1)).to be_nil
    end

    it "declines everything on a buffer with a syntax error" do
      expect(line_edit("def broken\n", 0)).to be_nil
      expect(file_edit("def broken\n")).to be_nil
    end
  end

  describe "#file_edit" do
    # Review of #3499 — a client that keeps a BOM holds it as U+FEFF first; the marker goes after it, at (0, 1), so the
    # BOM stays first and the header behind it is still skipped.
    it "inserts the marker after a BOM the client's buffer holds, behind its shebang and magic comments" do
      text = "\uFEFF#!/usr/bin/env ruby\n# frozen_string_literal: true\nx.foo\n"
      edit = file_edit(text)
      edited = apply(text, edit)

      expect(edit.dig(:range, :start)).to eq(line: 2, character: 0)
      expect(edited)
        .to eq("\uFEFF#!/usr/bin/env ruby\n# frozen_string_literal: true\n# rigor:disable-file #{rule}\nx.foo\n")
      expect(file_suppressed?(edited, rule)).to be(true)
    end

    it "inserts the marker at (0, 1) after a BOM when the file opens with code" do
      text = "\uFEFFx.foo\n"
      edit = file_edit(text)
      edited = apply(text, edit)

      expect(edit.dig(:range, :start)).to eq(line: 0, character: 1)
      expect(edited).to eq("\uFEFF# rigor:disable-file #{rule}\nx.foo\n")
      expect(file_suppressed?(edited, rule)).to be(true)
    end

    it "inserts `# rigor:disable-file <rule>` as the first line when the file opens with code" do
      text = "x.foo\n"
      edited = apply(text, file_edit(text))

      expect(edited).to eq("# rigor:disable-file call.undefined-method\nx.foo\n")
      expect(file_suppressed?(edited, rule)).to be(true)
    end

    it "inserts after the shebang and the magic comments, keeping the encoding comment where Ruby reads it" do
      text = "#!/usr/bin/env ruby\n# -*- coding: utf-8 -*-\n# frozen_string_literal: true\n# typed: true\n\n# Doc.\nx\n"
      edited = apply(text, file_edit(text))

      expect(edited).to eq("#!/usr/bin/env ruby\n# -*- coding: utf-8 -*-\n# frozen_string_literal: true\n" \
                           "# typed: true\n# rigor:disable-file call.undefined-method\n\n# Doc.\nx\n")
      magic = Prism.parse(edited).magic_comments.to_h { |m| [m.key, m.value] }
      expect(magic).to include("coding" => "utf-8", "frozen_string_literal" => "true")
    end

    it "stops the header at a code line, even one whose trailing comment reads as a magic comment" do
      text = "x = 1 # frozen_string_literal: true\ny\n"
      expect(apply(text, file_edit(text))).to eq("# rigor:disable-file call.undefined-method\n#{text}")
    end

    it "adds a file marker beside a line marker, which is not a file marker to extend" do
      text = "x = 1 # rigor:disable call.wrong-arity\n1.foo\n"
      edit = file_edit(text)

      expect(edit).to eq(range: { start: { line: 0, character: 0 }, end: { line: 0, character: 0 } },
                         newText: "# rigor:disable-file call.undefined-method\n")
    end

    it "uses the file's CRLF line ending" do
      text = "# frozen_string_literal: true\r\nx\r\n"
      expect(apply(text, file_edit(text)))
        .to eq("# frozen_string_literal: true\r\n# rigor:disable-file call.undefined-method\r\nx\r\n")
    end

    it "puts the marker on a new last line when the header is the whole file and has no trailing newline" do
      text = "# frozen_string_literal: true"
      edited = apply(text, file_edit(text))

      expect(edited).to eq("# frozen_string_literal: true\n# rigor:disable-file call.undefined-method")
      expect(file_suppressed?(edited, rule)).to be(true)
    end

    it "extends an existing `# rigor:disable-file` marker wherever it is, and never duplicates a rule" do
      text = "x\n# rigor:disable-file flow.dead-assignment\n"
      edited = apply(text, file_edit(text))

      expect(edited).to eq("x\n# rigor:disable-file flow.dead-assignment call.undefined-method\n")
      expect(file_edit(edited)).to be_nil
    end
  end
end
