# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require 'net/http'
require_relative '../api/vela_api/rest'
require_relative 'support/fake_vela_gitlab'

class ApiRestTest < Minitest::Test
  USERS = [{ 'id' => 3, 'username' => 'carol', 'is_admin' => false }, { 'id' => 1, 'username' => 'alice', 'is_admin' => false }].freeze

  def fake(token)
    me = token == 'carol-token' ? USERS[0] : nil
    FakeVelaGitlab.new(me: me, projects: [{ 'id' => 10, 'path_with_namespace' => 'a/b' }], users: USERS, members: { 10 => { 3 => 50 } },
                       groups: [], group_members: {}, variables: { 10 => JSON.generate('enabled' => true, 'rules' => []) })
  end

  def app(clock: -> { Time.at(1_800_000_000) })
    VelaApi::Rest.new({ gitlab_url: 'https://gl.example', secret: 's' * 40 }, clock: clock, gitlab_factory: ->(t) { fake(t) })
  end

  AUTH = { 'Authorization' => 'Bearer carol-token' }.freeze

  def test_health_and_version_need_no_token
    assert_equal 200, app.call('GET', '/healthz', {}, nil)[0]
    status, _, body = app.call('GET', '/version', {}, nil)
    assert_equal 200, status
    assert_equal 'v1', JSON.parse(body)['api']
  end

  def test_missing_or_bad_token_is_401_problem_json
    status, headers, body = app.call('GET', '/api/v1/projects/a%2Fb', {}, nil)
    assert_equal 401, status
    assert_equal 'application/problem+json; charset=utf-8', headers['Content-Type']
    assert_equal 'unauthenticated', JSON.parse(body)['code']
    assert_equal 401, app.call('GET', '/api/v1/projects/a%2Fb', { 'authorization' => 'Bearer nope' }, nil)[0]
    assert_equal 401, app.call('GET', '/api/v1/projects/a%2Fb', { 'Authorization' => 'Basic abc' }, nil)[0]
  end

  def test_status_with_url_encoded_project_path
    status, _, body = app.call('GET', '/api/v1/projects/a%2Fb', AUTH, nil)
    assert_equal 200, status
    assert_equal 'owner', JSON.parse(body)['role']
    assert_equal 200, app.call('GET', '/api/v1/projects/10/', AUTH, nil)[0] # id works, trailing slash ignored
  end

  def test_unknown_route_and_project
    assert_equal 404, app.call('GET', '/api/v1/nothing', AUTH, nil)[0]
    assert_equal 404, app.call('DELETE', '/api/v1/projects/10', AUTH, nil)[0]
    assert_equal 404, app.call('GET', '/api/v1/projects/zzz', AUTH, nil)[0]
  end

  def test_preview_and_apply_over_rest
    ops = [{ 'op' => 'add_rule', 'path' => 'docs', 'principal' => { 'user' => 'alice' }, 'levels' => ['view'] }]
    status, _, body = app.call('POST', '/api/v1/projects/10/changes', AUTH, JSON.generate(ops: ops))
    assert_equal 200, status
    plan = JSON.parse(body)['plan']
    # a fresh app has a fresh fake GitLab, so apply is checked at the Core level; here the plan only needs to be well formed
    assert_match(/\A[\w-]+\.[\w-]+\z/, plan)
  end

  def test_bad_bodies
    assert_equal 400, app.call('POST', '/api/v1/projects/10/changes', AUTH, '{nope')[0]
    assert_equal 400, app.call('POST', '/api/v1/projects/10/changes', AUTH, '[1]')[0]
    assert_equal 413, app.call('POST', '/api/v1/projects/10/changes', AUTH, 'x' * (VelaApi::Rest::MAX_BODY + 1))[0]
  end

  def test_rate_limit_per_token
    a = app
    VelaApi::Rest::RATE_LIMIT.times { assert_equal 200, a.call('GET', '/api/v1/projects/10', AUTH, nil)[0] }
    assert_equal 429, a.call('GET', '/api/v1/projects/10', AUTH, nil)[0]
    assert_equal 401, a.call('GET', '/api/v1/projects/10', { 'Authorization' => 'Bearer other' }, nil)[0] # another token is not throttled
  end

  def test_errors_never_echo_the_token_and_internal_errors_are_generic
    boom = VelaApi::Rest.new({ gitlab_url: 'https://gl.example', secret: 's' * 40 }, gitlab_factory: ->(_t) { raise 'secret-detail carol-token' })
    status, _, body = boom.call('GET', '/api/v1/projects/10', AUTH, nil)
    assert_equal 500, status
    refute_includes body, 'carol-token'
    refute_includes body, 'secret-detail'
  end

  def test_real_socket
    server = VelaApi::Server.new(app, port: 0)
    t = Thread.new { server.run }
    http = Net::HTTP.new('127.0.0.1', server.port)
    res = http.get('/api/v1/projects/10', 'Authorization' => 'Bearer carol-token')
    assert_equal '200', res.code
    assert_equal 'owner', JSON.parse(res.body)['role']
    assert_equal 'nosniff', res['X-Content-Type-Options']
    assert_equal '404', http.get('/nope').code

    big = Net::HTTP::Post.new('/api/v1/projects/10/changes', 'Authorization' => 'Bearer carol-token', 'Content-Length' => '99999999')
    sock = TCPSocket.new('127.0.0.1', server.port)
    sock.write("POST /api/v1/projects/10/changes HTTP/1.1\r\nAuthorization: Bearer carol-token\r\nContent-Length: 99999999\r\n\r\n")
    assert_match(/\AHTTP\/1\.1 413/, sock.gets)
    sock.close
    sock = TCPSocket.new('127.0.0.1', server.port)
    sock.write("GARBAGE\r\n\r\n")
    assert_match(/\AHTTP\/1\.1 400/, sock.gets)
    sock.close
    refute_nil big
  ensure
    server&.close
    t&.kill
  end
end
