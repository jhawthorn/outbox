# frozen_string_literal: true

module Outbox
  # Approving a new branch into the trunk it forked off (Repo#trunks), the
  # way a pull request is merged: as a merge commit, or rebased onto the
  # trunk's tip, which is a fast-forward when the trunk has not moved. The
  # trunk is pushed, not the branch, and the staged branch is then deleted,
  # its work being on the trunk.
  #
  # Like any approval, it is a job on the repo's actor, and refused if the
  # staged branch or the trunk has moved since the reviewer looked: both
  # say what the result will be.
  class Repo
    METHODS = %i[rebase merge].freeze

    # What approving a new branch into its trunk would do. trunk is the
    # push remote's branch, by name, and tip what upstream has there.
    # ahead and behind count the commits the branch has that the trunk
    # lacks and the other way about. conflicts names the files a merge of
    # the two would conflict in; merges says whether the branch's own
    # commits include a merge, which a rebase cannot replay.
    class Landing
      attr_reader :trunk, :tip, :ahead, :behind, :conflicts

      def initialize(trunk:, tip:, ahead:, behind:, conflicts:, merges:)
        @trunk = trunk
        @tip = tip
        @ahead = ahead
        @behind = behind
        @conflicts = conflicts
        @merges = merges
      end

      def fast_forward? = behind.zero?
      def merges? = @merges

      # Why method cannot be used, or nil when it can.
      def refusal(method)
        if conflicts.any? then "it conflicts with #{trunk} in #{conflicts.join(", ")}"
        elsif method == :rebase && merges? && !fast_forward? then "its commits include a merge, which a rebase cannot replay"
        end
      end
    end

    # What an approval into a trunk did: the trunk's tip before and after.
    class Landed
      attr_reader :branch, :trunk, :method, :old, :new

      def initialize(branch:, trunk:, method:, old:, new:)
        @branch = branch
        @trunk = trunk
        @method = method
        @old = old
        @new = new
      end

      def fast_forward? = method == :rebase && branch.staged == new
    end

    # The Landing of a new branch that forks off a trunk, nearer to it than
    # to any other base, or nil: for a branch that is not new, a repo with
    # no trunks, and a branch nearer some other base.
    def landing(branch)
      b = resolve(branch)
      return nil unless b.status == :new && trunks.any?
      ref, = nearest_base(b.staged)
      remote, _, trunk = ref.to_s.partition("/")
      return nil unless remote == push_remote && trunks.include?(trunk)
      tip = git("rev-parse", "--verify", "--quiet", "#{upstream_ref(trunk)}^{commit}", ok: [0, 1]).strip
      return nil if tip.empty?
      behind, ahead = git("rev-list", "--left-right", "--count", "#{tip}...#{b.staged}").split.map(&:to_i)
      merges = !git("rev-list", "--merges", "-n", "1", "#{tip}..#{b.staged}").strip.empty?
      conflicts = behind.zero? ? [] : merge_tree(tip, b.staged)[1]
      Landing.new(trunk:, tip:, ahead:, behind:, conflicts:, merges:)
    rescue GitError
      nil
    end

    # Approve a new branch into the trunk it forks off, by method (:merge or
    # :rebase), and delete the staged branch. expected is the staged tip
    # the reviewer saw and expected_trunk the trunk's (nil, from the CLI,
    # for whatever they are now); identity commits what is made. Returns
    # the Landed.
    def merge!(name, method:, identity:, expected: nil, expected_trunk: nil)
      method = method.to_sym
      raise ArgumentError, "no such way to approve: #{method}" unless METHODS.include?(method)
      b = branch(name)
      check_sha!(b, "changed", "deleted", expected, b.staged)
      l = landing(b) or raise GitError, "#{name} is not a new branch forked off a trunk, so there is nothing to approve it into"
      if expected_trunk && l.tip != expected_trunk
        raise GitError, "#{l.trunk} changed upstream since you reviewed #{name} (reviewed #{expected_trunk.to_s[0, 10]}, now #{l.tip[0, 10]}). Review it again."
      end
      if (why = l.refusal(method))
        raise GitError, "#{name} cannot be #{method == :merge ? "merged into" : "rebased onto"} #{l.trunk}: #{why}"
      end

      new =
        if method == :merge then merge_commit(b, l, identity)
        elsif l.fast_forward? then b.staged
        else rebased(b, l, identity)
        end
      ref = "refs/heads/#{l.trunk}"
      push("--force-with-lease=#{ref}:#{l.tip}", "#{new}:#{ref}")
      git("update-ref", upstream_ref(l.trunk), new)
      # A staged trunk with nothing of its own to review stays that way: it
      # follows upstream, as a fetch would have it. One with work of its own
      # is left where it is, now diverged.
      follow!(l.trunk, new, l.tip)
      begin
        git("update-ref", "-m", "outbox: approved into #{l.trunk}", "-d", "refs/heads/#{name}", b.staged)
      rescue GitError
        # Pushed to since it was looked at: that push is for review in turn.
      end
      Landed.new(branch: b, trunk: l.trunk, method:, old: l.tip, new:)
    end

    private

    # [tree, conflicted paths] of merging two commits.
    def merge_tree(ours, theirs)
      out = git("merge-tree", "--write-tree", "--name-only", "--no-messages", ours, theirs, ok: [0, 1])
      tree, *conflicts = out.lines.map(&:chomp).reject(&:empty?)
      [tree, conflicts.uniq]
    end

    def merge_commit(b, l, identity)
      tree, conflicts = merge_tree(l.tip, b.staged)
      raise GitError, "#{b.name} conflicts with #{l.trunk} in #{conflicts.join(", ")}" if conflicts.any?
      into = l.trunk == default_branch ? "" : " into #{l.trunk}"
      commit_tree(tree, [l.tip, b.staged], "Merge branch '#{b.name}'#{into}\n", identity.author_env, identity)
    end

    # The branch's commits made again on the trunk's tip, each keeping its
    # author, date and message, as git rebase would.
    def rebased(b, l, identity)
      shas = git("rev-list", "--reverse", "--topo-order", "#{l.tip}..#{b.staged}").split
      tip, = replay(l.tip, shas.map { |sha| Step.new(:pick, sha) }, identity)
      raise GitError, "rebasing #{b.name} onto #{l.trunk} leaves nothing to add" if tip == l.tip
      tip
    end
  end
end
