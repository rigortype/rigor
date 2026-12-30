# frozen_string_literal: true

require "spec_helper"
require "tmpdir"
require "fileutils"

# Issue #4318 — a class name keeps the encoding of its file, and text that joins an ISO-8859-1 `Dér` with a UTF-8
# `Thé` or `rét` raised `Encoding::CompatibilityError`, which lost every diagnostic of the file.
RSpec.describe "class names from files of different encodings" do
  let(:iso_source) do
    source = <<~RUBY
      # encoding: iso-8859-1
      class Dér
        def one(a) = a
        private def hid = 1
      end
      class Fac
        def make = Dér.new
      end
    RUBY
    source.encode(Encoding::ISO_8859_1)
  end

  let(:utf8_source) do
    <<~RUBY
      class Thé
      end
      class H
        def mk = Thé.new
      end
      class K
        def take(a) = a
        def rét
          [Fac.new.make]
        end
        def tet = Fac.new.make
      end
    RUBY
  end

  let(:signatures) do
    <<~RBS
      class H
        def mk: () -> Thé
      end
      class Thé
      end
      class K
        def take: (Thé a) -> void
        def rét: () -> Integer
        def tet: () -> Thé
      end
    RBS
  end

  def diagnostics_for(use)
    Dir.mktmpdir("mixed-encoding-") do |dir|
      Dir.chdir(dir) do
        FileUtils.mkdir_p(%w[lib sig])
        File.binwrite("lib/iso.rb", iso_source)
        File.write("lib/utf8.rb", utf8_source)
        File.binwrite("lib/use.rb", use)
        File.write("sig/utf8.rbs", signatures)
        configuration = Rigor::Configuration.new("paths" => ["lib"])
        runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil)
        guarded_run(runner, %w[lib]).diagnostics
      end
    end
  end

  def messages(use, path: "lib/use.rb")
    diagnostics_for(use).select { |d| d.path == path }.map { |d| "#{d.rule}: #{d.message}" }
  end

  {
    "call.undefined-method on a UTF-8 receiver" =>
      ["H.new.mk.zzé\n", "call.undefined-method: undefined method `zzé' for Thé"],
    "call.undefined-method on an ISO-8859-1 element" =>
      ["[Fac.new.make].zzé\n", "call.undefined-method: undefined method `zzé' for [Dér]"],
    "call.wrong-arity" =>
      ["Fac.new.make.one\n", "call.wrong-arity: wrong number of arguments to `one' on Dér (given 0, expected 1)"],
    "call.argument-type-mismatch" =>
      ["K.new.take([Fac.new.make])\n",
       "call.argument-type-mismatch: argument type mismatch at parameter `a' of `take' on K: expected Thé, got [Dér]"],
    "call.possible-nil-receiver" =>
      ["x = Fac.new.make\nx = nil if rand > 0.5\nx.one(1)\n",
       "call.possible-nil-receiver: possible nil receiver: `one' is undefined on NilClass"],
    "call.raise-non-exception" =>
      ["raise [Fac.new.make]\n", "call.raise-non-exception: `raise' operand types as [Dér], which is not"],
    "def.method-visibility-mismatch" =>
      ["Fac.new.make.hid\n", "def.method-visibility-mismatch: private method `hid' called on Dér receiver"]
  }.each do |name, (use, expected)|
    it "reports #{name}" do
      expect(messages(use)).to include(a_string_starting_with(expected))
    end
  end

  # The method name keeps the call's encoding, so this message joins it with the other file's class.
  it "reports call.undefined-method for an ISO-8859-1 method name on a UTF-8 class" do
    use = "# encoding: iso-8859-1\nH.new.mk.zzé\n".encode(Encoding::ISO_8859_1)

    expect(messages(use)).to include("call.undefined-method: undefined method `zzé' for Thé")
  end

  # `K#tet` returns the ISO-8859-1 class where the UTF-8 one is declared, and `Acceptance` names both in its reason.
  it "analyses a return value of one encoding against a declared class of the other" do
    expect(messages("1\n", path: "lib/utf8.rb")).not_to be_empty
  end

  it "reports def.return-type-mismatch over a UTF-8 method name and an ISO-8859-1 class" do
    expect(messages("1\n", path: "lib/utf8.rb"))
      .to include("def.return-type-mismatch: return-type mismatch on `rét': declared Integer, inferred [Dér]")
  end
end
