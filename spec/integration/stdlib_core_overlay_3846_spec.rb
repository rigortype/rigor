# frozen_string_literal: true

# Issue #3846 — `URI::Generic#to_str`, `IO#to_path` and `JSON::Ext::Generator::State#to_h` / `#to_hash` are defined by
# CRuby but omitted from the bundled RBS. Each reported `call.undefined-method` on correct code until
# `data/core_overlay/{uri,io,json}.rbs` declared them. The controls keep the silence honest: a misspelt name on the same
# receivers still reports, so the receivers did not quietly degrade to `Dynamic[top]`.

require "spec_helper"

RSpec.describe "stdlib core overlay: methods CRuby defines but the bundled RBS omits (#3846)", type: :runner do
  def error_rules(source)
    analyze(source).diagnostics.select(&:error?).map { |d| [d.line, d.qualified_rule] }
  end

  def dumped_types(source)
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source})).diagnostics.filter_map do |d|
      d.message.delete_prefix("dump_type: ") if d.message.start_with?("dump_type")
    end
  end

  it "does not report URI::Generic#to_str, and types it as String" do
    expect(error_rules(<<~RUBY)).to eq([])
      require "uri"
      u = URI("http://example.com/b")
      u.to_str
      URI.parse(URI("http://example.com/a")).to_str
    RUBY
    expect(dumped_types(<<~RUBY)).to eq(["String"])
      require "uri"
      dump_type(URI("http://example.com/b").to_str)
    RUBY
  end

  it "does not report IO#to_path, and types it as String?" do
    expect(error_rules(<<~RUBY)).to eq([])
      IO.pipe.first.to_path
      File.open("/dev/null").to_path
    RUBY
    expect(dumped_types(<<~RUBY)).to eq(["String?"])
      dump_type(IO.pipe.first.to_path)
    RUBY
  end

  it "does not report JSON::State#to_h or #to_hash, and types them as Hash[Symbol, untyped]" do
    expect(error_rules(<<~RUBY)).to eq([])
      require "json"
      s = JSON::State.new
      s.to_h
      s.to_hash
    RUBY
    expect(dumped_types(<<~RUBY)).to eq(["Hash[Symbol, Dynamic[top]]"])
      require "json"
      dump_type(JSON::State.new.to_h)
    RUBY
  end

  it "still reports a misspelt method on the same receivers" do
    expect(error_rules(<<~RUBY)).to eq(
      require "uri"
      require "json"
      URI("http://example.com/b").to_strr
      IO.pipe.first.to_pathh
      JSON::State.new.to_hh
    RUBY
      [[3, "call.undefined-method"], [4, "call.undefined-method"], [5, "call.undefined-method"]]
    )
  end
end
