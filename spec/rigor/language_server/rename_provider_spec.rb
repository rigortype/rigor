# frozen_string_literal: true

require "rigor/language_server"
require "rigor/configuration"

# Issue #3565 (#2730 R1) — `textDocument/prepareRename` and `textDocument/rename` for locals.
RSpec.describe Rigor::LanguageServer::RenameProvider do
  let(:buffer_table) { Rigor::LanguageServer::BufferTable.new }
  let(:configuration) { Rigor::Configuration.new("paths" => []) }
  # A strict double: local rename reads the target Ruby version and nothing else.
  let(:project_context) { instance_double(Rigor::LanguageServer::ProjectContext, configuration: configuration) }
  let(:provider) { described_class.new(buffer_table: buffer_table, project_context: project_context) }
  let(:uri) { "file:///tmp/rename.rb" }

  def open(text, version: 1)
    buffer_table.open(uri: uri, bytes: text, version: version)
  end

  def range(line, from, to) = { start: { line: line, character: from }, end: { line: line, character: to } }

  describe "#prepare" do
    it "answers the name's range and the name as the placeholder" do
      open("value = 1\nputs value\n")

      expect(provider.prepare(uri: uri, line: 1, character: 6)).to eq(range: range(1, 5, 10), placeholder: "value")
    end

    it "answers null where nothing can be renamed" do
      open("X = 1\n")

      expect(provider.prepare(uri: uri, line: 0, character: 0)).to be_nil
      expect(provider.prepare(uri: uri, line: 9, character: 0)).to be_nil
    end

    it "refuses with RequestFailed: the first reason and its line in the message, every reason in data" do
      open("x = 1\n\nbinding.irb\n")

      expect(provider.prepare(uri: uri, line: 0, character: 0)).to eq(
        error: {
          code: -32_803,
          message: "Cannot rename: the scope of `x` can read or write a local by name " \
                   "(`binding`, `eval`, `local_variable_get`, …) (line 3) [local.reflective]",
          data: [{ code: "local.reflective", sites: [range(2, 0, 7)] }]
        }
      )
    end

    it "answers a method name with the refusal that method rename is not available yet" do
      open("puts 1\n")

      expect(provider.prepare(uri: uri, line: 0, character: 1)[:error]).to include(
        code: -32_803, message: "Cannot rename: method rename is not available yet (line 1) [target.method]"
      )
    end

    it "refuses a document that is not open" do
      expect(provider.prepare(uri: uri, line: 0, character: 0).dig(:error, :data))
        .to eq([{ code: "local.buffer-unsynced", sites: [] }])
    end

    it "refuses a client that does not apply versioned document changes" do
      open("x = 1\n")

      expect(provider.prepare(uri: uri, line: 0, character: 0, versioned_edits: false).dig(:error, :data))
        .to eq([{ code: "client.cannot-apply", sites: [] }])
      expect(provider.rename(uri: uri, line: 0, character: 0, new_name: "y", versioned_edits: false)
        .dig(:error, :data)).to eq([{ code: "client.cannot-apply", sites: [] }])
    end
  end

  describe "#rename" do
    it "answers one TextDocumentEdit at the buffer's version" do
      open("x = 1\nputs x\n", version: 7)

      expect(provider.rename(uri: uri, line: 0, character: 0, new_name: "total")).to eq(
        documentChanges: [{
          textDocument: { uri: uri, version: 7 },
          edits: [{ range: range(0, 0, 1), newText: "total" }, { range: range(1, 5, 6), newText: "total" }]
        }]
      )
    end

    # `あ😀` is 7 bytes and 3 UTF-16 code units; `名前` is 6 bytes and 2 units.
    it "reads and writes positions in UTF-16 code units on a multibyte line" do
      open(%(名前 = "あ😀"; t = 名前\n))

      expect(provider.rename(uri: uri, line: 0, character: 16, new_name: "ラベル")[:documentChanges][0][:edits])
        .to eq([{ range: range(0, 0, 2), newText: "ラベル" }, { range: range(0, 16, 18), newText: "ラベル" }])
    end

    it "sends the new text as UTF-8" do
      open("x = 1\n")
      text = provider.rename(uri: uri, line: 0, character: 0, new_name: "名")[:documentChanges][0][:edits][0][:newText]

      expect(text.encoding).to eq(Encoding::UTF_8)
    end

    it "inserts a shorthand's value as an empty-range edit" do
      open("x = 1\nf(x:)\n")

      expect(provider.rename(uri: uri, line: 0, character: 0, new_name: "y")[:documentChanges][0][:edits].last)
        .to eq(range: range(1, 4, 4), newText: " y")
    end

    it "keeps CRLF line ends out of the columns" do
      open("x = 1\r\nputs x\r\n")

      expect(provider.rename(uri: uri, line: 1, character: 5, new_name: "y")[:documentChanges][0][:edits])
        .to eq([{ range: range(0, 0, 1), newText: "y" }, { range: range(1, 5, 6), newText: "y" }])
    end

    it "recomputes the refusal, with the sites of a new-name reason as ranges" do
      open("a = 1\nb = 2\n")

      expect(provider.rename(uri: uri, line: 0, character: 0, new_name: "b")[:error]).to include(
        code: -32_803, data: [{ code: "local.new-name-taken", sites: [range(1, 0, 1)] }]
      )
    end

    it "answers null where nothing can be renamed, and an empty edit for the same name" do
      open("X = 1\nx = 2\n", version: 3)

      expect(provider.rename(uri: uri, line: 0, character: 0, new_name: "y")).to be_nil
      expect(provider.rename(uri: uri, line: 1, character: 0, new_name: "x"))
        .to eq(documentChanges: [{ textDocument: { uri: uri, version: 3 }, edits: [] }])
    end
  end
end
