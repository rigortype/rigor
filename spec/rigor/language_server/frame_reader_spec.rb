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

  it "reads a header name in any case, beside other headers" do
    body = JSON.generate(first)
    yielded, = read_all("content-length: #{body.bytesize}\r\n" \
                        "Content-Type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n#{body}")

    expect(yielded).to eq([first])
  end

  it "counts a multi-byte body in bytes" do
    message = { jsonrpc: "2.0", method: "note", params: { text: "日本語 é" } }
    yielded, = read_all(frame(message) + frame(first))

    expect(yielded).to eq([message, first])
  end

  it "puts its IO into binary mode" do
    read, write = IO.pipe
    described_class.new(read, log: ->(_) {})

    expect(read).to be_binmode
  ensure
    [read, write].each(&:close)
  end

  it "reads a header block whose lines end in a bare LF" do
    body = JSON.generate(first)
    yielded, logged = read_all("Content-Length: #{body.bytesize}\n\n#{body}#{frame(second)}")

    expect(yielded).to eq([first, second])
    expect(logged).to be_empty
  end

  it "does not read X-Content-Length as Content-Length" do
    body = JSON.generate(first)
    yielded, = read_all("X-Content-Length: 3\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}#{frame(second)}")

    expect(yielded).to eq([first, second])
  end

  it "resynchronises at the last Content-Length after a skipped body that holds the header's text" do
    yielded, = read_all("Bogus: 1\r\n\r\n{\"x\":\"Content-Length: 3\"}#{frame(first)}#{frame(second)}")

    expect(yielded.drop(1)).to eq([first, second])
  end

  it "reads a body whose Content-Length is far beyond what arrives in chunks, ending at end of input" do
    yielded, logged = read_all("Content-Length: 99999999999999999\r\n\r\n{}")

    expect(yielded).to be_empty
    expect(logged).to eq(["input ended inside a 99999999999999999-byte body after 2 bytes"])
  end

  it "does not read an X-Content-Length after the real header as Content-Length" do
    body = JSON.generate(first)
    yielded, = read_all("Content-Length: #{body.bytesize}\r\nX-Content-Length: 3\r\n\r\n#{body}#{frame(second)}")

    expect(yielded).to eq([first, second])
  end

  it "takes the last of two Content-Length headers" do
    body = JSON.generate(first)
    yielded, = read_all("Content-Length: 1\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body}#{frame(second)}")

    expect(yielded).to eq([first, second])
  end

  # Guard: the skipped body's own line is not a whole `Content-Length` line once it is cut at its last
  # `Content-Length:`, so it pins the repro, not a line of the reader alone.
  it "takes the header line after a skipped body that ends in a line break of its own" do
    yielded, = read_all("Bogus: 1\r\n\r\n{\"x\":\"Content-Length: 3\"}\r\n#{frame(first)}#{frame(second)}")

    expect(yielded.drop(1)).to eq([first, second])
  end

  it "skips blank lines before a header block" do
    yielded, logged = read_all("\r\n\r\n#{frame(first)}")

    expect(yielded).to eq([first])
    expect(logged).to be_empty
  end

  it "stops at end of input after header lines with no blank line, after a log line" do
    yielded, logged = read_all("Content-Length: 5\r\n")

    expect(yielded).to be_empty
    expect(logged).to eq(["input ended inside a header block after 19 bytes"])
  end

  it "reads a body in chunks no larger than CHUNK" do
    sizes = []
    io = Class.new(StringIO) do
      define_method(:read) do |length = nil, *rest|
        sizes << length
        super(length, *rest)
      end
    end.new("Content-Length: 200000\r\n\r\n\"#{'a' * 199_998}\"")
    yielded = []
    described_class.new(io, log: ->(_) {}).read { |message| yielded << message }

    expect(yielded).to eq(["a" * 199_998])
    expect(sizes.max).to be <= described_class::CHUNK
  end

  it "logs nothing at end of input after only blank lines" do
    yielded, logged = read_all("#{frame(first)}\r\n")

    expect(yielded).to eq([first])
    expect(logged).to be_empty
  end

  it "reads the header after the leftover bytes of a body shorter than its Content-Length" do
    body = JSON.generate(first)
    yielded, = read_all("Content-Length: #{body.bytesize - 1}\r\n\r\n#{body}#{frame(second)}")

    expect(yielded.last).to eq(second)
  end
end
