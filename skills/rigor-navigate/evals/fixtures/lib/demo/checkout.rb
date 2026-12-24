# frozen_string_literal: true

require_relative "invoice"
require_relative "report_exporter"

module Demo
  class Checkout
    def receipt(lines)
      invoice = Invoice.new(1, lines)
      "paid #{invoice.total}"
    end

    def download(rows)
      ReportExporter.new(rows).export(:tsv)
    end

    def audit_row(entry)
      [entry.total, entry.reference_code]
    end
  end
end
