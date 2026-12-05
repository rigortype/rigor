# frozen_string_literal: true

require "rigor/language_server"

# Issue #3731 (#3730) — a world field is built once per epoch, and a build that started before the epoch moved installs
# nothing. Every interleaving is driven by queues: a build pushes to `entered` and blocks on `release` until the
# example lets it go. Each thread is joined with a bound, so an interleaving that deadlocks fails instead of hanging.
RSpec.describe Rigor::LanguageServer::WorldEpoch do
  # The owner's fields: the coordinator reads and writes them only through the reader and writer it was given.
  let(:fields) { {} }
  let(:world) { described_class.new(field: slot(:field), other: slot(:other)) }
  let(:threads) { [] }

  after { threads.each(&:kill) }

  def spawn(&)
    Thread.new(&).tap do |thread|
      thread.report_on_exception = false
      threads << thread
    end
  end

  def joined(thread)
    raise "the thread did not finish: it waits on a build that never ends" unless thread.join(30)

    thread.value
  end

  # Starts a build of `:@field` on its own thread that answers `value` once released, and returns when it is inside.
  def held_build(value)
    entered = Queue.new
    release = Queue.new
    thread = spawn do
      world.member(:field) do
        entered << true
        release.pop
        value
      end
    end
    entered.pop
    [thread, release]
  end

  def slot(name) = [-> { fields[name] }, ->(value) { fields[name] = value }]

  def field = fields[:field]

  it "builds a field once and serves it after" do
    expect(world.member(:field) { :built }).to eq(:built)
    expect(world.member(:field) { raise "built twice" }).to eq(:built)
    expect(field).to eq(:built)
  end

  it "makes a second reader wait for the build running under the current epoch instead of building one" do
    builder, release = held_build(:first)
    second = spawn { world.member(:field) { :second } }
    Thread.pass until second.stop?
    # Still waiting with the build held well past a short timeout: the wait is not a bounded one that then builds.
    expect(second.join(0.5)).to be_nil
    release << true

    expect(joined(builder)).to eq(:first)
    expect(joined(second)).to eq(:first)
    expect(field).to eq(:first)
  end

  it "installs nothing from a build that started before the epoch moved, and answers the current value" do
    stale, release = held_build(:stale)
    world.advance { fields.delete(:field) }
    fresh = spawn { world.member(:field) { :fresh } }

    expect(joined(fresh)).to eq(:fresh)
    release << true
    expect(joined(stale)).to eq(:fresh)
    expect(field).to eq(:fresh)
  end

  # A build the epoch moved past ends while the new epoch's build of the field still runs: it must not take that build's
  # marker with its own, or its reader starts a second build of the field.
  it "leaves the marker of the build running under the new epoch when one the epoch moved past ends" do
    entered = Queue.new
    release = Queue.new
    stale = spawn do
      world.member(:field) do
        entered << :stale
        release.pop
        :stale
      end
    end
    entered.pop
    world.advance { nil }
    fresh, fresh_release = held_build(:fresh)
    release << true
    Thread.pass until release.empty? && stale.stop?

    expect(entered.size).to eq(0)
    fresh_release << true
    expect([joined(stale), joined(fresh)]).to eq(%i[fresh fresh])
  end

  it "builds again under the new epoch when its own build was discarded and no one built since" do
    entered = Queue.new
    release = Queue.new
    builds = []
    builder = spawn do
      world.member(:field) do
        builds << world.current
        entered << true
        release.pop if builds.size == 1
        :"build#{builds.size}"
      end
    end
    entered.pop
    world.advance { nil }
    release << true

    expect(joined(builder)).to eq(:build2)
    expect(builds).to eq([0, 1])
  end

  it "wakes a reader waiting on a build when the epoch moves, so it builds under the new one" do
    stale, release = held_build(:stale)
    waiting = spawn { world.member(:field) { :fresh } }
    Thread.pass until waiting.stop?
    world.advance { nil }

    expect(joined(waiting)).to eq(:fresh)
    release << true
    expect(joined(stale)).to eq(:fresh)
  end

  it "runs the field's writer once, with what the build answered, and never for a build the epoch moved past" do
    written = []
    write = lambda do |value|
      written << value
      fields[:field] = value
    end
    world = described_class.new(field: [-> { fields[:field] }, write])
    entered = Queue.new
    release = Queue.new
    stale = spawn do
      world.member(:field) do
        entered << true
        release.pop
        :stale
      end
    end
    entered.pop
    world.advance { nil }
    joined(spawn { world.member(:field) { :fresh } })
    release << true

    expect(joined(stale)).to eq(:fresh)
    expect(written).to eq([:fresh])
  end

  it "replaces a field when the epoch and the field are the ones read, and leaves it otherwise" do
    world.member(:field) { :first }
    epoch = world.current

    world.replace(:field, epoch, :first) { :second }
    expect(field).to eq(:second)

    world.replace(:field, epoch, :first) { :third }
    expect(field).to eq(:second)

    world.advance { nil }
    world.replace(:field, epoch, :second) { :fourth }
    expect(field).to eq(:second)
  end

  it "answers each move of the epoch once" do
    expect(world.newly_moved?).to be(false)
    2.times { world.advance { nil } }

    expect(world.newly_moved?).to be(true)
    expect(world.newly_moved?).to be(false)
  end

  it "lets a waiting reader build when the build it waited on raised, though the builder's thread lives on" do
    entered = Queue.new
    release = Queue.new
    linger = Queue.new
    failing = spawn do
      world.member(:field) do
        entered << true
        release.pop
        raise "build failed"
      end
    rescue RuntimeError
      linger.pop
    end
    entered.pop
    waiting = spawn { world.member(:field) { :rebuilt } }
    Thread.pass until waiting.stop?
    release << true

    expect(joined(waiting)).to eq(:rebuilt)
    expect(failing).to be_alive
    linger << true
  end

  # A forked child has only the thread that forked: a build another thread was running is never finished there.
  it "does not wait, in a forked child, on a build another thread of the parent was running" do
    skip "fork is unavailable" unless Process.respond_to?(:fork)

    stale, release = held_build(:parent)
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      writer.write(world.member(:field) { :child }.to_s)
    ensure
      exit!(0)
    end
    writer.close
    answer = reader.read if reader.wait_readable(30)
    release << true

    expect(answer).to eq("child")
    expect(joined(stale)).to eq(:parent)
  ensure
    reader&.close
    reap(pid) if pid
  end

  def reap(pid)
    Process.kill(:KILL, pid)
  rescue Errno::ESRCH
    nil
  ensure
    Process.wait(pid)
  end
end
