module Audit
  def self.record = puts("called from #{caller_locations(1, 1).first.label}")
end

class Job
  def perform
    Audit.record
    "done"
  end
end

puts Job.new.perform
