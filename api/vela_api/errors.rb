# frozen_string_literal: true

module VelaApi
  # One error type for every front end. `code` is stable and goes to clients; the message never holds a token.
  class Error < StandardError
    STATUS = {
      'invalid_request' => 400, 'unauthenticated' => 401, 'forbidden' => 403, 'not_found' => 404,
      'policy_changed' => 409, 'plan_expired' => 410, 'too_large' => 413, 'invalid_rule' => 422,
      'rate_limited' => 429, 'policy_unreadable' => 502, 'backend_unavailable' => 502
    }.freeze

    attr_reader :code

    def initialize(code, message)
      raise ArgumentError, "unknown error code #{code}" unless STATUS.key?(code)

      super(message)
      @code = code
    end

    def status
      STATUS.fetch(code)
    end

    def to_problem
      { type: "https://avytrix.dev/opensource/gitlab-vela/errors/#{code}", title: code, status: status, code: code, detail: message }
    end
  end
end
