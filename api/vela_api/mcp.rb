# frozen_string_literal: true

require 'json'
require_relative 'core'
require_relative 'version'

module VelaApi
  # MCP server over stdio (newline-delimited JSON-RPC 2.0). One process = one person: the GitLab token comes from
  # the client's environment, so GitLab itself decides what that person may do. A thin adapter over Core.
  class Mcp
    PROTOCOLS = %w[2025-06-18 2025-03-26 2024-11-05].freeze
    PROJECT = { 'project' => { 'type' => 'string', 'description' => 'GitLab project id or full path, for example avytrix/vela' } }.freeze

    def self.tool(name, desc, props, required, read_only:)
      { 'name' => name, 'description' => desc,
        'inputSchema' => { 'type' => 'object', 'properties' => PROJECT.merge(props), 'required' => ['project'] + required, 'additionalProperties' => false },
        'annotations' => { 'readOnlyHint' => read_only, 'destructiveHint' => !read_only, 'idempotentHint' => read_only, 'openWorldHint' => true } }
    end

    PRINCIPAL = { 'type' => 'object', 'description' => 'Exactly one of {"user":"username"} or {"group":"full/path"}' }.freeze
    OPS = {
      'ops' => {
        'type' => 'array', 'minItems' => 1, 'maxItems' => 50,
        'description' => 'add_rule {path,type(dir|file),principal,levels[view|read|write],effect(allow|deny)}, ' \
                         'remove_rule {path,principal}, set_enabled {enabled}',
        'items' => { 'type' => 'object', 'properties' => { 'op' => { 'type' => 'string', 'enum' => %w[add_rule remove_rule set_enabled] },
                                                           'path' => { 'type' => 'string' }, 'type' => { 'type' => 'string', 'enum' => %w[dir file] },
                                                           'principal' => PRINCIPAL, 'levels' => { 'type' => 'array', 'items' => { 'type' => 'string', 'enum' => %w[view read write] } },
                                                           'effect' => { 'type' => 'string', 'enum' => %w[allow deny] }, 'enabled' => { 'type' => 'boolean' } },
                     'required' => ['op'] }
      }
    }.freeze

    TOOLS = [
      tool('vela_status', 'Is vela enabled on a project, the caller\'s role, rule count and the policy hash.', {}, [], read_only: true),
      tool('vela_list_rules', 'List the path rules. Below Owner, only rules for paths the caller can view are shown.', {}, [], read_only: true),
      tool('vela_explain', 'Why a person can or cannot view, read or write a path. Omit user to explain for yourself; explaining for someone else needs Owner or admin.',
           { 'user' => { 'type' => 'string' }, 'path' => { 'type' => 'string', 'description' => 'No leading or trailing slash' } }, ['path'], read_only: true),
      tool('vela_preview_change', 'Validate rule changes and return a plan with who gains or loses access. Changes nothing. Show the effects and locked_out list to the person and get a yes before vela_apply_change. Owner or admin only.',
           OPS, ['ops'], read_only: true),
      tool('vela_apply_change', 'Apply a plan from vela_preview_change, exactly as previewed. Fails with policy_changed if the policy moved since. Owner or admin only.',
           { 'plan' => { 'type' => 'string', 'description' => 'The plan token from vela_preview_change' } }, ['plan'], read_only: false),
      tool('vela_audit', 'Recent changes made through this service for the project. Owner or admin only.', {}, [], read_only: true),
      tool('vela_encryption_status', 'Folders listed as encrypted and, for Owners, how many recipient keys are listed. Encryption runs in vela-crypt on each machine.', {}, [], read_only: true)
    ].freeze

    SEMANTICS = <<~TEXT
      Levels: view, read, write. Each needs the ones before it. A write rule alone grants nothing.
      A directory rule covers its descendants. The most specific path wins. Deny beats allow at the same path.
      A path with any allow rule is an allow-list for every level. No rule means GitLab's own permissions decide.
      Paths: no leading slash, no trailing slash, no empty, . or .. segments. Case-sensitive.
      Admins and project Owners are never restricted. vela only removes access; it never grants any.
    TEXT

    def initialize(core, input: $stdin, output: $stdout, log: $stderr)
      @core = core
      @in = input
      @out = output
      @log = log
    end

    def run
      @in.each_line do |line|
        next if line.strip.empty?

        reply = handle_line(line)
        write(reply) if reply
      end
    end

    # One JSON-RPC message in, a response hash (or nil for a notification) out.
    def handle_line(line)
      msg = JSON.parse(line)
      return error_reply(nil, -32_600, 'Invalid Request') unless msg.is_a?(Hash) && msg['jsonrpc'] == '2.0'

      id = msg['id']
      return nil unless msg.key?('id') # notifications get no reply

      result = dispatch(msg['method'], msg['params'] || {})
      { 'jsonrpc' => '2.0', 'id' => id, 'result' => result }
    rescue JSON::ParserError
      error_reply(nil, -32_700, 'Parse error')
    rescue MethodMissing => e
      error_reply(id, -32_601, e.message)
    rescue ArgumentError => e
      error_reply(id, -32_602, e.message)
    end

    class MethodMissing < StandardError; end

    private

    def dispatch(method, params)
      case method
      when 'initialize'
        wanted = params['protocolVersion']
        { 'protocolVersion' => PROTOCOLS.include?(wanted) ? wanted : PROTOCOLS.first,
          'capabilities' => { 'tools' => { 'listChanged' => false }, 'resources' => { 'listChanged' => false } },
          'serverInfo' => { 'name' => 'vela', 'version' => VERSION },
          'instructions' => 'Preview every change, show the person who loses access, and apply only after they say yes. ' \
                            'vela does not stop git clone or fetch; read vela://docs/limits before promising anything.' }
      when 'ping' then {}
      when 'tools/list' then { 'tools' => TOOLS }
      when 'tools/call' then call_tool(params)
      when 'resources/list' then { 'resources' => resources }
      when 'resources/read' then read_resource(params)
      when 'prompts/list' then { 'prompts' => [] }
      else raise MethodMissing, "Method not found: #{method}"
      end
    end

    def call_tool(params)
      name = params['name'].to_s
      raise ArgumentError, "Unknown tool #{name}" unless TOOLS.any? { |t| t['name'] == name }

      args = params['arguments'] || {}
      raise ArgumentError, 'arguments must be an object' unless args.is_a?(Hash)

      data = @core.call(name.delete_prefix('vela_'), args['project'], args)
      { 'content' => [{ 'type' => 'text', 'text' => JSON.generate(data) }], 'structuredContent' => stringify(data), 'isError' => false }
    rescue Error => e
      # A failed operation is a tool result, not a protocol error, so the model can read it and react.
      { 'content' => [{ 'type' => 'text', 'text' => JSON.generate(e.to_problem) }], 'isError' => true }
    end

    def resources
      [{ 'uri' => 'vela://docs/semantics', 'name' => 'Rule semantics', 'mimeType' => 'text/plain' },
       { 'uri' => 'vela://docs/limits', 'name' => 'Known limits', 'mimeType' => 'text/plain' }]
    end

    def read_resource(params)
      text = case params['uri']
             when 'vela://docs/semantics' then SEMANTICS
             when 'vela://docs/limits' then Core::LIMITS.map { |l| "- #{l}" }.join("\n")
             else raise ArgumentError, "Unknown resource #{params['uri']}"
             end
      { 'contents' => [{ 'uri' => params['uri'], 'mimeType' => 'text/plain', 'text' => text }] }
    end

    def stringify(data)
      JSON.parse(JSON.generate(data))
    end

    def error_reply(id, code, message)
      { 'jsonrpc' => '2.0', 'id' => id, 'error' => { 'code' => code, 'message' => message } }
    end

    def write(reply)
      @out.puts(JSON.generate(reply))
      @out.flush
    end
  end
end
