local core = require "core"
local common = require "core.common"
local test = require "core.test"

-- Load the plugin from this checkout rather than the installed data directory.
local source = debug.getinfo(1, "S").source:sub(2)
local repository = system.absolute_path(common.dirname(source) or ".")
  :match("^(.*)[/\\]scripts[/\\]lua[/\\]tests$")
package.path = repository .. "/data/?.lua;" .. repository
  .. "/data/?/init.lua;" .. package.path

local git = require "plugins.git.git"

local function write(root, name, text)
  local file = assert(io.open(root .. PATHSEP .. name, "wb"))
  file:write(text)
  file:close()
end

local function run(root, ...)
  local ok, out, err = git.run(root, { ... })
  test.ok(ok, err)
  return out
end

local function status(root)
  local result, err = git.status(root)
  test.not_nil(result, err)
  return result
end

local function paths(entries)
  local list = {}
  for _, entry in ipairs(entries) do list[#list + 1] = entry.path end
  table.sort(list)
  return table.concat(list, ",")
end

local function wait_for(condition)
  local start = system.get_time()
  while not condition() do
    assert(system.get_time() - start < 15, "timed out")
    coroutine.yield(0.02)
  end
end

-- `common.rm` cannot delete the read-only object files of a repository.
local function remove_tree(path)
  local command = PLATFORM == "Windows"
    and { "cmd", "/c", "rmdir", "/s", "/q", path }
    or { "rm", "-rf", path }
  -- Retried, a refresh of the plugin may still be running inside the directory.
  wait_for(function()
    local proc = assert(process.start(command))
    while proc:running() do coroutine.yield(0.02) end
    return not system.get_file_info(path)
  end)
end

local function create_repository()
  local temp = os.getenv("TEMP") or os.getenv("TMPDIR") or "/tmp"
  local root = temp .. PATHSEP .. "git-test-" .. system.get_process_id()
    .. "-" .. math.floor(system.get_time() * 1000000)
  assert(common.mkdirp(root))
  run(root, "init", "-q", "-b", "main")
  run(root, "config", "user.name", "Test")
  run(root, "config", "user.email", "test@example.com")
  run(root, "config", "core.autocrlf", "false")
  run(root, "config", "commit.gpgsign", "false")
  return root
end

test.describe("git plugin", function()
  local root, projects

  test.before_each(function()
    projects = core.projects
    root = create_repository()
  end)
  test.after_each(function()
    core.projects = projects
    -- Opening a document moved into the repository, which would block removal.
    system.chdir(repository)
    remove_tree(root)
  end)

  test.test("parses branch tracking information", function()
    local parsed = git.parse_status(
      "## feature/a...origin/feature/a [ahead 2, behind 3]\0R  new name\0old\0"
    )
    test.equal(parsed.branch, "feature/a")
    test.equal(parsed.upstream, "origin/feature/a")
    test.equal(parsed.ahead, 2)
    test.equal(parsed.behind, 3)
    test.equal(parsed.staged[1].path, "new name")
    test.equal(parsed.staged[1].orig, "old")
    test.equal(#parsed.changes, 0)
  end)

  test.test("stages, unstages and commits before and after the first commit", function()
    write(root, "a [1].txt", "one\n")
    local result = status(root)
    test.ok(result.unborn)
    test.equal(result.branch, "main")
    test.ok(git.stage(root, result.changes))
    test.equal(paths(status(root).staged), "a [1].txt")
    test.ok(git.unstage(root, status(root).staged))
    test.equal(#status(root).staged, 0)
    test.ok(git.stage(root, status(root).changes))
    test.ok(git.commit(root, "first\n\n# kept line"))
    test.equal(#status(root).changes, 0)
    test.match(run(root, "log", "-1", "--format=%B"), "# kept line", nil, true)
  end)

  test.test("discards work tree changes but keeps the index", function()
    write(root, "a.txt", "one\n")
    write(root, "b.txt", "one\n")
    test.ok(git.stage(root, status(root).changes))
    test.ok(git.commit(root, "first"))
    write(root, "a.txt", "two\n")
    test.ok(git.stage(root, status(root).changes))
    write(root, "a.txt", "three\n")
    test.ok(os.remove(root .. PATHSEP .. "b.txt"))
    write(root, "new.txt", "new\n")
    test.ok(git.discard(root, status(root).changes))
    local result = status(root)
    test.equal(#result.changes, 0)
    test.equal(paths(result.staged), "a.txt")
    test.equal(git.read_blob(root, "", "a.txt"), "two\n")
    test.equal(git.read_blob(root, "HEAD", "a.txt"), "one\n")
  end)

  test.test("unstages both sides of a rename", function()
    write(root, "old.txt", "content\n")
    test.ok(git.stage(root, status(root).changes))
    test.ok(git.commit(root, "first"))
    run(root, "mv", "old.txt", "new.txt")
    test.ok(git.unstage(root, status(root).staged))
    local result = status(root)
    test.equal(#result.staged, 0)
    test.equal(paths(result.changes), "new.txt,old.txt")
  end)

  test.test("classifies changed lines", function()
    local editor = require "plugins.git.editor"
    local base = { "a\n", "b\n", "c\n", "d\n" }
    local marks, deletions = editor.compare(base, base)
    test.same(marks, {})
    test.same(deletions, {})
    marks = editor.compare(base, { "a\n", "new\n", "b\n", "c\n", "d\n" })
    test.same(marks, { [2] = "added" })
    marks = editor.compare(base, { "a\n", "B\n", "c\n", "d\n" })
    test.same(marks, { [2] = "modified" })
    marks, deletions = editor.compare(base, { "a\n", "d\n" })
    test.same(marks, {})
    test.same(deletions, { [2] = true })
    marks, deletions = editor.compare(base, { "a\n", "b\n", "c\n" })
    test.same(deletions, { [4] = true })
  end)

  test.test("switches branches and synchronizes with a remote", function()
    local remote = root .. "-remote"
    local other = root .. "-other"
    run(root, "init", "-q", "--bare", "-b", "main", remote)
    write(root, "a.txt", "one\n")
    test.ok(git.stage(root, status(root).changes))
    test.ok(git.commit(root, "first"))
    run(root, "remote", "add", "origin", remote)

    test.ok(git.push(root, status(root)))
    test.equal(status(root).upstream, "origin/main")

    test.ok(git.create_branch(root, "feature/x"))
    test.equal(status(root).branch, "feature/x")
    local branches = git.branches(root)
    local main
    for _, branch in ipairs(branches) do
      if branch.name == "main" then main = branch end
    end
    test.not_nil(main)
    test.ok(git.switch(root, main))
    test.equal(status(root).branch, "main")

    run(root, "clone", "-q", remote, other)
    run(other, "config", "user.name", "Other")
    run(other, "config", "user.email", "other@example.com")
    run(other, "config", "commit.gpgsign", "false")
    write(other, "b.txt", "two\n")
    test.ok(git.stage(other, status(other).changes))
    test.ok(git.commit(other, "second"))
    test.ok(git.push(other, status(other)))

    test.ok(git.fetch(root))
    test.equal(status(root).behind, 1)
    test.ok(git.pull(root))
    test.equal(status(root).behind, 0)

    local cancelled, err = git.fetch(root, { cancelled = true })
    test.not_ok(cancelled)
    test.equal(err, "cancelled")
    remove_tree(remote)
    remove_tree(other)
  end)

  test.test("selects and composes lines", function()
    local stage = require "plugins.git.stage"
    local old = { "a\n", "b\n", "c\n", "d\n" }
    local new = { "a\n", "B\n", "c\n", "d\n", "e\n" }
    local function strip(lines)
      local result = {}
      for i, line in ipairs(lines) do result[i] = line:gsub("\r?\n$", "") end
      return result
    end
    local rows = stage.rows(strip(old), strip(new))
    local function apply(side, range)
      local selected = stage.select(rows, side, { range })
      return stage.compose(rows, old, new, "\n", function(row)
        return selected[row] == true
      end)
    end
    test.equal(apply("b", { first = 2, last = 2, caret = true }), "a\nB\nc\nd\n")
    test.equal(apply("b", { first = 5, last = 5 }), "a\nb\nc\nd\ne\n")
    test.equal(apply("a", { first = 2, last = 2, caret = true }), "a\nB\nc\nd\n")
    test.equal(apply("b", { first = 3, last = 3, caret = true }), table.concat(old))

    -- A missing final newline is kept, and added before appended lines.
    old, new = { "a\n", "b" }, { "a\n", "b\n", "c\n" }
    rows = stage.rows(strip(old), strip(new))
    test.equal(apply("b", { first = 3, last = 3 }), "a\nb\nc\n")
    test.equal(apply("b", { first = 1, last = 1 }), "a\nb")

    -- Removed lines, including those at the end of the file.
    old, new = { "a\n", "b\n", "c\n" }, { "a\n" }
    rows = stage.rows(strip(old), strip(new))
    test.equal(apply("b", { first = 1, last = 1, caret = true }), "a\n")
    test.equal(apply("a", { first = 2, last = 2 }), "a\nc\n")
  end)

  test.test("stages, unstages and reverts lines", function()
    local stage = require "plugins.git.stage"
    local Doc = require "core.doc"
    local function lines(first, last)
      local result = {}
      for i = 1, 12 do
        result[i] = i == 2 and first or i == 11 and last or "line " .. i
      end
      return table.concat(result, "\r\n") .. "\r\n"
    end
    write(root, "a.txt", lines("line 2", "line 11"))
    test.ok(git.stage(root, status(root).changes))
    test.ok(git.commit(root, "first"))
    local changed = lines("two", "eleven")
    write(root, "a.txt", changed)

    local repo = {
      root = root, version = 0,
      absolute = function(_, path) return root .. PATHSEP .. path end,
    }
    local function apply(action, line)
      local ok, err = stage.apply(action, {
        repo = repo, path = "a.txt", side = "b",
        doc = Doc("a.txt", repo:absolute("a.txt")),
        ranges = { { first = line, last = line, caret = true } },
      })
      test.ok(ok, err)
    end

    apply("stage", 11)
    test.equal(git.read_blob(root, "", "a.txt"), lines("line 2", "eleven"))
    apply("stage", 2)
    test.equal(git.read_blob(root, "", "a.txt"), changed)
    apply("unstage", 2)
    test.equal(git.read_blob(root, "", "a.txt"), lines("line 2", "eleven"))

    local doc = Doc("a.txt", repo:absolute("a.txt"))
    test.ok(stage.apply("revert", {
      repo = repo, path = "a.txt", side = "b", doc = doc,
      ranges = { { first = 2, last = 2, caret = true } },
    }))
    test.equal(doc.lines[2], "line 2\n")
    test.equal(doc.lines[11], "eleven\n")

    -- Only part of a file that is not tracked yet.
    write(root, "new.txt", "one\ntwo\nthree")
    local ok, err = stage.apply("stage", {
      repo = repo, path = "new.txt", side = "b",
      doc = Doc("new.txt", repo:absolute("new.txt")),
      ranges = { { first = 1, last = 2 } },
    })
    test.ok(ok, err)
    test.equal(git.read_blob(root, "", "new.txt"), "one\ntwo\n")
    ok, err = stage.apply("unstage", {
      repo = repo, path = "new.txt", side = "b",
      doc = Doc("new.txt", repo:absolute("new.txt")),
      ranges = { { first = 1, last = 2 } },
    })
    test.ok(ok, err)
    test.equal(status(root).changes[#status(root).changes].y, "?")
  end)

  test.test("reads history and the files of commits", function()
    local history = require "plugins.git.history"
    test.same(history.load(root, 10), {})
    write(root, "a.txt", "one\n")
    test.ok(git.stage(root, status(root).changes))
    test.ok(git.commit(root, "first"))
    test.ok(git.create_branch(root, "side"))
    write(root, "b.txt", "two\n")
    test.ok(git.stage(root, status(root).changes))
    test.ok(git.commit(root, "on side"))
    run(root, "switch", "-q", "main")
    run(root, "mv", "a.txt", "c.txt")
    test.ok(git.commit(root, "renamed"))
    run(root, "merge", "-q", "--no-ff", "-m", "merged", "side")

    local commits = history.load(root, 10)
    test.equal(#commits, 4)
    test.equal(commits[1].subject, "merged")
    test.equal(#commits[1].parents, 2)
    test.equal(commits[1].refs[1], "main")
    test.equal(commits[1].graph.width, 2)
    test.equal(commits[4].subject, "first")
    test.equal(#commits[4].graph.below, 0)
    test.equal(history.files(root, commits[1])[1].path, "b.txt")
    test.equal(history.files(root, commits[4])[1].status, "A")
    for _, commit in ipairs(commits) do
      if commit.subject == "renamed" then
        local file = history.files(root, commit)[1]
        test.equal(file.status, "R")
        test.equal(file.orig, "a.txt")
        test.equal(file.path, "c.txt")
      end
    end
    test.equal(#history.load(root, 2), 2)
  end)

  test.test("resolves conflict markers", function()
    local conflicts = require "plugins.git.conflicts"
    local Doc = require "core.doc"
    local function doc_with(text)
      local doc = Doc()
      doc:insert(1, 1, text)
      return doc
    end
    local function accept(text, choice)
      local doc = doc_with(text)
      conflicts.accept(doc, conflicts.parse(doc.lines)[1], choice)
      return doc:get_text(1, 1, math.huge, math.huge)
    end
    local middle = "a\n<<<<<<< HEAD\nours\n||||||| base\nold\n=======\n"
      .. "theirs\n>>>>>>> side\nz"
    test.equal(accept(middle, "current"), "a\nours\nz")
    test.equal(accept(middle, "incoming"), "a\ntheirs\nz")
    test.equal(accept(middle, "both"), "a\nours\ntheirs\nz")
    local at_end = "a\n<<<<<<< HEAD\n=======\ntheirs\n>>>>>>> side"
    test.equal(accept(at_end, "incoming"), "a\ntheirs")
    test.equal(accept(at_end, "current"), "a")
    test.same(conflicts.parse({ "=======\n", ">>>>>>> x\n" }), {})
  end)

  test.test("finishes merges and rebases with conflicts", function()
    local function commit(text, message)
      write(root, "a.txt", text)
      test.ok(git.stage(root, status(root).changes))
      test.ok(git.commit(root, message))
    end
    local git_dir = select(2, git.discover(root))
    commit("base\n", "base")
    test.ok(git.create_branch(root, "side"))
    commit("side\n", "side")
    run(root, "switch", "-q", "main")
    commit("main\n", "main")

    test.not_ok((git.run(root, { "merge", "side" })))
    test.equal(git.operation(git_dir), "merge")
    test.equal(status(root).conflicts[1].path, "a.txt")
    test.ok(git.resolve_operation(root, "merge", "abort"))
    test.is_nil(git.operation(git_dir))

    test.not_ok((git.run(root, { "rebase", "side" })))
    test.equal(git.operation(git_dir), "rebase")
    write(root, "a.txt", "resolved\n")
    test.ok(git.stage(root, status(root).conflicts))
    local ok, err = git.resolve_operation(root, "rebase", "continue")
    test.ok(ok, err)
    test.is_nil(git.operation(git_dir))
    test.equal(git.read_blob(root, "HEAD", "a.txt"), "resolved\n")
  end)

  test.test("treats file names literally and respects ignored files", function()
    local stage = require "plugins.git.stage"
    local Doc = require "core.doc"
    write(root, "a[1].txt", "one\n")
    write(root, "a1.txt", "one\n")
    write(root, ".gitignore", "secret.txt\n")
    write(root, "secret.txt", "key\n")
    local entries = {}
    for _, entry in ipairs(status(root).changes) do
      if entry.path == "a[1].txt" then entries[1] = entry end
    end
    test.ok(git.stage(root, entries))
    test.equal(paths(status(root).staged), "a[1].txt")
    local ok, err = stage.apply("stage", {
      repo = { root = root, absolute = function(_, p) return root .. PATHSEP .. p end },
      path = "secret.txt", side = "b",
      doc = Doc("secret.txt", root .. PATHSEP .. "secret.txt"),
      ranges = { { first = 1, last = 1 } },
    })
    test.not_ok(ok)
    test.match(err, "is ignored", nil, true)
  end)

  test.test("saves, lists and applies stashes", function()
    write(root, "a.txt", "one\n")
    test.ok(git.stage(root, status(root).changes))
    test.ok(git.commit(root, "first"))
    test.not_ok((git.stash_push(root, "", true)))

    write(root, "a.txt", "two\n")
    write(root, "new.txt", "new\n")
    test.ok(git.stash_push(root, "work in progress", true))
    test.equal(#status(root).changes, 0)
    local stashes = git.stashes(root)
    test.equal(#stashes, 1)
    test.match(stashes[1].subject, "work in progress", nil, true)
    test.equal(#stashes[1].parents, 3)

    test.ok(git.stash(root, "apply", stashes[1]))
    test.equal(#status(root).changes, 2)
    test.ok(git.discard(root, status(root).changes))
    test.ok(git.stash(root, "drop", stashes[1]))
    test.equal(#git.stashes(root), 0)
    test.not_ok((git.stash(root, "drop", stashes[1])))
  end)

  test.test("blames lines, including unsaved ones", function()
    local blame = require "plugins.git.blame"
    local Doc = require "core.doc"
    write(root, "a.txt", "one\r\ntwo\r\n")
    test.ok(git.stage(root, status(root).changes))
    test.ok(git.commit(root, "first"))
    write(root, "a.txt", "one\r\nchanged\r\n")
    test.ok(git.stage(root, status(root).changes))
    test.ok(git.commit(root, "second"))

    local doc = Doc("a.txt", root .. PATHSEP .. "a.txt")
    doc:insert(3, 1, "\nunsaved")
    local lines = blame.load(root, "a.txt", doc)
    test.equal(lines[1].subject, "first")
    test.equal(lines[1].author, "Test")
    test.is_nil(lines[1].previous)
    test.equal(lines[2].subject, "second")
    test.equal(lines[2].previous, lines[1].hash)
    test.match(lines[#lines].hash, "^0+$")

    test.equal(blame.age(100, 100), "just now")
    test.equal(blame.age(0, 90000), "1 day ago")
    test.equal(blame.age(0, 7200), "2 hours ago")
  end)

  test.test("drives the sidebar", function()
    write(root, "a.txt", "one\n")
    local plugin = require "plugins.git"
    local model, sidebar = plugin.model, plugin.sidebar

    -- Stays in place so the plugin cannot switch back to a real repository.
    core.projects = { require("core.project")(root) }
    local expected = git.discover(root)
    wait_for(function()
      model.sync()
      return model.current and model.current.root == expected
    end)

    local repo = model.current
    local function settle()
      wait_for(function() return not repo.busy and not repo.refreshing end)
      sidebar:update()
    end
    repo:refresh()
    settle()

    local function draw()
      sidebar.position.x, sidebar.position.y = 0, 0
      sidebar.size.x, sidebar.size.y = 300, 600
      core.clip_rect_stack = { { 0, 0, 300, 600 } }
      sidebar:update()
      renderer.begin_frame(core.window)
      sidebar:draw()
      renderer.end_frame()
    end

    local function click(hint)
      -- Row buttons only exist while their row is hovered.
      for y = 0, 600, 4 do
        sidebar.mouse.x, sidebar.mouse.y = 150, y
        draw()
        for _, button in ipairs(sidebar.buttons) do
          if button.hint == hint then
            button.action()
            return
          end
        end
      end
      local seen = {}
      for _, button in ipairs(sidebar.buttons) do seen[#seen + 1] = button.hint end
      test.fail(string.format(
        "button not found: %s (rows %d, top %s, size %sx%s, buttons %s)",
        hint, #sidebar.rows, sidebar.top, sidebar.size.x, sidebar.size.y,
        table.concat(seen, "/")
      ))
    end

    click("Stage")
    settle()
    test.equal(#repo.staged, 1)
    click("Unstage all")
    settle()
    test.equal(#repo.staged, 0)
    click("Stage all changes")
    settle()

    sidebar.input:set_message("subject\n\nbody")
    sidebar:commit()
    settle()
    wait_for(function() return sidebar.input:get_message() == "" end)
    test.equal(#repo.staged + #repo.changes, 0)
    test.equal(run(root, "log", "-1", "--format=%s"), "subject\n")

    write(root, "a.txt", "two\n")
    repo:refresh()
    settle()
    draw()
    local diff = require "plugins.git.ui.diff"
    local node = core.root_view:get_primary_node()
    local function diff_view()
      for _, view in ipairs(node.views) do
        if view.doc_view_b then return view end
      end
    end
    diff.open(repo, repo.changes[1], "changes")
    wait_for(diff_view)
    local first = diff_view()
    test.equal(first:get_name(), "a.txt (Working Tree)")
    test.equal(first.doc_view_a.doc.lines[1], "one\n")
    test.equal(first.doc_view_b.doc.lines[1], "two\n")

    -- The next comparison replaces the previous tab.
    test.ok(git.stage(root, repo.changes))
    repo:refresh()
    settle()
    diff.open(repo, repo.staged[1], "staged")
    wait_for(function() return diff_view() ~= first end)
    test.equal(diff_view():get_name(), "a.txt (Index)")
    test.is_nil(node:get_view_idx(first))
    node:close_view(core.root_view.root_node, diff_view())

    -- Gutter markers follow unsaved edits.
    local doc = core.open_doc(repo:absolute("a.txt"))
    local doc_view = core.root_view:open_doc(doc)
    wait_for(function() return doc.git_markers end)
    test.same(doc.git_markers.lines, {})
    doc:insert(1, 1, "zero\n")
    wait_for(function() return next(doc.git_markers.lines) end)
    test.same(doc.git_markers.lines, { [1] = "added" })
    node:remove_view(core.root_view.root_node, doc_view)

    local function pick(text)
      plugin.actions.checkout()
      wait_for(function() return core.active_view == core.command_view end)
      core.command_view:set_text(text)
      core.command_view:update_suggestions()
      core.command_view:submit()
      settle()
    end
    pick("topic")
    test.equal(repo.branch, "topic")
    pick("main")
    test.equal(repo.branch, "main")

    -- The arrow of a working tree diff stages that change and reloads it.
    write(root, "a.txt", "zero\ntwo\nlast\n")
    repo:refresh()
    settle()
    local open_before = diff_view()
    diff.open(repo, repo.changes[1], "changes")
    wait_for(function() return diff_view() and diff_view() ~= open_before end)
    local view = diff_view()
    wait_for(function() return view.b_changes[1] end)
    view:sync(1, 1, false)
    wait_for(function() return view.doc_view_a.doc.lines[1] == "zero\n" end)
    test.equal(git.read_blob(root, "", "a.txt"), "zero\ntwo\n")

    -- The command acts on the change under the cursor.
    core.set_active_view(view.doc_view_b)
    view.doc_view_b.doc:set_selection(3, 1)
    test.ok(require("core.command").perform("git:stage-selection"))
    wait_for(function() return view.doc_view_a.doc.lines[3] == "last\n" end)
    node:close_view(core.root_view.root_node, view)

    -- History is read when its section is opened.
    local function row_of(predicate)
      sidebar:build_rows()
      for _, row in ipairs(sidebar.rows) do
        if predicate(row) then return row end
      end
    end
    local history = require "plugins.git.history"
    test.is_nil(repo.history)
    sidebar:toggle_history()
    wait_for(function() return repo.history end)
    local commit = row_of(function(row) return row.commit end).commit
    test.equal(commit.subject, "subject")
    sidebar:toggle_commit(commit)
    wait_for(function() return sidebar.files[commit.hash] end)
    local file_row = row_of(function(row) return row.file end)
    test.equal(file_row.file.path, "a.txt")
    draw()
    diff.open_commit(repo, file_row.of, file_row.file)
    wait_for(function()
      return diff_view()
        and diff_view():get_name() == "a.txt (" .. commit.hash:sub(1, 7) .. ")"
    end)
    test.is_nil(plugin.stage.target(diff_view().doc_view_b))
    node:close_view(core.root_view.root_node, diff_view())

    -- A new commit shows up without reopening the section.
    write(root, "a.txt", "more\n")
    repo:refresh()
    settle()
    test.ok(git.stage(root, repo.changes))
    test.ok(git.commit(root, "another"))
    repo:refresh()
    wait_for(function() return repo.history[1].subject == "another" end)

    -- A conflicted merge: accept in the editor, mark resolved and commit.
    test.ok(git.create_branch(root, "other"))
    write(root, "a.txt", "theirs\n")
    test.ok(git.stage(root, status(root).changes))
    test.ok(git.commit(root, "theirs"))
    run(root, "switch", "-q", "main")
    write(root, "a.txt", "ours\n")
    test.ok(git.stage(root, status(root).changes))
    test.ok(git.commit(root, "ours"))
    test.not_ok((git.run(root, { "merge", "other" })))
    repo:refresh()
    settle()
    test.equal(repo.operation, "merge")
    test.match(sidebar.input:get_message(), "Merge branch 'other'", nil, true)
    draw()

    local conflicted = core.open_doc(repo:absolute("a.txt"))
    conflicted:reload()
    local conflicted_view = core.root_view:open_doc(conflicted)
    core.set_active_view(conflicted_view)
    local command = require "core.command"
    test.ok(command.perform("git:next-conflict"))
    renderer.begin_frame(core.window)
    core.clip_rect_stack = { { 0, 0, 2000, 2000 } }
    conflicted_view.size.x, conflicted_view.size.y = 800, 600
    conflicted_view:draw()
    renderer.end_frame()
    test.ok(command.perform("git:accept-incoming"))
    test.equal(conflicted:get_text(1, 1, math.huge, math.huge), "theirs")
    conflicted:save()
    node:remove_view(core.root_view.root_node, conflicted_view)

    repo:refresh()
    settle()
    sidebar:mark_resolved(repo.conflicts[1])
    settle()
    test.equal(#repo.conflicts, 0)
    sidebar:commit()
    settle()
    wait_for(function() return not repo.operation end)
    sidebar:update()
    test.equal(sidebar.input:get_message(), "")
    test.equal(#history.load(root, 1)[1].parents, 2)

    -- A branch switch blocked by local changes can carry them over.
    test.ok(git.create_branch(root, "carry"))
    write(root, "a.txt", "committed on carry\n")
    test.ok(git.stage(root, status(root).changes))
    test.ok(git.commit(root, "carry"))
    write(root, "carried.txt", "untracked\n")
    local main
    for _, branch in ipairs(git.branches(root)) do
      if branch.name == "main" then main = branch end
    end
    plugin.actions.stash_and_switch(repo, main, true)
    settle()
    test.equal(repo.branch, "main")
    test.equal(#repo.stashes, 0)
    test.equal(repo.changes[1].path, "carried.txt")

    -- Stashes are listed, with their tracked and untracked files.
    write(root, "a.txt", "stashed\n")
    test.ok(git.stash_push(root, "keep", true))
    repo:refresh()
    settle()
    sidebar.collapsed.stashes = false
    sidebar.rows_dirty = true
    local stash = row_of(function(row) return row.stash end).stash
    sidebar:toggle_commit(stash)
    wait_for(function() return sidebar.files[stash.hash] end)
    test.equal(#sidebar.files[stash.hash], 2)
    draw()
    sidebar:use_stash("pop", stash)
    settle()
    test.equal(#repo.stashes, 0)
    test.equal(#repo.changes, 2)

    -- The blame of the focused document follows the cursor.
    local blamed = core.open_doc(repo:absolute("a.txt"))
    blamed:reload()
    local blamed_view = core.root_view:open_doc(blamed)
    core.set_active_view(blamed_view)
    blamed:set_selection(1, 1)
    local blame = require "plugins.git.blame"
    wait_for(function() return blame.at_cursor(blamed_view) end)
    test.match(blame.at_cursor(blamed_view).hash, "^0+$")
    node:remove_view(core.root_view.root_node, blamed_view)

    local panel = plugin.panel
    panel.show()
    test.ok(panel.is_shown())
    test.not_nil(panel.tree, "the sidebar should share the tree's pane")
    do
      test.equal(panel.tree.node.active_view, sidebar)
      panel.hide()
      test.equal(panel.tree.node.active_view, panel.tree)
      panel.show()
      require("core.command").perform("treeview:toggle-focus")
      test.equal(panel.tree.node.active_view, panel.tree)
      panel.focus_editor()
    end
  end)
end)
