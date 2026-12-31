# frozen_string_literal: true

require "spec_helper"
require "stringio"
require "tmpdir"

require_relative "../../tool/gate_lanes"

# CI runs its whole-`lib/` gates through `tool/gate_lanes.rb`, several at a time. A gate that failed, was killed or
# never ran must fail the step that judges it.
RSpec.describe "tool/gate_lanes.rb" do
  let(:dir) { File.join(Dir.mktmpdir("gate-lanes-"), "gates") }

  after { FileUtils.rm_rf(File.dirname(dir)) }

  def lanes(*argv)
    out = StringIO.new
    status = GateLanes.main(argv, out: out)
    [status, out.string]
  end

  it "answers each gate's own status and output, and leaves the verdict to them" do
    expect(lanes("run", dir, "2", "good=echo fine", "bad=echo broken >&2; exit 3").first).to eq(0)

    expect(lanes("result", dir, "good")).to eq([0, "fine\n"])
    expect(lanes("result", dir, "bad")).to eq([3, "broken\n"])
  end

  it "fails a gate when any of its commands fails, as a workflow step does" do
    lanes("run", dir, "1", "multi=false\necho reached")

    expect(lanes("result", dir, "multi")).to eq([1, ""])
  end

  it "gives a gate an empty standard input" do
    lanes("run", dir, "1", "reads=wc -c")

    expect(lanes("result", dir, "reads").last.strip).to eq("0")
  end

  it "fails a gate a signal ended" do
    lanes("run", dir, "1", "killed=kill -KILL $$")

    expect(lanes("result", dir, "killed").first).to eq(1)
  end

  it "fails a gate that recorded no result, a rerun's leftovers included" do
    lanes("run", dir, "1", "old=true")
    lanes("run", dir, "1", "new=true")

    expect(lanes("result", dir, "old")).to eq([1, "gate_lanes: no result recorded for old\n"])
  end

  it "runs JOBS gates at a time, and the next one when any ends" do
    marks = File.join(File.dirname(dir), "marks")
    gate = ->(name, seconds) { "#{name}=echo +#{name} >> #{marks}; sleep #{seconds}; echo -#{name} >> #{marks}" }
    lanes("run", dir, "2", gate["long", 1.2], gate["short", 0.3], gate["next", 0.3])

    running = 0
    peak = File.readlines(marks, chomp: true).map { |mark| running += mark.start_with?("+") ? 1 : -1 }.max
    expect(peak).to eq(2)
    expect(File.readlines(marks, chomp: true).last(3)).to eq(%w[+next -next -long])
  end

  it "refuses a malformed call without running anything" do
    calls = [["run", dir, "0", "a=true"], ["run", dir, "2"], ["run", dir, "2", "a"],
             ["run", dir, "2", "a=true", "a=true"], ["result", dir], ["other"]]
    allow(GateLanes).to receive(:warn)

    expect(calls.map { |call| lanes(*call).first }).to all(eq(2))
    expect(File.exist?(dir)).to be(false)
  end
end
