# frozen_string_literal: true

require 'minitest/autorun'
require_relative '../lib/path_permissions/suggest'

class SuggestTest < Minitest::Test
  S = PathPermissions::Suggest

  def entries
    [{ path: 'apps', name: 'apps', dir: true }, { path: 'docs', name: 'docs', dir: true }, { path: 'README.md', name: 'README.md', dir: false },
     { path: 'app.rb', name: 'app.rb', dir: false }, { path: 'backend', name: 'backend', dir: true }, { path: '.github', name: '.github', dir: true }]
  end

  def test_split_path_query
    assert_equal ['', ''], S.split_path_query('')
    assert_equal ['', 'ap'], S.split_path_query('ap')
    assert_equal ['apps', 'we'], S.split_path_query('apps/we')
    assert_equal ['apps/web', ''], S.split_path_query('apps/web/')
    assert_equal ['apps', 'we'], S.split_path_query('/apps/we') # a leading slash is ignored
    assert_equal ['', ''], S.split_path_query(nil)
  end

  def test_split_rejects_a_folder_part_that_is_not_a_valid_path
    assert_nil S.split_path_query('../x')
    assert_nil S.split_path_query('a/../b/c')
    assert_nil S.split_path_query('a//b/c')
    assert_nil S.split_path_query("a\0b/c")
    assert_nil S.split_path_query("\xff/x")
  end

  def test_query_is_trimmed_and_capped
    assert_equal 'abc', S.clean_query("  abc \n")
    assert_equal S::MAX_QUERY, S.clean_query('x' * 1000).length
  end

  def test_paths_prefix_first_then_contains_folders_before_files
    out = S.rank_paths(entries, 'app')
    assert_equal %w[apps app.rb], out.map { |e| e[:name] } # both start with "app"; folder first
    assert_equal %w[dir file], out.map { |e| e[:type] }
    assert_equal %w[backend], S.rank_paths(entries, 'ACK').map { |e| e[:name] } # case-insensitive contains
    assert_equal [], S.rank_paths(entries, 'zzz')
  end

  def test_paths_with_no_text_list_everything_folders_first
    names = S.rank_paths(entries, '').map { |e| e[:name] }
    assert_equal %w[.github apps backend docs app.rb README.md].map(&:downcase), names.map(&:downcase)
    assert_equal 2, S.rank_paths(entries, '', 2).size
  end

  def people
    [{ label: 'dev/frontend', name: 'Frontend', detail: 'Frontend team', related: true },
     { label: 'dev/backend', name: 'Backend', detail: '', related: true },
     { label: 'ops/frontend-tools', name: 'Frontend tools', detail: '', related: false },
     { label: 'alice', name: 'Alice Smith', detail: '', related: false },
     { label: 'alice', name: 'Duplicate', detail: '', related: false }]
  end

  def test_principals_with_no_text_show_only_related
    assert_equal %w[dev/backend dev/frontend], S.rank_principals(people, '').map { |c| c[:label] }
  end

  def test_principals_related_first_then_prefix_then_contains
    assert_equal %w[dev/frontend ops/frontend-tools], S.rank_principals(people, 'front').map { |c| c[:label] }
    assert_equal %w[alice], S.rank_principals(people, 'smith').map { |c| c[:label] } # matches the display name
    assert_equal [], S.rank_principals(people, 'nobody')
  end

  def test_principals_are_deduplicated_and_capped
    assert_equal 1, S.rank_principals(people, 'alice').size
    many = Array.new(30) { |i| { label: "u#{i}", name: '', detail: '', related: true } }
    assert_equal S::LIMIT, S.rank_principals(many, '').size
  end

  def test_output_only_carries_the_fields_the_page_needs
    assert_equal %i[detail label name related], S.rank_principals(people, 'alice').first.keys.sort
    assert_equal %i[name path type], S.rank_paths(entries, 'apps').first.keys.sort
  end
end
