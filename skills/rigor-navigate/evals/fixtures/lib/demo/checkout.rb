# frozen_string_literal: true

require_relative "invoice"
require_relative "report_exporter"
require_relative "download_job"

module Demo
  class Checkout
    def receipt(lines)
      invoice = Invoice.new(1, lines)
      "paid #{invoice.total}"
    end

    def download(rows)
      DownloadJob.new(ReportExporter.new(rows)).run(:tsv)
    end

    def audit_row(entry)
      [entry.total, entry.reference_code]
    end
  end
end
