# A stand-in for a vendored config gem: each `key = value` line becomes a setter call.
module IniLoader
  def self.load(path, into:)
    File.readlines(path, chomp: true).each do |line|
      key, value = line.split("=", 2).map(&:strip)
      into.public_send("#{key}=", value)
    end
    into
  end
end
