# frozen_string_literal: true

# Issue #4362 — no pass follows a block given to `super`, or a lambda parameter's default, so what either writes keeps
# its old type and takes a mark that withholds a report. Each comment gives what Ruby 4.0 does.
require "spec_helper"

RSpec.describe "a `super` block or a parameter default withholds reports on what it writes (#4362)", type: :runner do
  def reported(source)
    analyze(source).diagnostics.map(&:qualified_rule).grep(/\A(?:flow|call)\./) - ["flow.dead-assignment"]
  end

  # `go` is the parent's, which yields; `body` is the child's.
  def under_super(body)
    <<~RUBY
      class Base
        def go(*) = yield
      end
      class Sub < Base
        def go(a = 1)
      #{body.lines.map { |line| "    #{line}" }.join.chomp}
        end
      end
      Sub.new.go
    RUBY
  end

  def under_default(before:, write:, after:)
    <<~RUBY
      def m
        #{before}
        f = ->(a = (#{write})) { a }
        f.call
        #{after}
      end
      m
    RUBY
  end

  it "reports nothing on the issue's `super` program" do
    # Ruby prints "super".
    source = <<~RUBY
      class Base0
        def go = yield
      end

      class Sub0 < Base0
        def go
          x = 0
          super { x = 5 }
          puts "super" if x == 5
        end
      end
      Sub0.new.go
    RUBY
    expect(reported(source)).to eq([])
  end

  it "reports nothing on the issue's parameter default program" do
    # Ruby prints "default".
    source = <<~RUBY
      def default_param
        x = 0
        f = ->(a = (x = 5)) { a }
        f.call
        puts "default" if x == 5
      end
      default_param
    RUBY
    expect(reported(source)).to eq([])
  end

  {
    "`super { }`" => "super",
    "`super(a) { }`" => "super(a)"
  }.each do |form, call|
    it "reports no condition on a local, an instance variable or a local changed in place after #{form}" do
      # Ruby prints all three.
      source = under_super(<<~RUBY)
        x = 0
        @y = 0
        z = []
        #{call} { x = 5; @y = 5; z << 1 }
        puts "x" if x == 5
        puts "y" if @y == 5
        puts "z" unless z.empty?
      RUBY
      expect(reported(source)).to eq([])
    end
  end

  {
    "`call.undefined-method`" => ["x = nil", "x = \"s\"", "x.upcase"],
    "`call.argument-type-mismatch`" => ["x = nil", "x = \"s\"", "\"a\" + x"],
    "`call.possible-nil-receiver`" => ["x = [1].empty? ? \"s\" : nil", "x = \"t\"", "x.upcase"]
  }.each do |rule, (before, write, read)|
    it "reports no #{rule} after a `super` block" do
      # Ruby raises nothing.
      expect(reported(under_super("#{before}\nsuper { #{write} }\n#{read}"))).to eq([])
    end

    it "reports no #{rule} after a parameter default" do
      # Ruby raises nothing.
      expect(reported(under_default(before: before, write: write, after: read))).to eq([])
    end
  end

  {
    "a local" => "x",
    "an instance variable" => "@x"
  }.each do |kind, name|
    it "reports no call inside the lambda body on #{kind} its default wrote" do
      # Ruby raises nothing.
      source = <<~RUBY
        class Holder
          def m
            #{name} = nil
            f = ->(a = (#{name} = "s")) do
              #{name}.upcase
              a
            end
            f.call
          end
        end
        Holder.new.m
      RUBY
      expect(reported(source)).to eq([])
    end
  end

  it "reports no condition on an instance variable a default writes" do
    # Ruby prints nothing: the lambda is never called. The report held on master and is withheld.
    source = <<~RUBY
      class Kept
        def m
          @y = 0
          ->(a = (@y = 5)) { a }
          puts "y" if @y == 5
        end
      end
      Kept.new.m
    RUBY
    expect(reported(source)).to eq([])
  end

  it "reports no condition after a `super` block that is an operand" do
    # Ruby prints all three.
    source = under_super(<<~RUBY)
      x = 0
      y = 0
      z = 0
      r = [super { x = 5 }]
      super { y = 5 }.to_s
      p(super { z = 5 })
      puts "x" if x == 5
      puts "y" if y == 5
      puts "z" if z == 5
    RUBY
    expect(reported(source)).to eq([])
  end

  it "carries the mark out of a block around the `super` or the lambda" do
    # Ruby raises nothing.
    source = under_super(<<~RUBY)
      x = nil
      y = nil
      [1].each { super() { x = "s" } }
      [1].each { ->(a = (y = "s")) { a }.call }
      x.upcase
      y.upcase
    RUBY
    expect(reported(source)).to eq([])
  end

  it "reports no condition on a local a default changes in place" do
    # Ruby prints "one".
    source = <<~RUBY
      def m
        z = []
        f = ->(a = (z << 1)) { a }
        f.call
        puts "one" if z.size == 1
      end
      m
    RUBY
    expect(reported(source)).to eq([])
  end

  it "reports no condition on a size a `super` block changes in place" do
    # Ruby prints nothing: `z` holds one element.
    expect(reported(under_super("z = []\nsuper() { z << 1 }\nputs 1 if z.size == 0"))).to eq([])
  end

  it "keeps the reports on a name the block does not write" do
    # Ruby prints nothing and raises on `z.upcase`.
    source = under_super("x = 0\nz = nil\nsuper { x = 5 }\nputs 1 if z\nz.upcase")
    expect(reported(source)).to contain_exactly("flow.always-truthy-condition", "call.undefined-method")
  end

  it "keeps the reports on a name the default does not write" do
    # Ruby raises NoMethodError.
    expect(reported(under_default(before: "x = 0\n  z = nil", write: "x = 5", after: "z.upcase")))
      .to eq(["call.undefined-method"])
  end

  it "drops the mark at a write after the block" do
    # Ruby raises NoMethodError.
    source = under_super("x = 0\nsuper { x = 5 }\nx = nil\nx.upcase")
    expect(reported(source)).to eq(["call.undefined-method"])
  end

  it "replaces a slot's mark, which stops no call report, with the block's" do
    # Ruby raises nothing: `y` is "s".
    source = <<~RUBY
      def wr(h) = h[:k] = 1
      class Base1
        def go = yield
      end
      class Sub1 < Base1
        def go
          h = {}
          h[:k] ||= 0
          wr(h.itself)
          y = h[:k]
          super { y = "s" }
          y.upcase
        end
      end
      Sub1.new.go
    RUBY
    expect(reported(source)).to eq([])
  end

  it "keeps the block's mark where a join meets a slot's" do
    # Ruby raises nothing: `go(true)` keeps the block's "s".
    source = <<~RUBY
      def wr(h) = h[:k] = nil
      class Base2
        def go(_) = yield
      end
      class Sub2 < Base2
        def go(flag)
          x = nil
          super(flag) { x = "s" }
          h = {}
          h[:k] ||= "t"
          wr(h.itself)
          if flag
            p x
          else
            x = h[:k]
          end
          x.upcase
        end
      end
      Sub2.new.go(true)
    RUBY
    expect(reported(source)).to eq([])
  end

  it "keeps the block's mark where the slot's value is in the first arm" do
    # Ruby raises nothing: `go(false)` keeps the block's "s".
    source = <<~RUBY
      def wr(h) = h[:k] = nil
      class Base3
        def go(_) = yield
      end
      class Sub3 < Base3
        def go(flag)
          x = nil
          super(flag) { x = "s" }
          h = {}
          h[:k] ||= "t"
          wr(h.itself)
          if flag
            x = h[:k]
          else
            p x
          end
          x.upcase
        end
      end
      Sub3.new.go(false)
    RUBY
    expect(reported(source)).to eq([])
  end

  # The mark does not ask whether the write runs. Each of these reports held on master and is withheld.
  it "withholds a report that holds because the lambda is never called" do
    # Ruby raises NoMethodError.
    source = <<~RUBY
      def m
        x = nil
        ->(a = (x = "s")) { a }
        x.upcase
      end
      m
    RUBY
    expect(reported(source)).to eq([])
  end

  it "drops the type of what a `super` block rebinds, and changes none for a parameter default" do
    # Ruby has 5 past the `super` (#4478), and 0 past the lambda, which nothing calls.
    source = "require \"rigor/testing\"\ninclude Rigor::Testing\n" \
             "#{under_super("x = 0\nsuper { x = 5 }\nassert_type(\"Dynamic[top]\", x)\n" \
                            "y = 0\n->(a = (y = 5)) { a }\nassert_type(\"0\", y)")}"
    expect(analyze(source).diagnostics.map(&:message).grep(/\Aassert_type /)).to eq([])
  end
end
