# frozen_string_literal: true

require 'digest'
require 'json'
require 'socket'
require 'timeout'
require 'uri'
require_relative 'core'
require_relative 'gitlab'
require_relative 'version'

module VelaApi
  # REST adapter over Core. `Rest#call` is a pure function (method, path, headers, body) -> [status, headers, body],
  # so it is tested without a socket. `Server` is a small stdlib HTTP/1.1 listener around it; run it behind a
  # reverse proxy that terminates TLS.
  class Rest
    MAX_BODY = 256 * 1024
    RATE_LIMIT = 120 # requests per minute per token
    JSON_TYPE = { 'Content-Type' => 'application/json; charset=utf-8', 'Cache-Control' => 'no-store' }.freeze
    PROBLEM_TYPE = { 'Content-Type' => 'application/problem+json; charset=utf-8', 'Cache-Control' => 'no-store' }.freeze

    ROUTES = [
      ['GET', %r{\A/api/v1/projects/([^/]+)\z}, 'status'],
      ['GET', %r{\A/api/v1/projects/([^/]+)/rules\z}, 'list_rules'],
      ['POST', %r{\A/api/v1/projects/([^/]+)/explain\z}, 'explain'],
      ['POST', %r{\A/api/v1/projects/([^/]+)/changes\z}, 'preview_change'],
      ['POST', %r{\A/api/v1/projects/([^/]+)/changes/apply\z}, 'apply_change'],
      ['GET', %r{\A/api/v1/projects/([^/]+)/audit\z}, 'audit'],
      ['GET', %r{\A/api/v1/projects/([^/]+)/encryption\z}, 'encryption_status']
    ].freeze

    # config: gitlab_url, service_token (optional), secret, audit_log. clock is injectable for tests.
    def initialize(config, clock: -> { Time.now }, gitlab_factory: nil)
      @config = config
      @clock = clock
      @factory = gitlab_factory || ->(token) { Gitlab.new(config.fetch(:gitlab_url), token) }
      @service = config[:service_token] ? @factory.call(config[:service_token]) : nil
      @hits = Hash.new { |h, k| h[k] = [] }
      @mutex = Mutex.new
    end

    def call(method, path, headers, body)
      path = path.to_s.split('?', 2).first.to_s.chomp('/').then { |p| p.empty? ? '/' : p }
      return json(200, status: 'ok') if method == 'GET' && path == '/healthz'
      return json(200, version: VERSION, api: 'v1') if method == 'GET' && path == '/version'

      route = ROUTES.find { |m, re, _| m == method && re.match?(path) }
      raise Error.new('not_found', 'No such route') unless route

      token = bearer(headers)
      throttle!(token)
      raise Error.new('too_large', 'Request body is too large') if body.to_s.bytesize > MAX_BODY

      args = method == 'POST' ? parse_body(body) : {}
      project = URI.decode_www_form_component(route[1].match(path)[1])
      core = Core.new(gitlab: @factory.call(token), service: @service, secret: @config.fetch(:secret), audit_log: @config[:audit_log], clock: @clock)
      json(200, core.call(route[2], project, args))
    rescue Error => e
      [e.status, PROBLEM_TYPE, JSON.generate(e.to_problem)]
    rescue StandardError => e
      warn "vela-api: #{e.class}" # class only: a message could carry a path or a name
      [500, PROBLEM_TYPE, JSON.generate(type: 'about:blank', title: 'internal_error', status: 500, code: 'internal_error', detail: 'Unexpected error')]
    end

    private

    def json(status, hash)
      [status, JSON_TYPE, JSON.generate(hash)]
    end

    def bearer(headers)
      value = headers.transform_keys(&:downcase)['authorization'].to_s
      m = value.match(/\ABearer\s+(\S+)\z/i)
      raise Error.new('unauthenticated', 'Send your GitLab token as Authorization: Bearer <token>') unless m

      m[1]
    end

    def parse_body(body)
      return {} if body.to_s.strip.empty?

      data = JSON.parse(body)
      raise Error.new('invalid_request', 'The body must be a JSON object') unless data.is_a?(Hash)

      data
    rescue JSON::ParserError
      raise Error.new('invalid_request', 'The body is not valid JSON')
    end

    def throttle!(token)
      key = Digest::SHA256.hexdigest(token)
      now = @clock.call.to_f
      @mutex.synchronize do
        hits = @hits[key]
        hits.reject! { |t| t < now - 60 }
        raise Error.new('rate_limited', 'Too many requests. Try again in a minute.') if hits.size >= RATE_LIMIT

        hits << now
        @hits.delete_if { |_, v| v.empty? } if @hits.size > 10_000
      end
    end
  end

  # Small HTTP/1.1 listener: one thread per connection, Connection: close, bounded headers and body, read timeouts.
  class Server
    MAX_HEADER_LINES = 64
    MAX_LINE = 8192
    MAX_THREADS = 32
    TIMEOUT = 10
    REASONS = { 200 => 'OK', 400 => 'Bad Request', 401 => 'Unauthorized', 403 => 'Forbidden', 404 => 'Not Found', 409 => 'Conflict',
                410 => 'Gone', 413 => 'Payload Too Large', 422 => 'Unprocessable Entity', 429 => 'Too Many Requests',
                500 => 'Internal Server Error', 502 => 'Bad Gateway' }.freeze

    def initialize(app, host: '127.0.0.1', port: 8787)
      @app = app
      @server = TCPServer.new(host, port)
      @slots = SizedQueue.new(MAX_THREADS)
    end

    def port
      @server.addr[1]
    end

    def run
      loop do
        sock = begin
          @server.accept
        rescue IOError
          break # the listener was closed
        end
        @slots.push(true)
        Thread.new(sock) do |s|
          serve(s)
        ensure
          @slots.pop
        end
      end
    end

    def close
      @server.close
    end

    def serve(sock)
      method, path, headers, body = read_request(sock)
      status, hdrs, payload = @app.call(method, path, headers, body)
      write(sock, status, hdrs, payload)
    rescue Error => e
      write(sock, e.status, Rest::PROBLEM_TYPE, JSON.generate(e.to_problem))
    rescue IOError, SystemCallError, Timeout::Error
      nil
    ensure
      sock.close unless sock.closed?
    end

    private

    def read_request(sock)
      line = read_line(sock)
      method, target, version = line.split(' ', 3)
      raise Error.new('invalid_request', 'Bad request line') unless method && target && version.to_s.start_with?('HTTP/1.')

      headers = {}
      MAX_HEADER_LINES.times do
        l = read_line(sock)
        return [method, target, headers, read_body(sock, headers)] if l.empty?

        k, v = l.split(':', 2)
        raise Error.new('invalid_request', 'Bad header') unless v

        headers[k.strip.downcase] = v.strip
      end
      raise Error.new('invalid_request', 'Too many headers')
    end

    def read_line(sock)
      line = Timeout.timeout(TIMEOUT) { sock.gets("\n", MAX_LINE + 1) }
      raise IOError, 'closed' if line.nil?
      raise Error.new('invalid_request', 'Line too long') if line.bytesize > MAX_LINE

      line.chomp
    end

    def read_body(sock, headers)
      raise Error.new('invalid_request', 'Chunked bodies are not supported') if headers['transfer-encoding']

      len = headers['content-length']
      return '' unless len

      n = Integer(len, exception: false)
      raise Error.new('invalid_request', 'Bad Content-Length') unless n && n >= 0
      raise Error.new('too_large', 'Request body is too large') if n > Rest::MAX_BODY

      Timeout.timeout(TIMEOUT) { sock.read(n) } || ''
    end

    def write(sock, status, headers, payload)
      head = headers.merge('Content-Length' => payload.bytesize.to_s, 'Connection' => 'close', 'X-Content-Type-Options' => 'nosniff')
      sock.write("HTTP/1.1 #{status} #{REASONS.fetch(status, 'Status')}\r\n#{head.map { |k, v| "#{k}: #{v}" }.join("\r\n")}\r\n\r\n#{payload}")
    end
  end
end
