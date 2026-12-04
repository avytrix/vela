# frozen_string_literal: true

require_relative '../admin'
require_relative '../suggest'

module Vela
  class PathPermissionsController < Projects::ApplicationController
    layout 'project_settings'
    before_action :authorize_vela!
    feature_category :source_code_management
    urgency :low

    TEMPLATE = File.read(File.join(__dir__, 'show.html.erb'))
    SCRIPT = File.read(File.join(__dir__, 'suggest.js'))

    def show
      @enabled = PathPermissions::Admin.enabled?(project.id)
      stored = PathPermissions::Admin.rules(project.id)
      @pairs = stored.group_by { |r| [r[:rule].path, r[:rule].type, r[:rule].principal_type, r[:rule].principal_id] }
      @names = names_for(stored.map { |r| r[:rule] })
      @audits = PathPermissions::Admin.audits(project.id)
      @script = SCRIPT
      @explain = explain(stored.map { |r| r[:rule] }) if params[:explain_user].present? && params[:explain_path].present?
      render inline: TEMPLATE, type: :erb, layout: 'project_settings'
    end

    def toggle
      PathPermissions::Admin.set_enabled!(project.id, params[:enabled] == '1', current_user.id)
      redirect_to page_path, notice: params[:enabled] == '1' ? 'Path permissions turned on.' : 'Path permissions turned off.'
    end

    def add
      principal_type = params[:principal_type].to_s
      principal = resolve(principal_type, params[:principal].to_s.strip)
      raise PathPermissions::Admin::Error, "No #{principal_type} named '#{params[:principal]}' was found" unless principal

      PathPermissions::Admin.add_rule!(project.id, path: params[:path], type: params[:path_type], principal_type: principal_type,
                                                    principal_id: principal.id, levels: Array(params[:levels]), effect: params[:effect],
                                                    actor_id: current_user.id)
      redirect_to page_path, notice: 'Rule added.'
    rescue PathPermissions::Admin::Error, ArgumentError, NoMethodError => e
      redirect_to page_path, alert: "Could not add the rule: #{e.message}"
    end

    def remove
      PathPermissions::Admin.delete_pair!(project.id, path: params[:path], type: params[:path_type], principal_type: params[:principal_type],
                                                       principal_id: params[:principal_id].to_i, actor_id: current_user.id)
      redirect_to page_path, notice: 'Rule removed.'
    end

    # Search-as-you-type for the Add form. JSON only, read only, same access check as the page. They only help the
    # person type; the add action still resolves and validates everything itself.
    def suggest_paths
      dir, prefix = PathPermissions::Suggest.split_path_query(params[:q])
      return render(json: { items: [] }) unless dir

      render json: { items: PathPermissions::Suggest.rank_paths(tree_entries(dir), prefix) }
    end

    def suggest_principals
      query = PathPermissions::Suggest.clean_query(params[:q])
      candidates = params[:type] == 'user' ? user_candidates(query) : group_candidates(query)
      render json: { items: PathPermissions::Suggest.rank_principals(candidates, query) }
    end

    private

    def authorize_vela!
      render_404 unless PathPermissions::UI.can_manage?(current_user, project)
    end

    def page_path
      "/#{project.full_path}#{PathPermissions::UI::PATH}"
    end

    def resolve(type, text)
      case type
      when 'group' then Group.find_by_full_path(text)
      when 'user' then User.find_by_username(text)
      end
    end

    # One folder of the default branch: the same listing the Files page shows (so a read filter still applies).
    def tree_entries(dir)
      ref = project.default_branch
      return [] if ref.blank? || project.empty_repo?

      project.repository.tree(ref, dir).entries.map { |e| { path: e.path, name: e.name, dir: e.dir? } }
    rescue StandardError => e
      suggest_failed('paths', e)
    end

    # Project members first, then other active users once two or more letters are typed.
    def user_candidates(query)
      members = project.team.members.map { |u| user_candidate(u, true) }
      return members if query.length < 2

      members + ::User.active.search(query).limit(30).reject { |u| u.respond_to?(:bot?) && u.bot? }.map { |u| user_candidate(u, false) }
    rescue StandardError => e
      suggest_failed('users', e)
    end

    def user_candidate(user, related)
      { label: user.username, name: user.name, detail: related ? 'Project member' : '', related: related }
    end

    # The project's own group, its parents and groups it is shared with come first. The rest is limited to
    # groups the person can already see (an admin sees all).
    def group_candidates(query)
      related_ids = related_group_ids
      related = ::Group.where(id: related_ids).to_a
      others = query.length < 1 ? [] : visible_groups.search(query).limit(30).to_a
      (related + others).map { |g| { label: g.full_path, name: g.name, detail: related_ids.include?(g.id) ? 'Linked to this project' : '', related: related_ids.include?(g.id) } }
    rescue StandardError => e
      suggest_failed('groups', e)
    end

    def related_group_ids
      ids = project.project_group_links.map(&:group_id)
      ids += project.group.self_and_ancestors.map(&:id) if project.group
      ids.uniq
    end

    def visible_groups
      current_user.admin? ? ::Group.all : current_user.authorized_groups
    end

    def suggest_failed(what, error)
      Rails.logger.warn("path_permissions: #{what} suggestions failed: #{error.class}: #{error.message}")
      []
    end

    def names_for(rules)
      groups = Group.where(id: rules.select { |r| r.principal_type == :group }.map(&:principal_id)).index_by(&:id)
      users = User.where(id: rules.select { |r| r.principal_type == :user }.map(&:principal_id)).index_by(&:id)
      ->(type, id) { type == :group ? (groups[id]&.full_path || "group ##{id}") : "@#{users[id]&.username || "user ##{id}"}" }
    end

    # "Test as user": what the stored rules say about one user and path.
    def explain(rules)
      user = User.find_by_username(params[:explain_user].to_s.strip)
      return { error: "No user named '#{params[:explain_user]}'" } unless user
      return { user: user, exempt: true } if user.admin? || project.team.max_member_access(user.id) >= ::Gitlab::Access::OWNER

      clean = PathPermissions::Guard.normalize(params[:explain_path])
      return { error: 'That is not a valid path (no leading slash, no .. segments)' } if clean.nil?

      { user: user, path: clean == :root ? '' : clean,
        levels: PathPermissions.explain(rules, user_id: user.id, group_ids: PathPermissions::Store.group_ids_for(user), path: clean.to_s) }
    end
  end
end
