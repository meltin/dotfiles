-- Rex のアクション「worktree」: 今いるリポジトリの worktree を選び、
-- そのタブがあれば移動し、なければ新しいタブで開く。行の中身は gh wt -l に合わせている。
local terminal = "com.superlogical.terminal"
-- タブの状態を、人の手が要る順に並べたもの。知らない状態は idle として扱う
local urgency = { blocked = 1, error = 2, done = 3, working = 4, idle = 5, shell = 6 }

-- git worktree list --porcelain の出力から、開ける worktree だけを取り出す。
-- HEAD が切り離されている worktree は branch が nil になる
local function parse(porcelain)
  local trees = {}
  for record in (porcelain .. "\n"):gmatch("(.-)\n\n") do
    local path = record:match("^worktree ([^\n]+)")
    local lines = "\n" .. record .. "\n"
    if path and not lines:find("\nbare\n", 1, true) and not lines:find("\nprunable", 1, true) then
      trees[#trees + 1] = {
        path = path,
        head = lines:match("\nHEAD (%x+)"),
        branch = lines:match("\nbranch refs/heads/([^\n]+)"),
      }
    end
  end
  return trees
end

-- dir を含む worktree のパス。worktree が入れ子のときは一番深いもの
local function tree_of(dir, trees)
  local best
  for _, t in ipairs(trees) do
    local inside = dir == t.path or dir:sub(1, #t.path + 1) == t.path .. "/"
    if inside and (not best or #t.path > #best) then best = t.path end
  end
  return best
end

-- git status --porcelain=v2 --branch の出力を、gh wt -l と同じ印（↑2 ↓1 !1 +2 ~3 ?4）にする
local function marks(status)
  local counts = { ["!"] = 0, ["+"] = 0, ["~"] = 0, ["?"] = 0 }
  counts["↑"], counts["↓"] = status:match("# branch%.ab %+(%d+) %-(%d+)")
  for line in status:gmatch("[^\n]+") do
    local kind = line:sub(1, 2)
    if kind == "1 " or kind == "2 " then
      if line:sub(3, 3) ~= "." then counts["+"] = counts["+"] + 1 end
      if line:sub(4, 4) ~= "." then counts["~"] = counts["~"] + 1 end
    elseif kind == "u " then
      counts["!"] = counts["!"] + 1
    elseif kind == "? " then
      counts["?"] = counts["?"] + 1
    end
  end
  local parts = {}
  for _, mark in ipairs({ "↑", "↓", "!", "+", "~", "?" }) do
    if tonumber(counts[mark] or 0) > 0 then parts[#parts + 1] = mark .. counts[mark] end
  end
  return table.concat(parts, " ")
end

-- "#908 merged" のような PR の表示。語彙は gh wt -l と同じ（open、draft、merged、closed）
local function pr_text(pr)
  local state = pr.state == "OPEN" and (pr.isDraft and "draft" or "open") or tostring(pr.state):lower()
  return "#" .. pr.number .. " " .. state
end

do -- 自己チェック
  local t = parse("worktree /a\nHEAD 1f\nbranch refs/heads/feat/x\n\nworktree /a/b\nHEAD 2e\ndetached\n\nworktree /c\nbare\n\n")
  assert(#t == 2 and t[1].branch == "feat/x" and t[1].head == "1f" and t[2].branch == nil)
  assert(tree_of("/a/b/src", t) == "/a/b" and tree_of("/ab", t) == nil)
  assert(marks("# branch.ab +2 -1\n1 M. N\n1 .M N\n2 R. N\nu UU N\n? a\n? b\n") == "↑2 ↓1 !1 +2 ~1 ?2")
  assert(marks("# branch.oid 1f\n# branch.head x\n") == "")
  assert(pr_text({ state = "OPEN", isDraft = true, number = 7 }) == "#7 draft")
  assert(pr_text({ state = "MERGED", number = 8 }) == "#8 merged")
end

local function cwd_of(block_id)
  local p = rex.block.call(terminal, "process", { block_id = block_id })
  return p and ((p.foreground or {}).cwd or (p.child or {}).cwd)
end

-- エージェントがいるペインはその状態（working、done、blocked など）、いないペインは shell
local function state_of(block_id)
  local status = rex.block.call(terminal, "program_status", { block_id = block_id })
  local record = status and status.records and status.records[1]
  return record and record.state or "shell"
end

-- worktree の HEAD ごとの、最終コミットの時期（"2 days ago"）
local function commits(here, trees)
  local args = { "git", "-C", here, "log", "--no-walk=unsorted", "--format=%H%x09%cr" }
  for _, t in ipairs(trees) do
    -- コミットがまだ無いブランチ（gh wt --orphan）の HEAD は全ゼロで、渡すと git log 全体が失敗する
    if t.head and t.head:find("[^0]") then args[#args + 1] = t.head end
  end
  local r = rex.exec(args)
  local by_head = {}
  for head, when in (r and r.ok and r.stdout or ""):gmatch("(%x+)\t([^\n]*)") do
    by_head[head] = when
  end
  return by_head
end

-- worktree のブランチごとの PR を、1 回の問い合わせで裏から取りにいく。結果は prs_of で受け取る
local function start_pr_query(here, trees)
  -- zsh を挟む: Rex のサーバーの PATH は /usr/bin:/bin だけなので、zshenv が足す PATH で gh を見つける
  local args = { "/bin/zsh", "-c", 'exec gh api graphql "$@"', "gh", "-F", "owner={owner}", "-F", "name={repo}" }
  local vars, fields = {}, {}
  for i, t in ipairs(trees) do
    if t.branch then
      vars[#vars + 1] = "$h" .. i .. ":String!"
      fields[#fields + 1] = "b" .. i .. ":pullRequests(headRefName:$h" .. i
        .. ",first:5,orderBy:{field:CREATED_AT,direction:DESC}){nodes{number state isDraft isCrossRepository}}"
      args[#args + 1] = "-f"
      args[#args + 1] = "h" .. i .. "=" .. t.branch
    end
  end
  args[#args + 1] = "-f"
  args[#args + 1] = "query=query($owner:String!,$name:String!," .. table.concat(vars, ",")
    .. "){repository(owner:$owner,name:$name){defaultBranchRef{name} " .. table.concat(fields, " ") .. "}}"
  return rex.exec.start(args, { cwd = here, timeout = 2 })
end

-- ブランチ名 → PR。gh wt と同じく、開いている PR があればそれ、なければ一番新しいもの。
-- 取得できなければ nil（一部のブランチだけ欠けた場合も nil にして、欠けを「PR なし」に見せない）
local function prs_of(query, trees)
  local r = query and query:wait()
  local data = r and r.ok and rex.json.decode(r.stdout)
  local repo = data and data.data and data.data.repository
  if not repo then return nil end
  local default, prs = repo.defaultBranchRef and repo.defaultBranchRef.name, {}
  for i, t in ipairs(trees) do
    if t.branch then
      local found = repo["b" .. i]
      if not (found and found.nodes) then return nil end
      for _, pr in ipairs(found.nodes) do
        -- shortcut: fork からの PR は出さない（ブランチ名だけでは同名のブランチと区別できない）。fork の PR を worktree で見るようになったら remote も突き合わせる
        -- デフォルトブランチは gh wt と同じく、開いている PR だけを数える
        local counts = not pr.isCrossRepository and (pr.state == "OPEN" or t.branch ~= default)
        local kept = prs[t.branch]
        if counts and (not kept or (kept.state ~= "OPEN" and pr.state == "OPEN")) then prs[t.branch] = pr end
      end
    end
  end
  return prs
end

-- 選択画面に出す材料を集める。返すのは worktree ごとの表示内容と、PR を取得できたかどうか
local function gather(ctx)
  local here = assert(cwd_of(assert(ctx.block_id, "端末のペインを選んでから実行してください")),
    "ペインの作業ディレクトリを取得できません")
  local r = assert(rex.exec({ "git", "-C", here, "worktree", "list", "--porcelain" }))
  assert(r.ok, r.stderr) -- 終了コードが 0 以外のとき rex.exec は nil ではなく ok = false を返す
  local trees = parse(r.stdout)

  -- 時間のかかる問い合わせ（PR と、各 worktree の変更）を先に裏で走らせ、待つ間に手元の情報を集める
  local query = start_pr_query(here, trees)
  for _, t in ipairs(trees) do
    -- --no-optional-locks: 見るだけなので、動いているエージェントの git と index.lock を取り合わない
    t.status = rex.exec.start({ "git", "--no-optional-locks", "-C", t.path, "status", "--porcelain=v2", "--branch" },
      { timeout = 2 })
  end

  -- worktree ごとに、タブの数と「いちばん手が要るタブ」を集める。選ぶとそのタブへ飛ぶ
  local tabs, seen = {}, {}
  for _, b in ipairs(assert(rex.session.list_blocks{}).blocks) do
    local dir = b.window_id and cwd_of(b.block_id)
    local path = dir and tree_of(dir, trees)
    if path then
      local tab = tabs[path] or { count = 0 }
      tabs[path] = tab
      if not seen[path .. "\n" .. b.window_id] then
        seen[path .. "\n" .. b.window_id] = true
        tab.count = tab.count + 1
      end
      local state = state_of(b.block_id)
      if not tab.state or (urgency[state] or urgency.idle) < (urgency[tab.state] or urgency.idle) then
        tab.state, tab.window_id = state, b.window_id
      end
    end
  end

  local current, last = tree_of(here, trees), commits(here, trees)
  local prs = prs_of(query, trees)
  local rows = {}
  for _, t in ipairs(trees) do
    local status = t.status and t.status:wait()
    local pr, tab = prs and t.branch and prs[t.branch], tabs[t.path]
    -- 今いる worktree は先頭に置く。印を付けない代わりに、並びで示す
    table.insert(rows, t.path == current and 1 or #rows + 1, {
      path = t.path,
      branch = t.branch or "(detached)",
      -- 読めなかったときは gh wt と同じく unknown。空のままだと「変更なし」に見える
      changes = status and status.ok and marks(status.stdout) or "unknown",
      pr = pr and pr_text(pr),
      when = last[t.head],
      state = tab and tab.state .. (tab.count > 1 and " (" .. tab.count .. " tabs)" or ""),
      window_id = tab and tab.window_id,
    })
  end
  return rows, prs ~= nil
end

local function open_worktree(ctx)
  local rows, prs_ok = gather(ctx)
  local items, window_of = {}, {}
  for _, row in ipairs(rows) do
    -- 件名は出さない: 選択画面の幅が固定で、ほぼ切れてしまう。色も付けられないので印は文字だけ
    local parts = {}
    if row.pr then parts[#parts + 1] = row.pr end
    if row.changes ~= "" then parts[#parts + 1] = row.changes end
    parts[#parts + 1] = row.when
    window_of[row.path] = row.window_id
    items[#items + 1] = {
      id = row.path,
      title = row.branch,
      subtitle = table.concat(parts, " / "),
      detail = row.state,
      icon = row.window_id and "terminal" or "branch",
    }
  end

  local path, reason = rex.ui.pick{
    title = prs_ok and "Open worktree" or "Open worktree (PRs unavailable)",
    items = items,
  }
  if not path then
    assert(reason == "cancelled" or reason == "timeout", "選択画面を出せません: " .. tostring(reason))
    return
  end
  if window_of[path] then
    return assert(rex.session.focus_window{ window_id = window_of[path] })
  end
  -- window_label は付けない: 付けるとサイドバーの名前が固定され、エージェントの要約が出なくなる
  return assert(rex.session.new_window{
    layout = rex.layout.block{ flavor = terminal .. ".shell", options = { cwd = path } },
  })
end

rex.action{ name = "worktree", title = "Open worktree", run = open_worktree }
