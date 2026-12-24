# frozen_string_literal: true

# Issue #4209 — judging a `T?` parameter by `T` on a multi-overload method made `call.argument-type-mismatch` reach
# signatures rbs declares more narrowly than CRuby accepts. `data/core_overlay/{socket,tempfile,uri,
# uri_rfc3986_extract}.rbs` add the accepted shapes; each silent call here runs on CRuby 4.0.10, and each reported one
# raises `TypeError` there.

require "spec_helper"

RSpec.describe "core overlays for optional parameters CRuby accepts more widely (#4209)", type: :runner do
  def mismatches(source)
    analyze(source).diagnostics.select { |d| d.qualified_rule == "call.argument-type-mismatch" }.map(&:line)
  end

  # `URI::RFC3986_Parser#extract` is declared from rbs 4.3; below it the call reads untyped.
  rfc3986 = Gem::Version.new(RBS::VERSION) >= Gem::Version.new("4.3")

  cases = {
    "Addrinfo.foreach's family and host" => [
      [%(Addrinfo.foreach("127.0.0.1", 80, :INET) { }), %(Addrinfo.foreach(2130706433, 80, "INET") { })],
      [%(Addrinfo.foreach("127.0.0.1", 80, []) { }), %(Addrinfo.foreach([], 80) { })]
    ],
    "Addrinfo.getaddrinfo's family and host" => [
      [%(Addrinfo.getaddrinfo("127.0.0.1", 80, "INET")), %(Addrinfo.getaddrinfo(2130706433, 80))],
      [%(Addrinfo.getaddrinfo("127.0.0.1", 80, [])), %(Addrinfo.getaddrinfo([], 80))]
    ],
    "Socket.getaddrinfo's host" => [
      [%(Socket.getaddrinfo(2130706433, 80))],
      [%(Socket.getaddrinfo([], 80))]
    ],
    "Tempfile.create's tmpdir" => [
      [%(Tempfile.create("x", Pathname("/tmp")) { })],
      [%(Tempfile.create("x", 1))]
    ],
    "Tempfile.new's tmpdir" => [
      [%(Tempfile.new("x", Pathname("/tmp")))],
      [%(Tempfile.new("x", 1))]
    ],
    "URI.extract's schemes" => [
      [%(URI.extract("s", "http")), %(URI.extract("s", :http)), %(URI.extract("s", [:http]))],
      [%(URI.extract("s", 1))]
    ],
    "URI::RFC2396_Parser#extract's schemes" => [
      [%(URI::RFC2396_Parser.new.extract("s", "http"))],
      [%(URI::RFC2396_Parser.new.extract("s", 1))]
    ],
    "URI::RFC3986_Parser#extract's schemes" => [
      [%(URI::RFC3986_Parser.new.extract("s", "http"))],
      rfc3986 ? [%(URI::RFC3986_Parser.new.extract("s", 1))] : []
    ]
  }

  cases.each do |parameter, (accepted, refused)|
    it "accepts what CRuby accepts for #{parameter}, and reports what it refuses" do
      lines = ['require "socket"', 'require "tempfile"', 'require "pathname"', 'require "uri"', *accepted, *refused]
      expected = (1..refused.size).map { |i| lines.size - refused.size + i }

      expect(mismatches("#{lines.join("\n")}\n")).to eq(expected)
    end
  end

  it "keeps a method of each re-opened class typed" do
    dumped = analyze(<<~RUBY).diagnostics.filter_map { |d| d.message[/\Adump_type: (.*)/, 1] }
      require "rigor/testing"
      include Rigor::Testing
      require "socket"
      require "tempfile"
      dump_type(Addrinfo.tcp("x", 1))
      dump_type(Socket.gethostname)
      dump_type(Tempfile.create("x"))
    RUBY

    expect(dumped).to eq(%w[Addrinfo String File])
  end

  describe "the library gates" do
    def env(libraries)
      Rigor::Environment::RbsLoader.build_env_for(libraries: libraries, signature_paths: [])
    end

    it "declares none of the classes where no library that carries them is loaded" do
      %w[::Addrinfo ::Socket ::Tempfile ::Net::HTTP].each do |name|
        expect(env([]).class_decls).not_to have_key(RBS::TypeName.parse(name))
      end
    end

    # `net-http` is not a default library, so the run names it.
    it "accepts a String port for Net::HTTP.start where the project names net-http, and reports an Array" do
      source = %(require "net/http"\nNet::HTTP.start("h", "80", "p", "3128")\nNet::HTTP.start("h", [])\n)
      result = analyze(source, config: { "libraries" => ["net-http"] })

      expect(result.diagnostics.select { |d| d.qualified_rule == "call.argument-type-mismatch" }.map(&:line))
        .to eq([3])
    end

    it "loads the socket arms where only a library depending on socket is named" do
      definition = RBS::DefinitionBuilder.new(env: env(["resolv"])).build_singleton(RBS::TypeName.parse("::Addrinfo"))
      families = definition.methods[:foreach].method_types.map { |mt| mt.type.optional_positionals.first.type.to_s }

      expect(families.join(" | ")).to include("Symbol")
    end
  end
end
