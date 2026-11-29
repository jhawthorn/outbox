# frozen_string_literal: true

require_relative "test_helper"

# Approving a new branch into the trunk it forks off (lib/outbox/merge.rb).
class MergeTest < OutboxTest::RepoCase
  def setup
    super
    @me = Outbox::Repo::Identity.new(name: "Rev Iewer", email: "rev@example.com")
    trunk!(["main"])
  end

  def trunk!(trunks)
    @repo.configure!(push: "upstream", remotes: @repo.remotes, bases: [], trunks:)
    @repo = Outbox::Repo.find!("demo")
  end

  def up(ref = "main") = rev(@upstream, "refs/heads/#{ref}")

  # A new branch topic off main, with commits adding a.txt and b.txt.
  def topic
    git("checkout", "--quiet", "-b", "topic", "main", chdir: @stage)
    a = commit(@stage, "a.txt", "a\n", "Add a")
    b = commit(@stage, "b.txt", "b\n", "Add b")
    push(@stage, "topic")
    [a, b]
  end

  def merge(method, expected_trunk: up, expected: rev(@repo.path, "refs/heads/topic"))
    @repo.merge!("topic", method:, expected:, expected_trunk:, identity: @me)
  end

  def test_a_new_branch_off_a_trunk_lands_there
    topic
    l = @repo.landing("topic")
    assert_equal "main", l.trunk
    assert_equal up, l.tip
    assert_equal [2, 0], [l.ahead, l.behind]
    assert l.fast_forward?
    assert_nil l.refusal(:rebase)
    assert_nil l.refusal(:merge)
  end

  def test_no_landing_without_a_trunk_or_for_a_branch_upstream_has
    topic
    trunk!([])
    assert_nil @repo.landing("topic")
    trunk!(["main"])
    stage_commit
    assert_nil @repo.landing("main"), "main is upstream already"
  end

  def test_a_branch_nearer_another_base_does_not_land_on_the_trunk
    add_upstream_branch("stable")
    git("fetch", "--quiet", "origin", chdir: @stage)
    git("checkout", "--quiet", "-b", "topic", "origin/main", chdir: @stage)
    git("reset", "--quiet", "--hard", rev(@repo.path, "refs/remotes/upstream/stable"), chdir: @stage)
    commit(@stage, "a.txt", "a\n", "Add a")
    push(@stage, "topic")
    @repo.configure!(push: "upstream", remotes: @repo.remotes, bases: ["upstream/stable"], trunks: ["main"])
    @repo = Outbox::Repo.find!("demo")
    assert_nil @repo.landing("topic"), "it forks off stable, which is not a trunk"
    trunk!(%w[main stable])
    assert_equal "stable", @repo.landing("topic").trunk
  end

  def test_rebasing_onto_an_unmoved_trunk_fast_forwards_it
    _, b = topic
    landed = merge(:rebase)
    assert landed.fast_forward?
    assert_equal b, up
    assert_equal b, rev(@repo.path, "refs/remotes/upstream/main")
    refute ref_exists?(@repo.path, "refs/heads/topic"), "the staged branch is done with"
    assert_equal b, rev(@repo.path, "refs/heads/main"), "staged main follows, having nothing of its own"
    refute ref_exists?(@upstream, "refs/heads/topic"), "the branch itself is never pushed"
  end

  def test_rebasing_onto_a_moved_trunk_replays_the_commits
    topic
    before = up
    upstream_commit
    @repo.fetch!
    l = @repo.landing("topic")
    assert_equal 1, l.behind
    landed = merge(:rebase)
    refute landed.fast_forward?
    assert_equal ["Add b", "Add a", "Upstream change"], git("log", "--format=%s", "-3", "main", chdir: @upstream).lines.map(&:chomp)
    assert_equal "Test test@example.com", git("log", "-1", "--format=%an %ae", "main", chdir: @upstream).strip
    assert_equal "Rev Iewer rev@example.com", git("log", "-1", "--format=%cn %ce", "main", chdir: @upstream).strip
    refute_equal before, landed.old
    assert_equal up, landed.new
  end

  def test_merging_makes_a_merge_commit_even_when_it_could_fast_forward
    _, b = topic
    old = up
    landed = merge(:merge)
    assert_equal [old, b], git("log", "-1", "--format=%P", "main", chdir: @upstream).split
    assert_equal "Merge branch 'topic'", git("log", "-1", "--format=%s", "main", chdir: @upstream).strip
    assert_equal "Rev Iewer rev@example.com", git("log", "-1", "--format=%an %ae", "main", chdir: @upstream).strip
    assert_equal up, landed.new
  end

  def test_a_conflict_refuses_both_ways
    git("checkout", "--quiet", "-b", "topic", "main", chdir: @stage)
    commit(@stage, "README", "mine\n", "Change README")
    push(@stage, "topic")
    upstream_commit("README", "theirs\n", "Change README upstream")
    @repo.fetch!
    l = @repo.landing("topic")
    assert_equal ["README"], l.conflicts
    assert_match(/conflicts with main in README/, l.refusal(:merge))
    e = assert_raises(Outbox::GitError) { merge(:rebase) }
    assert_match(/cannot be rebased onto main/, e.message)
    assert ref_exists?(@repo.path, "refs/heads/topic")
  end

  def test_a_merge_among_its_commits_can_only_be_merged_once_the_trunk_moves
    git("checkout", "--quiet", "-b", "side", "main", chdir: @stage)
    commit(@stage, "s.txt", "s\n", "Side")
    git("checkout", "--quiet", "-b", "topic", "main", chdir: @stage)
    commit(@stage, "t.txt", "t\n", "Topic")
    git("merge", "--quiet", "--no-edit", "side", chdir: @stage)
    push(@stage, "topic")
    assert_nil @repo.landing("topic").refusal(:rebase), "a fast-forward replays nothing"
    upstream_commit
    @repo.fetch!
    assert_match(/include a merge/, @repo.landing("topic").refusal(:rebase))
    merge(:merge)
    assert_equal "Merge branch 'topic'", git("log", "-1", "--format=%s", "main", chdir: @upstream).strip
  end

  def test_refused_when_the_trunk_moved_since_review
    topic
    seen = up
    upstream_commit
    @repo.fetch!
    e = assert_raises(Outbox::GitError) { merge(:rebase, expected_trunk: seen) }
    assert_match(/main changed upstream since you reviewed topic/, e.message)
  end

  def test_refused_when_the_branch_moved_since_review
    a, = topic
    e = assert_raises(Outbox::GitError) { merge(:merge, expected: a) }
    assert_match(/changed since you reviewed/, e.message)
  end

  def test_a_staged_trunk_with_work_of_its_own_is_left_alone
    git("checkout", "--quiet", "main", chdir: @stage)
    mine = stage_commit
    git("checkout", "--quiet", "-B", "topic", rev(@repo.path, "refs/remotes/upstream/main"), chdir: @stage)
    commit(@stage, "a.txt", "a\n", "Add a")
    push(@stage, "topic")
    merge(:merge)
    assert_equal mine, rev(@repo.path, "refs/heads/main")
    assert_equal :diverged, status_of("main")
  end

  def test_trunks_are_bases_ahead_of_the_others
    add_upstream_branch("stable")
    @repo.configure!(push: "upstream", remotes: @repo.remotes, bases: ["upstream/stable"], trunks: ["main"])
    assert_equal %w[upstream/main upstream/stable], Outbox::Repo.find!("demo").bases
  end
end
