# frozen_string_literal: true

require 'minitest/autorun'
require 'tmpdir'
require 'json'
require_relative '../api/vela_api/core'
require_relative '../lib/path_permissions/hook'
require_relative 'support/fake_vela_gitlab'

class ApiCoreTest < Minitest::Test
  SECRET = 'x' * 40
  USERS = [
    { 'id' => 1, 'username' => 'alice', 'is_admin' => false },
    { 'id' => 2, 'username' => 'bob', 'is_admin' => false },
    { 'id' => 3, 'username' => 'carol', 'is_admin' => false },
    { 'id' => 4, 'username' => 'root', 'is_admin' => true },
    { 'id' => 5, 'username' => 'eve', 'is_admin' => false }
  ].freeze
  PROJECT = { 'id' => 10, 'path_with_namespace' => 'avytrix/vela', 'default_branch' => 'main' }.freeze

  def rule(path, gid, level, effect = 'allow')
    { 'path' => path, 'type' => 'dir', 'principal_type' => 'group', 'principal_id' => gid, 'level' => level, 'effect' => effect }
  end

  def policy_json(extra: {})
    rules = %w[view read write].flat_map { |l| [rule('frontend', 101, l), rule('backend', 102, l)] }
    JSON.generate({ 'enabled' => true, 'rules' => rules }.merge(extra))
  end

  # alice: developer in group 101 (frontend). bob: developer in 102. carol: Owner. eve: not a member.
  def gitlab(me:, policy: policy_json)
    FakeVelaGitlab.new(
      me: me, projects: [PROJECT], users: USERS,
      members: { 10 => { 1 => 30, 2 => 30, 3 => 50 } },
      groups: [{ 'id' => 101, 'full_path' => 'dev/frontend' }, { 'id' => 102, 'full_path' => 'dev/backend' }],
      group_members: { 101 => [1], 102 => [2] },
      variables: policy ? { 10 => policy } : {},
      files: { '.vela/recipients' => "# keys\nssh-ed25519 AAA a\nssh-ed25519 BBB b\n" }
    )
  end

  def core(me, gl: nil, service: true, audit: nil, clock: -> { Time.at(1_800_000_000) }, policy: policy_json)
    gl ||= gitlab(me: me, policy: policy)
    VelaApi::Core.new(gitlab: gl, service: service ? gl : nil, secret: SECRET, audit_log: audit, clock: clock)
  end

  def user(name) = USERS.find { |u| u['username'] == name }

  def code_of
    yield
    flunk 'expected a VelaApi::Error'
  rescue VelaApi::Error => e
    e.code
  end

  def add_op(path: 'docs/private', user: 'alice', levels: %w[view read write])
    { 'op' => 'add_rule', 'path' => path, 'type' => 'dir', 'principal' => { 'user' => user }, 'levels' => levels, 'effect' => 'allow' }
  end

  def test_variable_name_matches_the_hook
    assert_equal PathPermissions::Hook::VARIABLE, VelaApi::Core::VARIABLE
  end

  def test_secret_must_be_long_enough
    assert_raises(ArgumentError) { VelaApi::Core.new(gitlab: nil, secret: 'short') }
  end

  def test_status_for_owner
    s = core(user('carol')).status('avytrix/vela')
    assert_equal 'owner', s[:role]
    assert s[:can_change]
    assert s[:enabled]
    assert_equal 6, s[:rule_count]
    assert_includes s[:limits].join, 'git clone'
  end

  def test_a_non_member_is_told_the_project_does_not_exist
    assert_equal 'not_found', code_of { core(user('eve')).status('avytrix/vela') }
    assert_equal 'not_found', code_of { core(user('carol')).status('nope/nope') }
  end

  def test_unknown_token_is_unauthenticated
    gl = gitlab(me: nil)
    assert_equal 'unauthenticated', code_of { VelaApi::Core.new(gitlab: gl, secret: SECRET).status('avytrix/vela') }
  end

  def test_below_owner_sees_only_rules_for_paths_they_can_view
    rules = core(user('alice')).list_rules('avytrix/vela')
    paths = rules[:rules].map { |r| r[:path] }.uniq
    assert_equal ['frontend'], paths # backend is hidden, and its name must not appear anywhere
    refute_includes JSON.generate(rules), 'backend'
    assert rules[:filtered]
  end

  def test_owner_sees_every_rule_with_names
    rules = core(user('carol')).list_rules('avytrix/vela')
    assert_equal %w[backend frontend], rules[:rules].map { |r| r[:path] }
    assert_equal({ group: 'dev/backend' }, rules[:rules].first[:principal])
    assert_equal %w[view read write], rules[:rules].first[:levels]
  end

  def test_below_maintainer_needs_the_service_token
    assert_equal 'forbidden', code_of { core(user('alice'), service: false).list_rules('avytrix/vela') }
  end

  def test_developer_cannot_preview_or_apply
    c = core(user('alice'))
    assert_equal 'forbidden', code_of { c.preview_change('avytrix/vela', ops: [add_op]) }
    assert_equal 'forbidden', code_of { c.apply_change('avytrix/vela', plan: 'x.y') }
    assert_equal 'forbidden', code_of { c.audit('avytrix/vela') }
  end

  def test_explain_self_and_other
    own = core(user('alice')).explain('avytrix/vela', path: 'frontend/app.js')
    assert_equal true, own[:levels]['write'][:allowed]
    other = core(user('carol')).explain('avytrix/vela', user: 'bob', path: 'frontend/app.js')
    assert_equal false, other[:levels]['view'][:allowed]
    assert_includes other[:levels]['view'][:why], 'frontend'
  end

  def test_developer_cannot_explain_for_someone_else
    assert_equal 'forbidden', code_of { core(user('alice')).explain('avytrix/vela', user: 'bob', path: 'backend/a.rb') }
  end

  def test_explaining_an_owner_says_they_are_exempt
    r = core(user('carol')).explain('avytrix/vela', user: 'root', path: 'frontend/x')
    assert r[:exempt]
  end

  def test_explain_rejects_a_bad_path
    assert_equal 'invalid_rule', code_of { core(user('carol')).explain('avytrix/vela', path: '../etc') }
  end

  def test_preview_reports_who_loses_access_and_skips_owners
    p = core(user('carol')).preview_change('avytrix/vela', ops: [add_op])
    assert_equal ['bob'], p[:locked_out] # alice is on the new list; carol is an Owner so never restricted
    bob = p[:effects].find { |e| e[:user] == 'bob' }
    assert_equal({ 'view' => true, 'read' => true, 'write' => true }, bob[:before])
    assert_equal({ 'view' => false, 'read' => false, 'write' => false }, bob[:after])
    refute(p[:effects].any? { |e| e[:user] == 'carol' })
    assert p[:complete]
    assert_equal 'alice', p[:diff][:added].first[:principal][:user]
    assert_includes p[:warnings].join, 'lose access: bob'
  end

  def test_preview_changes_nothing
    gl = gitlab(me: user('carol'))
    core(user('carol'), gl: gl).preview_change('avytrix/vela', ops: [add_op])
    assert_empty gl.writes
  end

  def test_apply_writes_exactly_what_was_previewed_and_the_hook_can_read_it
    Dir.mktmpdir do |dir|
      log = File.join(dir, 'audit.jsonl')
      gl = gitlab(me: user('carol'))
      c = core(user('carol'), gl: gl, audit: log)
      plan = c.preview_change('avytrix/vela', ops: [add_op])[:plan]
      res = c.apply_change('avytrix/vela', plan: plan)
      assert res[:applied]
      assert_equal 9, res[:rule_count]
      assert_equal [:put], gl.writes.map(&:first)

      # The hook parses the new value and the evaluator agrees with the preview.
      api = Object.new
      value = gl.variables[10]
      api.define_singleton_method(:get) { |*_a, **_k| { 'value' => value } }
      rules, = PathPermissions::Hook.load_policy(api, 10)
      assert PathPermissions.allowed?(rules, user_id: 1, group_ids: [101], path: 'docs/private/x', level: :write)
      refute PathPermissions.allowed?(rules, user_id: 2, group_ids: [102], path: 'docs/private/x', level: :read)

      entry = JSON.parse(File.read(log))
      assert_equal 'carol', entry['actor']
      assert_equal res[:etag_after], entry['etag_after']
      assert_equal '600', format('%o', File.stat(log).mode & 0o777)
      assert_equal 1, c.audit('avytrix/vela')[:entries].size

      # Same plan again: the policy moved, so it must be refused.
      assert_equal 'policy_changed', code_of { c.apply_change('avytrix/vela', plan: plan) }
    end
  end

  def test_a_stale_plan_is_refused_when_someone_else_changed_the_policy
    gl = gitlab(me: user('carol'))
    c = core(user('carol'), gl: gl)
    plan = c.preview_change('avytrix/vela', ops: [add_op])[:plan]
    gl.variables[10] = policy_json(extra: { 'encrypted' => ['secrets'] })
    assert_equal 'policy_changed', code_of { c.apply_change('avytrix/vela', plan: plan) }
    assert_empty gl.writes
  end

  def test_expired_tampered_and_foreign_plans_are_refused
    now = Time.at(1_800_000_000)
    c = core(user('carol'), clock: -> { now })
    plan = c.preview_change('avytrix/vela', ops: [add_op])[:plan]
    later = core(user('carol'), clock: -> { now + 601 })
    assert_equal 'plan_expired', code_of { later.apply_change('avytrix/vela', plan: plan) }

    body, sig = plan.split('.')
    forged = Base64.urlsafe_encode64(JSON.generate(JSON.parse(Base64.urlsafe_decode64(body)).merge('p' => 99)), padding: false)
    assert_equal 'invalid_request', code_of { c.apply_change('avytrix/vela', plan: "#{forged}.#{sig}") }
    assert_equal 'invalid_request', code_of { c.apply_change('avytrix/vela', plan: 'garbage') }
    assert_equal 'invalid_request', code_of { c.apply_change('avytrix/vela', plan: nil) }

    other = VelaApi::Core.new(gitlab: gitlab(me: user('root')), secret: 'y' * 40)
    assert_equal 'invalid_request', code_of { other.apply_change('avytrix/vela', plan: plan) } # signed with another secret
  end

  def test_a_plan_made_by_one_person_cannot_be_applied_by_another
    plan = core(user('carol')).preview_change('avytrix/vela', ops: [add_op])[:plan]
    assert_equal 'invalid_request', code_of { core(user('root')).apply_change('avytrix/vela', plan: plan) }
  end

  def test_invalid_changes_are_rejected
    c = core(user('carol'))
    assert_equal 'invalid_rule', code_of { c.preview_change('avytrix/vela', ops: [add_op(path: '../x')]) }
    assert_equal 'invalid_rule', code_of { c.preview_change('avytrix/vela', ops: [add_op(path: '')]) }
    assert_equal 'invalid_request', code_of { c.preview_change('avytrix/vela', ops: [add_op(levels: ['delete'])]) }
    assert_equal 'invalid_request', code_of { c.preview_change('avytrix/vela', ops: []) }
    assert_equal 'invalid_request', code_of { c.preview_change('avytrix/vela', ops: [{ 'op' => 'drop_table' }]) }
    assert_equal 'invalid_request', code_of { c.preview_change('avytrix/vela', ops: [add_op(user: 'nobody')]) }
    gone = [{ 'op' => 'remove_rule', 'path' => 'nope', 'principal' => { 'user' => 'alice' } }]
    assert_equal 'invalid_rule', code_of { c.preview_change('avytrix/vela', ops: gone) }
    both = { 'op' => 'add_rule', 'path' => 'x', 'principal' => { 'user' => 'alice', 'group' => 'dev/frontend' }, 'levels' => ['view'] }
    assert_equal 'invalid_request', code_of { c.preview_change('avytrix/vela', ops: [both]) }
  end

  def test_a_conflicting_rule_is_rejected_for_the_whole_set
    deny = add_op(path: 'frontend', user: 'alice').merge('principal' => { 'group' => 'dev/frontend' }, 'effect' => 'deny')
    assert_equal 'invalid_rule', code_of { core(user('carol')).preview_change('avytrix/vela', ops: [deny]) }
  end

  def test_remove_rule
    op = { 'op' => 'remove_rule', 'path' => 'backend', 'principal' => { 'group' => 'dev/backend' } }
    p = core(user('carol')).preview_change('avytrix/vela', ops: [op])
    assert_equal 3, p[:diff][:removed].first[:levels].size
    assert_empty p[:locked_out] # removing the allow-list restores access
  end

  def test_no_policy_yet_creates_one_disabled_and_says_so
    gl = gitlab(me: user('carol'), policy: nil)
    c = core(user('carol'), gl: gl, policy: nil)
    p = c.preview_change('avytrix/vela', ops: [add_op])
    assert_equal false, p[:enabled_after]
    assert_includes p[:warnings].join, 'not enabled'
    c.apply_change('avytrix/vela', plan: p[:plan])
    assert_equal [:post], gl.writes.map(&:first)
    assert_equal false, JSON.parse(gl.variables[10])['enabled']
  end

  def test_set_enabled_and_existing_keys_are_kept
    gl = gitlab(me: user('carol'), policy: policy_json(extra: { 'encrypted' => ['secrets'], 'note' => 'keep' }))
    c = core(user('carol'), gl: gl)
    p = c.preview_change('avytrix/vela', ops: [{ 'op' => 'set_enabled', 'enabled' => false }])
    c.apply_change('avytrix/vela', plan: p[:plan])
    doc = JSON.parse(gl.variables[10])
    assert_equal false, doc['enabled']
    assert_equal ['secrets'], doc['encrypted']
    assert_equal 'keep', doc['note']
  end

  def test_an_unreadable_policy_is_an_error_not_an_empty_list
    ['not json', '[]', JSON.generate('enabled' => true, 'rules' => [{ 'path' => '../x' }])].each do |bad|
      assert_equal 'policy_unreadable', code_of { core(user('carol'), policy: bad).list_rules('avytrix/vela') }
    end
  end

  def test_unlistable_group_is_reported_not_guessed
    gl = gitlab(me: user('carol'))
    gl.instance_variable_get(:@group_members).delete(102)
    p = core(user('carol'), gl: gl).preview_change('avytrix/vela', ops: [add_op])
    assert_equal false, p[:complete]
    assert_equal ['dev/backend'], p[:unresolved_groups]
  end

  def test_encryption_status_is_filtered_below_owner
    pol = policy_json(extra: { 'encrypted' => %w[frontend/keys backend/secrets] })
    owner = core(user('carol'), policy: pol).encryption_status('avytrix/vela')
    assert_equal %w[frontend/keys backend/secrets], owner[:folders]
    assert_equal 2, owner[:recipient_count]
    dev = core(user('alice'), policy: pol).encryption_status('avytrix/vela')
    assert_equal ['frontend/keys'], dev[:folders]
    assert_equal 1, dev[:hidden_folder_count]
    refute dev.key?(:recipient_count)
    refute_includes JSON.generate(dev), 'backend'
  end

  def test_audit_is_off_without_a_log
    assert_equal false, core(user('carol')).audit('avytrix/vela')[:audit_enabled]
  end
end
