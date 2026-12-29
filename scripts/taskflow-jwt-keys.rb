# frozen_string_literal: true

require "base64"
require "openssl"
require "open3"
require "tempfile"
require "yaml"

module TaskflowJWTKeys
  PATH = "gitops/apps/taskflow/taskflow-jwt-secrets.yaml"
  PRIVATE = "APP_RSA_PRIVATE_KEY"
  PUBLIC = "APP_RSA_PUBLIC_KEY"
  MIN_BITS = 3072
  class Invalid < StandardError; end

  def self.encode(der)
    Base64.strict_encode64(Base64.strict_encode64(der))
  end

  def self.validate(data)
    private_der, public_der = [PRIVATE, PUBLIC].map do |field|
      value = data[field]
      raise Invalid, "#{field} is missing" unless value.is_a?(String)

      begin
        Base64.strict_decode64(Base64.strict_decode64(value))
      rescue ArgumentError
        raise Invalid, "#{field} must have two strict base64 layers"
      end
    end
    private_key = OpenSSL::PKey.read(private_der)
    public_key = OpenSSL::PKey.read(public_der)
    unless private_key.is_a?(OpenSSL::PKey::RSA) && private_key.private? &&
           private_key.private_to_der == private_der
      raise Invalid, "#{PRIVATE} must be PKCS#8 RSA private DER"
    end
    unless public_key.is_a?(OpenSSL::PKey::RSA) && public_key.public_to_der == public_der
      raise Invalid, "#{PUBLIC} must be SPKI RSA public DER"
    end
    raise Invalid, "RSA public and private keys do not match" unless private_key.public_to_der == public_der
    raise Invalid, "RSA key must be at least #{MIN_BITS} bits" if private_key.n.num_bits < MIN_BITS

    private_key.n.num_bits
  rescue OpenSSL::OpenSSLError
    raise Invalid, "invalid RSA key DER"
  end

  def self.sops(*args, input: "")
    output, _, status = Open3.capture3("sops", *args, stdin_data: input)
    raise Invalid, "SOPS #{args.first} failed; check the workstation identity and repository configuration" unless status.success?

    output
  end

  def self.read_secret(text)
    doc = YAML.safe_load(text)
    unless doc.is_a?(Hash) && doc["kind"] == "Secret" &&
           doc.dig("metadata", "name") == "taskflow-jwt-keys" &&
           doc.dig("metadata", "namespace") == "taskflow" && doc["data"].is_a?(Hash) &&
           !doc.key?("stringData")
      raise Invalid, "expected the taskflow/taskflow-jwt-keys Secret with data"
    end
    doc
  end

  def self.run(mode)
    Dir.chdir(File.expand_path("..", __dir__))
    original = File.binread(PATH)
    doc = read_secret(sops("decrypt", PATH))
    return validate(doc.fetch("data")) if mode == "check"

    key = OpenSSL::PKey::RSA.generate(MIN_BITS)
    data = doc.fetch("data")
    data[PRIVATE] = encode(key.private_to_der)
    data[PUBLIC] = encode(key.public_to_der)
    bits = validate(data)
    encrypted = sops("encrypt", "--filename-override", PATH, input: YAML.dump(doc))
    envelope = read_secret(encrypted)
    recipient = YAML.safe_load(File.read(".sops.yaml")).fetch("creation_rules").first.fetch("age")
    unless envelope.dig("sops", "mac").to_s.start_with?("ENC[") &&
           Array(envelope.dig("sops", "age")).any? { |age| age["recipient"] == recipient } &&
           envelope.fetch("data").values.all? { |value| value.to_s.start_with?("ENC[") }
      raise Invalid, "SOPS output is not encrypted for the configured recipient"
    end

    Tempfile.create([".jwt-", "-secrets.yaml"], File.dirname(PATH)) do |file|
      file.write(encrypted)
      file.close
      verified = read_secret(sops("decrypt", file.path))
      raise Invalid, "SOPS round trip changed the Secret" unless verified == doc
      raise Invalid, "Secret changed during rotation; retry" unless File.binread(PATH) == original

      File.rename(file.path, PATH)
    end
    bits
  end
end

if $PROGRAM_NAME == __FILE__
  abort "Usage: ruby scripts/taskflow-jwt-keys.rb check|rotate" unless ARGV.length == 1 && %w[check rotate].include?(ARGV.first)

  begin
    bits = TaskflowJWTKeys.run(ARGV.first)
    puts "OK TaskFlow JWT Secret: #{bits}-bit PKCS#8/SPKI RSA pair"
  rescue TaskflowJWTKeys::Invalid => e
    abort "ERROR #{e.message}"
  rescue Psych::Exception, SystemCallError, OpenSSL::OpenSSLError, KeyError
    abort "ERROR could not read, generate or update the TaskFlow JWT Secret"
  end
end
