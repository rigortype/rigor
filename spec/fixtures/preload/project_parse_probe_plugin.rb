# frozen_string_literal: true

require "rigor/plugin"
require "rigor/source/project_parse"

# A plugin for `project_parse_installs_spec` (issue #4123): it parses through `Rigor::Source::ProjectParse`, naming no
# version, while the project scan compiles template units. The bundled plugins name their own target there
# (`Plugin::Base#parse_source`), so without this reader nothing shows that the scan installs one.
class ProjectParseProbePlugin < Rigor::Plugin::Base
  manifest(id: "project-parse-probe", version: "0.1.0", template_globs: ["app/probes/*.probe"])

  def template_units_for_file(path:, source:) # rubocop:disable Lint/UnusedMethodArgument
    Rigor::Source::ProjectParse.parse(source)
    []
  end
end

Rigor::Plugin.register(ProjectParseProbePlugin)
