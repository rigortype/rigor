# frozen_string_literal: true

require "json"
require "stringio"
require "rigor/mcp"

RSpec.describe Rigor::MCP::Loop do
  def make_loop(input_lines, server, err: StringIO.new)
    input  = StringIO.new(input_lines.join)
    output = StringIO.new
    loop_instance = described_class.new(input: input, output: output, server: server, err: err)
    [loop_instance, output]
  end

  def responses(output_io)
    output_io.string.lines.map { |l| JSON.parse(l) }
  end

  let(:server) do
    Class.new do
      def handle(request)
        id = request["id"]
        return nil unless id

        { "jsonrpc" => "2.0", "id" => id, "result" => { "echo" => request["method"] } }
      end
    end.new
  end

  describe "#run" do
    it "dispatches a well-formed request and writes the response" do
      req = JSON.generate({ "jsonrpc" => "2.0", "id" => 1, "method" => "ping" })
      instance, output = make_loop(["#{req}\n"], server)
      instance.run

      result = responses(output)
      expect(result.size).to eq(1)
      expect(result.first.dig("result", "echo")).to eq("ping")
    end

    it "dispatches multiple requests in order" do
      reqs = [1, 2, 3].map { |i| "#{JSON.generate({ 'jsonrpc' => '2.0', 'id' => i, 'method' => "m#{i}" })}\n" }
      instance, output = make_loop(reqs, server)
      instance.run

      ids = responses(output).map { |r| r["id"] }
      expect(ids).to eq([1, 2, 3])
    end

    it "skips blank lines without writing a response" do
      req = JSON.generate({ "jsonrpc" => "2.0", "id" => 1, "method" => "ping" })
      instance, output = make_loop(["\n", "\n", "#{req}\n"], server)
      instance.run

      expect(responses(output).size).to eq(1)
    end

    it "writes a parse-error response for malformed JSON" do
      instance, output = make_loop(["not-json\n"], server)
      instance.run

      result = responses(output)
      expect(result.size).to eq(1)
      expect(result.first.dig("error", "code")).to eq(-32_700)
      expect(result.first["id"]).to be_nil
    end

    it "continues processing after a parse error" do
      req = JSON.generate({ "jsonrpc" => "2.0", "id" => 7, "method" => "ping" })
      instance, output = make_loop(["bad-json\n", "#{req}\n"], server)
      instance.run

      results = responses(output)
      expect(results.size).to eq(2)
      expect(results.last.dig("result", "echo")).to eq("ping")
    end

    it "does not write a response for a notification (server returns nil)" do
      notif = JSON.generate({ "jsonrpc" => "2.0", "method" => "notifications/initialized" })
      instance, output = make_loop(["#{notif}\n"], server)
      instance.run

      expect(output.string).to be_empty
    end

    # #3411 — the real server, so a non-object line reaches `Server#handle`; only ping runs, no tool.
    it "answers a non-object line with -32600 and goes on serving" do
      ping = JSON.generate({ "jsonrpc" => "2.0", "id" => 2, "method" => "ping" })
      batch = JSON.generate([{ "jsonrpc" => "2.0", "id" => 1, "method" => "ping" }])
      lines = ["#{batch}\n", "7\n", "null\n", "#{ping}\n"]
      instance, output = make_loop(lines, Rigor::MCP::Server.new(err: StringIO.new))
      instance.run

      results = responses(output)
      expect(results.map { |r| r.dig("error", "code") }).to eq([-32_600, -32_600, -32_600, nil])
      expect(results.last).to eq("jsonrpc" => "2.0", "id" => 2, "result" => {})
    end

    # #3426 — the real server. Each line is one of the three inputs that used to end `rigor mcp`; the `ping` after it
    # must still be answered, and every output line must be valid UTF-8 JSON.
    def ping_line
      <<~JSON
        {"jsonrpc":"2.0","id":2,"method":"ping"}
      JSON
    end

    {
      "a non-finite id (1e400)" => [%({"jsonrpc":"2.0","id":1e400,"method":"ping"}), -32_600],
      "invalid JSON whose bytes are also invalid UTF-8" => ["{\xff}", -32_700],
      "a string id that is not valid UTF-8" => [%({"jsonrpc":"2.0","id":"\xff","method":"ping"}), -32_600]
    }.each do |label, (bad_line, code)|
      it "answers #{label} with #{code} and goes on serving" do
        instance, output = make_loop(["#{bad_line}\n", ping_line], Rigor::MCP::Server.new(err: StringIO.new))
        instance.run

        results = responses(output)
        expect(results.size).to eq(2)
        expect(results.first.dig("error", "code")).to eq(code)
        expect(results.first["id"]).to be_nil
        expect(results.last).to eq("jsonrpc" => "2.0", "id" => 2, "result" => {})
      end
    end

    it "scrubs the parser's message for invalid JSON whose bytes are invalid UTF-8, so it encodes" do
      instance, output = make_loop(["{\xff}\n"], Rigor::MCP::Server.new(err: StringIO.new))
      instance.run

      message = responses(output).first.dig("error", "message")
      expect(message).to start_with("Parse error: ")
      expect(message.encoding).to eq(Encoding::UTF_8)
      expect(message).to be_valid_encoding
    end

    # #3435 — a stub server, so the failure comes from `handle` or from the write, not from the real dispatch.
    describe "a failure while answering one request" do
      let(:stub) do
        Class.new do
          def handle(request)
            raise "server exploded" if request["method"] == "boom"
            return nil unless request["id"]

            result = request["method"] == "nan" ? { "x" => Float::NAN } : {}
            { "jsonrpc" => "2.0", "id" => request["id"], "result" => result }
          end
        end.new
      end

      it "answers a request whose handle raises with -32603 and its id, then goes on" do
        boom = JSON.generate({ "jsonrpc" => "2.0", "id" => 1, "method" => "boom" })
        err = StringIO.new
        instance, output = make_loop(["#{boom}\n", ping_line], stub, err: err)
        instance.run

        results = responses(output)
        expect(results.first).to include("id" => 1, "error" => { "code" => -32_603, "message" => "Internal error" })
        expect(results.last).to eq("jsonrpc" => "2.0", "id" => 2, "result" => {})
        expect(err.string).to include("rigor mcp: RuntimeError: server exploded")
      end

      it "writes nothing for a notification whose handle raises, and logs it" do
        boom = JSON.generate({ "jsonrpc" => "2.0", "method" => "boom" })
        err = StringIO.new
        instance, output = make_loop(["#{boom}\n"], stub, err: err)
        instance.run

        expect(output.string).to be_empty
        expect(err.string).to include("server exploded")
      end

      it "answers a refused response for an id that is not valid JSON-RPC with -32603 and a null id" do
        bad_id = <<~JSON
          {"jsonrpc":"2.0","id":1e400,"method":"nan"}
        JSON
        instance, output = make_loop([bad_id, ping_line], stub, err: StringIO.new)
        instance.run

        results = responses(output)
        expect(results.first).to include("id" => nil, "error" => { "code" => -32_603, "message" => "Internal error" })
        expect(results.last).to eq("jsonrpc" => "2.0", "id" => 2, "result" => {})
      end

      it "answers a response JSON refuses to encode with -32603 for the same id, then goes on" do
        nan = JSON.generate({ "jsonrpc" => "2.0", "id" => 3, "method" => "nan" })
        err = StringIO.new
        instance, output = make_loop(["#{nan}\n", ping_line], stub, err: err)
        instance.run

        results = responses(output)
        expect(results.first).to include("id" => 3, "error" => { "code" => -32_603, "message" => "Internal error" })
        expect(results.last).to eq("jsonrpc" => "2.0", "id" => 2, "result" => {})
        expect(err.string).to include("JSON::GeneratorError")
      end
    end

    # #3426 — a non-string, non-number id (JSON-RPC 2.0 § 4) cannot be echoed as a valid id, so it is refused with a
    # null id; the server goes on reading.
    it "answers a boolean id with -32600 and a null id, then goes on serving" do
      instance, output = make_loop(["{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"ping\"}\n", ping_line],
                                   Rigor::MCP::Server.new(err: StringIO.new))
      instance.run

      results = responses(output)
      expect(results.first).to include("id" => nil, "error" => { "code" => -32_600, "message" => anything })
      expect(results.last).to eq("jsonrpc" => "2.0", "id" => 2, "result" => {})
    end

    it "processes no messages when input is empty" do
      instance, output = make_loop([], server)
      instance.run

      expect(output.string).to be_empty
    end
  end
end
