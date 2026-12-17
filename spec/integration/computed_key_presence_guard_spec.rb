# frozen_string_literal: true

# Issue #1703 — a `key?` guard with a non-literal key did not rule out the miss `nil` of the matching index read. A
# closed hash shape read by a computed key answers every value plus the miss `nil` (#1278), so typelizer 0.14.0's
# `COLUMN_TYPE_MAP.key?(property.column_type) && …` followed by `COLUMN_TYPE_MAP[property.column_type].dup` and a
# `[]=` on the copy reported `call.possible-nil-receiver` on correct code. The guard now only withholds that report;
# the types every other rule reads are unchanged.
#
# The guard may only remove that report. Each example below other than the first pins a way an earlier version of
# the fix added a diagnostic, or kept withholding where the guard no longer held; every source line marked `# fires`
# is a report the un-narrowed engine makes and this one must keep.

require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/configuration"

RSpec.describe "a key? guard with a non-literal key withholds the nil-receiver report on the index read (#1703)" do
  def diagnostics(source, effects: {})
    FileUtils.mkdir_p("lib")
    File.write(File.join("lib", "mapper.rb"), source)
    configuration = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "workers" => 0, "effects" => effects)
    )
    result = guarded_run(
      Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib]
    )
    result.diagnostics.map { |d| [d.line, d.qualified_rule] }
  end

  def marked_lines(source, rule)
    source.lines.each_index.select { |i| source.lines[i].include?("# fires") }.map { |i| [i + 1, rule] }
  end

  around do |example|
    Dir.mktmpdir("rigor-computed-key-guard-") { |dir| Dir.chdir(dir) { example.run } }
  end

  let(:guarded) do
    <<~RUBY
      class Mapper
        MAP = { integer: { type: :integer }, string: { type: :string } }.freeze

        def by_local(prop)
          k = prop.column_type
          if MAP.key?(k)
            r = MAP[k].dup
            r[:a] = 1
          end
        end

        def by_chain(prop, mapping)
          if prop.column_type && MAP.has_key?(prop.column_type) && !overridden?(prop, mapping)
            result = MAP[prop.column_type].dup
            result[:type] = :string
            result
          end
        end

        def by_ivar
          if MAP.include?(@kind)
            r = MAP[@kind]
            r[:a] = 1
          end
        end

        def local_receiver(name)
          h = { a: { x: 1 }, b: { x: 2 } }
          k = name.to_sym
          if h.member?(k)
            r = h[k]
            r[:y] = 1
          end
        end

        def overridden?(_prop, mapping) = mapping.nil?
      end
    RUBY
  end

  let(:unguarded) do
    <<~RUBY
      class Mapper
        MAP = { integer: { type: :integer }, string: { type: :string } }.freeze
        NILS = { integer: { type: :integer }, none: nil }.freeze
        OPEN = { integer: { type: :integer }, string: { type: :string } }
        LOOSE = { integer: { type: :integer }, string: { type: :string } }

        def key_rebound(prop)
          k = prop.column_type
          if MAP.key?(k)
            k = prop.other
            r = MAP[k]
            r[:a] = 1 # fires
          end
        end

        def key_root_called(prop)
          if MAP.key?(prop.column_type)
            prop.reload
            r = MAP[prop.column_type]
            r[:a] = 1 # fires
          end
        end

        def different_key(prop)
          if MAP.key?(prop.column_type)
            r = MAP[prop.sql_type]
            r[:a] = 1 # fires
          end
        end

        def intrinsic_nil(name)
          k = name.to_sym
          if NILS.key?(k)
            r = NILS[k]
            r[:a] = 1 # fires
          end
        end

        def false_branch(name)
          k = name.to_sym
          unless MAP.key?(k)
            r = MAP[k]
            r[:a] = 1 # fires
          end
        end

        def ivar_key_after_self_call
          if MAP.key?(@kind)
            refresh
            r = MAP[@kind]
            r[:a] = 1 # fires
          end
        end

        def consuming_key(queue)
          if MAP.key?(queue.shift)
            r = MAP[queue.shift]
            r[:a] = 1 # fires
          end
        end

        def receiver_passed(name)
          h = { a: { x: 1 }, b: { x: 2 } }
          k = name.to_sym
          if h.key?(k)
            purge(h, k)
            r = h[k]
            # Silent since #2595: `purge`'s `h.delete(k)` is a counted write, so the callee floor reads `h` bare
            # (`Hash[untyped, untyped]`) and the miss `nil` goes with it. The conservative direction: the callee does
            # mutate. A remover-only floor that keeps the miss is #2634.
            r[:y] = 1
          end
        end

        def receiver_aliased(name)
          h = { a: { x: 1 }, b: { x: 2 } }
          k = name.to_sym
          if h.key?(k)
            g = h
            g.delete(k)
            r = h[k]
            r[:y] = 1 # fires
          end
        end

        def constant_aliased(name)
          k = name.to_sym
          if OPEN.key?(k)
            g = OPEN
            g.delete(k)
            r = OPEN[k]
            r[:y] = 1 # fires
          end
        end

        def self_handed_on(name, other)
          @h = { a: { x: 1 }, b: { x: 2 } }
          k = name.to_sym
          if @h.key?(k)
            other.mutate_owner(self)
            r = @h[k]
            r[:y] = 1 # fires
          end
        end

        def aliased_before_guard(name)
          h = { a: { x: 1 }, b: { x: 2 } }
          g = h
          k = name.to_sym
          if h.key?(k)
            g.delete(k)
            r = h[k]
            r[:y] = 1 # fires
          end
        end

        def purged_in_condition(name)
          h = { a: { x: 1 }, b: { x: 2 } }
          k = name.to_sym
          if h.key?(k) && purge(h, k)
            r = h[k]
            # Silent since #2595, as in `receiver_passed` (#2634); the `&&` edge also re-narrows the `key?` guard the
            # call dropped (#2635).
            r[:y] = 1
          end
        end

        def key_aliased_before_guard(name)
          k = name.dup
          j = k
          h = { "a" => { x: 1 }, "b" => { x: 2 } }
          if h.key?(k)
            j << "zz"
            r = h[k]
            r[:y] = 1 # fires
          end
        end

        def key_rebound_in_loop(names)
          h = { a: { x: 1 }, b: { x: 2 } }
          k = names.first.to_sym
          if h.key?(k)
            names.each do |n|
              r = h[k]
              r[:y] = 1 # fires
              k = n.to_sym
            end
          end
        end

        def deleted_before_rescue(name)
          h = { a: { x: 1 }, b: { x: 2 } }
          k = name.to_sym
          if h.key?(k)
            begin
              h.delete(k)
              raise "x"
            rescue StandardError
              r = h[k]
              # Silent since #3789: the raise sources hold `h` before and after the `delete`, so ADR-139 R2 enters the
              # clause with `h` at `Dynamic[top]`. Ruby raises here; a true-positive loss.
              r[:y] = 1
            end
          end
        end

        def deleted_in_rescue(name)
          h = { a: { x: 1 }, b: { x: 2 } }
          k = name.to_sym
          if h.key?(k)
            begin
              raise "x"
            rescue StandardError
              g = h
              g.delete(k)
              r = h[k]
              r[:y] = 1 # fires
            end
          end
        end

        def aliased_through_itself(k)
          h = { a: "x", b: "y" }
          x = h.itself
          if h.key?(k)
            x.delete(k)
            v = h[k]
            v.upcase # fires
          end
        end

        def aliased_through_to_h(k)
          h = { a: "x", b: "y" }
          x = h.to_h
          if h.key?(k)
            x.clear
            v = h[k]
            # Not marked since #3594: `to_h` is read by name on any receiver, a may-alias, so `x.clear` floors `h`
            # only gradually. Ruby raises here (a Hash's `to_h` is itself); a pinned true-positive loss.
            v.upcase
          end
        end

        def key_aliased_through_a_call(k)
          map = { "a" => "x", "b" => "y" }
          s = k.itself
          if map.key?(k)
            s << "zz"
            v = map[k]
            v.upcase # fires
          end
        end

        def unfrozen_constant(name)
          k = name.to_sym
          if LOOSE.key?(k)
            r = LOOSE[k]
            r[:y] = 1 # fires
          end
        end

        def purge(h, k) = h.delete(k)
        def refresh; end
      end
    RUBY
  end

  # Every shape a value read under the guard can flow through: the analysis the certainty rules read is the one
  # without the guard, so none of them reaches a verdict the guard would have made. Each `if` / `case` here is live.
  let(:merges) do
    <<~RUBY
      class Mapper
        STR = { a: "x", b: "y" }.freeze
        NUM = { a: 1, b: 2 }.freeze

        def ternary(k, f)
          if STR.key?(k)
            v = f ? STR[k] : "z"
            return 1 if v == nil
            v = if f then STR[k] else "w" end
            return 2 if v == nil
            v = begin
              STR[k]
            end
            return 3 if v == nil
            v = (1; STR[k])
            return 4 if v == nil
            v = (STR[k] rescue "r")
            return 5 if v == nil
            v
          end
        end

        def containers(k)
          if STR.key?(k)
            arr = [STR[k]]
            return 1 if arr[0] == nil
            return 2 if arr.first == nil
            h = { v: STR[k] }
            return 3 if h[:v] == nil
            return 4 if h.fetch(:v) == nil
            h
          end
        end

        def writes(k)
          if NUM.key?(k) && STR.key?(k)
            n = 0
            n += NUM[k].to_i
            return 1 if n == 0
            v = nil
            v ||= STR[k]
            return 2 if v == nil
            $gq = STR[k]
            return 3 if $gq == nil
            v
          end
        end

        def clauses(k)
          if STR.key?(k)
            v = STR[k]
            a = case v
                when String then 1
                when NilClass then 2
                end
            b = case v
                in String then 1
                in nil then 2
                end
            c = case v
                when String then 1
                else 2
                end
            [a, b, c]
          end
        end

        def aliased_before_guard(name, f)
          h = { a: "x", b: "y" }
          g = h
          k = name.to_sym
          if h.key?(k)
            g.delete(k)
            v = f ? h[k] : "z"
            return :reachable if v == nil
            v
          end
        end
      end
    RUBY
  end

  # The narrowed read and every value computed from it are optimistic: a check written against them stays live,
  # through a method `NilClass` answers (`to_i`, `to_s`, `inspect`, `to_a`) and past it, as it is without the guard.
  let(:defensive) do
    <<~RUBY
      class Mapper
        MAP = { integer: 1, string: 2 }.freeze
        STR = { a: "x", b: "y" }.freeze

        def rank(a, b)
          a = a.to_sym
          b = b.to_sym
          if MAP.key?(a) && MAP.key?(b)
            x = MAP[a]
            y = MAP[b]
            return 0 if x.nil? || y.nil?
            return 0 if MAP[a].nil? || MAP[b].nil?
            x < y ? 1 : 2
          end
        end

        def positive(k)
          if MAP.key?(k)
            return 1 if MAP[k].to_i > 0
            return 2 if MAP[k].to_i.positive?
            3
          end
        end

        def defaulted(k)
          if STR.key?(k)
            v = STR[k].to_s
            v = "default" if v == ""
            return v unless STR[k].to_s.empty?
            v
          end
        end

        def described(k)
          if MAP.key?(k)
            return 1 if MAP[k].inspect == "nil"
            MAP[k].to_a.empty? ? 2 : 3
          end
        end
      end
    RUBY
  end

  # A callee's return summary is computed without the guard: a narrowed type crossing the method boundary would
  # carry no optimistic mark, so the caller sees what it sees without the guard, the miss `nil` included.
  let(:caller_side) do
    <<~RUBY
      class Lookup
        TABLE = { a: "x", b: "y" }.freeze

        def find(name)
          return "none" unless TABLE.key?(name)
          TABLE[name]
        end
      end

      class Client
        def use(name)
          s = Lookup.new.find(name)
          Rigor.dump_type(s)
          return :missing if s.nil?
          s
        end
      end
    RUBY
  end

  it "drops the miss nil for a local, a reader chain and an ivar key, under every presence predicate" do
    expect(diagnostics(guarded)).to eq([])
  end

  # #409 — the re-walk used to decline while the effect collector was active, so a collecting run (the default
  # since v0.5.0) reported every guarded read. It now runs with the collector suspended.
  it "drops the miss nil with effect collection on and off alike" do
    expect(diagnostics(guarded, effects: {})).to eq([])
    expect(diagnostics(guarded, effects: false)).to eq([])
  end

  # The re-walk types the file a second time, under guards, inside the file's collection window. It runs with no
  # accumulator installed, so nothing it types records into the file's effect summary.
  it "runs the guarded re-walk with the effect collector suspended" do
    accumulator = Rigor::Effects::Collector.send(:const_get, :ACCUMULATOR)
    seen = []
    allow(Rigor::Inference::KeyPresenceGuard).to receive(:rewalk).and_wrap_original do |original, *args|
      seen << Rigor::TypingState.current[accumulator]
      original.call(*args)
    end

    expect(diagnostics(guarded, effects: {})).to eq([])
    expect(seen).not_to be_empty
    expect(seen).to all(be_nil)
  end

  it "keeps reporting where the guard no longer proves the read, and on the false branch" do
    expect(diagnostics(unguarded)).to eq(marked_lines(unguarded, "call.possible-nil-receiver"))
  end

  it "does not let a value computed from the narrowed read fold a defensive check into a certainty verdict" do
    expect(diagnostics(defensive)).to eq([])
  end

  it "reaches no certainty or clause verdict through any value computed from a guarded read" do
    expect(diagnostics(merges)).to eq([])
  end

  it "does not publish the narrowed read in a method's return summary" do
    FileUtils.mkdir_p("lib")
    File.write(File.join("lib", "mapper.rb"), caller_side)
    configuration = Rigor::Configuration.new(Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "workers" => 0))
    result = guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib])
    rows = result.diagnostics.map { |d| [d.line, d.qualified_rule, d.message] }
    expect(rows).to eq([[13, "dump.type", "dump_type: \"none\" | \"x\" | \"y\" | nil"]])
  end
end
