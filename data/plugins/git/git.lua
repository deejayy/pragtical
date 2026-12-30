-- Git process execution and repository operations.
-- Every function that runs git must be called from inside a coroutine.
local common = require "core.common"
local config = require "core.config"

local git = {}

---@class plugins.git.entry
---@field path string Path relative to the repository root, using "/"
---@field orig? string Previous path of a rename or copy
---@field x string Index status letter
---@field y string Work tree status letter
---@field conflicted boolean

---@class plugins.git.status
---@field branch string
---@field upstream? string
---@field ahead integer
---@field behind integer
---@field unborn boolean
---@field staged plugins.git.entry[]
---@field changes plugins.git.entry[]
---@field conflicts plugins.git.entry[]

local function command_path()
  local conf = config.plugins.git
  return conf and conf.git_path or "git"
end

-- Commands given file names, which must not be read as patterns. The flag must
-- not reach others: `stash`, also when run by a pull, relies on patterns.
local TAKES_PATHS = {
  add = true, blame = true, clean = true, ["ls-files"] = true,
  ["ls-tree"] = true, reset = true, restore = true, rm = true,
}

---Run git and collect its output.
---@param cwd string
---@param args string[]
---@param input? string Written to stdin
---@param job? {cancelled?: boolean} Set `cancelled` to kill the process
---@return boolean ok
---@return string stdout
---@return string stderr
function git.run(cwd, args, input, job)
  local command = { command_path() }
  if TAKES_PATHS[args[1]] then command[#command + 1] = "--literal-pathspecs" end
  for _, arg in ipairs(args) do command[#command + 1] = arg end
  local started, proc, errmsg = pcall(process.start, command, {
    cwd = cwd,
    env = {
      GIT_TERMINAL_PROMPT = "0",
      GIT_OPTIONAL_LOCKS = "0",
      GIT_EDITOR = "true",
    },
  })
  if not started or not proc then
    return false, "", tostring(not started and proc or errmsg)
  end
  if input then proc.stdin:write(input) end
  proc.stdin:close()

  local out, err = {}, {}
  while true do
    -- Observe exit before reading so the final buffered bytes are drained.
    local running = proc:running()
    -- Both pipes must be drained, a full one blocks the process.
    local stdout = proc:read_stdout(65536)
    local stderr = proc:read_stderr(65536)
    local received = false
    if stdout and stdout ~= "" then out[#out + 1], received = stdout, true end
    if stderr and stderr ~= "" then err[#err + 1], received = stderr, true end
    if not running and not received then break end
    if job and job.cancelled then
      proc:kill()
      err = { "cancelled" }
      break
    end
    coroutine.yield(received and 0 or 0.01)
  end
  local ok = proc:returncode() == 0 and not (job and job.cancelled)
  proc.stdout:close()
  proc.stderr:close()
  return ok, table.concat(out), table.concat(err)
end

local function check(ok, stdout, stderr)
  if ok then return true end
  local message = stderr ~= "" and stderr or stdout
  return false, (message:gsub("%s+$", ""))
end

---Find the work tree containing a directory.
---@param directory string
---@return string? root
---@return string? git_dir
function git.discover(directory)
  local ok, out = git.run(directory, {
    "rev-parse", "--show-toplevel", "--absolute-git-dir"
  })
  if not ok then return end
  local root, git_dir = out:match("^([^\r\n]+)\r?\n([^\r\n]+)")
  if not root then return end
  return common.normalize_path(root), common.normalize_path(git_dir)
end

local function parse_branch(line, status)
  local unborn = line:match("^No commits yet on (.+)$")
  if unborn then
    status.unborn = true
    line = unborn
  end
  if line:match("^HEAD %(no branch%)") then
    status.branch = "detached HEAD"
    return
  end
  local tracking = line:match(" %[(.-)%]$")
  if tracking then
    line = line:sub(1, -(#tracking + 4))
    status.ahead = tonumber(tracking:match("ahead (%d+)")) or 0
    status.behind = tonumber(tracking:match("behind (%d+)")) or 0
  end
  local branch, upstream = line:match("^(.-)%.%.%.(.+)$")
  status.branch, status.upstream = branch or line, upstream
end

---Parse `git status --porcelain=v1 -z --branch`.
---@param output string
---@return plugins.git.status
function git.parse_status(output)
  local status = {
    branch = "", ahead = 0, behind = 0, unborn = false,
    staged = {}, changes = {}, conflicts = {},
  }
  local records = {}
  for record in output:gmatch("([^%z]*)%z") do records[#records + 1] = record end
  local i = 1
  while records[i] do
    local record = records[i]
    if record:sub(1, 3) == "## " then
      parse_branch(record:sub(4), status)
    else
      local x, y = record:sub(1, 1), record:sub(2, 2)
      local entry = { x = x, y = y, path = record:sub(4), conflicted = false }
      if x == "R" or x == "C" or y == "R" or y == "C" then
        i = i + 1
        entry.orig = records[i]
      end
      if x == "U" or y == "U" or x .. y == "AA" or x .. y == "DD" then
        entry.conflicted = true
        table.insert(status.conflicts, entry)
      elseif x == "?" then
        table.insert(status.changes, entry)
      else
        if x ~= " " then table.insert(status.staged, entry) end
        if y ~= " " then table.insert(status.changes, entry) end
      end
    end
    i = i + 1
  end
  return status
end

---@param root string
---@return plugins.git.status?
---@return string? errmsg
function git.status(root)
  local ok, out, err = git.run(root, {
    "status", "--porcelain=v1", "-z", "--branch", "--untracked-files=all"
  })
  if not ok then return nil, select(2, check(ok, out, err)) end
  return git.parse_status(out)
end

---Run a command over many paths without exceeding the command line limit.
local function run_paths(root, args, paths)
  local first = 1
  while first <= #paths do
    local command, length = { table.unpack(args) }, 0
    command[#command + 1] = "--"
    repeat
      command[#command + 1] = paths[first]
      length = length + #paths[first] + 3
      first = first + 1
    until first > #paths or length + #paths[first] > 8000
    local ok, err = check(git.run(root, command))
    if not ok then return false, err end
  end
  return true
end

---@param entries plugins.git.entry[]
function git.stage(root, entries)
  local paths = {}
  for _, entry in ipairs(entries) do paths[#paths + 1] = entry.path end
  return run_paths(root, { "add", "-A" }, paths)
end

---@param entries plugins.git.entry[]
function git.unstage(root, entries)
  local paths = {}
  for _, entry in ipairs(entries) do
    paths[#paths + 1] = entry.path
    if entry.x == "R" then paths[#paths + 1] = entry.orig end
  end
  -- Unlike `restore --staged`, this also works before the first commit.
  return run_paths(root, { "reset", "-q" }, paths)
end

---Whether discarding an unstaged change is safe to offer.
---@param entry plugins.git.entry
function git.can_discard(entry)
  return not entry.conflicted
    and (entry.y == "M" or entry.y == "D" or entry.y == "T" or entry.y == "?")
end

---Restore tracked files from the index and delete untracked files.
---@param entries plugins.git.entry[]
function git.discard(root, entries)
  local tracked, untracked = {}, {}
  for _, entry in ipairs(entries) do
    if git.can_discard(entry) then
      table.insert(entry.y == "?" and untracked or tracked, entry.path)
    end
  end
  local ok, err = run_paths(root, { "restore", "--worktree" }, tracked)
  if not ok then return false, err end
  return run_paths(root, { "clean", "-f", "-d" }, untracked)
end

---@param message string
function git.commit(root, message)
  return check(git.run(root, { "commit", "-F", "-" }, message))
end

---Read a file version, "HEAD" for the last commit or "" for the index.
---@param revision "HEAD"|""
---@param path string
---@return string? content
---@return string? errmsg
function git.read_blob(root, revision, path)
  local ok, out, err = git.run(root, {
    "cat-file", "blob", revision .. ":" .. path
  })
  if not ok then return nil, select(2, check(ok, out, err)) end
  return out
end

---@class plugins.git.stash
---@field ref string Position such as `stash@{0}`, shifts as stashes are dropped
---@field hash string
---@field parents string[] The third one, if present, holds untracked files
---@field age string
---@field subject string

---@return plugins.git.stash[]
function git.stashes(root)
  local ok, out = git.run(root, {
    "stash", "list", "--format=%gd%x09%H%x09%P%x09%cr%x09%gs"
  })
  local stashes = {}
  if not ok then return stashes end
  for ref, hash, parents, age, subject in out:gmatch(
    "(stash@{%d+})\t(%x+)\t([%x ]+)\t([^\t\n]*)\t([^\r\n]*)"
  ) do
    local stash = {
      ref = ref, hash = hash, age = age, subject = subject, parents = {},
    }
    for parent in parents:gmatch("%x+") do
      stash.parents[#stash.parents + 1] = parent
    end
    stashes[#stashes + 1] = stash
  end
  return stashes
end

---@param message string May be empty
---@param untracked? boolean Include untracked files
function git.stash_push(root, message, untracked)
  local args = { "stash", "push" }
  if untracked then args[#args + 1] = "--include-untracked" end
  if message ~= "" then
    args[#args + 1] = "-m"
    args[#args + 1] = message
  end
  local ok, out, err = git.run(root, args)
  if ok and out:find("No local changes", 1, true) then
    return false, "there are no changes to stash"
  end
  return check(ok, out, err)
end

---@param action "apply"|"pop"|"drop"
---@param stash plugins.git.stash
function git.stash(root, action, stash)
  -- The position may refer to another stash by now.
  local _, out = git.run(root, { "rev-parse", "-q", "--verify", stash.ref })
  if out:match("%x+") ~= stash.hash then
    return false, "the list of stashes changed, try again"
  end
  return check(git.run(root, { "stash", action, "-q", stash.ref }))
end

---The interrupted operation of a repository, if any.
---@param git_dir string
---@return "rebase"|"cherry-pick"|"revert"|"merge"|nil
function git.operation(git_dir)
  for _, item in ipairs({
    { "rebase", "rebase-merge" }, { "rebase", "rebase-apply" },
    { "cherry-pick", "CHERRY_PICK_HEAD" }, { "revert", "REVERT_HEAD" },
    { "merge", "MERGE_HEAD" },
  }) do
    if system.get_file_info(git_dir .. PATHSEP .. item[2]) then return item[1] end
  end
end

---@param operation string
---@param action "continue"|"skip"|"abort"
function git.resolve_operation(root, operation, action)
  return check(git.run(root, { operation, "--" .. action }))
end

---Remove a path from the index and the work tree.
function git.remove(root, path)
  return check(git.run(root, { "rm", "-f", "-q", "--", path }))
end

---@class plugins.git.branch
---@field name string
---@field remote boolean
---@field current boolean
---@field date string

---Local and remote branches, most recently committed first.
---@return plugins.git.branch[]?
---@return string? errmsg
function git.branches(root)
  local ok, out, err = git.run(root, {
    "for-each-ref", "--sort=-committerdate",
    "--format=%(refname)%09%(HEAD)%09%(committerdate:relative)",
    "refs/heads", "refs/remotes"
  })
  if not ok then return nil, select(2, check(ok, out, err)) end
  local branches = {}
  for ref, head, date in out:gmatch("([^\t\n]+)\t([^\t\n]*)\t([^\r\n]*)") do
    local name = ref:match("^refs/heads/(.+)$")
    local remote = not name and ref:match("^refs/remotes/(.+)$")
    if name or remote and not remote:match("/HEAD$") then
      branches[#branches + 1] = {
        name = name or remote,
        remote = not name,
        current = head == "*",
        date = date,
      }
    end
  end
  return branches
end

---Switch to a branch, creating a tracking branch for a remote one.
---@param branch plugins.git.branch
function git.switch(root, branch)
  if not branch.remote then
    return check(git.run(root, { "switch", branch.name }))
  end
  local name = branch.name:match("^[^/]+/(.+)$")
  if git.run(root, { "rev-parse", "-q", "--verify", "refs/heads/" .. name }) then
    return check(git.run(root, { "switch", name }))
  end
  return check(git.run(root, { "switch", "--track", branch.name }))
end

---@param name string
function git.create_branch(root, name)
  return check(git.run(root, { "switch", "-c", name }))
end

function git.fetch(root, job)
  return check(git.run(root, { "fetch", "--all", "--prune" }, nil, job))
end

---@param mode? "merge"|"rebase" How to reconcile, Git's configuration if unset
function git.pull(root, mode, job)
  local args = { "pull" }
  if mode then
    args[#args + 1] = mode == "rebase" and "--rebase" or "--no-rebase"
  end
  return check(git.run(root, args, nil, job))
end

---Push, publishing the branch first if it has no upstream.
---@param status plugins.git.status
function git.push(root, status, job)
  if status.upstream then
    return check(git.run(root, { "push" }, nil, job))
  end
  local ok, out = git.run(root, { "remote" })
  local remotes = {}
  for remote in out:gmatch("[^\r\n]+") do remotes[#remotes + 1] = remote end
  if not ok or #remotes == 0 then return false, "there is no remote to push to" end
  local target = remotes[1]
  for _, remote in ipairs(remotes) do
    if remote == "origin" then target = remote end
  end
  return check(git.run(root, { "push", "-u", target, status.branch }, nil, job))
end

return git
