# frozen_string_literal: true

require "spec_helper"

# ADR-140's walk only withholds a block parameter the selection bound; it never chooses one (#2823). In each program
# the walk leaves one overload, or takes the first proven one, that Ruby does not: it must answer nothing, and no
# correct program may be reported.
RSpec.describe "the block probe binds nothing where the walk and the selection disagree", type: :runner do
  def errors(rbs, source) = analyze(source, sig: { "k.rbs" => rbs }).diagnostics.select(&:error?).map(&:message)

  let(:board) do
    <<~RBS
      class Point
      end
      class Board
        def corners: () -> Array[Integer]
        def options: () -> Hash[Symbol, Integer]
        def at: ([Integer, Integer]) { (Integer) -> void } -> void | (Point) { (String) -> void } -> void
        def ta: (Point) { (String) -> void } -> void | ([Integer, Integer]) { (Integer) -> void } -> void
        def with: ({ id: Integer }) { (Integer) -> void } -> void | (Point) { (String) -> void } -> void
        def cb: ([Integer, Integer]) { (Integer) -> void } -> void | (^() -> void) { (String) -> void } -> void
      end
    RBS
  end

  # A prior drops the tuple or record arm and the one left is only undecided.
  it "does not bind an undecided arm left after a prior drops a tuple or record arm" do
    source = <<~RUBY
      board = Board.new
      board.at(board.corners) { |cell| puts cell.even? }
      board.ta(board.corners) { |cell| puts cell.even? }
      board.with(board.options) { |id| puts id.even? }
      board.cb(board.corners) { |cell| puts cell.even? }
      board.at(JSON.parse("[3, 5]")) { |cell| puts cell.even? }
      board.with(JSON.parse('{"id": 7}', symbolize_names: true)) { |id| puts id.even? }
    RUBY

    expect(errors(board, "require \"json\"\n#{source}")).to eq([])
  end

  # A class row refutes one arm, and the one left is only undecided: the signature leaves out a `String` id.
  it "does not bind the only arm left over after another is refuted" do
    rbs = <<~RBS
      class Record
        def name: () -> String
      end
      class Query
      end
      class Store
        def find: (Integer id) { (Record) -> void } -> void | (Query query) { (Array[Record]) -> void } -> void
      end
    RBS
    source = <<~RUBY
      class Record
        attr_reader :name
      end
      class Query
      end
      class Store
        def find(key) = key.is_a?(Query) ? yield([Record.new]) : yield(Record.new)
      end
      Store.new.find(ENV.fetch("ID", "7")) { |record| puts record.name }
    RUBY

    expect(errors(rbs, source)).to eq([])
  end

  # A method defined on one object is in no class the walk can read.
  it "does not bind past a method the source defines on one object" do
    rbs = <<~RBS
      class Pk
        def conv: (_ToInt) { (Integer) -> void } -> void | (untyped) { (String) -> void } -> void
      end
    RBS
    source = <<~RUBY
      count = String.new("7")
      def count.to_int = 7
      Pk.new.conv(count) { |v| puts v.even? }
      label = String.new("four")
      label.define_singleton_method(:to_int) { 4 }
      Pk.new.conv(label) { |v| puts v.even? }
    RUBY

    expect(errors(rbs, source)).to eq([])
  end

  # The walk stops at the first overload proven to take the argument; the selection tries the strict ones first.
  it "does not let the first proven overload beat a later strict one" do
    rbs = <<~RBS
      class Fmt
        def show: (_ToS) { (String) -> void } -> void | (Integer) { (Integer) -> void } -> void
        def any: (untyped) { (String) -> void } -> void | (Integer) { (Integer) -> void } -> void
      end
    RBS
    source = <<~RUBY
      Fmt.new.show(4) { |v| puts v.even? }
      Fmt.new.any(4) { |v| puts v.even? }
    RUBY

    expect(errors(rbs, source)).to eq([])
  end

  # Withholding a binding makes the parameter `Dynamic[top]`, so a nil test on it keeps both arms. A call with no
  # untyped argument is left to the selection, whose parameter is never nil here.
  it "keeps the selection's parameter for a typed argument, so a nil test narrows it" do
    rbs = <<~RBS
      class Fmt
        def show: (_ToS) { (String) -> void } -> void | (Integer) { (Integer) -> void } -> void
      end
    RBS
    source = <<~RUBY
      Fmt.new.show(4) do |n|
        kind = nil
        kind = "int" unless n.nil?
        puts kind.upcase
      end
      File.open(ENV["HOME"] && __FILE__) do |file|
        mode = nil
        mode = "open" unless file.nil?
        puts mode.upcase
      end
    RUBY

    expect(errors(rbs, source)).to eq([])
  end

  # The limit: with an untyped argument the parameter is untyped where the overloads disagree, so the same idiom
  # reports. Flip this when narrowing reads a nil test on an untyped value as proof.
  it "reports the idiom where an untyped argument leaves the parameter untyped" do
    rbs = <<~RBS
      class Fmt
        def show: (String) { (String) -> void } -> void | (Integer) { (Integer) -> void } -> void
      end
    RBS
    source = <<~RUBY
      Fmt.new.show(JSON.parse("4")) do |n|
        kind = nil
        kind = "int" unless n.nil?
        puts kind.upcase
      end
    RUBY

    reports = errors(rbs, "require \"json\"\n#{source}")

    expect(reports).to eq(["possible nil receiver: `upcase' is undefined on NilClass"])
  end
end
