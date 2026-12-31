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
end
