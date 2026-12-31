# frozen_string_literal: true

require "spec_helper"

# Issues #1375, #1439 — a loop's body runs again after it ran, so a match global or `$?` its head reads may be one a
# later pass has rebound. The head keeps the type and takes a report mark ({Rigor::Inference::LoopHeadDoubt}), so
# no report is made over that type. Each example names what Ruby answers.
RSpec.describe Rigor::Inference::LoopHeadDoubt, type: :runner do
  def reports(source)
    analyze(source).diagnostics.filter_map do |d|
      [d.qualified_rule, d.line] if d.qualified_rule.start_with?("flow.always", "flow.unreachable", "call.", "def.")
    end
  end

  def types(source)
    analyze(%(require "rigor/testing"\ninclude Rigor::Testing\n#{source})).diagnostics.filter_map do |d|
      d.message.delete_prefix("dump_type: ") if d.message.start_with?("dump_type")
    end
  end

  # A method whose loop head reads `$1` as nil, bound by the failed match before the loop: Ruby has "z" on each later
  # pass. `line` is the read, `rebind` what the loop runs after it.
  def from_nil(line, rebind: "items[i] =~ /(z)/", head: "while i < items.size")
    <<~RUBY
      def run(s, items)
        s = "\#{s}"
        return if s =~ /(\\d+)/
        i = 0
        #{head}
          #{line}
          #{rebind}
          i += 1
        end
      end
    RUBY
  end

  def undefined = [["call.undefined-method", 6]]

  # Ruby: `run("ab", %w[z z])` prints "Z" once.
  it "reports no call on a group a later pass binds" do
    source = "puts $1.upcase if i > 0"
    expect(reports(from_nil(source))).to eq([])
    expect(reports(from_nil(source, head: "until i >= items.size"))).to eq([])
    expect(reports(from_nil(source, rebind: "puts items[i]"))).to eq(undefined)
  end

  # Ruby: "Z", "Z" and "z" for the same call.
  it "reports no call on a copy, on `$~`, or with the group as an argument" do
    ["puts $~[1].upcase if i > 0", "(group = $1) && i > 0 && puts(group.upcase)", "puts File.basename($1) if i > 0"]
      .each { |line| expect(reports(from_nil(line))).to eq([]), line }
    expect(reports(from_nil("puts File.basename($1) if i > 0", rebind: "puts items[i]")))
      .to eq([["call.argument-type-mismatch", 6]])
  end

  # Ruby: `run("a1", %w[b2 c3])` => ["S", "T"].
  it "reports no possible `nil` on a value looked up by the group" do
    source = <<~RUBY
      LETTERS = { "1" => "s", "2" => "t" }.freeze
      def run(s, rest)
        return [] unless s =~ /(\\d)/
        out = []
        for item in rest
          letter = LETTERS.dig($1)
          out << letter.upcase
          item =~ /(\\d)/
        end
        out
      end
    RUBY
    expect(reports(source)).to eq([])
    expect(reports(source.sub("item =~ /(\\d)/", "puts item"))).to eq([["call.possible-nil-receiver", 7]])
  end

  # Ruby: ["1", "none"] for `run("a1", %w[b c])`.
  it "marks the head of a `for` and of a post-condition loop" do
    body = "width = $1 ? 4 : 'none'\n  puts width.upcase if i > 0"
    { "for item in items" => "end", "begin" => "end while (item = items.shift)" }.each do |head, tail|
      source = <<~RUBY
        def run(s, items)
          return unless s =~ /(\\d+)/
          i = 0
          item = "x"
          #{head}
            #{body}
            item =~ /(z)/
            i += 1
          #{tail}
        end
      RUBY
      expect(reports(source)).to eq([]), head
      expect(reports(source.sub("item =~ /(z)/", "puts item"))).to eq([["call.undefined-method", 7]]), head
    end
  end

  # Ruby: `run("ab", %w[z z])` prints 1, "Z", 2, "Z".
  it "marks the head of a loop whose predicate matches" do
    predicate = <<~RUBY
      def run(s, items)
        s = "\#{s}"
        return if s =~ /(\\d+)/
        n = 0
        while (puts $1.upcase if n > 0; n += 1; items.shift =~ /(z)/)
          puts n
        end
      end
    RUBY
    expect(reports(predicate)).to eq([])
    expect(reports(predicate.sub("items.shift =~ /(z)/", "items.shift"))).to eq([["call.undefined-method", 5]])
  end

  # Ruby prints "1" and then nil for each: the type is the first pass's, and stays so.
  it "changes no type" do
    expect(types(<<~RUBY)).to eq(["String", "String", "MatchData", "Process::Status", "Process::Status"])
      def run(s, items)
        return unless s =~ /(\\d+)/
        for item in items
          dump_type($1)
          item =~ /(z)/
        end
        return unless s =~ /(\\d+)/
        while (item = items.shift)
          dump_type($1)
          dump_type($~)
          item =~ /(z)/
        end
        system("a")
        while (item = items.shift)
          dump_type($?)
          begin; system("b"); rescue Interrupt; end
        end
        system("a")
        3.times { dump_type($?); (system("b") rescue nil) }
      end
    RUBY
  end

  # Ruby raises NoMethodError in each: the mark is for the binding the loop was entered with.
  it "still reports where the loop runs no match, on a match of the pass itself, and past the loop" do
    typo = "$1.no_such_method"
    [["#{typo}\n    puts item", 4], ["next unless item =~ /(\\w)/\n    #{typo}", 5]].each do |body, line|
      source = "def run(s, items)\n  return unless s =~ /(\\d+)/\n  for item in items\n    #{body}\n  end\nend\n"
      expect(reports(source)).to eq([["call.undefined-method", line]]), body
    end
    expect(reports(<<~RUBY)).to eq([["call.undefined-method", 6]])
      def run(s, items)
        return unless s =~ /(\\d+)/
        for item in items do item =~ /(z)/ end
        return unless s =~ /(\\d+)/

        #{typo}
      end
    RUBY
  end

  # Ruby raises NoMethodError in each for `run("12", %w[z z])`. A `while` leaves the globals unbound and the mark of
  # its head in place, so the match that binds them again has to end it.
  describe "a match past the loop, or in a second one, ends the mark" do
    { "guard" => "return unless s =~ /(\\d+)/\n  $1.no_such_method\n",
      "branch" => "if s =~ /(\\d+)/\n    $1.no_such_method\n  end\n",
      "case" => "case s\n  when /(\\d+)/ then $1.no_such_method\n  end\n",
      "match data" => "return unless s =~ /(\\d+)/\n  $~.no_such_method\n",
      "copy" => "return unless s =~ /(\\d+)/\n  v = $1; v.no_such_method\n",
      "second loop" => "while (j = items.pop)\n    $1.no_such_method if j =~ /(z)/\n  end\n" }.each do |shape, tail|
      %w[while until].each do |keyword|
        it "after `#{keyword}`: #{shape}" do
          test = keyword == "while" ? "i < items.size" : "i >= items.size"
          expect(reports(<<~RUBY)).to eq([["call.undefined-method", 10]])
            def run(s, items)
              s = "\#{s}"
              return unless s =~ /(\\d+)/
              i = 0
              #{keyword} #{test}
                items[i] =~ /(z)/
                i += 1
              end
              #{tail}end
          RUBY
        end
      end
    end
  end

  # Ruby raises NoMethodError at each: `$~` is what the line before wrote.
  it "ends the mark at a write to `$~`" do
    ["$~ = nil", "$~, x = nil, 1"].each do |write|
      expect(reports(<<~RUBY).size).to eq(1), write
        def run(s, items)
          return unless s =~ /(\\d+)/
          for i in items
            #{write}
            $~.no_such_method
            i =~ /(z)/
          end
        end
      RUBY
    end
  end

  # A mark another rule set may outlive its binding and still withhold a false report over the next one. A match past
  # the loop ends the loop head's mark alone.
  describe "a mark of another rule, left where the globals are unbound" do
    def retried(block, last, loop: "")
      <<~RUBY
        def run(s)
          return 1 unless s =~ /(\\d+)/
          lit = "abc"
          t = 0
          begin
            t += 1
            #{loop}
            [1].each { |w| #{block} }
            Integer("q") if t < 2
          rescue ArgumentError
            retry if t < 3
          end
          return 1 unless s =~ /(a)/
          #{last}
        end
      RUBY
    end

    # Ruby: `run("a1")` => 6, 6, 1 and 6.
    it "still withholds past a `retry`, with a loop in the retried body too" do
      test = "if $~ == nil then 5 else 6 end"
      expect(reports(retried("w === 1", test))).to eq([])
      expect(reports(retried("lit === w", test))).to eq([])
      expect(reports(retried("lit === w", "$1.foo rescue 1"))).to eq([])
      expect(reports(retried("lit === w", test, loop: "for i in [1, 2] do s =~ /(a)/ end"))).to eq([])
    end

    # Ruby: `run("a1", /(z)/, true)` and `run("a1", /(z)/, false)` => 6. The mark is the pin's (#4149).
    it "still withholds past a join with an arm that forgets a pin's mark" do
      expect(reports(<<~RUBY)).to eq([])
        def run(s, pattern, flag)
          return 1 unless s =~ /(\\d+)/
          lit = "abc"
          if flag
            case s
            in ^pattern then 1
            else 2
            end
          else
            [1].each { |w| lit === w }
          end
          return 1 unless s =~ /(a)/
          if $~ == nil then 5 else 6 end
        end
      RUBY
    end
  end

  # The matches a block's entry does not count. Ruby: `run("ab", %w[z z])` prints "Z" for each.
  describe "a match the block scan passes over" do
    ["items[i].send(:match, /(z)/)", "items[i].public_send(:=~, /(z)/)", "items[i].__send__('[]', /(z)/)",
     "eval('items[i] =~ /(z)/')", "binding.eval('items[i] =~ /(z)/')", "w = items[i].dup; w[/(z)/] = 'q'",
     "w = items[i].dup; w[/(z)/, 1] = 'q'", "w = items[i].dup; w[/(z)/] += 'q'", "w = items[i].dup; w[/(z)/] ||= 'q'",
     "w = items[i].dup; w.send(:[]=, /(z)/, 'q')", "[1].each { items[i].send(:match, /(z)/) }"].each do |rebind|
      it "is counted: `#{rebind}`" do
        expect(reports(from_nil("puts $1.upcase if i > 0", rebind: rebind))).to eq([])
      end
    end

    # Ruby raises NoMethodError on the second pass of each, since none matches.
    ["puts({ 'a' => 1 }[items[i]])", "puts [1, 2].index(items)", "items[i].send(:size)", "items[i].send(:[], 0)",
     "items[i].public_send(items[i])", "eval('items.size')", "eval(items[i])", "binding.eval(items[i])",
     "Kernel.eval(items[i])", "::Kernel.eval(items[i])", "out = []; out[i] = /(z)/",
     "out = []; out.send(:[]=, i, /(z)/)", "out = {}; out[items[i]] = 1", "puts items[i + 1]",
     "def helper(text) = text.send(:match, /(z)/)"].each do |rebind|
      it "is none: `#{rebind}`" do
        expect(reports(from_nil("puts $1.upcase if i > 0", rebind: rebind))).to include(*undefined)
      end
    end
  end

  # Ruby: `run("ab", %w[z z])` prints "Z": the lambda matches in the method's frame.
  it "marks the head where a closure of the method matches" do
    source = <<~RUBY
      def run(s, items)
        s = "\#{s}"
        scan = ->(cell) { cell =~ /(z)/ }
        return if s =~ /(\\d+)/
        later = false
        for item in items
          puts $1.upcase if later
          later = true
          scan.call(item)
        end
      end
    RUBY
    expect(reports(source)).to eq([])
    expect(reports(source.sub("cell =~ /(z)/", "cell.size"))).to include(["call.undefined-method", 7])
  end

  # Ruby: `run("ab", %w[z z])` prints "Z": the default runs, and matches, in the method's frame.
  it "marks the head where a closure in a parameter default matches" do
    source = <<~RUBY
      def run(s, items, scan = ->(cell) { cell =~ /(z)/ })
        s = "\#{s}"
        return if s =~ /(\\d+)/
        later = false
        for item in items
          puts $1.upcase if later
          later = true
          scan.call(item)
        end
      end
    RUBY
    expect(reports(source)).to eq([])
    expect(reports(source.sub("cell =~ /(z)/", "cell.size"))).to include(["call.undefined-method", 6])
  end

  # Ruby raises NoMethodError on each call. The third stays unreported (a known limit below), since the closure matches
  # by then. The frame lists its closures once, and each head asks about them with the types it has.
  it "asks what a closure's key is at each head" do
    source = <<~RUBY
      def run(s, items)
        key = "b"
        scan = proc { |cell| cell[key] }
        return unless s =~ /(\\d+)/
        for item in items do $1.no_such_a end
        key = 1
        for item in items do $1.no_such_b end
        key = /(z)/
        for item in items do $1.no_such_c end
        scan
      end
    RUBY
    expect(reports(source)).to eq([["call.undefined-method", 5], ["call.undefined-method", 7]])
  end

  # Ruby raises NoMethodError in each: `helper` and the thread match in a frame of their own, and the plain block has
  # run by the loop.
  it "asks about no closure of a `def` in the frame, no block that runs in place and no thread's" do
    ["def helper = ->(cell) { cell =~ /(z)/ }", "ARGV.each { |cell| cell =~ /(z)/ }",
     "Thread.new { 'z' =~ /(z)/ }"].each do |line|
      source = "s = ARGV[0].to_s\n#{line}\nexit unless s =~ /(\\d+)/\nfor item in ARGV do $1.no_such_method end\n"
      expect(reports(source)).to eq([["call.undefined-method", 4]]), line
    end
  end

  it "walks a frame's body for its closures once, however many loops it holds" do
    walks = [1, 6].map do |loops|
      roots = []
      allow(Rigor::Inference::MatchRebinding).to receive(:closure_sites).and_wrap_original do |walk, node, *rest|
        roots << node if rest.empty? && node
        walk.call(node, *rest)
      end
      reports("def run(s, items)\n  return unless s =~ /(\\d+)/\n#{"for item in items do puts $1 end\n" * loops}end\n")
      roots.size
    end
    expect(walks.first).to be_positive
    expect(walks.last).to eq(walks.first)
  end

  # Ruby: `run("a1", %w[b2 c3])` => ["NONE", "NONE"]. The head asks whether a closure matches before the walk does, when
  # `@unit` is still nil; the walk's own answer, asked after the write, must not be that one.
  it "leaves the walk's own answer about a closure alone" do
    expect(reports(<<~RUBY)).to eq([])
      class Cells
        def run(line, cells)
          @unit = nil
          scan = ->(cell) { cell[@unit] }
          out = []
          return out unless line =~ /(\\d)/
          for cell in cells
            @unit = /(zz)/
            width = $1 ? 4 : "none"
            scan.call(cell)
            size = $1 ? 4 : "none"
            out << size.upcase
          end
          out
        end
      end
    RUBY
  end

  describe "`$?`" do
    # Ruby raises NoMethodError on the first pass of both; the control has no rescue.
    it "is marked where the body holds a rescue, in a loop and in a block" do
      ["for item in items", "items.each do |item|"].each do |head|
        source = <<~RUBY
          def run(items)
            system("a")
            #{head}
              state = $? ? 5 : "s"
              state.upcase
              begin; system(item); rescue Interrupt; end
            end
          end
        RUBY
        expect(reports(source)).to eq([]), head
        expect(reports(source.sub("; rescue Interrupt", ""))).to eq([["call.undefined-method", 5]]), head
      end
    end

    # Ruby raises NoMethodError: `system` has just set it.
    it "is read afresh past a subprocess, and keeps its mark past an `ensure`" do
      body = "for item in items\n    %s\n    $?.sucess?\n    (puts item) rescue nil\n  end"
      run = ->(line) { "def run(items)\n  system('a')\n  #{format(body, line)}\nend\n" }
      expect(reports(run.call("system(item)"))).to eq([["call.undefined-method", 5]])
      expect(reports(run.call("begin; puts item; ensure; puts 1; end"))).to eq([])
    end

    # Ruby raises NoMethodError in each: past the clause `$?` is what `system` set before it.
    it "takes no mark past an `ensure` clause from a loop inside it" do
      ["for item in items\n      Integer(item) rescue 0\n    end",
       "for item in items\n      system('b')\n      for x in items do x.to_i rescue 0 end\n    end"].each do |clause|
        source = "def run(items)\n  system('a')\n  begin\n    items.size\n  ensure\n    #{clause}\n  end\n  " \
                 "$?.sucess?\nend\n"
        expect(reports(source).map(&:first)).to eq(["call.undefined-method"]), clause
      end
    end

    # Ruby raises NoMethodError in either arm.
    it "is not marked where it is unbound" do
      expect(reports(<<~RUBY)).to eq([["call.undefined-method", 4]])
        def run(items)
          for item in items
            state = $? ? 5 : 6
            state.upcase
            Integer(item) rescue 0
          end
        end
      RUBY
    end
  end

  # Ruby: `run("ab")` => ["Z", "Z"]. The mark of the retry edge (#1283) is found at a group too.
  it "reports no call on a group a retried body has rebound" do
    source = <<~RUBY
      def run(s)
        s = "\#{s}"
        return if s =~ /(\\d+)/
        n = 0
        out = []
        begin
          out << $1.upcase if n > 0
          "z" =~ /(z)/
          n += 1
          raise "x" if n < 3
        rescue
          retry
        end
        out
      end
    RUBY
    expect(reports(source)).to eq([])
    expect(reports(source.sub("    retry\n", "    nil\n"))).to include(["call.undefined-method", 7])
  end

  # Each runs in Ruby without an error, and reading the head's group as `Dynamic[top]` would report each on the line
  # after `group`: the arm the type closes would open.
  describe "a test on the group that the type closes" do
    def tested(body)
      "def run(s, rest)\n  return [] unless s =~ /(\\d)/\n  ok = true\n  out = []\n  while ok\n    group = $1\n" \
        "#{body.gsub(/^/, '    ')}    ok = rest.shift =~ /(\\d)/\n  end\n  out\nend\n"
    end

    # Ruby: [1, 1], ["1", "2"] and [2, 2] for `run("a1", ["b2", nil])`.
    ["if group.is_a?(Integer) then out << group.upcase else out << group.size end\n",
     "if group.nil? then out << group.upcase else out << group end\n",
     "rank = case group\n       when String then 1\n       end\nout << rank + 1\n",
     "word = group ? 'k' : nil\nout << word.upcase\n"].each do |body|
      it "adds no report: `#{body.lines.first.chomp}`" do
        expect(reports(tested(body))).to eq([])
      end
    end

    # Ruby: `run("ab:", %w[c3 d4])` prints nothing.
    it "adds no report behind a guard that never holds and a call that forgets the group" do
      expect(reports(<<~RUBY)).to eq([])
        def run(line, items)
          return unless line =~ /^(\\w+):/
          table = %w[a b]
          for item in items
            unless $1
              puts table[item.size]
              group = $1
              puts group.upcase
            end
            item =~ /(\\d)/
          end
        end
      RUBY
    end
  end

  # Known limits: Ruby runs each without an error for `run("ab", %w[z z])`, `master` reports it, and so does this. The
  # mark is on a variable, and none of these reads one plainly.
  describe "a false report that stays (known limit)" do
    ["puts [$1].first.upcase if i > 0", "puts ($1 || nil).upcase if i > 0",
     "@h = { a: $1 }; puts @h[:a].upcase if i > 0",
     "if $1 then v = 'x' else v = 5 end; puts v.upcase if i > 0"].each do |line|
      it "on `#{line}`" do
        expect(reports(from_nil(line))).to eq(undefined)
      end
    end

    # The key may be a Regexp for all the analyzer knows. Ruby: `run("ab", %w[z z], /(z)/)` prints "Z".
    it "on a group a lookup by an unknown pattern rebinds" do
      source = from_nil("puts $1.upcase if i > 0", rebind: "items[i][pattern]").sub("items)", "items, pattern)")
      expect(reports(source)).to eq(undefined)
    end

    # The loop's value has the head's `nil`, and no mark goes with it. Ruby: `run("ab", %w[z z z])` prints "Z".
    it "on the value a `break` hands out of the loop" do
      expect(reports(<<~RUBY)).to eq([["flow.always-truthy-condition", 10]])
        def run(s, items)
          s = "\#{s}"
          return if s =~ /(\\d+)/
          i = 0
          value = while i < items.size
            break $1 if i > 1
            items[i] =~ /(z)/
            i += 1
          end
          puts value.upcase if value
        end
      RUBY
    end

    # The analyzer does not know that `on` keeps its block. Ruby: `run("ab", %w[z z])` prints "Z".
    it "on a group a block another method keeps rebinds" do
      expect(reports(<<~RUBY)).to eq([["call.undefined-method", 9]])
        def on(&block) = (@kept = block)
        def emit(cell) = @kept.call(cell)
        def run(s, items)
          s = "\#{s}"
          on { |cell| cell =~ /(z)/ }
          return if s =~ /(\\d+)/
          later = false
          for item in items
            puts $1.upcase if later
            later = true
            emit(item)
          end
        end
      RUBY
    end
  end

  # Known limits: Ruby raises NoMethodError on the first pass of each, which the mark does not tell from a later one.
  describe "a true report that is lost (known limit)" do
    def looped(body, tail)
      "def run(s, items)\n  return unless s =~ /(\\d+)/\n  for item in items\n    #{body}\n    #{tail}\n  end\nend\n"
    end

    { "a call on the group" => "$1.no_such_method", "a call on `$~`" => "$~.no_such_method",
      "a value computed from the group, wrong in either arm" => "n = $1 ? 5 : 6; n.upcase" }.each do |shape, body|
      it "on #{shape}" do
        expect(reports(looped(body, "item =~ /(z)/"))).to eq([])
        expect(reports(looped(body, "puts item"))).to eq([["call.undefined-method", 4]])
      end
    end

    it "on a group the loop's own match binds to the same value" do
      source = "def run(s, items)\n  return unless s =~ /(\\d+)/\n  begin\n    $1.no_such_method\n  " \
               "end while items.shift && s =~ /(\\d+)/\nend\n"
      expect(reports(source)).to eq([])
    end

    # #4474. Ruby raises NoMethodError on the last line of each for `run("12", %w[z z])`. A match that is a condition
    # ends the mark past the loop (above).
    ["s =~ /(\\d+)/", "x = (s =~ /(\\d+)/)", "s.match(/(\\d+)/)", "[s].each { |t| t =~ /(\\d+)/ }"].each do |match|
      it "past a `while` on a match that is no condition: `#{match}`" do
        source = <<~RUBY
          def run(s, items)
            s = "\#{s}"
            return unless s =~ /(\\d+)/
            i = 0
            while i < items.size
              items[i] =~ /(z)/
              i += 1
            end
            #{match}
            $1.no_such_method if $1
          end
        RUBY
        expect(reports(source)).to eq([])
        expect(reports(source.sub("items[i] =~ /(z)/", "puts items[i]"))).to eq([["call.undefined-method", 10]])
      end
    end

    it "on `$?` in a body that rescues anything" do
      source = "def run(items)\n  system('a')\n  items.each do |item|\n    %s\n    Integer(item) rescue 0\n  end\nend\n"
      ["$?.sucess?", "n = $? ? 5 : 's'; n.upcase"].each do |body|
        expect(reports(format(source, body))).to eq([]), body
        expect(reports(format(source, body).sub(" rescue 0", ""))).to eq([["call.undefined-method", 4]]), body
      end
    end
  end

  # Issue #2244 — an ordinary global or class variable the loop writes. `%<v>s` stands for the variable.
  describe "a global or class variable the loop writes" do
    def both(source)
      %w[$c @@c].to_h { |name| [name, "class T\n#{source.gsub('%v', name).gsub(/^/, '  ')}end\n"] }
    end

    def expect_reports(source, rows)
      both(source).each { |name, text| expect(reports(text)).to eq(rows), "#{name}: #{reports(text)}\n#{text}" }
    end

    # `line` reads what the loop was entered with; `rebind` is what the loop runs after it. Ruby has the loop's own
    # value on the second pass.
    def looped(line, start:, rebind:, head: "while i < 3", tail: "end")
      "def run(o)\n  %v = #{start}\n  i = 0\n  #{head}\n    #{line}\n    #{rebind}\n    i += 1\n  #{tail}\nend\n"
    end

    # Ruby: `:g`. A guard: the predicate's reads widen the counter already.
    it "reports no condition on a counter the condition of the loop reads" do
      expect_reports(<<~RUBY, [])
        def run
          %v = 0
          while %v < 10
            %v += 1
            return :g if %v > 3
          end
          :fin
        end
      RUBY
    end

    # Ruby: 4. The value the `break` hands out is computed from the counter, so `r` carries its mark.
    it "reports no call on the value of a loop that breaks with the counter" do
      expect_reports(<<~RUBY, [])
        def run
          %v = 0
          r = while true
            %v += 1
            break %v if %v > 2
          end
          r + 1
        end
      RUBY
    end

    # Ruby prints "b" for `run(true)`.
    it "reports no condition past a loop on what a `break` left" do
      ["while true", "until false", "for i in 1..3"].each do |head|
        source = <<~RUBY
          def run(c)
            %v = "a"
            #{head}
              %v = "b"
              break if c
              %v = 1
              break
            end
            puts "b" if %v == "b"
          end
        RUBY
        expect_reports(source, [])
      end
    end

    # Ruby prints "b" for `run(true)`: the predicate wrote the name, and then the body did.
    it "reports no condition past a loop whose predicate writes the name too" do
      expect_reports(<<~RUBY, [])
        def run(c)
          %v = "a"
          while (%v = nil).nil?
            %v = "b"
            break if c
            %v = 1
          end
          puts "b" if %v == "b"
        end
      RUBY
    end

    # Ruby prints "end": the predicate ran again.
    it "reports no condition on what the predicate stored on its first run" do
      source = <<~RUBY
        def run
          i = 0
          while (%v = [nil, 1, "s"][i += 1])
            break if i > 5
          end
          puts "end" unless %v
        end
      RUBY
      expect_reports(source, [])
    end

    # Each reads the first pass's value where Ruby has the loop's own.
    describe "withholds each report over the value from before the loop" do
      { "call.undefined-method" => ["nil", '"s"', "puts %v.size if i > 0"],
        "call.argument-type-mismatch" => ["nil", '"s"', "puts File.basename(%v) if i > 0"],
        "flow.always-raises" => ["0", "2", "puts 10 / %v if i > 0"],
        "call.wrong-arity" => ['"s"', "o", "puts %v.upcase(1, 2, 3, 4) if i > 0"],
        "call.raise-non-exception" => ["1", '"s"', "raise %v if i > 0"] }.each do |rule, (start, value, line)|
        it rule do
          expect_reports(looped(line, start: start, rebind: "%v = #{value}"), [])
          expect_reports(looped(line, start: start, rebind: "puts i"), [[rule, 6]])
        end
      end

      # Ruby: Infinity from the second pass on. The receiver is the doubtful half of the division here.
      it "flow.always-raises, where the loop writes the receiver" do
        line = "puts(%v / 0) if i > 0"
        expect_reports(looped(line, start: "1", rebind: "%v = 2.0"), [])
        expect_reports(looped(line, start: "1", rebind: "puts i"), [["flow.always-raises", 6]])
      end

      # Ruby: "s" on every path, since the body runs before the condition is first asked.
      it "call.possible-nil-receiver" do
        source = "def run(c)\n  %v = c ? nil : 'a'\n  begin\n    %v = 's'\n  end while c\n  v = %v\n  v.size\nend\n"
        expect_reports(source, [])
        expect_reports(source.sub("    %v = 's'", "    puts 1"), [["call.possible-nil-receiver", 8]])
      end

      it "def.return-type-mismatch" do
        returned = lambda do |body|
          source = "class T\n  def run(c)\n    @@c = c ? nil : 'a'\n    begin\n      #{body}\n    end while c\n    " \
                   "@@c\n  end\nend\n"
          sig = { "t.rbs" => "class T\n  def run: (bool) -> String\nend\n" }
          analyze(source, sig: sig).diagnostics.map(&:qualified_rule).grep(/return-type/)
        end
        expect(returned.call("@@c = 's'")).to eq([])
        expect(returned.call("puts 1")).to eq(["def.return-type-mismatch"])
      end
    end

    it "marks the name for each form of write, in a block or lambda and in a nested loop too" do
      ['%v ||= "s"', "%v, j = 's', 1", "[1].each { %v = 's' }", "-> { %v = 's' }.call", "o && (%v = 's')",
       "puts(%v = 's')", "for %v in ['s'] do puts 1 end", "begin; o.x; rescue => %v; end",
       "while o.y do %v = 's' end"].each do |write|
        expect_reports(looped("puts %v.size if i > 0", start: "nil", rebind: write), [])
      end
    end

    it "marks the head of each loop" do
      [["until i > 2", "end"], ["for j in [1, 2]", "end"], ["begin", "end while i < 3"], ["begin", "end until i > 2"]]
        .each do |head, tail|
          expect_reports(looped("puts %v.size if i > 0", start: "nil", rebind: "%v = 's'", head: head, tail: tail), [])
        end
    end

    # Ruby prints "b". A class variable a block writes is handed out by type, so what the loop left goes along.
    it "carries the mark of a class variable out of a block that holds the loop" do
      source = <<~RUBY
        class T
          def run(c)
            @@c = "a"
            [1].each do
              while true
                @@c = "b"
                break if c
                @@c = 1
                break
              end
            end
            puts "b" if @@c == "b"
          end
        end
      RUBY
      expect(reports(source)).to eq([])
    end

    it "changes no type" do
      expect(types(<<~RUBY)).to eq(["0", "0", "0 | 5", "0 | 5"])
        class T
          def run(c)
            $c = 0
            @@c = 0
            while c
              dump_type($c)
              dump_type(@@c)
              $c = 5
              @@c = 5
            end
            dump_type($c)
            dump_type(@@c)
          end
        end
      RUBY
    end

    # Ruby raises NoMethodError in each.
    it "still reports on a name the loop does not write" do
      expect_reports(looped("%v.size", start: "nil", rebind: "puts i"), [["call.undefined-method", 6]])
      expect_reports(looped("%v.size", start: "nil", rebind: "def helper = (%v = 's')"), [["call.undefined-method", 6]])
      expect_reports(looped("%v.size", start: "nil", rebind: "$other = 's'; @other = 's'"),
                     [["call.undefined-method", 6]])
    end

    # Ruby raises NoMethodError in each: the write is the last the name had.
    it "still reports past a sure write, in the loop and after it" do
      ["%v = nil", "%v, j = nil, 1", "puts(%v = nil)", "j = (%v = nil)",
       "begin; o.x; ensure; %v = nil; end"].each do |write|
        expect_reports(looped("#{write}; %v.size", start: "'a'", rebind: "%v = 's'"), [["call.undefined-method", 6]])
        after = looped("puts i", start: "'a'", rebind: "%v = 's'").sub(/^end\n\z/, "  #{write}; %v.size\nend\n")
        expect_reports(after, [["call.undefined-method", 10]])
      end
    end

    # Ruby raises NoMethodError in each. The type holds no literal value, so it stands for every run of the predicate.
    it "still reports on what the predicate stores, where the type holds no literal value" do
      source = "def run(c)\n  while (%v = c ? Object.new : nil)\n    %v.no_such_method\n  end\nend\n"
      expect_reports(source, [["call.undefined-method", 4]])
      # Another plain write gives the name's writes together another type than the one the predicate stored.
      expect_reports(source.sub("  while", "  %v = 'a'\n  while"), [["call.undefined-method", 5]])
    end

    # Ruby raises NoMethodError in each: `$~` and `$_` have rules of their own.
    it "still reports on `$~` and `$_` past a loop that writes them" do
      %w[$~ $_].each do |name|
        source = "def run(o)\n  #{name} = nil\n  for i in o do #{name} = nil end\n  #{name}.no_such_method\nend\n"
        expect(reports(source)).to eq([["call.undefined-method", 4]]), name
      end
    end

    # Ruby prints nothing. The type is that of every write the file makes, so no pass has stored another value.
    it "still reports where the type holds every write of the name, and all of them are plain" do
      source = "def run(o)\n  %v = 'a'\n  for i in o do %v = 'z' end\n  puts 'b' if %v == 'b'\nend\n"
      expect_reports(source, [["flow.always-truthy-condition", 5]])
      expect_reports(source.sub("%v = 'z'", "%v, j = 'z', 1"), [])
    end

    # Ruby raises nothing in each: the second run of the predicate reads what the first one stored.
    it "reports no call in a predicate on what its own later part writes" do
      predicate = "(%v.size if i > 0; i += 1; %v, j = 'z', 1; i < 3)"
      expect_reports("def run\n  i = 0\n  %v = nil\n  while #{predicate}\n    puts i\n  end\nend\n", [])
    end

    # Ruby prints "b" in each: the `break` leaves what the multiple assignment stored.
    it "reports nothing where one of the loop's writes of the name is no plain one" do
      loop_body = "    %v, j = 'z', 1\n    break if i\n    %v = 'a'\n"
      source = "def run(o)\n  %v = 'a'\n  for i in o do\n#{loop_body}  end\n  puts 'b' if %v == 'z'\nend\n"
      expect_reports(source, [])
    end

    # The mark of the retry edge (#1283) is another rule's, and a loop in the retried body leaves it alone. Ruby: "x".
    it "leaves the mark a `retry` set" do
      expect_reports(<<~RUBY, [])
        def run(o)
          %v = 1
          t = 0
          begin
            t += 1
            for i in [1, 2] do puts i end
            %v.upcase if t > 1
            o.call
          rescue ArgumentError
            %v = "x"
            retry if t < 3
          end
        end
      RUBY
    end

    it "walks a loop's body for its writes once, however often an enclosing loop evaluates it" do
      roots = []
      allow(described_class).to receive(:writes).and_wrap_original do |walk, node, *rest|
        roots << node if rest.empty?
        walk.call(node, *rest)
      end
      reports("def run(c)\n  $c = n = 0\n  while c.a\n    while c.b\n      $c = 1\n      n += 1\n    end\n  end\nend\n")
      expect(roots.map(&:object_id).tally.values.uniq).to eq([1])
    end

    # Ruby raises nothing in each and runs the reported line; `master` reports each, and so does this.
    describe "a false report that stays (known limit)" do
      # #3794: the engine hands no global out of a block.
      it "on a global a block that repeats writes" do
        source = "def run\n  $c = 0\n  [1].each { $c = 5 }\n  puts 'five' if $c == 5\nend\n"
        expect(reports(source)).to eq([["flow.always-truthy-condition", 4]])
      end

      # #4461.
      it "on a class variable a method the loop calls writes" do
        source = <<~RUBY
          class T
            def self.bump = (@@c = 5)
            @@c = 0
            for i in [1, 2]
              bump
            end
            puts "five" if @@c == 5
          end
        RUBY
        expect(reports(source)).to eq([["flow.always-truthy-condition", 7]])
      end

      it "on a value an arm closed by the counter stored" do
        source = "def run\n  $c = 0\n  for i in 1..5\n    v = nil\n    $c += 1\n    v = 's' if $c == 3\n    " \
                 "puts v.size if i == 3\n  end\nend\n"
        expect(reports(source)).to eq([["call.undefined-method", 7]])
      end

      it "on a copy the body makes, read on the next pass before it is made again" do
        source = "def run\n  w = nil\n  i = 0\n  %v = nil\n  while i < 3\n    puts w.upcase if i > 1\n    " \
                 "w = %v\n    %v = 's'\n    i += 1\n  end\nend\n"
        expect_reports(source, [["call.undefined-method", 7]])
      end

      it "on what the predicate stored from a variable the body rewrites" do
        source = "def run\n  v = nil\n  i = 0\n  while (%v = v) || i < 2\n    puts %v.upcase if i > 0\n    " \
                 "v = 's'\n    i += 1\n    break if i > 3\n  end\nend\n"
        expect_reports(source, [["call.undefined-method", 6]])
      end

      it "on a name written by `class_variable_set`, through an `alias` or in an operand of a `for` index" do
        set = looped("puts @@c.upcase if i > 0", start: "nil", rebind: "T.class_variable_set(:@@c, 's')")
        expect(reports("class T\n#{set.gsub('%v', '@@c')}end\n")).to eq([["call.undefined-method", 6]])
        aliased = looped("puts $c.upcase if i > 0", start: "nil", rebind: "$d = 's'").gsub("%v", "$c")
        expect(reports("alias $d $c\n#{aliased}")).to eq([["call.undefined-method", 6]])
        operand = "def run(a)\n  %v = nil\n  for a[(%v = 's'; 0)] in [1, 2]\n    puts %v.upcase\n  end\nend\n"
        expect_reports(operand, [["call.undefined-method", 5]])
      end
    end

    # Ruby raises NoMethodError in the first and the last, and never prints in the second.
    it "loses a true report on a name the loop writes (known limit)" do
      expect_reports(looped("%v.size", start: "nil", rebind: "%v = 's'"), [])
      expect_reports("def run(o)\n  %v = 0\n  while o do %v = 1 end\n  puts 2 if %v == 2\nend\n", [])
      expect_reports(looped('msg = "n=#{%v}"; msg.no_such', start: "0", rebind: "%v += 1"), [])
    end
  end
end
