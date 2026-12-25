# frozen_string_literal: true

# Issue #4362 — a block passed to `super` and a lambda parameter's default may write a captured variable. Each comment
# gives what Ruby 4.0 prints.
require "spec_helper"

RSpec.describe "a `super` block and a parameter default floor what they write (#4362)", type: :runner do
  def diagnostics(source)
    analyze("require \"rigor/testing\"\ninclude Rigor::Testing\n#{source}")
      .diagnostics.map { |d| [d.qualified_rule, d.message] }
  end

  def folds(source)
    diagnostics(source).map(&:first).grep(/\Aflow\./)
  end

  def in_method(body)
    <<~RUBY
      class Base0
        def go(*) = yield
      end

      class Sub0 < Base0
        def go
      #{body.gsub(/^/, '    ')}  end
      end
      Sub0.new.go
    RUBY
  end

  {
    "`super` with no parentheses" => "super { x = 5 }",
    "`super` with arguments" => "super(1) { x = 5 }",
    "`super` with empty arguments" => "super() do x = 5 end",
    "a `super` in an operand" => "[super { x = 5 }]",
    "a `super` as a receiver" => "super { x = 5 }.to_s",
    "a block nested in a `super` block" => "super { [1].each { x = 5 } }",
    "a `super` nested in a block" => "[1].each { super { x = 5 } }",
    "a `super` block that breaks" => "super { x = 5; break }"
  }.each do |shape, call|
    it "reports nothing on a test of what #{shape} wrote" do
      # Ruby prints "five".
      expect(folds(in_method("x = 0\n#{call}\nputs \"five\" if x == 5\n"))).to eq([])
    end
  end

  it "floors an instance variable, global and local changed in place, and reads the instance variable's writes" do
    # Ruby prints "written".
    source = in_method(<<~RUBY)
      @i = 0
      @@c = 0
      $g = 0
      a = []
      super { @i = 5; @@c = 5; $g = 5; a << 1 }
      assert_type("0 | 5", @i)
      assert_type("Dynamic[top]", @@c)
      assert_type("Dynamic[top]", $g)
      puts "written" if @i == 5 && @@c == 5 && $g == 5 && a.size == 1
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "floors an index slot the block stores" do
    # Ruby prints "gone".
    source = in_method(<<~RUBY)
      h = { a: [nil, 1].sample }
      return unless h[:a]
      super { h[:a] = nil }
      puts "gone" if h[:a].nil?
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "keeps a name the block does not write (control)" do
    # Ruby prints nothing.
    source = in_method("x = 0\nz = 0\nsuper { x = 5 }\nputs \"never\" if z == 3\nputs x\n")
    expect(folds(source)).to eq(["flow.always-truthy-condition"])
  end

  it "floors in full what a `super` block with a `redo` changes in place" do
    # Ruby prints "three".
    source = in_method(<<~RUBY)
      n = 0
      seen = []
      super { seen << 1; n += 1; redo if n < 3 }
      assert_type("Dynamic[top]", seen)
      puts "three" if n == 3 && seen.size == 3
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  {
    "an optional parameter's default" => "f = ->(a = (x = 5)) { a }",
    "a keyword parameter's default" => "f = ->(a: (x = 5)) { a }",
    "the default of a lambda with no body" => "f = ->(a = (x = 5)) {}",
    "the default of a lambda in an operand" => "f = [->(a = (x = 5)) { a }].first"
  }.each do |shape, literal|
    it "reports nothing on a test of what was written by #{shape}" do
      # Ruby prints "five".
      source = <<~RUBY
        x = 0
        #{literal}
        f.call
        puts "five" if x == 5
      RUBY
      expect(folds(source)).to eq([])
    end
  end

  it "enters the lambda body with what its parameter default wrote" do
    # Ruby prints "five".
    source = <<~RUBY
      x = 0
      f = ->(a = (x = 5)) do
        assert_type("Dynamic[top]", x)
        puts "five" if x == 5
      end
      f.call
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "floors a local a parameter default changes in place" do
    # Ruby prints "one".
    source = <<~RUBY
      s = []
      f = ->(a = (s << 1)) {}
      f.call
      puts "one" if s.size == 1
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "keeps a name no parameter default writes (control)" do
    # Ruby prints nothing.
    source = <<~RUBY
      x = 0
      z = 0
      f = ->(a = (x = 1)) { a }
      f.call
      puts "never" if z == 3
    RUBY
    expect(folds(source)).to eq(["flow.always-truthy-condition"])
  end
end
