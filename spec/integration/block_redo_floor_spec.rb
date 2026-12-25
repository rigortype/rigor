# frozen_string_literal: true

# Issue #4139 — a `redo` in a block or lambda body runs the body again without yielding, and no block pass follows
# that edge. Each comment gives what Ruby 4.0 prints.
require "spec_helper"

RSpec.describe "a `redo` in a block body floors what the body writes (#4139)", type: :runner do
  def diagnostics(source)
    analyze("require \"rigor/testing\"\ninclude Rigor::Testing\n#{source}")
      .diagnostics.map { |d| [d.qualified_rule, d.message] }
  end

  def folds(source)
    diagnostics(source).map(&:first).grep(/\Aflow\./)
  end

  def mismatches(source)
    diagnostics(source).map(&:last).grep(/\Aassert_type /)
  end

  {
    "`each`" => ["[1].each do", ""],
    "`times`" => ["1.times do", ""],
    "a `lambda` block" => ["f = lambda do", "f.call\n"],
    "a `->` lambda" => ["f = -> do", "f.call\n"]
  }.each do |shape, (opener, call)|
    it "reports nothing on a test of what #{shape} wrote before its `redo`" do
      # Ruby prints "five".
      source = <<~RUBY
        x = 0
        #{opener}
          if x == 0
            x = 5
            redo
          end
        end
        #{call}puts "five" if x == 5
      RUBY
      expect(folds(source)).to eq([])
    end
  end

  it "reports nothing inside a `define_singleton_method` body that redoes" do
    # Ruby prints "five".
    source = <<~RUBY
      def m
        w = 0
        define_singleton_method(:q) do
          if w == 0
            w = 5
            redo
          end
        end
        q
        puts "five" if w == 5
      end
      m
    RUBY
    expect(folds(source)).to eq([])
  end

  it "floors the captured local at the entry of every pass and after the call" do
    # Ruby prints "again" and then "five".
    source = <<~RUBY
      x = 0
      [1].each do
        assert_type("Dynamic[top]", x)
        puts "again" if x == 5
        if x == 0
          x = 5
          redo
        end
        assert_type("Dynamic[top]", x)
      end
      assert_type("Dynamic[top]", x)
      puts "five" if x == 5
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "reads untyped after a `map` whose value the block's `redo` reaches" do
    # Ruby prints "five".
    source = <<~RUBY
      w = 0
      [1].map do
        if w == 0
          w = 5
          redo
        end
        w
      end
      assert_type("Dynamic[top]", w)
      puts "five" if w == 5
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "floors a lambda literal's captured local at the body's entry" do
    # Ruby prints nothing here: the lambda is never called.
    source = <<~RUBY
      z = 0
      g = -> do
        assert_type("Dynamic[top]", z)
        if z == 0
          z = 5
          redo
        end
      end
    RUBY
    expect(mismatches(source)).to eq([])
  end

  it "floors a captured instance variable" do
    # Ruby prints "ri".
    source = <<~RUBY
      class R
        def redo_ivar
          @x = 0
          [1].each do
            if @x == 0
              @x = 5
              redo
            end
          end
          assert_type("Dynamic[top]", @x)
          puts "ri" if @x == 5
        end
      end
      R.new.redo_ivar
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "floors a captured global and class variable" do
    # Ruby prints "five".
    source = <<~RUBY
      class R
        def run
          $g = 0
          @@c = 0
          [1].each do
            assert_type("Dynamic[top]", $g)
            assert_type("Dynamic[top]", @@c)
            if $g == 0
              $g = 5
              @@c = 5
              redo
            end
          end
          assert_type("Dynamic[top]", $g)
          assert_type("Dynamic[top]", @@c)
          puts "five" if $g == 5 && @@c == 5
        end
      end
      R.new.run
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "floors a captured local the body only mutates in place" do
    # Ruby prints "three".
    source = <<~RUBY
      seen = []
      [1].each do
        seen << 1
        redo if seen.size < 3
      end
      assert_type("Dynamic[top]", seen)
      puts "three" if seen.size == 3
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "floors the block a value position types, so a `next` arm a later run takes joins the value" do
    # Ruby prints "first".
    source = <<~RUBY
      y = 0
      r = 1.then do
        next :first if y == 1
        if y == 0
          y = 1
          redo
        end
        :second
      end
      assert_type(":first | :second", r)
      puts "first" if r == :first
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "forgets the match data, last line and last status the body may have replaced" do
    # Ruby prints "b".
    source = <<~'RUBY'
      def f(s, io)
        return unless s =~ /(a)/
        return unless io.gets
        system("true")
        n = 0
        [1].each do
          assert_type("String?", $1)
          assert_type("Dynamic[top]", $_)
          assert_type("Dynamic[top]", $?)
          if n == 0
            n = 1
            "b" =~ /(b)/
            redo
          end
          puts $1
        end
      end
      require "stringio"
      f("a", StringIO.new("l\n"))
    RUBY
    expect(mismatches(source)).to eq([])
  end

  it "floors an instance variable, class variable and global the body only changes in place" do
    # Ruby prints "three".
    source = <<~RUBY
      class R
        def run
          @a = []
          @@b = []
          $c = []
          [1].each do
            @a << 1
            @@b << 1
            $c << 1
            redo if $c.size < 3
          end
          assert_type("Dynamic[top]", @a)
          assert_type("Dynamic[top]", @@b)
          assert_type("Dynamic[top]", $c)
          puts "three" if @a.size == 3 && @@b.size == 3 && $c.size == 3
        end
      end
      R.new.run
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "forgets the last line a `redo` body could read again" do
    # Ruby prints "l".
    source = <<~RUBY
      require "stringio"
      def f(io)
        return unless io.gets
        n = 0
        [1].each do
          assert_type("Dynamic[top]", $_)
          redo if (n += 1) < 2
        end
        puts $_
      end
      f(StringIO.new("l\n"))
    RUBY
    expect(mismatches(source)).to eq([])
  end

  {
    "after a `when` arm, past the call" => <<~'RUBY',
      def f(line)
        case line
        when /\A(\w+)=(\w+)\z/
          tries = 0
          2.times { tries += 1; redo if tries == 1 }
          key = $1
          [key.to_sym, $2.upcase]
        end
      end
      p f("a=b")
    RUBY
    "inside the block" => <<~'RUBY',
      def f(s)
        return unless s =~ /(a)/
        n = 0
        [1].each do
          puts $1.upcase
          redo if (n += 1) < 2
        end
      end
      f("a")
    RUBY
    "after a `tap`" => <<~'RUBY',
      def f(s)
        return unless s =~ /(a)/
        n = 0
        s.tap { redo if (n += 1) < 2 }
        puts $1.upcase
      end
      f("a")
    RUBY
    "in a method declared to return `String`" => <<~'RUBY'
      class C
        #: (String) -> String
        def f(s)
          return "" unless s =~ /(a)/
          n = 0
          [1].each { redo if (n += 1) < 2 }
          $1
        end
      end
      puts C.new.f("a")
    RUBY
  }.each do |place, source|
    it "keeps the caller's match data #{place} when the body runs no match" do
      # Ruby runs each program without error.
      expect(diagnostics(source)).to eq([])
    end
  end

  it "forgets the match data when only a later run of the body reaches the match" do
    # Ruby prints "gone" and "gone after": the third run reads what the second run's failed match left.
    source = <<~RUBY
      def f(s)
        return unless s =~ /(a)/
        n = 0
        s.tap do
          assert_type("String?", $1)
          puts "gone" if $1.nil?
          n += 1
          redo if n == 1
          "b".start_with?(/(z)/)
          redo if n == 2
        end
        assert_type("String?", $1)
        puts "gone after" if $1.nil?
      end
      f("a")
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "keeps the caller's instance variable when the block runs on another object, and reports the true fold" do
    # Ruby prints "never set".
    source = <<~RUBY
      class Other; end
      class R
        def run
          @x = 0
          n = 0
          Other.class_eval do
            @x = 1
            redo if (n += 1) < 2
          end
          assert_type("0", @x)
          puts "never set" if @x == 0
        end
      end
      R.new.run
    RUBY
    expect(diagnostics(source).map(&:first)).to eq(["flow.always-truthy-condition"])
  end

  it "keeps the caller's instance variable the foreign block only changes in place" do
    # Ruby prints 0.
    source = <<~RUBY
      class Other; end
      class R
        def run
          @a = []
          n = 0
          Other.class_eval do
            (@a ||= []) << 1
            @a << 1
            redo if (n += 1) < 2
          end
          assert_type("[]", @a)
          puts @a.size
        end
      end
      R.new.run
    RUBY
    expect(mismatches(source)).to eq([])
  end

  it "keeps the names the block introduces" do
    # Ruby prints 1, nil, 2 and 2.
    source = <<~RUBY
      n = 0
      [1].each do |e; t|
        assert_type("1", e)
        assert_type("nil", t)
        t = 2
        u = 2
        assert_type("2", u)
        p e, t if false
        if n == 0
          n = 1
          redo
        end
        e = 3
        t = 4
      end
    RUBY
    expect(mismatches(source)).to eq([])
  end

  it "keeps a block without a `redo` as it was (control)" do
    # Ruby prints nothing: `x` is 5 after the call.
    source = <<~RUBY
      x = 0
      [1].each { x = 5 if x == 0 }
      assert_type("0 | 5", x)
      puts "zero" if x == 0
    RUBY
    expect(diagnostics(source)).to eq([])
  end

  it "floors nothing for a `redo` that targets a `while` nested in the block (control)" do
    # Ruby prints nothing.
    source = <<~RUBY
      x = 0
      i = 0
      [1].each do
        i = 0
        while i < 1
          i += 1
          redo if i == 0
        end
        x = 5
      end
      assert_type("0 | 5", x)
    RUBY
    expect(mismatches(source)).to eq([])
  end

  it "still folds a name the redoing block leaves alone (control)" do
    # Ruby prints nothing.
    source = <<~RUBY
      x = 0
      z = 0
      [1].each do
        if x == 0
          x = 5
          redo
        end
      end
      puts "never" if z == 3
    RUBY
    expect(folds(source)).to eq(["flow.always-truthy-condition"])
  end
end
