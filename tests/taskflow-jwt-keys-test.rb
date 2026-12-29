# frozen_string_literal: true

require_relative "../scripts/taskflow-jwt-keys"

keys = TaskflowJWTKeys
pair = OpenSSL::PKey::RSA.generate(3072)
small = OpenSSL::PKey::RSA.generate(2048)
data = { keys::PRIVATE => keys.encode(pair.private_to_der), keys::PUBLIC => keys.encode(pair.public_to_der) }
abort "valid pair rejected" unless keys.validate(data) == 3072

{
  "missing outer base64" => { keys::PRIVATE => Base64.strict_encode64(pair.private_to_der) },
  "invalid base64" => { keys::PRIVATE => "#{data.fetch(keys::PRIVATE)}\n" },
  "PKCS#1 private key" => { keys::PRIVATE => keys.encode(pair.to_der) },
  "public-only private key" => { keys::PRIVATE => keys.encode(pair.public_to_der) },
  "private key in public field" => { keys::PUBLIC => keys.encode(pair.private_to_der) },
  "mismatched pair" => { keys::PUBLIC => keys.encode(small.public_to_der) },
  "undersized pair" => { keys::PRIVATE => keys.encode(small.private_to_der), keys::PUBLIC => keys.encode(small.public_to_der) }
}.each do |label, override|
  begin
    keys.validate(data.merge(override))
  rescue TaskflowJWTKeys::Invalid
    next
  end
  abort "accepted #{label}"
end
puts "OK TaskFlow JWT key format tests"
