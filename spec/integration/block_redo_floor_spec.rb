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
    # Ruby prints "x".
    source = <<~RUBY
      def f
        $_ = "x"
        n = 0
        [1].each do
          assert_type("Dynamic[top]", $_)
          redo if (n += 1) < 2
        end
        assert_type("Dynamic[top]", $_)
        puts $_
      end
      f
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
    "inside the block" => <<~RUBY,
      def f(s)
        return unless s =~ /(a)/
        n = 0
        [1].each do
          k = $1
          puts k.upcase
          redo if (n += 1) < 2
        end
      end
      f("a")
    RUBY
    "after a `tap`" => <<~RUBY
      def f(s)
        return unless s =~ /(a)/
        n = 0
        s.tap { redo if (n += 1) < 2 }
        k = $1
        puts k.upcase
      end
      f("a")
    RUBY
  }.each do |place, source|
    it "keeps the caller's match data #{place} when the body runs no match" do
      # Ruby runs each program without error.
      expect(diagnostics(source)).to eq([])
    end
  end

  it "keeps the caller's match data a method declared to return `String` answers with" do
    # Ruby prints "a".
    source = <<~RUBY
      class C
        def f(s)
          return "" unless s =~ /(a)/
          n = 0
          [1].each { redo if (n += 1) < 2 }
          $1
        end
      end
      puts C.new.f("a")
    RUBY
    sig = { "c.rbs" => "class C\n  def f: (String) -> String\nend\n" }
    expect(analyze(source, sig: sig).diagnostics.map(&:message)).to eq([])
  end

  {
    "after a thread whose block matches" => ["AB", <<~'RUBY'
      def f(line)
        if line =~ /(\w+)/
          n = 0
          t = Thread.new do
            "zz" =~ /(q)/
            n += 1
            redo if n < 2
          end
          t.join
          k = $1
          puts k.upcase
        end
      end
      f("ab")
    RUBY
    ],
    "after a chained thread whose block matches" => ["AB", <<~'RUBY'
      def f(line)
        if line =~ /(\w+)/
          n = 0
          Thread.new { n += 1; redo if n < 2; "zz".sub(/(q)/, "") }.join
          k = $1
          puts k.upcase
        end
      end
      f("ab")
    RUBY
    ],
    "after a fiber whose block matches" => ["AB", <<~'RUBY'
      def f(line)
        if line =~ /(\w+)/
          n = 0
          f = Fiber.new { n += 1; redo if n < 2; "zz".sub(/(q)/, "") }
          f.resume
          k = $1
          puts k.upcase
        end
      end
      f("ab")
    RUBY
    ],
    "in a `define_method` body" => ["B twice", <<~RUBY
      class Matcher
        if "abc" =~ /(b)/
          n = 0
          define_method(:go) do
            k = $1
            puts k.upcase
            n += 1
            redo if n < 2
            "b".gsub(/z/, "")
          end
          new.go
        end
      end
    RUBY
    ],
    "in a `define_singleton_method` body" => ["A three times", <<~RUBY
      def f(s)
        if s =~ /(a)/
          n = 0
          define_singleton_method(:reader) do
            k = $1
            puts k.upcase
            n += 1
            redo if n < 3
            "b".sub(/(b)/, "")
          end
          public_send(:reader)
        end
      end
      f("a")
    RUBY
    ],
    "in a `tap` whose `start_with?` follows the last `redo`" => ["A, A and true", <<~RUBY
      def f(s)
        if s =~ /(a)/
          n = 0
          s.tap do |v|
            k = $1
            puts k.upcase
            n += 1
            redo if n < 2
            puts v.start_with?(/a/)
          end
        end
      end
      f("a")
    RUBY
    ],
    "in a `then` whose `!~` follows the last `redo`" => ["A, A and true", <<~RUBY
      def f(s)
        if s =~ /(a)/
          n = 0
          s.then do |v|
            k = $1
            puts k.upcase
            n += 1
            redo if n < 2
            puts(v !~ /z/)
          end
        end
      end
      f("a")
    RUBY
    ],
    "in a `tap` whose `any?` follows the last `redo`" => ["A, A and false", <<~RUBY
      def f(s, xs)
        if s =~ /(a)/
          n = 0
          s.tap do
            k = $1
            puts k.upcase
            n += 1
            redo if n < 2
            puts xs.any?(/a/)
          end
        end
      end
      f("a", ["b"])
    RUBY
    ],
    "past a `case` in an operand whose `when` is unknown" => ['[[2], "A"]', <<~RUBY
      def f(s, xs, k0)
        if s =~ /(a)/
          n = 0
          y = [xs.map { |x| n += 1; redo if n < 2; case x when k0 then 1 else 2 end }, (b = $1; b.upcase)]
          p y
        end
      end
      f("a", ["b"], "k")
    RUBY
    ],
    "past a `split` whose separator the body writes later" => ["A three times", <<~RUBY
      def f(s)
        if s =~ /(a)/
          n = 0
          sep = ","
          [1].each do
            k = $1
            puts k.upcase
            "a,b".split(sep)
            n += 1
            if n < 2
              sep = ";"
              redo
            end
            sep = /;/
          end
          k = $1
          puts k.upcase
        end
      end
      f("a")
    RUBY
    ]
  }.each do |place, (printed, source)|
    it "keeps the match data a floor cannot vouch for quiet #{place}" do
      expect(diagnostics(source)).to eq([]), "Ruby prints #{printed}"
    end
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
            @a << 1
            redo if (n += 1) < 2
          end
          assert_type("Array[Dynamic[top]]", @a)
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
