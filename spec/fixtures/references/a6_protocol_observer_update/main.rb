require_relative "vendor/observable/observable"

class Ticker
  include Observable

  def tick(price)
    changed
    notify_observers(price)
  end
end

class Display
  def update(price) = puts("price: #{price}")
end

ticker = Ticker.new
ticker.add_observer(Display.new)
ticker.tick(10)
Display.new.update(5)
