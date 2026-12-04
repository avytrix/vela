# frozen_string_literal: true

require 'json'
require 'uri'
require_relative '../../api/vela_api/errors'

# In-memory stand-in for the GitLab REST calls vela's API makes. Same interface as VelaApi::Gitlab.
class FakeVelaGitlab
  attr_reader :variables, :writes

  # me: the caller's user hash (nil = a token GitLab rejects). members: {project_id => {user_id => access_level}}.
  def initialize(me:, projects:, members:, users:, groups:, group_members:, variables: {}, files: {})
    @me = me
    @projects = projects
    @members = members
    @users = users
    @groups = groups
    @group_members = group_members
    @variables = variables
    @files = files
    @writes = []
  end

  def get(path, missing: [404])
    result = lookup(path)
    return result unless result == :missing

    raise VelaApi::Error.new('not_found', 'Not found') unless missing.include?(404)

    nil
  end

  def get_raw(path, missing: [404])
    file = @files[URI.decode_www_form_component(path[%r{/files/([^/]+)/raw}, 1].to_s)]
    return file if file
    raise VelaApi::Error.new('not_found', 'Not found') unless missing.include?(404)

    nil
  end

  def get_all(path)
    case path
    when %r{\A/projects/(\d+)/members/all\z}
      (@members[Regexp.last_match(1).to_i] || {}).map { |uid, lvl| @users.find { |u| u['id'] == uid }.merge('access_level' => lvl) }
    when %r{\A/groups/(\d+)/members/all\z}
      raise VelaApi::Error.new('forbidden', 'no') unless @group_members.key?(Regexp.last_match(1).to_i)

      @group_members[Regexp.last_match(1).to_i].map { |uid| @users.find { |u| u['id'] == uid } }
    else raise "unexpected get_all #{path}"
    end
  end

  def put(path, body)
    @writes << [:put, path, body]
    @variables[path[%r{/projects/(\d+)/}, 1].to_i] = body[:value]
    {}
  end

  def post(path, body)
    @writes << [:post, path, body]
    @variables[path[%r{/projects/(\d+)/}, 1].to_i] = body[:value]
    {}
  end

  private

  def lookup(path)
    case path
    when '/user'
      raise VelaApi::Error.new('unauthenticated', 'GitLab did not accept the token') unless @me

      @me
    when %r{\A/projects/(\d+)/members/all/(\d+)\z}
      lvl = (@members[Regexp.last_match(1).to_i] || {})[Regexp.last_match(2).to_i]
      lvl ? { 'access_level' => lvl } : :missing
    when %r{\A/projects/(\d+)/variables/VELA_PATH_POLICY\z}
      v = @variables[Regexp.last_match(1).to_i]
      v ? { 'value' => v } : :missing
    when %r{\A/projects/([^/]+)\z}
      key = URI.decode_www_form_component(Regexp.last_match(1))
      @projects.find { |p| p['id'].to_s == key || p['path_with_namespace'] == key } || :missing
    when %r{\A/users\?username=(.+)\z}
      @users.select { |u| u['username'] == URI.decode_www_form_component(Regexp.last_match(1)) }
    when %r{\A/users/(\d+)\z} then @users.find { |u| u['id'] == Regexp.last_match(1).to_i } || :missing
    when %r{\A/groups/(\d+)/members/all/(\d+)\z}
      (@group_members[Regexp.last_match(1).to_i] || []).include?(Regexp.last_match(2).to_i) ? {} : :missing
    when %r{\A/groups/(\d+)\z} then @groups.find { |g| g['id'] == Regexp.last_match(1).to_i } || :missing
    when %r{\A/groups/([^/]+)\z}
      @groups.find { |g| g['full_path'] == URI.decode_www_form_component(Regexp.last_match(1)) } || :missing
    else raise "unexpected get #{path}"
    end
  end
end
