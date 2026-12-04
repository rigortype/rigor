class Vault
  HIDDEN = %w[secret code].join("_").to_sym

  def secret_code = "1234"
  def reveal = secret_code

  private HIDDEN
end

puts Vault.new.reveal
