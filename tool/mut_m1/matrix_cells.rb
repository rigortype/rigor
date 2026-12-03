# frozen_string_literal: true

# 135-M1 (#3557), O14: every row of the 135-M0 soundness matrix as the engine answers it now, written as JSON.
# Run once per arm and diff the two files:
#
#   MUT_M1_OUT=tmp/cells-base.json bundle exec rspec tool/mut_m1/matrix_cells.rb </dev/null
#   RIGOR_MUT_ARM=proto MUT_M1_OUT=tmp/cells-proto.json bundle exec rspec tool/mut_m1/matrix_cells.rb </dev/null
#
# It asserts only that the witness and the sentinel ran, so a cell is never read off a run that analysed nothing.
require "spec_helper"
require "json"
require_relative "../../spec/support/mut_soundness_matrix"

RSpec.describe "135-M1 matrix cells", type: :runner do
  include MutSoundnessMatrix

  cells = []

  MutSoundnessMatrix.rows.each do |row|
    it "computes #{row['id']}" do
      w = witness(row)
      e = engine(row)
      expect(w[:ok]).to be(true)
      expect(e[:sentinel]).to be(true)
      cells << {
        id: row["id"], group: row["group"], from: Array(row["from"]), record: row["record"], pinned: row["state"],
        kind: computed_kind(row), fires: fired_at(row), dumps: e[:dumps], ruby: w[:dumps], verdicts: dump_verdicts(row)
      }
    end
  end

  after(:all) do
    File.write(ENV.fetch("MUT_M1_OUT"), JSON.pretty_generate(cells))
  end
end
