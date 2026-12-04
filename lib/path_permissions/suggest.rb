# frozen_string_literal: true

require_relative 'evaluator'

module PathPermissions
  # Pure helpers behind the settings page's search-as-you-type boxes. No Rails, no GitLab, no I/O: the controller
  # fetches the candidates (a folder listing, project members, groups) and this module only parses the query and
  # orders them. Suggestions are a convenience; the add form still validates everything on the server.
  module Suggest
    LIMIT = 12
    MAX_QUERY = 200

    module_function

    # Bytes that are not valid UTF-8 are dropped, so a bad query can never raise.
    def clean_query(query)
      query.to_s.dup.force_encoding(Encoding::UTF_8).scrub('').strip[0, MAX_QUERY].to_s
    end

    # "apps/we" => ["apps", "we"]: list the folder "apps" and keep names matching "we".
    # "apps/" => ["apps", ""], "we" => ["", "we"]. nil when the folder part is not a valid path.
    def split_path_query(query)
      return nil unless query.to_s.dup.force_encoding(Encoding::UTF_8).valid_encoding?

      text = clean_query(query).sub(%r{\A/+}, '')
      return nil if text.include?("\0")

      dir, _, prefix = text.rpartition('/')
      return ['', prefix] if dir.empty?
      return nil unless PathPermissions.valid_path?(dir)

      [dir, prefix]
    end

    # entries: [{path:, name:, dir: true|false}] from one folder listing.
    # Names that start with the text come first, then names that contain it; folders before files; then A to Z.
    def rank_paths(entries, prefix, limit = LIMIT)
      needle = prefix.to_s.downcase
      scored = entries.filter_map do |entry|
        name = entry[:name].to_s.downcase
        rank = if needle.empty? || name.start_with?(needle) then 0 elsif name.include?(needle) then 1 end
        [rank, entry[:dir] ? 0 : 1, name, entry] if rank
      end
      scored.sort_by { |rank, kind, name, _| [rank, kind, name] }.first(limit).map do |*, entry|
        { path: entry[:path], name: entry[:name], type: entry[:dir] ? 'dir' : 'file' }
      end
    end

    # candidates: [{label:, name:, detail:, related:}]. label is what goes into the form (group full path or
    # username), name is the display name. related means "belongs to this project" (member, or the project's own,
    # parent or shared group) and is listed first. With no text, only related candidates are shown.
    def rank_principals(candidates, query, limit = LIMIT)
      needle = clean_query(query).downcase
      seen = {}
      scored = candidates.filter_map do |c|
        next if seen[c[:label]]

        label = c[:label].to_s.downcase
        name = c[:name].to_s.downcase
        rank = if needle.empty? then (c[:related] ? 0 : nil)
               elsif label.start_with?(needle) || name.start_with?(needle) then 0
               elsif label.include?(needle) || name.include?(needle) then 1
               end
        next unless rank

        seen[c[:label]] = true
        [c[:related] ? 0 : 1, rank, label, c]
      end
      scored.sort_by { |related, rank, label, _| [related, rank, label] }.first(limit).map do |*, c|
        { label: c[:label], name: c[:name].to_s, detail: c[:detail].to_s, related: c[:related] ? true : false }
      end
    end
  end
end
