# frozen_string_literal: true

require "json"
require "stringio"
require "rigor/language_server"

RSpec.describe Rigor::LanguageServer::FrameReader do
  def frame(payload)
    body = JSON.generate(payload)
    "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
  end

  # What the reader yields for `bytes`, and the lines it logs.
  def read_all(bytes)
    logged = []
    yielded = []
    described_class.new(StringIO.new(bytes), log: ->(line) { logged << line }).read { |message| yielded << message }
    [yielded, logged]
  end

  let(:first) { { jsonrpc: "2.0", id: 1, method: "initialize" } }
  let(:second) { { jsonrpc: "2.0", id: 2, method: "shutdown" } }

  it "yields each framed message in order" do
    yielded, logged = read_all(frame(first) + frame(second))

    expect(yielded).to eq([first, second])
    expect(logged).to be_empty
  end

  it "yields a ParseError for a header without Content-Length, logs it, and resynchronises at the next frame" do
    yielded, logged = read_all("Bogus: 1\r\n\r\n{}#{frame(first)}")

    expect(yielded.size).to eq(2)
    expect(yielded.first).to be_a(described_class::Malformed)
    expect(yielded.first.code).to eq(Rigor::LanguageServer::Server::ERROR_PARSE_ERROR)
    expect(yielded.last).to eq(first)
    expect(logged).to contain_exactly(a_string_including("no Content-Length"))
  end

  it "yields a ParseError for a body that is not JSON and reads the frame after it" do
    yielded, logged = read_all("Content-Length: 4\r\n\r\n{NOT#{frame(first)}")

    expect(yielded.first).to be_a(described_class::Malformed)
    expect(yielded.last).to eq(first)
    expect(logged).to contain_exactly(a_string_including("not JSON"))
  end

  it "stops at a body cut short by end of input, after the messages before it and a log line" do
    yielded, logged = read_all("#{frame(first)}Content-Length: 100\r\n\r\n{\"a\":1")

    expect(yielded).to eq([first])
    expect(logged).to contain_exactly("input ended inside a 100-byte body after 6 bytes")
  end

  it "stops at a header block cut short by end of input, after a log line" do
    yielded, logged = read_all("#{frame(first)}Content-Len")

    expect(yielded).to eq([first])
    expect(logged).to contain_exactly("input ended inside a header block after 11 bytes")
  end
end
