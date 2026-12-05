# frozen_string_literal: true

require "spec_helper"
require "fileutils"
require "tmpdir"

require "rigor/analysis/runner"
require "rigor/configuration"

# Issue #1311, settled by 135-S2 (#3719): `chunk`, `chunk_while`, `slice_when`, `slice_before` and `slice_after` on an
# Array, a Hash, a Set, a Range or an Enumerator answer an Enumerator that keeps the block and runs it only when the
# Enumerator is consumed. `ENUMERABLE_NON_ESCAPING` listed them for those receivers, so a local the block writes kept
# its value from before the call, and a guard on it folded. They now classify `:unknown`, as they already did on the
# streams (`stream_enumerable_block_escape_spec.rb`).
RSpec.describe "deferred Enumerable blocks on the collections (#1311)", type: :runner do
  def always_truthy_lines(source)
    Dir.mktmpdir("rigor-collection-deferred-") do |tmpdir|
      FileUtils.mkdir_p(File.join(tmpdir, "lib"))
      File.write(File.join(tmpdir, "lib", "chunks.rb"), source)
      Dir.chdir(tmpdir) do
        configuration = Rigor::Configuration.new("paths" => ["lib"])
        result = guarded_run(Rigor::Analysis::Runner.new(configuration: configuration, cache_store: nil))
        result.diagnostics.select { |d| d.rule == "flow.always-truthy-condition" }.map(&:line)
      end
    end
  end

  # The line of the last `hit ? :yes : :no`, `eager_hit?`'s guard.
  def eager_guard_line(source)
    source.lines.rindex { |line| line.include?("hit ? :yes : :no") } + 1
  end

  # The block runs when `to_a` consumes the Enumerator, after `armed` has changed, so `hit` is `true` at runtime and
  # both methods answer `:yes`. `eager_hit?` is the positive control: `each_with_index` runs its block inside the call,
  # before `armed` changes, so `hit` is really `false` there and the rule must still fire on its guard.
  let(:source) do
    <<~RUBY
      # frozen_string_literal: true

      class Chunks
        def array_chunk_hit?
          armed = false
          hit = false
          chunks = %w[a b c].chunk { |_l| hit = armed }
          armed = true
          chunks.to_a
          hit ? :yes : :no
        end

        def hash_slice_when_hit?
          armed = false
          hit = false
          slices = { a: 1, b: 2 }.slice_when { |_x, _y| hit = armed }
          armed = true
          slices.to_a
          hit ? :yes : :no
        end

        def eager_hit?
          armed = false
          hit = false
          %w[a b c].each_with_index { |_l, _i| hit = armed }
          armed = true
          hit ? :yes : :no
        end
      end
    RUBY
  end

  it "reads no chunk or slice_when block on an Array or a Hash as if it ran during the call" do
    expect(always_truthy_lines(source)).to eq([eager_guard_line(source)])
  end
end
