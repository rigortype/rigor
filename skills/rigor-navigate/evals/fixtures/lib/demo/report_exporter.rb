# frozen_string_literal: true

module Demo
  class ReportExporter
    def initialize(rows)
      @rows = rows
    end

    def export(format)
      public_send("export_#{format}")
    end

    def export_csv
      @rows.map { |row| row.join(",") }.join("\n")
    end

    def export_tsv
      @rows.map { |row| row.join("\t") }.join("\n")
    end
  end
end
