require_relative "lib/settings"
require_relative "vendor/ini_loader/ini_loader"

settings = IniLoader.load(File.join(__dir__, "config/app.ini"), into: Settings.new)
puts settings.host
puts settings.port
settings.host = "localhost"
puts settings.host
