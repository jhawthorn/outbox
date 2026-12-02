# outbox

A git remote that holds pushes for human review before forwarding them to the real remote.

Push to `http://localhost:8080/<name>.git` instead of the upstream. A web UI shows each
branch's commits and diff against upstream. A human approves (outbox pushes to upstream)
or discards (staged branch is reset). Nothing reaches upstream without approval.

## Configuration

Which repositories exist, and which remotes each one tracks, is itself kept in git and
changed through the same review. The approved copy is a bare repo at
`$OUTBOX_DATA/config.git` holding one file, `outbox.conf`, in git's own config syntax:

```
[remote "you"]
    url = https://github.com/you/${name}.git
[remote "ruby"]
    url = https://github.com/ruby/${name}.git

[repo "ruby"]
    push = you
    fetch = ruby
    base = ruby/master
    base = ruby/ruby_4_0

[repo "myapp"]
    push = you
    trunk = main
```

A remote is named once, and `${name}` in its url stands for each repository's name, as in
Gerrit's replication config. A url without `${name}` is one repository, so only one entry
may use it. Remote names are ref path components in every clone: no `/` or `.`, and not
`origin`.

- `push` is the remote approvals go to (`upstream` in the rest of this README).
- `fetch`, any number, are remotes that are only ever fetched: the repo a fork came from,
  say.
- `base`, any number, as `remote/branch`, are where new work starts. A new branch is
  shown against the one it builds on, the one leaving it the fewest commits of its own,
  the first listed on a tie. Without any, the base is the push remote's default branch.
  Its commits are everything from where it forks off that base, the same range its diff
  covers, including any another remote has, such as those of a branch it is stacked on.

- `trunk`, any number, are branches of the push remote (`main`, not `you/main`) that work
  comes back into. A new branch forked off one is approved into it, rather than pushed
  under its own name (Approving into a trunk, below). Each trunk is a base too, listed
  ahead of the others. Without one, every branch is pushed as itself.

`upstream = <url>` in place of `push` is the older form: a push remote called `upstream`,
with that url. It can be combined with `fetch` and `base`.

Each staging repo keeps its remotes as git remotes of the same names, fetched into
`refs/remotes/<remote>/*`, and records which is the push remote (`outbox.push`) and the
bases (`outbox.base`) in its own git config.

That repo is never served. What is served is `_config.git`, a staging repo like any
other whose upstream is the approved copy. Anyone who can push, agents included, can
clone it, edit the file, and push; the change shows up for review with a diff, and
approving it is what makes it real. Then the outbox creates a staging repo for each new
entry and brings the remotes of the others in line: adds new ones, re-points moved ones,
renames the push remote when only its name changed (keeping what it has, so pending
branches stay pending against it), and removes ones no longer listed along with their
fetched refs. Every repo that is new, or gained or re-pointed a remote, is fetched. Nothing
is fetched from a proposed remote until a human has approved it.

Nothing is ever deleted by a configuration change. A staging repo whose entry is removed
stays on disk and in the UI until the operator runs `bin/outbox remove <name>`, which is
the only thing that deletes one. A staging repo that predates the configuration is in the
same position: on disk, served, reviewed, just not listed in `outbox.conf`.

Agents can read `outbox.conf` from a clone of `_config.git` to learn which repositories
exist and what their remotes are. Its `main` is the staged copy and may hold proposals
not yet approved; `refs/remotes/upstream/main` in the same repo is the approved state.

`bin/outbox add` and `remove` edit the approved copy directly, for the operator. In the
container, run it as the server's user, since the data directory belongs to it:

```sh
podman compose exec -u outbox outbox bin/outbox add myapp git@github.com:you/myapp.git
```

## Layout

- `lib/outbox/config.rb` — the configuration above: creating the two repos, reading
  the approved file with `git config --blob`, and `apply!`, which makes `repos/` match.
- `lib/outbox/repo.rb` — one bare repo per name under `$OUTBOX_DATA/repos/<name>.git`.
  `refs/heads/*` is what was pushed here; `refs/remotes/<push>/*` is the real remote,
  and `refs/remotes/<other>/*` each fetch-only one. A branch is pending when it differs
  from the push remote's. States: ready, new, deleted, diverged, synced. A diverged
  branch moved onto a newer base is also rebased (below).
- `lib/outbox/git_http.rb` — Rack middleware serving smart HTTP via `git http-backend`.
- `lib/outbox/app.rb`, `views/` — Sinatra UI. Routes: `/`, `/repos/:name` (what awaits review),
  `/repos/:name/branches/*`, `.../commits/:sha`, each also as `.patch` (raw diff),
  plus POST `approve` (with `method` `rebase` or `merge`, into a trunk), `discard`, `comments`, `fetch`, the edits (Editing, below), and `/events`,
  which keeps pages current (below). The browsing pages are under `/repos/:name` too (Browsing, below).
- `lib/outbox/comment.rb` — a review comment, in git-appraise's format (Review comments,
  below).
- `lib/outbox/edit.rb` — editing a staged branch while reviewing it: changing files in its
  own commits, and rewording, squashing, moving and dropping those commits (Editing, below).
- `lib/outbox/merge.rb` — approving a new branch into its trunk, as a merge commit or
  rebased onto it (Approving into a trunk, below).
- `lib/outbox/github.rb` — where to go on GitHub after an approval (After approving,
  below).
- `lib/outbox/browse.rb` — what the browsing pages read: branch names in URLs, history,
  the file list, `git grep`, `git blame`, every ref with its tip.
- `lib/outbox/diff.rb` — parses a patch for the summary: files, status, counts, and
  lines with hidden characters. The diff body itself is drawn in the browser.
- `assets/diffs.js` — the diff viewer: [@pierre/diffs](https://diffs.com) (Shiki
  highlighting), fetching the `.patch` URL and drawing every file in one CodeView, which
  becomes the page's scroller (the rest of the page is its header). File headers are
  pierre's, with outbox's fold toggle, mode/binary notes and hidden-character badge in
  their slots, from data attributes on the server's file sections. An image (an SVG
  as well as its text) is shown as it was and as it is, above its lines, from
  `/repos/<name>/blobs/<id>/<file name>`, served sandboxed like raw files. Each file can be
  shown whole, and selected line numbers go in the URL (`#f1-R10-R14`, `L` for the old
  side), so lines can be linked to. Beside a diff of five files or more, its files as a
  tree, in the diff's order, following the file being read (a button shows or hides it
  for any diff). A file page is the same CodeView with one file item (`#L10-L14` selects
  lines). `rake assets` bundles it with esbuild into `public/diffs/`
  (gitignored; needs pnpm). Without it the pages still work, with a notice and a link to
  the raw patch instead of rendered diffs.
- `assets/browse.js` — the rest of what pages do in the browser: the branch picker, the
  file finder (ranked by [fzy.js](https://github.com/jhawthorn/fzy.js)), keyboard
  shortcuts, copy buttons, filtering the branch list, and markdown
  (marked, then DOMPurify). Bundled beside diffs.js. Without it, markdown shows as its
  source and the picker's menu is a link to the branch list.
- `lib/outbox/git.rb` — git wrapper. Arguments as arrays, never a shell. Subprocesses get
  a minimal environment (`unsetenv_others`), not the server's.
- `lib/outbox/repo_actor.rb` — one Ractor per repo; the only thing that writes to it.
  Jobs (fetch, approve, discard) arrive on its port; it reports progress and results.
- `lib/outbox/hub.rb` — main-Ractor side: spawns actors, queues jobs, folds their events
  into a per-repo Status that the UI reads. Reads (branches, diffs) bypass the actor.
  Applies the configuration at boot and after each approval on `_config`. Fetches after
  every push and on a 30-minute timer (Fetching, below). Tells open pages about every
  change, through the notifier.
- `lib/outbox/notifier.rb` — the `/events` stream: holds every open page's connection
  and writes to them all from one thread.
- `lib/outbox/push_watcher.rb` — notices pushes, which land through the git daemon in
  another container, by the mark each repo's `post-receive` hook leaves, for the hub to
  tell open pages and fetch.
- `bin/outbox` — CLI for the same operations, synchronous, in its own process.
- `test/` — minitest unit tests, `smoke_test.rb` against a booted server, and `browser/`,
  Playwright tests in Chromium for what only runs in the browser: the diff viewer, live
  updates, confirm dialogs, the offline page, and that pages fit a phone's screen.

Pushes to upstream use `--force-with-lease` against the last fetched sha. Diverged
branches need an explicit force. Approve and discard carry both the staged and the upstream sha the reviewer
saw, and are refused if either has moved, since the diff runs between the two. A branch's diff runs from upstream's current tip to the
staged tip, so for a diverged branch it is exactly what the force push changes there: an
amended commit shows as the amendment, and anything only upstream has shows as removed.

A branch rebased onto a newer base is diverged too, but that diff would be mostly the
base's own commits, so a rebase is told apart and shown for what it is. A diverged branch
is rebased when its staged commits build on one commit a remote has (`git rev-list
--boundary`, against every remote's refs) and that is not where upstream's version of the
branch builds; the commits between are counted as picked up, not as the branch's. The
page then lists only the branch's own commits, resting on the commit it was rebased onto,
and diffs the staged tip against upstream's version of the branch replayed onto that
commit (`git merge-tree`): a plain rebase shows no changes, an amend shows the amendment,
and a conflict shows the markers being replaced by the resolution, with the files named.
On every diverged branch, `git range-diff` pairs the staged commits with upstream's: each
staged commit is marked unchanged or changed from the one it carries over, and only the
upstream commits nothing carries over are listed as dropped. The pairing is skipped past
200 commits a side, since it compares each commit with every other.

## Approving into a trunk

In a repository with a trunk, work can arrive as topic branches, one per piece of work,
rather than everyone pushing to `main`. A new branch whose nearest base is a trunk is
shown, and approved, as a proposal for that trunk: its page says what the trunk has done
since the branch forked off it, and the approve button is a split button, as GitHub's merge
button is. It says what it will do, and the arrow beside it opens the other ways, each with
a line on what it does:

- **Rebase onto main** replays the branch's commits onto the trunk's tip, each keeping its
  author, date and message, committed as `OUTBOX_AUTHOR` (as edits are), with the same
  `merge-tree` replay as editing. When the trunk has not moved this is a fast-forward and
  is labelled so: the commits go up as they are, shas and all.
- **Merge into main** makes a merge commit, `Merge branch '<branch>'`, on the trunk's tip,
  even when it could fast-forward, as GitHub's merge button does.
- **Push as a new branch** is the approval a branch has without a trunk.

Rebase is offered first; a choice made in the menu relabels the button, and is remembered
for the repository in the browser and offered again the next time it can be used. The
button's label follows the checked choice in CSS (`:has()`), so it says what will be posted
even without the script. Only the trunk is pushed, with
`--force-with-lease` against the tip the reviewer saw, which the form carries besides the
staged sha: if the trunk has moved since, the approval is refused, as it is when the
branch has. Then the staged branch is deleted, since its work is on the trunk, and the
staged trunk follows upstream if it had nothing of its own staged. The verdict comment on
the reviewed tip says where the work went, naming the trunk's new sha, since a rebase
makes commits whoever pushed has never seen.

When the branch conflicts with the trunk's newer commits (`git merge-tree`, run for
the page), both ways in are disabled and the page names the files: the branch has to
be rebased and pushed again, or pushed as a new branch. A branch with merges among its
commits can be merged but not rebased once the trunk has moved. A rebase that merges
cleanly as a whole but not commit by commit is only found out on approving, and refused
then, naming the commit.

`bin/outbox approve <name> <branch> --rebase` (or `--merge`) does the same from the shell.

## After approving

Approving goes back to the repository's Review page, which says, once the push is made,
what was approved, with where to go next when the push remote is on github.com:

- **Open a pull request**, for a branch pushed under its own name, into the base it was
  shown against (`compare/<base>...<branch>?expand=1`; across forks,
  `<owner>:<branch>`). The base is read before the push, as the nearest base (`ruby/master`
  for a fork's topic branch), and none is offered when that is the branch itself
  upstream, as for `main` pushed to `main`. For a branch that was already upstream,
  GitHub's page shows the pull request already open, if there is one.
- **Compare**, `<old>...<new>`, what the push changed, for a branch that was upstream
  already, and for a trunk an approval went into.

Only the pull request is the page's green button; Compare is a plain one. These are kept,
the last five, until dismissed, unlike the quiet "last did X" line, which the next fetch
replaces. Approving a branch again takes the place of its notice, and when the push
follows on from the last, Compare covers both. Remotes elsewhere get the same notice
without links.

## Review comments

A branch page's review panel has a Comment button, for a comment on the whole of what is
staged, and each line of its diff a `+` beside its number (drag along the numbers for
several lines) that opens a form under it. Comments show under the review panel, once there
are any, and line comments under their lines as well. After another push, what was said
about the earlier ones is folded beneath them: each tip the branch's reflog has that has
comments (every push and discard moves the branch, and bare repos here keep reflogs). Any
commit's own page, `/repos/<name>/commit/<sha>`, shows the comments on it. Comments are kept in git, as [git-appraise](https://github.com/google/git-appraise)
keeps them: git notes under `refs/notes/devtools/discuss`, one line of JSON per comment
in its [comment format](https://github.com/google/git-appraise/blob/master/schema/comment.json):

```json
{"timestamp":"1761654000","author":"jh","location":{"commit":"<sha>","path":"lib/a.rb","range":{"startLine":3,"endLine":5}},"description":"Why?"}
```

The note is on the staged tip that was reviewed (git-appraise puts it on a review's first
commit, but a branch here has no first commit that survives a rebase). `location` is
absent for a comment on the whole of it; its `commit` is the staged tip for lines the
change has, and the commit the diff starts from for lines it removes. Approving and
discarding leave a comment too, with `resolved` true or false, git-appraise's accepted
and rejected. `author` is the username the reviewer gave with the password (`reviewer`
without one).

Comments can be edited and deleted; approvals and discards can't. An edit is a new line
that repeats the comment with the new text and sets `original` to the id of the comment it
replaces, where a comment's id is the SHA-1 of its line. This is how git-appraise does it.
The latest edit is the one shown. Deleting a comment removes its line, and the lines of its
edits, from the note.

So whoever pushed reads the review with git, from the same remote:

```sh
git fetch origin 'refs/notes/devtools/*:refs/notes/devtools/*'
git notes --ref=devtools/discuss show <sha>     # or: git log --notes=devtools/discuss
```

Pushes cannot write there (the `update` hook allows only branches), so a comment is always
the reviewer's. Comments are written from requests and from repo actors alike, so a write
goes through a private notes ref and moves `refs/notes/devtools/discuss` only if nobody
else has meanwhile, trying again if they have (`Repo#add_comment!`).

## Browsing

Each repository's pages read like a code host's, under four tabs. Review comes first, since
reviewing is what the outbox is for: `/repos/<name>` lists the branches awaiting review,
each with its latest commit, and approve and discard come back to it. Code is the default
branch's files and the last commit to touch each (a README is a file like any other, not
drawn beneath them); Commits is the history, one list, newest first;
Branches every branch of every remote.

URLs name a commit the way people do: `/repos/<name>/tree/<rev>/<path>`, where `<rev>` is a
staged branch (`main`, `topic/x`), a remote's branch (`upstream/main`, `ruby/master`), a
tag, or a sha, full or abbreviated. Branch names have slashes, so the longest leading run
of path segments that names a ref is the ref. A staged branch is what was pushed here, so
it may hold work not yet approved; its pages say so and link to the review. The same
shape serves `raw/` (the bytes, never as anything a browser would run: text as text,
images as images, all sandboxed), `blame/`, and `commits/` (history, of a path if one is
given). `/repos/<name>/commit/<sha>` is any commit in the repository, with its diff;
`/repos/<name>/branches` every branch of every remote, and tags; `/repos/<name>/search`
`git grep` in one commit, a fixed string or an extended regexp, ignoring case unless the
query has a capital; `/repos/<name>/compare/<base>...<head>` what one rev has that another
does not, commits and diff, the way a pull request shows it. GitHub's `/blob/` URLs redirect
to `/tree/`.

Any diff can be read with whitespace changes hidden (`?w=1`, `git diff -w`, on the page and
its `.patch`); the page then says so, since indentation can matter.

A directory lists the last commit to touch each entry, filled in after the page is drawn
from one walk of the history (`tree-commits/`), which stops once every entry has one or
after five seconds. Blame is coloured in the browser with the file view's highlighter,
and each run of lines links to the blame before the commit that last changed it.

Markdown files are rendered in the browser and sanitised there with
DOMPurify. What a pusher writes runs on a page behind the reviewer's password, so besides
scripts and handlers, forms and buttons are removed too: one could post an approval from
this origin. Relative links go to the file's page here, images to `raw/`; images from
anywhere else are not loaded until clicked, since loading one tells its author when the
file was read and from where. `?plain=1` shows a markdown file as code.

Every name a pusher chooses (branches, paths) is percent-encoded in every URL and escaped
everywhere else, and no page builds script from one: the confirm questions on approve and
discard are `data-confirm` attributes. A staged branch cannot stand in for anything else by
its name: a full sha in a URL is that commit, and a remote's branch or a tag wins over a
staged branch of the same name, which the branch picker then leaves out.

Keys: `/` search, `t` find a file by name, `y` turn the URL into a permalink (the branch
replaced by its sha), `b` blame, `h` history, `j`/`k` next and previous file in a diff, `?`
the list.

## Editing

A small fix needn't go back to whoever pushed. The commits a branch adds, the ones no
remote has yet, can be edited while reviewing them, and what that makes is staged like
any push: it waits for review, and nothing reaches upstream until it is approved.

- **Files, in the diff.** Each file in a branch's or a commit's diff has an Edit button,
  which turns the diff into an editor where it is (pierre's, so the diff stays current as
  you type). Several files can be edited at once. A bar at the foot of the page saves
  them: folded into one of the branch's commits, which keeps its message, or as a new
  commit on top, with a message. It offers the commit the page is of, on a commit's page;
  otherwise the last of the branch's commits to change the file, as that is most likely
  where a fix belongs; a new commit if none did. <kbd>Ctrl</kbd>+<kbd>Enter</kbd> saves.
  A file's own page (Code) has the same Edit on a branch being reviewed.
- **Commits, in the list.** Each of the branch's own commits has a menu, in the branch
  page's list and on its own page: Edit message (in place of the message), Squash into
  the commit before it (adding this message to that one's), Fixup into it (keeping only
  that one's), Move up and down (in the list), Drop, and Move to a new branch.
- **A commit to a branch of its own.** Move to a new branch asks for a name (suggesting
  one from the subject) and cherry-picks the commit onto the point where the branch
  forks off its nearest base, so it can be reviewed, approved and opened as a pull
  request separately. It is removed from the original branch and later commits are
  rebased; a branch left with nothing that is not upstream is deleted. Both branches move
  in one `update-ref --stdin` transaction, so a push to either in the meantime cancels the
  whole thing. A commit that depends on earlier ones conflicts, and nothing changes. Undo
  on the original branch puts the commit back; the new branch stays.
- **Rebasing onto what it builds on.** When what the branch's own commits build on has
  moved on, the review panel says how far, with Rebase onto `<ref>`, which makes them
  again on its tip, as `git rebase` would: each keeping its author, date and message, and
  one that is then empty (its change is upstream already) dropped. That is upstream's
  version of the branch when upstream moved on under it, so approving it is a plain push
  rather than a force; for a branch upstream does not have, its nearest base. It is not
  offered when the commits do not build on that ref's history (a branch stacked on
  another, whose commits a move onto the base would lose), when the branch reworks
  commits upstream has (range-diff pairs one as changed), nor for a branch going into a
  trunk, which approving rebases. A commit that no longer applies refuses the whole
  thing, naming the commit and files; that one is rebased by hand and pushed again.
- **Undo.** While an edit is the branch's last move, its page says what it did, with Undo,
  which puts the tip back.

Only a straight line of commits is edited (no merges), up to 200, and only files that are
text: not binary, not a symlink, UTF-8, under 1 MB. A file whose lines end in CRLF keeps
them.

Nothing here has a worktree. A change to files is made as a commit on the commit whose
files were edited (a throwaway index: `GIT_INDEX_FILE`, `update-index --index-info`,
`write-tree`), and then every edit is a replay, as `git rebase -i` would do it: each of
the branch's commits made again on the one before, with `git merge-tree
--merge-base=<its parent>` and `git commit-tree`, keeping its author, author date and
message; the committer is whoever edited. A change folded into a commit is a `fixup` put
after it; one made on an earlier commit's page is of the files as they were then, and the
later commits are replayed on it. A commit already on the right parent is kept as it is,
sha and all, and one a replay leaves empty is dropped. If a commit no longer applies,
nothing changes and the page says which commit and which files; what was typed stays.

An edit moves the branch the way a push does: `update-ref` from the tip it was read at,
so a push that lands first wins and the edit is refused. That is why edits are written
from the request, as comments are, and not queued on the repo's actor: they are pushes
from the browser, and git's compare-and-swap is what keeps them apart from the other
pushes. A file edit is not refused only because the branch has moved on: it is made on
the commit that was edited, if that is still one of the branch's.

Each edit is in the branch's reflog as `outbox: edit by <who>: <what>`, which is how the
page knows the last move was one. Every edit also leaves a review comment on the tip it
replaced, "Edited in the outbox: <what>. <branch> is now <sha>.", so whoever pushed that
learns from its review what became of it. Undo takes the comment back.

New commits are authored, and every commit an edit makes is committed, as
`OUTBOX_AUTHOR` (`Name <email>`) from the server's environment; without it, as the
reviewer's username, `<outbox@localhost>`.

## Live pages

Pages follow what happens without a reload: a push landing, a job queued, running and
finishing, an approval made in another tab. Each page opens `GET /events`, a stream of
server-sent events, each naming a repository and saying whether its refs may have moved
(`refs`: a push, a finished job), a review comment was written (`comments`), or only its
job status changed (`status`). The index
cares about every repository, a repository's pages about their own. On an event the page
fetches itself again, at most about once a second.

The index and a repository's page swap in the new content. A branch page, and a commit
page, do not: what gets approved must be what was reviewed, so a page never changes under
the reader. When the branch has moved, or the page is gone, a notice says so and offers a
reload, and the page's approve and discard buttons are disabled. (The server would refuse
them anyway if the staged sha moved: each carries the sha the page showed.)

New comments also get a notice with a reload button, but approve and discard stay enabled,
because a comment doesn't change what would be approved. To tell when the comments have
changed, each page carries a hash of the ones it shows.

Every event has an id counting up from the server's start, pages are drawn with the id
they reflect, and a stream opens by saying the latest. A page that missed something while
it had no stream (still loading, in a hidden tab, reconnecting after a restart) sees the
difference and fetches itself once. A hidden tab closes its stream, since a browser allows
only a few connections to one host over HTTP/1.1, and opens it again when shown.

The server knows of its own jobs. Pushes are another matter: agents push to the git
daemon, a separate container, and the only trace of a push in this process is on the
shared volume. Each staging repo has a `post-receive` hook (installed with the `update`
hook, on creation and on every fetch) that touches `outbox-pushed` in the repo, and the
`PushWatcher` stats that file in every repo once a second.

The stream holds no puma thread. `/events` answers with a Rack 3 streaming body; puma
writes the headers, hands it the socket and moves on, and the notifier's one thread writes
every event to every socket, a burst (git's progress lines) collapsed to one per repository
and kind, with a comment every 15 seconds when quiet. A socket that will not take a write
is dropped rather than waited on; its browser reconnects. Behind a proxy the stream must
not be buffered (`X-Accel-Buffering: no` is sent for nginx).

## Upstream auth

Remotes are https URLs or local paths. One token, `OUTBOX_UPSTREAM_TOKEN` in the
server's environment, authenticates every fetch and push. On GitHub that is a fine-grained
personal access token with Contents read and write on the repositories the outbox may
push to; adding a repository is then one line in `outbox.conf` and nothing else. Git only
asks for it when a remote demands credentials, so a public fetch-only remote never sees
it; one that does ask, on any host, is given it.

Git asks for credentials through `GIT_ASKPASS`, set to `bin/outbox-askpass`, which git
runs directly (no shell) and which answers from its environment, so the token is never a
command-line argument. Only the fetch and push commands get it. The commands that read the
local repo, `git http-backend`, and the git daemon container never see it.

ssh and `git://` upstreams are refused by the configuration check, since there is nothing
here to authenticate them with. Local paths need no token.

## Access

`OUTBOX_PASSWORD` is required; the server refuses to start without it. Every request
needs it as HTTP basic auth (any username). Browsers remember it; git stores it in your
credential helper after the first prompt. It travels in the clear, so this assumes a
trusted LAN. Put a TLS proxy in front if that is not true.

An agent must never have the password: with it, an agent can approve its own push. Two
ways to give agents git access without it:

- `OUTBOX_GIT_AUTH=none`: the git endpoint on the main port (`/<name>.git/*`) needs no
  password. Simplest. Means anything on the LAN can clone and push.
- Default: the git endpoint needs the password too, and agents use `outbox-git`, a plain
  `git daemon` with push enabled on the compose `agents` network, not published to the
  host and mounting only the repos volume. Agent containers join that network and use
  `git://outbox-git/<name>.git`. The network is `internal`, so agents need a second
  network for the LLM API.

Either way agents get no credentials of any kind.

Every staging repo has an `update` hook that rejects pushes to anything but
`refs/heads/*`. Without it, `receive-pack` would accept an update to
`refs/remotes/upstream/<branch>`, which is the outbox's record of what upstream has.
The hook applies to pushes over the daemon and over HTTP alike, and is installed on
create and re-checked on every fetch.

## Fetching

Every remote of a repo is fetched, the push remote first, when its entry is approved or
changed, once per repo at boot, after every push to it, every 30 minutes, and when you
click "Fetch upstream" on a repo page or "Fetch all upstreams" on the index. A fetch-only
remote that fails does not stop the push remote's fetch from taking effect.

The fetch after a push is what keeps a branch page honest. It is computed against upstream
as of the last fetch, so a branch an agent built on a newer upstream than the outbox had
would otherwise show upstream's own commits as new work. The `PushWatcher` notices the
push and queues the fetch behind whatever the repo is doing; a burst of pushes shares one,
since a fetch that has not started yet will see all of them.

The timer looks once a minute and fetches every repo whose last fetch finished 30 minutes
ago or more, whatever started it, unless one is already queued or running. So a repo that
gets pushed to often is not also fetched on the clock, and one whose upstream is down is
tried again every 30 minutes rather than hammered. A successful fetch clears an earlier
fetch's failure, but leaves another job's failure (an approval refused, say) showing until
it is dismissed, so a fetch nobody asked for does not hide it.

A push can land while a fetch runs. A branch only follows upstream from the sha the fetch
saw it at (`update-ref` with the old value), so a push in between stands.

Clones see only `refs/heads/*` unless told otherwise (review comments are fetched the
same way; see Review comments). A client that also fetches
`+refs/remotes/*:refs/remotes/*` from the staging repo gets every remote's branches beside
its own `origin/*`: `you/main` is what the push remote has, `ruby/master` a fetch-only
remote's.

## Run

```sh
bundle install
bundle exec rake assets                     # diff viewer bundle; needs pnpm
OUTBOX_PASSWORD=... OUTBOX_UPSTREAM_TOKEN=... bundle exec puma -p 8080 config.ru   # data in ./data
bin/outbox add myapp https://github.com/you/myapp.git    # or push to _config.git and approve
                                            # (in the container: podman compose exec -u outbox outbox bin/outbox add ...)
bundle exec rake test                       # unit tests, git against temp dirs
bundle exec rake smoke                      # end-to-end, uses a temp dir and a random port
bundle exec rake browser                    # Playwright in Chromium; needs pnpm, builds the bundle
```

The browser tests are `test/browser/*.spec.js`. Playwright starts `test/browser/server.rb`,
which seeds repositories in each state the tests look at into a temp dir and boots puma on
port 48080 (`OUTBOX_TEST_PORT` to change). `rake browser -- --headed` watches, `--ui` steps
through; see `test/browser/playwright.config.js`.

Container: put `OUTBOX_PASSWORD=...` and `OUTBOX_UPSTREAM_TOKEN=...` in `.env`, then
`podman compose up -d --build` (or `docker compose`) and open port 8080 on this machine.
Data lives in the `outbox-repos` and `outbox-config` volumes. Rootless podman is fine;
nothing needs root.

## Not yet done

Things discussed and deliberately left.

- **Adding, deleting and renaming files from the browser, and editing a branch with
  nothing to review.** Editing is for fixing what is being reviewed; new work is pushed.
- **Resolving a conflict in the browser.** An edit that does not replay cleanly is
  refused, with the commit and files named.

- **Reading the approved configuration from a clone.** Agents have to know to look at
  `refs/remotes/upstream/main` of `_config.git` rather than `main` if they want only
  approved entries. Serving the approved copy read-only under its own name would be
  plainer, at the cost of a second served repo.
- **Upstream webhooks.** Fetching on a push from GitHub would see upstream changes within
  seconds rather than 30 minutes, but needs the outbox reachable from the internet.
- **Diff base for a new branch** is the merge-base with the nearest base, like a GitHub
  compare. A branch forked from a remote branch that is not a base shows that branch's
  commits too. `git rev-list --boundary <branch> --not --remotes` finds the exact
  attachment point in one call and would be more accurate when there is a single boundary.
- **Base patterns.** `base = ruby/ruby_*`, so a new stable branch needs no config change.
- **One remote name, different places.** A remote's name means one url pattern in every
  repo. Scoping a remote to one repo (`[remote "upstream.nokogiri"]`, winning over
  `[remote "upstream"]` there) would lift that; remote names have no `.` to keep it free.
- **Proposals not named for branches.** Pushes to something like
  `refs/for/<remote>/<branch>` rather than branch names matched one-to-one.
- **Commit limits disagree.** The branch page lists up to 200 commits; the commit page
  validates against 1000. Past 200 the two views do not match.
- **Replies from the pusher.** Agents can read comments but not write them, since pushes
  to `refs/notes/*` are refused. Accepting pushes to the notes ref would need the hook to
  check that they only add comments, and never verdicts.
- **Telling mailroom.** Open pages hear of a new comment; nothing outside does.
  `Hub#commented` is where that would go.
- **Editing the merge commit's message, and squashing.** A merge into a trunk is
  `Merge branch '<branch>'`; GitHub's third way in, squash and merge, is left out.
- **Approving a branch upstream already has into a trunk.** Only new branches are offered
  it; one that is already a branch upstream (a pull request's, say) is pushed as itself.
- **Merge commits** get a "merge" badge in the commit list. GitHub does not badge them;
  it shows the parents on the commit page instead. Undecided.
