# frozen_string_literal: true

# Source-text and AST positioning utilities.
#
# Anything that maps between a Ruby source buffer and Prism AST nodes belongs here. The contents of this
# namespace deliberately stay independent of the inference engine so that future tooling (LSP, refactoring
# helpers, doc extractors) can reuse the same primitives without dragging in `Rigor::Type`.
module Rigor
  module Source
  end
end

require_relative "source/node_children"
require_relative "source/node_locator"
require_relative "source/node_walker"
require_relative "source/utf8_text"
require_relative "source/literals"
require_relative "source/constant_path"
require_relative "source/parameter_envelope"
require_relative "source/block_parameter"
require_relative "source/prism_node_classes"
require_relative "source/project_parse"
require_relative "source/reflective_call"
