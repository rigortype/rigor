# frozen_string_literal: true

require "prism"
require_relative "../../reflective_spelling_matrix"

# Spelling-matrix columns for the flow and frame sites (`$?`, `return` barriers).
module ReflectiveSpellingMatrix
  # Without a scope: no `send` is proved genuine (WD3), so the answer is the syntactic one `DefReturnTyper`'s
  # scope-less callers get.
  column "rigor/inference/return_barrier.rb#SEND_CALLS",
         target: :define_method, args: ":m", program: "class K\n%<prelude>s%<call>s\nend\n" do |_source, node|
    Rigor::Inference::ReturnBarrier.block_call?(node)
  end

  column "rigor/inference/last_status.rb#SENDS", target: :waitall,
                                                 program: "%<prelude>s%<call>s\n" do |_source, node|
    Rigor::Inference::LastStatus.clears?(node)
  end
end
