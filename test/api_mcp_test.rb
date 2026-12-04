# frozen_string_literal: true

require 'minitest/autorun'
require 'json'
require 'stringio'
require_relative '../api/vela_api/mcp'
require_relative 'support/fake_vela_gitlab'

class ApiMcpTest < Minitest::Test
  def mcp(me: { 'id' => 3, 'username' => 'carol', 'is_admin' => false })
    users = [{ 'id' => 3, 'username' => 'carol', 'is_admin' => false }]
    gl = FakeVelaGitlab.new(me: me, projects: [{ 'id' => 10, 'path_with_namespace' => 'a/b' }], users: users, members: { 10 => { 3 => 50 } },
                            groups: [], group_members: {}, variables: { 10 => JSON.generate('enabled' => true, 'rules' => []) })
    VelaApi::Mcp.new(VelaApi::Core.new(gitlab: gl, secret: 's' * 40))
  end

  def rpc(server, method, params = {})
    server.handle_line(JSON.generate('jsonrpc' => '2.0', 'id' => 1, 'method' => method, 'params' => params))
  end

  def test_initialize_negotiates_and_states_capabilities
    r = rpc(mcp, 'initialize', { 'protocolVersion' => '2025-03-26' })
    assert_equal '2025-03-26', r['result']['protocolVersion']
    assert_equal 'vela', r['result']['serverInfo']['name']
    assert r['result']['capabilities'].key?('tools')
    assert_equal '2025-06-18', rpc(mcp, 'initialize', { 'protocolVersion' => '1999-01-01' })['result']['protocolVersion']
  end

  def test_notifications_get_no_reply
    assert_nil mcp.handle_line(JSON.generate('jsonrpc' => '2.0', 'method' => 'notifications/initialized'))
  end

  def test_tools_are_listed_with_honest_annotations
    tools = rpc(mcp, 'tools/list')['result']['tools']
    assert_equal %w[vela_status vela_list_rules vela_explain vela_preview_change vela_apply_change vela_audit vela_encryption_status], tools.map { |t| t['name'] }
    apply = tools.find { |t| t['name'] == 'vela_apply_change' }
    assert_equal true, apply['annotations']['destructiveHint']
    assert_equal false, apply['annotations']['readOnlyHint']
    assert(tools.reject { |t| t['name'] == 'vela_apply_change' }.all? { |t| t['annotations']['readOnlyHint'] })
    assert(tools.all? { |t| t['inputSchema']['required'].include?('project') })
  end

  def test_call_a_tool
    r = rpc(mcp, 'tools/call', { 'name' => 'vela_status', 'arguments' => { 'project' => 'a/b' } })['result']
    assert_equal false, r['isError']
    assert_equal true, r['structuredContent']['enabled']
    assert_equal r['structuredContent'], JSON.parse(r['content'][0]['text'])
  end

  def test_a_failed_operation_is_a_tool_result_the_model_can_read
    r = rpc(mcp, 'tools/call', { 'name' => 'vela_status', 'arguments' => { 'project' => 'x/y' } })['result']
    assert_equal true, r['isError']
    assert_equal 'not_found', JSON.parse(r['content'][0]['text'])['code']
  end

  def test_protocol_errors
    assert_equal(-32_602, rpc(mcp, 'tools/call', { 'name' => 'vela_drop', 'arguments' => {} })['error']['code'])
    assert_equal(-32_601, rpc(mcp, 'nope')['error']['code'])
    assert_equal(-32_700, mcp.handle_line('{bad')['error']['code'])
    assert_equal(-32_600, mcp.handle_line('[1]')['error']['code'])
    assert_equal(-32_602, rpc(mcp, 'resources/read', { 'uri' => 'vela://x' })['error']['code'])
  end

  def test_resources_carry_the_limits_word_for_word
    text = rpc(mcp, 'resources/read', { 'uri' => 'vela://docs/limits' })['result']['contents'][0]['text']
    VelaApi::Core::LIMITS.each { |l| assert_includes text, l }
    assert_equal 2, rpc(mcp, 'resources/list')['result']['resources'].size
  end

  def test_stdio_loop
    input = StringIO.new("#{JSON.generate('jsonrpc' => '2.0', 'id' => 1, 'method' => 'ping')}\n\n#{JSON.generate('jsonrpc' => '2.0', 'method' => 'notifications/initialized')}\n")
    out = StringIO.new
    VelaApi::Mcp.new(mcp.instance_variable_get(:@core), input: input, output: out).run
    assert_equal 1, out.string.lines.size
    assert_equal({}, JSON.parse(out.string)['result'])
  end
end
