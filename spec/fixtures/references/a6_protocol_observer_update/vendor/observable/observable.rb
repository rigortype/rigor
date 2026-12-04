# A stand-in for the `observer` gem's Observable, which calls a listener's method by a default name.
module Observable
  def add_observer(observer, func = :update)
    raise NoMethodError, "observer does not respond to `#{func}'" unless observer.respond_to?(func)

    (@observers ||= {})[observer] = func
  end

  def changed(state = true) = @changed = state

  def notify_observers(*args)
    return unless @changed

    @observers&.each { |observer, func| observer.public_send(func, *args) }
    @changed = false
  end
end
