# A stand-in for a doctest gem: it runs each `@example` line of a file's comments and compares the result.
module Doctest
  def self.run(path)
    count = 0
    File.readlines(path, chomp: true).grep(/\A\s*#\s{2,}(.+?)\s*#=>\s*(.+)\z/) do
      code = Regexp.last_match(1)
      expected = Regexp.last_match(2).strip
      actual = TOPLEVEL_BINDING.eval(code).inspect
      raise "#{code}: expected #{expected}, got #{actual}" unless actual == expected
      count += 1
    end
    "examples run: #{count}"
  end
end
