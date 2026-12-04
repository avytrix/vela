# frozen_string_literal: true

require 'digest'
require 'json'
require 'time'
require 'uri'
require_relative '../../lib/path_permissions/evaluator'
require_relative 'errors'
require_relative 'plan_token'

module VelaApi
  # The one place policy is read, previewed and changed. REST and MCP are thin adapters over this class.
  # Backend: the project CI/CD variable the pre-receive hook reads (Tier A), through GitLab's REST API only.
  #
  # Authorization comes from GitLab itself: the caller's own token says who they are, their project role says what
  # they may see (Reporter and up) or change (Owner or admin). Writes use the caller's token too, so vela never
  # holds more power than the person using it.
  class Core
    VARIABLE = 'VELA_PATH_POLICY' # must equal PathPermissions::Hook::VARIABLE (a test checks it)
    PLAN_TTL = 600
    LEVELS = PathPermissions::LEVELS.map(&:to_s).freeze
    OWNER = 50
    MAINTAINER = 40
    REPORTER = 20

    LIMITS = [
      'git clone and git fetch are not restricted: View and Read rules do not hide content from anyone who can fetch',
      'vela only removes access; it never grants anything GitLab does not already grant',
      'Admins and project Owners are never restricted by vela rules',
      'Plaintext already in history stays readable until history is rewritten, and any secret there must be rotated',
      'Only GitLab versions with green results in docs/compat/ are tested'
    ].freeze

    Ctx = Struct.new(:user, :project, :level, :admin) do
      def privileged?
        admin || level >= OWNER
      end

      def maintainer?
        admin || level >= MAINTAINER
      end
    end
    Policy = Struct.new(:raw, :doc, :rules, :encrypted, :etag) do
      def exists?
        !raw.nil?
      end

      def enabled?
        doc ? doc['enabled'] == true : false
      end
    end

    def initialize(gitlab:, secret:, service: nil, audit_log: nil, clock: -> { Time.now })
      @gl = gitlab
      @service = service
      @tokens = PlanToken.new(secret)
      @audit_log = audit_log
      @clock = clock
      @names = {}
    end

    # ---- operations -------------------------------------------------------------------------------------------

    def status(project)
      ctx = context(project)
      pol = read_policy(ctx)
      ok(project: project_info(ctx), role: role_name(ctx), enabled: pol.enabled?, policy_exists: pol.exists?,
         etag: pol.etag, rule_count: visible_rules(ctx, pol).size, can_change: ctx.privileged?,
         encrypted_folders: visible_paths(ctx, pol, pol.encrypted).size)
    end

    def list_rules(project)
      ctx = context(project)
      pol = read_policy(ctx)
      ok(etag: pol.etag, enabled: pol.enabled?, filtered: !ctx.privileged?, rules: render_rules(visible_rules(ctx, pol)))
    end

    def explain(project, user: nil, path: nil)
      ctx = context(project)
      path = clean_path(path)
      raise Error.new('invalid_rule', 'That is not a valid path') unless PathPermissions.valid_path?(path)

      pol = read_policy(ctx)
      target, groups_client = target_user(ctx, user)
      exempt = target['is_admin'] == true || owner_of?(ctx, target['id'])
      groups = group_ids(pol.rules, target['id'], groups_client)
      result = PathPermissions.explain(pol.rules, user_id: target['id'], group_ids: groups, path: path)
      ok(user: target['username'], path: path, policy_enabled: pol.enabled?, exempt: exempt,
         levels: result.transform_keys(&:to_s), note: explain_note(pol, exempt))
    end

    # Validates the operations against the whole rule set and returns a plan. Changes nothing.
    def preview_change(project, ops: nil)
      ctx = privileged!(project)
      pol = read_policy(ctx)
      nops = normalize_ops(ops)
      rules, enabled = apply_ops(pol.rules, pol.enabled?, nops)
      added = rules - pol.rules
      removed = pol.rules - rules
      effects, locked_out, unresolved = compute_effects(ctx, pol.rules, rules, added + removed)
      token = @tokens.sign('v' => 1, 'p' => ctx.project['id'], 'a' => ctx.user['id'], 'e' => pol.etag,
                           'ops' => nops, 'x' => @clock.call.to_i + PLAN_TTL)
      ok(plan: token, expires_in: PLAN_TTL, no_change: added.empty? && removed.empty? && enabled == pol.enabled?,
         enabled_before: pol.enabled?, enabled_after: enabled,
         diff: { added: render_rules(added), removed: render_rules(removed) },
         effects: effects, locked_out: locked_out, complete: unresolved.empty?, unresolved_groups: unresolved,
         warnings: preview_warnings(pol, enabled, locked_out, unresolved))
    end

    # Applies a plan exactly as previewed. Refuses if the policy changed since the preview.
    def apply_change(project, plan: nil)
      ctx = privileged!(project)
      payload = @tokens.verify(plan)
      raise Error.new('plan_expired', 'The plan has expired. Preview the change again.') if payload['x'].to_i < @clock.call.to_i
      unless payload['p'] == ctx.project['id'] && payload['a'] == ctx.user['id']
        raise Error.new('invalid_request', 'That plan was made for another project or person.')
      end

      pol = read_policy(ctx)
      raise Error.new('policy_changed', 'The policy changed since the preview. Preview the change again.') unless pol.etag == payload['e']

      rules, enabled = apply_ops(pol.rules, pol.enabled?, payload['ops'])
      value = JSON.generate((pol.doc || {}).merge('enabled' => enabled, 'rules' => serialize(rules)))
      write_policy(ctx, pol, value)
      after = Digest::SHA256.hexdigest(value)
      result = { applied: true, etag_before: pol.etag, etag_after: after, enabled: enabled, rule_count: rules.size }
      begin
        audit!(ctx, 'apply_change', payload['ops'], pol.etag, after)
      rescue SystemCallError => e
        # The change is already in GitLab; say so plainly instead of reporting a failure.
        result[:audit_error] = "The change was applied but the audit log could not be written (#{e.class})"
      end
      ok(result)
    end

    def audit(project)
      ctx = privileged!(project)
      return ok(audit_enabled: false, entries: []) unless @audit_log && File.exist?(@audit_log)

      rows = File.foreach(@audit_log).map { |l| JSON.parse(l) rescue nil }.compact # rubocop:disable Style/RescueModifier
      ok(audit_enabled: true, entries: rows.select { |r| r['project_id'] == ctx.project['id'] }.last(50))
    end

    def encryption_status(project)
      ctx = context(project)
      pol = read_policy(ctx)
      folders = visible_paths(ctx, pol, pol.encrypted)
      out = { folders: folders, hidden_folder_count: ctx.privileged? ? 0 : pol.encrypted.size - folders.size }
      out[:recipient_count] = recipient_count(ctx) if ctx.privileged?
      ok(out.merge(note: 'Encryption itself runs in client/vela-crypt on each person\'s machine. This service never sees a private key.'))
    end

    # Calls an operation by its public name. Used by both adapters.
    def call(op, project, args = {})
      case op
      when 'status' then status(project)
      when 'list_rules' then list_rules(project)
      when 'explain' then explain(project, user: args['user'], path: args['path'])
      when 'preview_change' then preview_change(project, ops: args['ops'])
      when 'apply_change' then apply_change(project, plan: args['plan'])
      when 'audit' then audit(project)
      when 'encryption_status' then encryption_status(project)
      else raise Error.new('not_found', "No such operation: #{op}")
      end
    end

    private

    def ok(hash)
      hash.merge(limits: LIMITS)
    end

    # ---- identity and access ---------------------------------------------------------------------------------

    def context(project)
      raise Error.new('invalid_request', 'A project id or path is required') if project.to_s.strip.empty?

      user = @gl.get('/user', missing: [])
      raise Error.new('unauthenticated', 'GitLab did not accept the token') unless user.is_a?(Hash) && user['id']

      proj = @gl.get("/projects/#{enc(project)}")
      raise Error.new('not_found', 'Project not found') unless proj.is_a?(Hash) && proj['id']

      admin = user['is_admin'] == true
      member = @gl.get("/projects/#{proj['id']}/members/all/#{user['id']}")
      level = member ? member['access_level'].to_i : 0
      # A caller who may not read the project is told it does not exist.
      raise Error.new('not_found', 'Project not found') if !admin && level < REPORTER

      Ctx.new(user, proj, level, admin)
    end

    def privileged!(project)
      ctx = context(project)
      raise Error.new('forbidden', 'Only a project Owner or an administrator may change or preview vela rules') unless ctx.privileged?

      ctx
    end

    def owner_of?(ctx, user_id)
      m = @gl.get("/projects/#{ctx.project['id']}/members/all/#{user_id}")
      !m.nil? && m['access_level'].to_i >= OWNER
    end

    def role_name(ctx)
      return 'admin' if ctx.admin

      { 50 => 'owner', 40 => 'maintainer', 30 => 'developer', 20 => 'reporter' }.fetch(ctx.level) { ctx.level >= OWNER ? 'owner' : 'member' }
    end

    def project_info(ctx)
      { id: ctx.project['id'], path: ctx.project['path_with_namespace'], default_branch: ctx.project['default_branch'] }
    end

    # The user an explain is about, and the client that may check their group membership.
    def target_user(ctx, username)
      return [ctx.user, @gl] if username.nil? || username.to_s.empty? || username.to_s.casecmp?(ctx.user['username'])
      raise Error.new('forbidden', 'Only an Owner or an administrator may explain access for another person') unless ctx.privileged?

      client = @service || (ctx.admin ? @gl : nil)
      raise Error.new('forbidden', 'Explaining for another person needs the service token (VELA_TOKEN) or an administrator') unless client

      [lookup_user(username), client]
    end

    def lookup_user(username)
      rows = @gl.get("/users?username=#{URI.encode_www_form_component(username.to_s)}", missing: []) || []
      row = rows.find { |u| u['username'].to_s.casecmp?(username.to_s) }
      raise Error.new('invalid_request', "No GitLab user named #{username}") unless row

      row
    end

    def group_ids(rules, user_id, client)
      rules.select { |r| r.principal_type == :group }.map(&:principal_id).uniq
           .select { |g| client.get("/groups/#{g}/members/all/#{user_id}") }
    end

    # ---- policy storage ----------------------------------------------------------------------------------------

    def read_policy(ctx)
      client = ctx.maintainer? ? @gl : @service
      raise Error.new('forbidden', 'Reading the policy below Maintainer needs the service token (VELA_TOKEN), which is not configured') unless client

      # Same meaning as the hook: a 404 is "no policy"; its 403 (CI/CD off) too, but only for the service token,
      # because for the caller's own token a 403 more likely means "your token cannot read variables".
      missing = client.equal?(@gl) ? [404] : [404, 403]
      var = client.get("/projects/#{ctx.project['id']}/variables/#{VARIABLE}", missing: missing)
      return Policy.new(nil, nil, [], [], Digest::SHA256.hexdigest('none')) unless var

      parse_policy(var['value'].to_s)
    end

    def parse_policy(raw)
      doc = JSON.parse(raw)
      raise TypeError unless doc.is_a?(Hash)

      encrypted = Array(doc['encrypted']).map(&:to_s)
      raise ArgumentError unless encrypted.all? { |d| PathPermissions.valid_path?(d) }

      rules = doc.fetch('rules', []).map do |r|
        PathPermissions::Rule.new(path: r['path'], type: r['type'].to_sym, principal_type: r['principal_type'].to_sym,
                                  principal_id: Integer(r['principal_id']), level: r['level'].to_sym, effect: r['effect'].to_sym)
      end
      Policy.new(raw, doc, PathPermissions.validate!(rules), encrypted, Digest::SHA256.hexdigest(raw))
    rescue JSON::ParserError, KeyError, TypeError, NoMethodError, ArgumentError, PathPermissions::InvalidRule
      raise Error.new('policy_unreadable', 'The policy could not be read. Treat every path as denied until it is fixed.')
    end

    def write_policy(ctx, pol, value)
      base = "/projects/#{ctx.project['id']}/variables"
      if pol.exists?
        @gl.put("#{base}/#{VARIABLE}", { value: value })
      else
        @gl.post(base, { key: VARIABLE, value: value, variable_type: 'env_var', protected: false, masked: false, raw: true })
      end
    end

    def serialize(rules)
      rules.sort_by { |r| [r.path, r.type.to_s, r.principal_type.to_s, r.principal_id, PathPermissions::LEVELS.index(r.level)] }
           .map { |r| { 'path' => r.path, 'type' => r.type.to_s, 'principal_type' => r.principal_type.to_s,
                        'principal_id' => r.principal_id, 'level' => r.level.to_s, 'effect' => r.effect.to_s } }
    end

    # ---- operations on rules ---------------------------------------------------------------------------------

    # Resolves names to ids once, at preview time. The plan carries ids, so apply needs no lookups.
    def normalize_ops(ops)
      raise Error.new('invalid_request', 'ops must be a non-empty list') unless ops.is_a?(Array) && !ops.empty?
      raise Error.new('invalid_request', 'At most 50 operations per change') if ops.size > 50

      ops.map do |op|
        raise Error.new('invalid_request', 'Each operation must be an object') unless op.is_a?(Hash)

        case op['op']
        when 'add_rule' then normalize_add(op)
        when 'remove_rule' then normalize_remove(op)
        when 'set_enabled'
          raise Error.new('invalid_request', 'set_enabled needs true or false') unless [true, false].include?(op['enabled'])

          { 'op' => 'enable', 'enabled' => op['enabled'] }
        else raise Error.new('invalid_request', "Unknown operation #{op['op'].inspect}")
        end
      end
    end

    def normalize_add(op)
      levels = Array(op['levels']).map(&:to_s)
      raise Error.new('invalid_request', "levels must be a non-empty list of #{LEVELS.join(', ')}") if levels.empty? || !(levels - LEVELS).empty?

      type = (op['type'] || 'dir').to_s
      effect = (op['effect'] || 'allow').to_s
      raise Error.new('invalid_request', 'type must be file or dir') unless %w[file dir].include?(type)
      raise Error.new('invalid_request', 'effect must be allow or deny') unless %w[allow deny].include?(effect)

      pt, pid = resolve_principal(op['principal'])
      { 'op' => 'add', 'path' => clean_path(op['path']), 'type' => type, 'principal_type' => pt, 'principal_id' => pid,
        'levels' => levels.uniq, 'effect' => effect }
    end

    def normalize_remove(op)
      pt, pid = resolve_principal(op['principal'])
      { 'op' => 'remove', 'path' => clean_path(op['path']), 'principal_type' => pt, 'principal_id' => pid }
    end

    def resolve_principal(principal)
      raise Error.new('invalid_request', 'principal must be {"user": "name"} or {"group": "full/path"}') unless principal.is_a?(Hash) && principal.size == 1

      if principal['user']
        ['user', lookup_user(principal['user'])['id']]
      elsif principal['group']
        grp = @gl.get("/groups/#{enc(principal['group'])}")
        raise Error.new('invalid_request', "No GitLab group #{principal['group']}") unless grp.is_a?(Hash) && grp['id']

        ['group', grp['id']]
      else
        raise Error.new('invalid_request', 'principal must be {"user": "name"} or {"group": "full/path"}')
      end
    end

    def clean_path(path)
      path.to_s.strip.sub(%r{\A/+}, '').sub(%r{/+\z}, '')
    end

    def apply_ops(rules, enabled, nops)
      rules = rules.dup
      nops.each do |op|
        case op['op']
        when 'enable' then enabled = op['enabled']
        when 'add'
          op['levels'].each do |level|
            rule = PathPermissions::Rule.new(path: op['path'], type: op['type'].to_sym, principal_type: op['principal_type'].to_sym,
                                             principal_id: op['principal_id'], level: level.to_sym, effect: op['effect'].to_sym)
            rules << rule unless rules.include?(rule)
          end
        when 'remove'
          before = rules.size
          rules.reject! { |r| r.path == op['path'] && r.principal_type.to_s == op['principal_type'] && r.principal_id == op['principal_id'] }
          raise Error.new('invalid_rule', 'There is no rule to remove for that path and principal') if rules.size == before
        else raise Error.new('invalid_request', 'Unknown operation in plan')
        end
      end
      [PathPermissions.validate!(rules), enabled]
    rescue PathPermissions::InvalidRule => e
      raise Error.new('invalid_rule', e.message)
    end

    # ---- effects ---------------------------------------------------------------------------------------------

    # Who gains or loses which level on the touched paths. Owners and admins are never restricted, so they are
    # left out. A group whose members cannot be listed is reported, not guessed.
    def compute_effects(ctx, before, after, changed)
      paths = changed.map(&:path).uniq
      return [[], [], []] if paths.empty?

      pid = ctx.project['id']
      members = @gl.get_all("/projects/#{pid}/members/all").reject { |m| m['access_level'].to_i >= OWNER }
      group_ids = (before + after).select { |r| r.principal_type == :group }.map(&:principal_id).uniq
      client = @service || @gl
      group_members = {}
      unresolved = []
      group_ids.each do |g|
        group_members[g] = client.get_all("/groups/#{g}/members/all").map { |m| m['id'] }
      rescue Error
        unresolved << group_name(g)
      end
      effects = []
      lost = []
      members.each do |m|
        groups = group_members.select { |_, ids| ids.include?(m['id']) }.keys
        paths.each do |path|
          b = levels_for(before, m['id'], groups, path)
          a = levels_for(after, m['id'], groups, path)
          next if a == b

          lost << m['username'] if LEVELS.any? { |l| b[l] && !a[l] }
          effects << { path: path, user: m['username'], before: b, after: a }
        end
      end
      [effects, lost.uniq, unresolved]
    end

    def levels_for(rules, user_id, groups, path)
      LEVELS.to_h { |l| [l, PathPermissions.allowed?(rules, user_id: user_id, group_ids: groups, path: path, level: l.to_sym)] }
    end

    def preview_warnings(pol, enabled, locked_out, unresolved)
      w = []
      w << 'The policy is not enabled, so these rules do nothing yet. Add a set_enabled operation to turn it on.' unless enabled
      w << "These people lose access: #{locked_out.join(', ')}. Show this to the person asking and get a yes before applying." unless locked_out.empty?
      w << "Members of #{unresolved.join(', ')} could not be listed, so the effects above are incomplete." unless unresolved.empty?
      w << 'The existing policy has an "encrypted" list; it is kept as it is.' unless pol.encrypted.empty?
      w
    end

    # ---- filtered views ----------------------------------------------------------------------------------------

    # Below Owner a caller sees only rules for paths they can view themselves, so no hidden path name leaks.
    def visible_rules(ctx, pol)
      return pol.rules if ctx.privileged?

      groups = group_ids(pol.rules, ctx.user['id'], @gl)
      pol.rules.select { |r| PathPermissions.level_allowed?(pol.rules, ctx.user['id'], groups, r.path, :view) }
    end

    def visible_paths(ctx, pol, paths)
      return paths if ctx.privileged?

      groups = group_ids(pol.rules, ctx.user['id'], @gl)
      paths.select { |p| PathPermissions.level_allowed?(pol.rules, ctx.user['id'], groups, p, :view) }
    end

    def render_rules(rules)
      rules.group_by { |r| [r.path, r.type, r.principal_type, r.principal_id, r.effect] }.map do |(path, type, pt, pid, effect), rs|
        levels = rs.map { |r| r.level.to_s }.sort_by { |l| LEVELS.index(l) }
        { path: path, type: type.to_s, principal: pt == :user ? { user: user_name(pid) } : { group: group_name(pid) },
          levels: levels, effect: effect.to_s }
      end.sort_by { |r| [r[:path], r[:effect]] }
    end

    def explain_note(pol, exempt)
      return 'This person is an administrator or project Owner, so vela rules never restrict them.' if exempt
      return 'vela is not enabled for this project, so GitLab\'s own permissions decide.' unless pol.enabled?

      nil
    end

    def user_name(id)
      @names[[:user, id]] ||= (@gl.get("/users/#{id}")&.fetch('username', nil) rescue nil) || "user:#{id}" # rubocop:disable Style/RescueModifier
    end

    def group_name(id)
      @names[[:group, id]] ||= (@gl.get("/groups/#{id}")&.fetch('full_path', nil) rescue nil) || "group:#{id}" # rubocop:disable Style/RescueModifier
    end

    def recipient_count(ctx)
      ref = ctx.project['default_branch'] || 'HEAD'
      text = @gl.get_raw("/projects/#{ctx.project['id']}/repository/files/#{enc('.vela/recipients')}/raw?ref=#{URI.encode_www_form_component(ref)}")
      text&.lines&.count { |l| !l.strip.empty? && !l.start_with?('#') }
    rescue Error
      nil
    end

    # ---- audit -------------------------------------------------------------------------------------------------

    def audit!(ctx, action, ops, before, after)
      return unless @audit_log

      row = { time: @clock.call.utc.iso8601, project_id: ctx.project['id'], actor_id: ctx.user['id'], actor: ctx.user['username'],
              action: action, ops: ops, etag_before: before, etag_after: after }
      File.open(@audit_log, 'a', 0o600) do |f|
        f.flock(File::LOCK_EX)
        f.puts(JSON.generate(row))
      end
    end

    def enc(str)
      URI.encode_www_form_component(str.to_s).gsub('+', '%20')
    end
  end
end
