# frozen_string_literal: true

require_relative "plugin_boundary"

# ADR-128 WD4 — switches the plugin-boundary recorder on for a whole rspec run and fails the run at its end when a
# bundled plugin reached past the plugin-facing interfaces. Loaded by `spec_helper.rb` only when
# `RIGOR_PLUGIN_BOUNDARY` is set, because a `TracePoint` over every call roughly doubles a run's time.
# `make test-integration-plugins` sets it; `bin/verify-changed` does not, so CI is the gate. `spec_helper.rb`
# requires every `support/` file, so the guard below is what keeps the hooks off in an ordinary run.
#
# It records nothing from the default suite, whose plugin specs use fixture plugins outside `plugins/` and
# `examples/`; its coverage is whatever the plugin integration specs in the run exercise.
#
# `RIGOR_PLUGIN_BOUNDARY_REQUIRE_CALLS=1` also fails the run when the recorder saw no plugin->engine call. A narrow run
# leaves it unset, because an engine-silent plugin's spec legitimately records none. `make test-integration-plugins`
# runs its files in binpacker's worker processes, one rspec run per batch, where a batch of engine-silent specs is such
# a narrow run: it sets `RIGOR_PLUGIN_BOUNDARY_CALLS_DIR` instead, each run writes its count of calls there, and the
# target fails when the counts of the whole run sum to zero.
return unless ENV["RIGOR_PLUGIN_BOUNDARY"]

RSpec.configure do |config|
  recorder = PluginBoundary::Recorder.new
  require_calls = ENV["RIGOR_PLUGIN_BOUNDARY_REQUIRE_CALLS"] == "1"
  calls_dir = ENV.fetch("RIGOR_PLUGIN_BOUNDARY_CALLS_DIR", nil)

  config.before(:suite) { recorder.start }
  config.after(:suite) do
    recorder.stop
    config.reporter.message("plugin-boundary gate: #{recorder.calls.size} distinct plugin->engine call(s) recorded")
    File.write(File.join(calls_dir, "#{Process.pid}-#{Time.now.to_f}.count"), "#{recorder.calls.size}\n") if calls_dir
    PluginBoundary.check!(recorder, require_calls: require_calls)
  end
end
