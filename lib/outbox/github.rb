# frozen_string_literal: true

require "erb"

module Outbox
  # Where on GitHub to go after an approval: opening a pull request for a
  # branch just pushed, or seeing what a push changed. Only for remotes
  # whose url is a github.com repository; any other gets no links.
  module GitHub
    URL_RE = %r{\Ahttps://(?:[^@/]+@)?github\.com/([^/\s]+)/([^/\s]+?)(?:\.git)?/?\z}i

    # A link after an approval: what it says, and where it goes.
    class Link
      attr_reader :label, :url

      def initialize(label, url)
        @label = label.freeze
        @url = url.freeze
        freeze
      end
    end

    # [owner, name] of a github.com repository url, or nil.
    def self.repository(url)
      m = URL_RE.match(url.to_s) or return nil
      [m[1], m[2]]
    end

    def self.base_url((owner, name)) = "https://github.com/#{esc(owner)}/#{esc(name)}"

    # Each part of a branch name escaped, its slashes kept.
    def self.path(branch) = branch.to_s.split("/", -1).map { |s| esc(s) }.join("/")

    def self.esc(text) = ERB::Util.url_encode(text)

    # GitHub's page for opening a pull request of head, a branch of the
    # repository at head_url, into base, a branch of the one at base_url.
    # nil unless both are on GitHub.
    def self.pull_request_url(base_url, base, head_url, head)
      to = repository(base_url) or return nil
      from = repository(head_url) or return nil
      spec =
        if to.map(&:downcase) == from.map(&:downcase) then path(head)
        elsif to[1].casecmp?(from[1]) then "#{esc(from[0])}:#{path(head)}"
        else "#{esc(from[0])}:#{esc(from[1])}:#{path(head)}"
        end
      "#{self.base_url(to)}/compare/#{path(base)}...#{spec}?expand=1"
    end

    # What an approval of b (Repo::Branch, as it was before it was pushed)
    # can be followed by, as Links: a pull request into pr_base
    # ("remote/branch", or nil for none), and the branch or what changed on
    # it.
    def self.approval_links(repo, b, pr_base)
      push_url = repo.remotes[repo.push_remote]
      home = repository(push_url) or return []
      links = []
      if b.staged && pr_base
        remote, _, base = pr_base.partition("/")
        url = pull_request_url(repo.remotes[remote], base, push_url, b.name)
        links << Link.new("Open a pull request into #{pr_base}", url) if url
      end
      case b.status
      when :new
        links << Link.new("View #{b.name} on GitHub", "#{base_url(home)}/tree/#{path(b.name)}")
      when :ready, :diverged
        links << Link.new("Compare #{b.upstream[0, 7]}…#{b.staged[0, 7]} on GitHub", "#{base_url(home)}/compare/#{b.upstream}...#{b.staged}")
      when :deleted
        links << Link.new("Branches on GitHub", "#{base_url(home)}/branches")
      end
      links
    end

    # What an approval into a trunk can be followed by (Repo::Landed): what
    # it changed there, and the trunk's history.
    def self.landed_links(repo, l)
      home = repository(repo.remotes[repo.push_remote]) or return []
      [Link.new("Compare #{l.old[0, 7]}…#{l.new[0, 7]} on GitHub", "#{base_url(home)}/compare/#{l.old}...#{l.new}"),
       Link.new("#{l.trunk} history on GitHub", "#{base_url(home)}/commits/#{path(l.trunk)}")]
    end
  end
end
