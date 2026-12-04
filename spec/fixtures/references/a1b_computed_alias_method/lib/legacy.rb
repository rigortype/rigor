module Legacy
  def self.keep_old_name(klass, old, *parts)
    klass.alias_method(old, parts.join("_"))
  end
end
