# frozen_string_literal: true

# Issues #3369 / #3368 — the `send_target` entry of the call ladder: a literal `send`'s target asks the
# top-level-def rung and the overriding-def rung ahead of the dispatcher, as a plain call does. Before the
# fix `send(:format, "x")` read `Kernel#format`'s `String` where the project top-level `def format` answers
# `1`, and `sub.send(:target)` read a project ancestor's `-> nil` declaration where `sub.target` reads the
# subclass's own `def`. The rung examples carry a control line that must still fire, so clean lines are
# pinned against a blanket silence; the alias-floor examples pin the argument alignment itself (each
# call with fresh locals), through the top-level rung, the overriding rung, and the
# user-method fallback an undeclared receiver reaches.

require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/configuration"

RSpec.describe "literal send asks the top-level-def and overriding-def rungs (#3369, #3368)" do
  def diagnostics(source, sig: nil)
    FileUtils.mkdir_p("lib")
    File.write(File.join("lib", "t.rb"), source)
    if sig
      FileUtils.mkdir_p("sig")
      File.write(File.join("sig", "base.rbs"), sig)
    end
    configuration = Rigor::Configuration.new(
      Rigor::Configuration::DEFAULTS.merge("paths" => %w[lib], "workers" => 0)
    )
    result = guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil), %w[lib])
    result.diagnostics.map { |d| [d.line, d.qualified_rule] }
  end

  around do |example|
    Dir.mktmpdir("rigor-literal-send-rungs-") { |dir| Dir.chdir(dir) { example.run } }
  end

  it "answers a bare send from the top-level def a plain call answers from (#3369)" do
    source = <<~RUBY
      def format(x) = 1

      format("x").bit_length
      send(:format, "x").bit_length
      public_send(:format, "x").bit_length
      send(:format, "x").upcase
    RUBY

    expect(diagnostics(source)).to eq([[6, "call.undefined-method"]])
  end

  it "binds the top-level def's parameters to the send's own arguments, not its selector (#3369)" do
    source = <<~RUBY
      def shout(x) = x.upcase

      shout("a").size
      send(:shout, "a").size
      send(:shout, "a").bit_length
    RUBY

    expect(diagnostics(source)).to eq([[5, "call.undefined-method"]])
  end

  it "answers a send from the receiver's own overriding def over an ancestor's declaration (#3368)" do
    # `Sub` is declared (without `target`) so the dispatcher answers the ancestor's `-> nil` for a Sub
    # receiver: without the declaration the dispatcher declines and the user-method fallback answers the
    # same body the overriding rung reads, and the example would pass with the rung removed.
    sig = <<~RBS
      class Base
        def target: () -> nil
      end

      class Sub < Base
      end
    RBS
    source = <<~RUBY
      class Base
        def target = nil
      end

      class Sub < Base
        def target = "real"
      end

      Sub.new.target.upcase
      Sub.new.send(:target).upcase
      Sub.new.public_send(:target).upcase
      Base.new.send(:target).upcase
    RUBY

    expect(diagnostics(source, sig: sig)).to eq([[12, "call.undefined-method"]])
  end

  # Issue #3369 (review round 2) — a send target's body is re-typed with the target's argument types
  # against the OUTER send node's N+1 argument nodes, so the shared-argument floor landed one slot
  # late: a stale floored shape fired here, and an unshared last parameter was over-floored silent.
  # Each source makes one call with fresh locals (a call widens the locals it took).
  it "floors a shared top-level argument in its own slot, as the plain call does" do
    source = <<~RUBY
      def growh(x, y, z)
        y[:zz] = 5
        x
      end

      h1 = { k: 1 }
      w1 = { w: 0 }
      send(:growh, h1, h1, w1)[:zz].bit_length
    RUBY

    expect(diagnostics(source)).to eq([])
  end

  it "does not floor an unshared last top-level argument, as the plain call does not" do
    source = <<~RUBY
      def m3z(x, y, z) = z

      a1 = [1, 2]
      c1 = [3, 4]
      send(:m3z, a1, a1, c1).first.nope
    RUBY

    expect(diagnostics(source)).to eq([[5, "call.undefined-method"]])
  end

  it "floors a shared overriding argument in its own slot, as the plain call does" do
    sig = <<~RBS
      class Base
        def target: (untyped, untyped, untyped) -> untyped
      end

      class Sub < Base
      end
    RBS
    source = <<~RUBY
      class Sub < Base
        def target(x, y, z)
          y[:zz] = 5
          x
        end
      end

      h1 = { k: 1 }
      w1 = { w: 0 }
      Sub.new.send(:target, h1, h1, w1)[:zz].bit_length
    RUBY

    expect(diagnostics(source, sig: sig)).to eq([])
  end

  # The same alignment through the user-method fallback: with no declaration of the receiver, a send
  # target falls past the dispatcher to that rung with the outer node — floors land in their slots.
  it "floors a shared user-method argument in its own slot, as the plain call does" do
    source = <<~RUBY
      class PBox
        def mrg(x, y, z)
          y[:zz] = 5
          x
        end
      end

      h1 = { k: 1 }
      w1 = { w: 0 }
      PBox.new.mrg(h1, h1, w1)[:zz].bit_length
      h2 = { k: 1 }
      w2 = { w: 0 }
      PBox.new.send(:mrg, h2, h2, w2)[:zz].bit_length
    RUBY

    expect(diagnostics(source)).to eq([])
  end

  it "does not floor an unshared last user-method argument, as the plain call does not" do
    source = <<~RUBY
      class PBox2
        def m3u(x, y, z) = z
      end

      a1 = [1, 2]
      c1 = [3, 4]
      PBox2.new.send(:m3u, a1, a1, c1).first.nope
    RUBY

    expect(diagnostics(source)).to eq([[7, "call.undefined-method"]])
  end
end
