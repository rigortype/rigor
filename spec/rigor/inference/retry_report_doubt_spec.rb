# frozen_string_literal: true

require "spec_helper"

# Issue #1283 — a class variable or global that a `retry` can re-enter with a new value keeps its entry type and takes a
# `:retry` mark (`StatementEvaluator#mark_retry_crossings`), so no report is made over that type.
RSpec.describe "Retry-edge report doubts" do
  def reports(source)
    configuration = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("workers" => 0))
    runner = Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil)
    diagnostics = guarded_run_source(runner, source: source, path: "mem.rb").diagnostics
    diagnostics.filter_map { |d| [d.qualified_rule, d.line] if d.qualified_rule.start_with?("flow.", "call.") }
  end

  # The same program without its `retry`, the control for a silence: the report is there for the edge to withhold.
  def without_retry(source) = reports(source.gsub(/^(\s*)retry$/, "\\1nil"))

  # The issue's programs.
  { "global" => "$tries", "class variable" => "@@tries" }.each do |kind, counter|
    it "reports nothing on a #{kind} retry counter" do
      source = <<~RUBY
        #{counter} = 0
        begin
          #{counter} += 1
          raise "boom" if #{counter} < 3
        rescue
          retry
        end
      RUBY
      expect(reports(source)).to eq([])
      expect(without_retry(source)).to eq([["flow.always-truthy-condition", 4]])
    end

    it "reports nothing on a #{kind} only the retrying clause changes" do
      source = <<~RUBY
        #{counter} = 0
        begin
          raise "boom" if #{counter} < 3
        rescue
          #{counter} += 1
          retry
        end
      RUBY
      expect(reports(source)).to eq([])
    end

    it "types the #{kind} counter from its entry value, under a mark" do
      source = <<~RUBY
        #{counter} = 0
        begin
          #{counter} += 1
          raise "boom" if #{counter} < 3
        rescue
          retry
        end
      RUBY
      program = Prism.parse(source).value
      index = Rigor::Inference::ScopeIndexer.index(program, default_scope: Rigor::Scope.empty)
      node = program.statements.body.last.statements.body.last.predicate
      reader = kind == "global" ? :global : :cvar

      expect(index[node].public_send(reader, counter.to_sym).describe).to eq("1")
      expect(index[node].report_doubts[[reader, counter.to_sym]]).to contain_exactly(:retry)
    end
  end

  it "reports nothing on a clause that only writes a flag and a connection" do
    source = <<~RUBY
      $conn = nil
      begin
        puts "none" unless $conn
        raise "x" unless $conn
        $conn.upcase
      rescue
        $conn = "c"
        retry
      end
    RUBY
    expect(reports(source)).to eq([])
  end

  it "reports nothing on a local bound from a marked global, and on a call on it" do
    source = <<~RUBY
      $conn = nil
      tries = 0
      begin
        tries += 1
        raise "down" if tries < 2
        c = $conn
        puts c.upcase
        puts "set" if c
      rescue
        $conn = "conn"
        retry
      end
    RUBY
    expect(reports(source)).to eq([])
    expect(without_retry(source)).to include(["call.undefined-method", 7])
  end

  it "reports no argument mismatch on a marked global" do
    source = <<~RUBY
      $s = nil
      begin
        puts "a" + $s
      rescue TypeError
        $s = "b"
        retry
      end
    RUBY
    expect(reports(source)).to eq([])
    expect(without_retry(source)).to eq([["call.argument-type-mismatch", 3]])
  end

  # The type holds the `nil` already, so the report is not one over a value the type lacks: `call.possible-nil-receiver`
  # does not read the reason.
  it "still reports a possible `nil` on a local bound from a marked global" do
    source = <<~RUBY
      $t = rand < 0.5 ? "a" : nil
      begin
        c = $t
        c.upcase
      rescue NoMethodError
        $t = "b"
        retry
      end
    RUBY
    expect(reports(source)).to eq([["call.possible-nil-receiver", 4]])
  end

  it "still reports on a global whose new value the entry already accepts" do
    source = <<~RUBY
      $mode = rand < 0.5 ? 1 : 2
      tries = 0
      begin
        tries += 1
        puts "three" if $mode == 3
        raise "x" if tries < 3
      rescue
        $mode = 1
        retry
      end
    RUBY
    expect(reports(source)).to eq([["flow.always-truthy-condition", 5]])
  end

  it "reports no dead clause over a marked global" do
    source = <<~RUBY
      $state = :start
      begin
        case $state
        when :start then puts "start"
        when :again then puts "again"
        end
        raise "x" if $state == :start
      rescue
        $state = :again
        retry
      end
    RUBY
    expect(reports(source)).to eq([])
  end

  it "keeps a guard that cannot hold unreported, as it does without the `retry`" do
    source = <<~RUBY
      $g = 0
      begin
        case $g
        when String then $g.shout
        end
        $g += 1
        raise "x" if $g < 3
      rescue
        retry
      end
    RUBY
    expect(reports(source)).to eq([])
  end

  # The mark is for a value the entry does not accept, on a name the retried body's edge changes.
  it "still reports on a global the retried `begin` does not write" do
    source = <<~RUBY
      $mode = 1
      tries = 0
      begin
        tries += 1
        puts "one" if $mode == 1
        raise "x" if tries < 3
      rescue
        retry
      end
    RUBY
    expect(reports(source)).to eq([["flow.always-truthy-condition", 5]])
  end

  it "still reports on a global the clause writes with the value it already holds" do
    source = <<~RUBY
      $mode = 1
      tries = 0
      begin
        tries += 1
        puts "one" if $mode == 1
        raise "x" if tries < 3
      rescue
        $mode = 1
        retry
      end
    RUBY
    expect(reports(source)).to eq([["flow.always-truthy-condition", 5]])
  end

  it "reports again once the program writes the global afresh" do
    source = <<~RUBY
      $tries = 0
      begin
        $tries += 1
        raise "boom" if $tries < 3
      rescue
        retry
      end
      $tries = 0
      puts "zero" if $tries == 0
    RUBY
    expect(reports(source)).to eq([["flow.always-truthy-condition", 9]])
  end

  it "marks a global only the second pass writes, and widens no local for it" do
    source = <<~RUBY
      $s = 1
      again = false
      state = :first
      begin
        $s = "x" if again
        state.object_id
        $s.fooo
        raise "boom"
      rescue
        state = :again
        again = true
        retry
      end
    RUBY
    program = Prism.parse(source).value
    index = Rigor::Inference::ScopeIndexer.index(program, default_scope: Rigor::Scope.empty)
    body = program.statements.body.last.statements.body

    expect(index[body[1]].local(:state).describe).to eq(":again | :first")
    expect(index[body[2]].report_doubts[%i[global $s]]).to contain_exactly(:retry)
  end

  it "carries the retry mark to a local the body reads before it writes it from a marked global" do
    source = <<~RUBY
      $s = 1
      copy = 1
      begin
        copy.fooo
        copy = $s
        raise "boom"
      rescue
        $s = "x"
        retry
      end
    RUBY
    program = Prism.parse(source).value
    index = Rigor::Inference::ScopeIndexer.index(program, default_scope: Rigor::Scope.empty)
    read = program.statements.body.last.statements.body.first

    expect(index[read].report_doubts[%i[local copy]]).to contain_exactly(:retry)
  end

  # The pass under the retried entry enters the clause as the first one does: past what the body's operands mutated.
  { "a global counter" => "$n", "a local counter" => "n" }.each do |name, counter|
    it "reads no literal in the clause for a local an operand mutated, with #{name}" do
      source = <<~RUBY
        def fill!(xs) = xs << "a"
        def work(*) = raise(IOError, "w")
        #{counter} = 0
        xs = []
        begin
          #{counter} += 1
          work(fill!(xs), 2)
        rescue IOError
          puts xs.first.upcase
          xs = []
          retry if #{counter} < 3
        end
      RUBY
      expect(reports(source)).to eq([])
    end
  end

  # Shapes of the retries in ten surveyed projects: counters and flags kept in locals and instance variables, `$!`
  # printed in the clause, and a memo in a class variable.
  it "adds no report to the common shapes of a retry" do
    source = <<~RUBY
      class Client
        @@codec = nil

        def fetch(url)
          retries = 0
          retrying = false
          begin
            @attempts ||= 0
            @attempts += 1
            @@codec ||= "utf-8"
            get(url, @@codec)
          rescue IOError
            $stderr.puts $!
            retries += 1
            retrying = true
            retry if retries < 3 && @attempts < 5
          end
          retrying
        end
      end
    RUBY
    expect(reports(source)).to eq([])
  end

  # The body runs again with what the clause leaves, not with what a raise point held before the clause ran.
  it "reports over a counter the retrying clause resets, as the program without the retry does" do
    source = <<~RUBY
      def connect = (rand < 0.7 ? raise(IOError) : :ok)
      $attempt = 0
      begin
        $attempt += 1
        connect
        puts "first" if $attempt == 1
        puts "second" if $attempt == 2
      rescue IOError
        $attempt = 0
        retry
      end
    RUBY
    expect(reports(source)).to eq([["flow.always-truthy-condition", 6], ["flow.always-truthy-condition", 7]])
  end

  # A value holding `Dynamic` does not accept itself, so the equality check keeps the unchanged binding unmarked.
  it "takes no mark on a global the retried begin leaves unchanged, a `Dynamic` element type included" do
    source = <<~RUBY
      $list = [frobnicate]
      tries = 0
      begin
        $list.fooo
        raise "x" if (tries += 1) < 2
      rescue
        retry
      end
    RUBY
    expect(reports(source)).to include(["call.undefined-method", 4])
  end

  # Known limits where the stale type chooses an arm and the mark does not reach the report. Ruby takes each reported
  # condition the other way too. Flip this when #1283 is fixed: none of these lines is reported.
  it "still reports past an arm that ends in a retried begin (known limit)" do
    source = <<~RUBY
      $n = 0
      if rand < 2
        begin
          $n += 1
          raise "x" if $n < 3
        rescue
          retry
        end
      end
      puts "three" if $n == 3
    RUBY
    expect(reports(source)).to eq([["flow.always-truthy-condition", 10]])
  end

  it "still reports past a conditional write the stale value chooses (known limit)" do
    source = <<~RUBY
      $state = :new
      tries = 0
      begin
        tries += 1
        raise "x" if tries < 2
      rescue
        $state = :again
        retry
      end
      if $state == :new
        $state = :failed
      end
      puts "failed" if $state == :failed
    RUBY
    expect(reports(source)).to eq([["flow.always-truthy-condition", 13]])
  end

  # Known limits: Ruby raises on the first entry of each, and a retried body's mark withholds the report.
  [
    <<~RUBY,
      $conn = nil
      begin
        $conn.query
      rescue NoMethodError
        $conn = "c"
        retry
      end
    RUBY
    <<~RUBY
      $s = "x"
      begin
        $s.fooo if $s
      rescue NoMethodError
        $s = nil
        retry
      end
    RUBY
  ].each_with_index do |source, index|
    it "withholds a true call report on a marked global (known limit #{index + 1})" do
      expect(reports(source)).to eq([])
      expect(without_retry(source).map(&:first)).to include("call.undefined-method")
    end
  end
end
