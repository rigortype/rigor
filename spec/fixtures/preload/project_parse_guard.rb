# frozen_string_literal: true

require "rigor/source/project_parse"

# Test-only record of every `Rigor::Source::ProjectParse` parse (issue #4123). A reader that holds no configuration
# reads the target installed on its thread, and a missing install is silent: the parse is for Prism's default version.
#
# Loaded with `ruby -r` into a child process, whose `RIGOR_PROJECT_PARSE_LOG` names the file it appends to: one line a
# parse, `<caller>\t<target>`, where the target is `MISSING` when nothing is installed and the caller named no
# version, then the stack beneath the parse. A file, so that a forked worker and a thread that swallows an error
# report too. Never loaded into the suite's own process.
module ProjectParseGuard
  LOG = ENV.fetch("RIGOR_PROJECT_PARSE_LOG")
  ROOT = "#{File.expand_path('../../..', __dir__)}/".freeze

  # Written out, not `define_method`: a Ractor may not call a method made from a block.
  def parse(source, **options)
    ProjectParseGuard.record(options, target_ruby, caller)
    super
  end

  def parse_file(path, **options)
    ProjectParseGuard.record(options, target_ruby, caller)
    super
  end

  def parse_lex(source, **options)
    ProjectParseGuard.record(options, target_ruby, caller)
    super
  end

  # The caller named is the reader: `Plugin::Base#parse_source` passes the configured target on behalf of one.
  def self.record(options, installed, frames)
    target = options.key?(:version) ? options[:version] || "nil" : installed || "MISSING"
    stack = frames.select { |frame| frame.start_with?("#{ROOT}lib/", "#{ROOT}plugins/") }
                  .map { |frame| frame.delete_prefix(ROOT) }
                  .reject { |frame| frame.start_with?("lib/rigor/plugin/base.rb:") }
    line = [stack.first.to_s[/\A[^:]+/], target, *(stack.first(25) if target == "MISSING")]
    File.write(LOG, "#{line.join("\t")}\n", mode: "a")
  end
end

Rigor::Source::ProjectParse.singleton_class.prepend(ProjectParseGuard)
