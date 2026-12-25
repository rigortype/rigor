Thread.new { sleep 200; Thread.list.each { |t| $stderr.puts "== #{t.inspect}", t.backtrace }; $stderr.flush }
