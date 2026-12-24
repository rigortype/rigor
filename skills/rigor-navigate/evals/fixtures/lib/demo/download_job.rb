# frozen_string_literal: true

module Demo
  class DownloadJob
    def initialize(exporter)
      @exporter = exporter
    end

    def run(format)
      @exporter.public_send("export_#{format}")
    end
  end
end
