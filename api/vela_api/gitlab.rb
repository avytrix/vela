# frozen_string_literal: true

require 'json'
require 'net/http'
require 'openssl'
require 'uri'
require_relative 'errors'

module VelaApi
  # Minimal GitLab REST client. One instance = one token. The token is never put in an error message.
  class Gitlab
    ATTEMPTS = 3
    PAGE = 100
    MAX_PAGES = 50

    def initialize(base, token, sleeper: Kernel.method(:sleep))
      raise Error.new('unauthenticated', 'A GitLab token is required') if token.to_s.empty?

      @base = URI(base.to_s.sub(%r{/+\z}, ''))
      raise ArgumentError, 'GitLab URL must be http(s)' unless %w[http https].include?(@base.scheme)

      @token = token
      @sleeper = sleeper
    end

    # Parsed JSON; nil when the status is in `missing`. 401 and 403 are errors unless listed in `missing`.
    def get(path, missing: [404])
      parse(request(Net::HTTP::Get, path, nil, missing))
    end

    # Raw body text (a file), nil when missing.
    def get_raw(path, missing: [404])
      request(Net::HTTP::Get, path, nil, missing)
    end

    def put(path, body)
      parse(request(Net::HTTP::Put, path, body, []))
    end

    def post(path, body)
      parse(request(Net::HTTP::Post, path, body, []))
    end

    def get_all(path)
      out = []
      (1..MAX_PAGES).each do |page|
        sep = path.include?('?') ? '&' : '?'
        rows = get("#{path}#{sep}per_page=#{PAGE}&page=#{page}", missing: [])
        raise Error.new('backend_unavailable', 'GitLab returned an unexpected list') unless rows.is_a?(Array)

        out.concat(rows)
        return out if rows.size < PAGE
      end
      raise Error.new('backend_unavailable', 'GitLab list is too long to read safely')
    end

    private

    def parse(text)
      text.nil? ? nil : JSON.parse(text)
    rescue JSON::ParserError
      raise Error.new('backend_unavailable', 'GitLab returned something that is not JSON')
    end

    # Only reads are retried (a brief outage or a 5xx); a write is tried once so it can never apply twice.
    def request(klass, path, body, missing)
      retryable = klass == Net::HTTP::Get
      attempt = 0
      res = nil
      loop do
        attempt += 1
        begin
          res = perform(klass, path, body)
          break unless res.code.to_i >= 500 && retryable && attempt < ATTEMPTS
        rescue Timeout::Error, SystemCallError, IOError, SocketError, OpenSSL::SSL::SSLError
          raise Error.new('backend_unavailable', 'GitLab could not be reached') unless retryable && attempt < ATTEMPTS
        end
        @sleeper.call(0.5 * attempt)
      end
      code = res.code.to_i
      return res.body if (200..299).cover?(code)
      return nil if missing.include?(code)

      raise Error.new('unauthenticated', 'GitLab did not accept the token') if code == 401
      raise Error.new('forbidden', 'GitLab says this token may not do that') if code == 403
      raise Error.new('not_found', 'Not found') if code == 404
      raise Error.new('invalid_request', "GitLab refused the request (#{code})") if [400, 422].include?(code)

      raise Error.new('backend_unavailable', "GitLab answered #{code}")
    end

    def perform(klass, path, body)
      uri = URI("#{@base}/api/v4#{path}")
      req = klass.new(uri, { 'PRIVATE-TOKEN' => @token, 'Accept' => 'application/json' })
      if body
        req['Content-Type'] = 'application/json'
        req.body = JSON.generate(body)
      end
      Net::HTTP.start(uri.host, uri.port, use_ssl: uri.scheme == 'https', open_timeout: 5, read_timeout: 15) { |h| h.request(req) }
    end
  end
end
