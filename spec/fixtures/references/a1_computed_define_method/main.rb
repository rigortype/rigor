require_relative "lib/person"
require_relative "lib/titles"

Titles.decorate(Employee, "full")
puts Employee.new("Ada", "Lovelace").full_name
