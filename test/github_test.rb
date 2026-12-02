# frozen_string_literal: true

require_relative "test_helper"

# Where an approval sends the reviewer next on GitHub (lib/outbox/github.rb).
class GitHubTest < Minitest::Test
  # As much of a Repo as the links read.
  class FakeRepo
    attr_reader :push_remote, :remotes

    def initialize(push_remote, remotes)
      @push_remote = push_remote
      @remotes = remotes
    end
  end

  SHA1 = "1" * 40
  SHA2 = "2" * 40

  def branch(name, status, staged: SHA2, upstream: SHA1)
    Outbox::Repo::Branch.new(name:, staged:, upstream:, status:, ahead: 1, behind: 0, time: Time.now)
  end

  def fork = FakeRepo.new("jhawthorn", { "jhawthorn" => "https://github.com/jhawthorn/ruby.git", "ruby" => "https://github.com/ruby/ruby.git" })
  def own = FakeRepo.new("jhawthorn", { "jhawthorn" => "https://github.com/jhawthorn/serviette" })

  def test_repository_reads_github_urls_only
    assert_equal %w[jhawthorn ruby], Outbox::GitHub.repository("https://github.com/jhawthorn/ruby.git")
    assert_equal %w[jhawthorn ruby], Outbox::GitHub.repository("https://x-access-token@github.com/jhawthorn/ruby/")
    assert_nil Outbox::GitHub.repository("https://gitlab.com/jhawthorn/ruby.git")
    assert_nil Outbox::GitHub.repository("/srv/git/ruby.git")
  end

  def test_a_new_branch_on_a_fork_opens_a_pull_request_into_the_project_it_forks
    links = Outbox::GitHub.approval_links(fork, branch("fix/a b", :new, upstream: nil), "ruby/master")
    assert_equal ["Open a pull request into ruby/master"], links.map(&:label)
    assert_equal "https://github.com/ruby/ruby/compare/master...jhawthorn:fix/a%20b?expand=1", links[0].url
  end

  def test_a_fork_with_another_name_is_named_in_full
    repo = FakeRepo.new("me", { "me" => "https://github.com/me/my-ruby", "ruby" => "https://github.com/ruby/ruby" })
    url = Outbox::GitHub.approval_links(repo, branch("x", :new, upstream: nil), "ruby/master").first.url
    assert_equal "https://github.com/ruby/ruby/compare/master...me:my-ruby:x?expand=1", url
  end

  def test_an_updated_branch_compares_what_the_push_changed
    links = Outbox::GitHub.approval_links(own, branch("topic", :ready), "jhawthorn/main")
    assert_equal "https://github.com/jhawthorn/serviette/compare/main...topic?expand=1", links[0].url
    assert_equal "https://github.com/jhawthorn/serviette/compare/#{SHA1}...#{SHA2}", links[1].url
    assert_equal "Compare 1111111…2222222 on GitHub", links[1].label
  end

  def test_a_branch_that_is_its_own_base_gets_no_pull_request
    links = Outbox::GitHub.approval_links(own, branch("main", :diverged), nil)
    assert_equal ["Compare 1111111…2222222 on GitHub"], links.map(&:label)
    refute links[0].primary?, "comparing is not the thing to do next"
  end

  def test_only_a_pull_request_is_primary
    links = Outbox::GitHub.approval_links(own, branch("topic", :ready), "jhawthorn/main")
    assert_equal [true, false], links.map(&:primary?)
  end

  def test_join_widens_a_comparison_to_the_push_before
    sha3 = "3" * 40
    earlier = Outbox::GitHub.approval_links(own, branch("main", :ready), nil)
    newer = Outbox::GitHub.approval_links(own, branch("main", :ready, upstream: SHA2, staged: sha3), nil)
    joined = Outbox::GitHub.join(earlier, newer)
    assert_equal ["Compare 1111111…3333333 on GitHub"], joined.map(&:label)
    assert_equal "https://github.com/jhawthorn/serviette/compare/#{SHA1}...#{sha3}", joined[0].url
    assert Ractor.shareable?(joined[0]), "sent between ractors as it is"
  end

  def test_join_leaves_a_comparison_that_does_not_follow_on
    sha3 = "3" * 40
    earlier = Outbox::GitHub.approval_links(own, branch("main", :ready), nil)
    newer = Outbox::GitHub.approval_links(own, branch("main", :diverged, upstream: sha3, staged: SHA1), nil)
    assert_equal newer, Outbox::GitHub.join(earlier, newer)
  end

  def test_a_deleted_branch_gets_none
    assert_empty Outbox::GitHub.approval_links(own, branch("old", :deleted, staged: nil), nil)
  end

  def test_no_links_off_github
    repo = FakeRepo.new("upstream", { "upstream" => "/srv/git/x.git" })
    assert_empty Outbox::GitHub.approval_links(repo, branch("x", :new, upstream: nil), "upstream/main")
  end

  def test_an_approval_into_a_trunk_compares_the_trunk
    b = branch("topic", :new, upstream: nil)
    landed = Outbox::Repo::Landed.new(branch: b, trunk: "main", method: :merge, old: SHA1, new: SHA2)
    links = Outbox::GitHub.landed_links(own, landed)
    assert_equal ["https://github.com/jhawthorn/serviette/compare/#{SHA1}...#{SHA2}"], links.map(&:url)
  end
end
