# frozen_string_literal: true

require 'base64'
require 'json'
require 'openssl'
require_relative 'errors'

module VelaApi
  # Stateless, signed, expiring plan token. It holds no secret: only what was previewed (project, actor, policy
  # hash, resolved operations). The HMAC stops anyone from editing it.
  class PlanToken
    MIN_SECRET = 32

    def initialize(secret)
      raise ArgumentError, "VELA_API_SECRET must be at least #{MIN_SECRET} characters" unless secret.is_a?(String) && secret.length >= MIN_SECRET

      @secret = secret
    end

    def sign(payload)
      body = b64(JSON.generate(payload))
      "#{body}.#{b64(mac(body))}"
    end

    # Returns the payload or raises invalid_request. Expiry is checked by the caller (it owns the clock).
    def verify(token)
      body, sig = token.to_s.split('.', 2)
      raise bad unless body && sig && !sig.empty?

      expected = mac(body)
      given = Base64.urlsafe_decode64(sig)
      raise bad unless given.bytesize == expected.bytesize && OpenSSL.fixed_length_secure_compare(given, expected)

      JSON.parse(Base64.urlsafe_decode64(body))
    rescue ArgumentError, JSON::ParserError
      raise bad
    end

    private

    def mac(body)
      OpenSSL::HMAC.digest('SHA256', @secret, body)
    end

    def b64(str)
      Base64.urlsafe_encode64(str, padding: false)
    end

    def bad
      Error.new('invalid_request', 'The plan is not valid. Preview the change again.')
    end
  end
end
