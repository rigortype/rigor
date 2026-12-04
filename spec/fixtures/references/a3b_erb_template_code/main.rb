require "erb"

class Page
  def heading = "Welcome"

  def render
    ERB.new(<<~T).result(binding)
      <h1><%= heading %></h1>
    T
  end
end

puts Page.new.render
puts Page.new.heading
