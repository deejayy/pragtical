-- Commit history and the layout of its graph.
local git = require "plugins.git.git"

local history = {}

---@class plugins.git.graph
---@field lane integer Lane of the commit
---@field incoming boolean A line enters the commit from above
---@field edges integer[][] Lines passing by, from a lane to a lane
---@field parents integer[] Lanes of the parents
---@field below integer[] Lanes continuing under the commit
---@field width integer

---@class plugins.git.commit
---@field hash string
---@field author string
---@field date string
---@field subject string
---@field refs string[]
---@field parents string[]
---@field graph plugins.git.graph

---Lay out lanes for commits in topological order.
---Adapted from the Pragtical SCM plugin.
---@param commits plugins.git.commit[]
function history.layout(commits)
  local lanes = {}
  local function find(hash)
    for i, value in ipairs(lanes) do
      if value == hash then return i end
    end
  end
  for _, commit in ipairs(commits) do
    local lane = find(commit.hash)
    local incoming = lane ~= nil
    if not lane then
      lane = #lanes + 1
      lanes[lane] = commit.hash
    end
    local before = { table.unpack(lanes) }
    table.remove(lanes, lane)
    for i, hash in ipairs(commit.parents) do
      if not find(hash) then
        table.insert(
          lanes, i == 1 and math.min(lane, #lanes + 1) or #lanes + 1, hash
        )
      end
    end
    local graph = {
      lane = lane, incoming = incoming, edges = {}, parents = {}, below = {},
      width = math.max(#before, #lanes, 1),
    }
    for i, hash in ipairs(before) do
      if i ~= lane then graph.edges[#graph.edges + 1] = { i, find(hash) } end
    end
    for _, hash in ipairs(commit.parents) do
      graph.parents[#graph.parents + 1] = find(hash)
    end
    for i = 1, #lanes do graph.below[i] = i end
    commit.graph = graph
  end
end

---Identifies the state of all references, to notice new history.
function history.refs_key(root)
  local _, out = git.run(root, { "show-ref", "--head" })
  return out
end

---@param limit integer
---@return plugins.git.commit[]?
---@return string? errmsg
function history.load(root, limit)
  local ok, out, err = git.run(root, {
    "log", "--topo-order", "--no-color", "--decorate=short", "-n",
    tostring(limit), "--format=%H%x00%an%x00%at%x00%s%x00%D%x00%P",
    "--exclude=refs/stash", "--all", "--"
  })
  if not ok then return nil, (err:gsub("%s+$", "")) end
  local commits = {}
  for line in out:gmatch("[^\n]+") do
    local hash, author, time, subject, refs, parents = line:match(
      "^(%x+)%z([^%z]*)%z(%d*)%z([^%z]*)%z([^%z]*)%z([%x ]*)"
    )
    if hash then
      local commit = {
        hash = hash, author = author, subject = subject,
        date = os.date("%Y-%m-%d %H:%M", tonumber(time) or 0),
        refs = {}, parents = {},
      }
      for ref in refs:gmatch("[^,]+") do
        ref = ref:gsub("^%s+", ""):gsub("^HEAD %-> ", "")
        if not ref:match("/HEAD$") then commit.refs[#commit.refs + 1] = ref end
      end
      for parent in parents:gmatch("%x+") do
        commit.parents[#commit.parents + 1] = parent
      end
      commits[#commits + 1] = commit
    end
  end
  history.layout(commits)
  return commits
end

---Files changed by a commit, compared with its first parent.
---@param commit plugins.git.commit
---@return {status: string, path: string, orig?: string}[]?
---@return string? errmsg
function history.files(root, commit)
  local args = { "diff-tree", "-r", "-M", "-z", "--name-status" }
  if commit.parents[1] then
    args[#args + 1] = commit.parents[1]
  else
    args[#args + 1] = "--root"
    args[#args + 1] = "--no-commit-id"
  end
  args[#args + 1] = commit.hash
  local ok, out, err = git.run(root, args)
  if not ok then return nil, (err:gsub("%s+$", "")) end
  local records = {}
  for record in out:gmatch("([^%z]*)%z") do records[#records + 1] = record end
  local files, i = {}, 1
  while records[i + 1] do
    local file = { status = records[i]:sub(1, 1), path = records[i + 1] }
    if file.status == "R" or file.status == "C" then
      file.orig, file.path = file.path, records[i + 2]
      i = i + 1
    end
    files[#files + 1] = file
    i = i + 2
  end
  return files
end

return history
