class Banner
  def label = "method"

  def show
    title = "local"
    [title, label].join(" ")
  end
end

puts Banner.new.show
