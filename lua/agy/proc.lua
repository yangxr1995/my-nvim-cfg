---进程与终端发现模块：定位与当前 Neovim 同工作目录运行的 agy / opencode TUI。
local M = {}

local uv = vim.uv or vim.loop

---@alias agy.Kind "agy" | "opencode"

---@class agy.ProcCandidate
---@field pid integer
---@field ppid? integer
---@field starttime integer
---@field cwd string
---@field argv string[]
---@field env table<string, string>

---@class agy.Target
---@field kind agy.Kind
---@field transport "nvim_terminal" | "zellij" | "tmux"
---@field buf? integer
---@field chan? integer
---@field session? string
---@field socket? string
---@field pane? string
---@field pid? integer

local AGY_NON_TUI_FLAGS = {
  ["-p"] = true,
  ["--print"] = true,
  ["--prompt"] = true,
  ["--hub"] = true,
  ["-h"] = true,
  ["--help"] = true,
  ["--version"] = true,
}

local AGY_VALUE_FLAGS = {
  ["--add-dir"] = true,
  ["--agent"] = true,
  ["--conversation"] = true,
  ["-r"] = true,
  ["--resume"] = true,
  ["--effort"] = true,
  ["--hub-port"] = true,
  ["--input-format"] = true,
  ["--json-schema"] = true,
  ["--log-file"] = true,
  ["--mode"] = true,
  ["--model"] = true,
  ["--output-format"] = true,
  ["--print-timeout"] = true,
  ["--project"] = true,
  ["-i"] = true,
  ["--prompt-interactive"] = true,
  ["--settings"] = true,
}

local AGY_NON_TUI_SUBCOMMANDS = {
  acp = true,
  agent = true,
  agents = true,
  changelog = true,
  conversations = true,
  help = true,
  install = true,
  login = true,
  logout = true,
  mcp = true,
  ["mic-serve"] = true,
  models = true,
  plugin = true,
  plugins = true,
  ["remote-control"] = true,
  server = true,
  update = true,
  usage = true,
}

local OPENCODE_NON_TUI_FLAGS = {
  ["-h"] = true,
  ["--help"] = true,
  ["-v"] = true,
  ["--version"] = true,
}

local OPENCODE_VALUE_FLAGS = {
  ["-m"] = true,
  ["--model"] = true,
  ["-s"] = true,
  ["--session"] = true,
  ["--port"] = true,
  ["--hostname"] = true,
  ["--log-level"] = true,
  ["--prompt"] = true,
  ["--agent"] = true,
  ["--title"] = true,
}

local OPENCODE_NON_TUI_SUBCOMMANDS = {
  acp = true,
  agent = true,
  attach = true,
  auth = true,
  completion = true,
  db = true,
  debug = true,
  export = true,
  github = true,
  import = true,
  mcp = true,
  models = true,
  pr = true,
  run = true,
  serve = true,
  session = true,
  stats = true,
  uninstall = true,
  upgrade = true,
  web = true,
}

---@param path string
---@return string?
local function read_file(path)
  local f = io.open(path, "r")
  if not f then
    return nil
  end
  local data = f:read("*a")
  f:close()
  return data
end

---规范化目录路径（解析符号链接并去除末尾斜杠）。
---@param dir? string
---@return string?
function M.normalize_dir(dir)
  if type(dir) ~= "string" or dir == "" then
    return nil
  end
  local real = uv.fs_realpath(dir)
  local norm = real or vim.fn.fnamemodify(dir, ":p")
  if #norm > 1 then
    norm = norm:gsub("/+$", "")
  end
  return norm
end

---解析 NUL 分隔的 /proc/<pid>/cmdline 为参数数组。
---@param raw? string
---@return string[]
function M.parse_cmdline(raw)
  if type(raw) ~= "string" or raw == "" then
    return {}
  end
  local argv = {}
  local pos = 1
  local len = #raw
  while pos <= len do
    local nul = raw:find("\0", pos, true)
    if nul then
      argv[#argv + 1] = raw:sub(pos, nul - 1)
      pos = nul + 1
    else
      argv[#argv + 1] = raw:sub(pos)
      break
    end
  end
  return argv
end

---解析 NUL 分隔的 /proc/<pid>/environ 为键值表。
---@param raw? string
---@return table<string, string>
function M.parse_environ(raw)
  local env = {}
  if type(raw) ~= "string" or raw == "" then
    return env
  end
  local pos = 1
  local len = #raw
  while pos <= len do
    local nul = raw:find("\0", pos, true)
    local entry = nul and raw:sub(pos, nul - 1) or raw:sub(pos)
    local eq = entry:find("=", 1, true)
    if eq and eq > 1 then
      env[entry:sub(1, eq - 1)] = entry:sub(eq + 1)
    end
    if not nul then
      break
    end
    pos = nul + 1
  end
  return env
end

---解析 /proc/<pid>/stat 提取 ppid（第 4 字段）与 starttime（第 22 字段）。
---@param raw? string
---@return { ppid: integer?, starttime: integer }
function M.parse_stat(raw)
  if type(raw) ~= "string" or raw == "" then
    return { ppid = nil, starttime = 0 }
  end
  -- 进程名 (comm) 可能含空格或括号，用贪婪匹配定位最后一个 ')'
  local rest = raw:match("^%d+%s+%(.+%)%s+(.+)$")
  if not rest then
    return { ppid = nil, starttime = 0 }
  end
  local fields = {}
  for tok in rest:gmatch("%S+") do
    fields[#fields + 1] = tok
    if #fields >= 20 then
      break
    end
  end
  -- rest[1] 为字段 3(state)，故 rest[2] 为字段 4(ppid)，rest[20] 为字段 22(starttime)
  return {
    ppid = tonumber(fields[2]),
    starttime = tonumber(fields[20]) or 0,
  }
end

---判断命令行参数数组是否属于交互式 TUI 进程（排除 server/acp/print/hub 等非 TUI 进程）。
---@param kind agy.Kind
---@param argv string[]
---@return boolean
function M.is_tui_cmdline(kind, argv)
  if type(argv) ~= "table" or #argv == 0 then
    return false
  end
  local exe = argv[1]:match("([^/]+)$")
  if exe ~= kind then
    return false
  end

  local non_tui_flags = kind == "agy" and AGY_NON_TUI_FLAGS or OPENCODE_NON_TUI_FLAGS
  local value_flags = kind == "agy" and AGY_VALUE_FLAGS or OPENCODE_VALUE_FLAGS
  local non_tui_subcommands = kind == "agy" and AGY_NON_TUI_SUBCOMMANDS or OPENCODE_NON_TUI_SUBCOMMANDS

  local i = 2
  local seen_positional = false
  while i <= #argv do
    local arg = argv[i]
    if arg == "--" then
      i = i + 1
      break
    end
    if arg:sub(1, 1) == "-" then
      local flag_name = arg:match("^([^=]+)=") or arg
      if non_tui_flags[flag_name] then
        return false
      end
      if not arg:find("=", 1, true) and value_flags[flag_name] then
        i = i + 2
      else
        i = i + 1
      end
    else
      if not seen_positional then
        seen_positional = true
        if non_tui_subcommands[arg] then
          return false
        end
      end
      i = i + 1
    end
  end

  return true
end

---@param kind agy.Kind
---@param cwd string
---@param deps? table
---@return agy.ProcCandidate[]
function M.list_matching_pids(kind, cwd, deps)
  deps = deps or {}
  local norm_cwd = M.normalize_dir(cwd)
  if not norm_cwd then
    return {}
  end

  local proc_root = deps.proc_root or "/proc"
  local read = deps.read_file or read_file
  local readlink = deps.readlink or uv.fs_readlink
  local normalize = deps.normalize_dir or M.normalize_dir

  local pids = deps.pids
  if not pids then
    pids = {}
    local handle = uv.fs_scandir(proc_root)
    if not handle then
      return {}
    end
    while true do
      local name = uv.fs_scandir_next(handle)
      if not name then
        break
      end
      if name:match("^%d+$") then
        pids[#pids + 1] = tonumber(name)
      end
    end
  end

  local candidates = {}
  for _, pid in ipairs(pids) do
    local base = ("%s/%d"):format(proc_root, pid)
    local comm = read(base .. "/comm")
    if comm and comm:gsub("%s+$", "") == kind then
      local argv = M.parse_cmdline(read(base .. "/cmdline"))
      if M.is_tui_cmdline(kind, argv) then
        local proc_cwd = normalize(readlink(base .. "/cwd"))
        if proc_cwd == norm_cwd then
          local stat = M.parse_stat(read(base .. "/stat"))
          local env = M.parse_environ(read(base .. "/environ"))
          candidates[#candidates + 1] = {
            pid = pid,
            ppid = stat.ppid,
            starttime = stat.starttime,
            cwd = proc_cwd,
            argv = argv,
            env = env,
          }
        end
      end
    end
  end

  return candidates
end

---沿 /proc/<pid>/stat 的 ppid 链向上查找祖先 PID 集合（含自身）。
---@param pid integer
---@param ppid_hint? integer
---@param read_fn? fun(path: string): string?
---@param proc_root? string
---@return table<integer, boolean>
local function ancestor_pids(pid, ppid_hint, read_fn, proc_root)
  local read = read_fn or read_file
  local root = proc_root or "/proc"
  local set = { [pid] = true }
  local cur = ppid_hint
  if not cur then
    cur = M.parse_stat(read(("%s/%d/stat"):format(root, pid))).ppid
  end
  for _ = 1, 16 do
    if not cur or cur <= 1 or set[cur] then
      break
    end
    set[cur] = true
    cur = M.parse_stat(read(("%s/%d/stat"):format(root, cur))).ppid
  end
  return set
end

---收集当前 Neovim 内所有活跃终端 buffer 信息。
---@return { buf: integer, chan: integer, jobpid: integer?, name: string, visible: boolean }[]
local function collect_nvim_terminals()
  local visible_bufs = {}
  for _, win in ipairs(vim.api.nvim_list_wins()) do
    if vim.api.nvim_win_is_valid(win) then
      visible_bufs[vim.api.nvim_win_get_buf(win)] = true
    end
  end

  local terms = {}
  for _, buf in ipairs(vim.api.nvim_list_bufs()) do
    if vim.api.nvim_buf_is_loaded(buf) then
      local chan = vim.b[buf].terminal_job_id
      if chan and chan > 0 then
        local ok_pid, jobpid = pcall(vim.fn.jobpid, chan)
        terms[#terms + 1] = {
          buf = buf,
          chan = chan,
          jobpid = ok_pid and type(jobpid) == "number" and jobpid > 0 and jobpid or nil,
          name = vim.api.nvim_buf_get_name(buf),
          visible = visible_bufs[buf] == true,
        }
      end
    end
  end
  return terms
end

---从 `term://<dir>//<pid>:<cmd>` 解析出命令与初始目录。
---@param buf_name string
---@return string? term_dir, string? cmd
local function parse_term_buf_name(buf_name)
  local dir, cmd = buf_name:match("^term://(.-)//%d+:(.+)$")
  if not dir then
    return nil, nil
  end
  return dir, cmd
end

---判断 `term://` buffer 的命令行是否匹配目标 TUI。
---@param kind agy.Kind
---@param cmd string
---@return boolean
local function term_cmd_matches(kind, cmd)
  local argv = {}
  for tok in cmd:gmatch("%S+") do
    argv[#argv + 1] = tok
  end
  return M.is_tui_cmdline(kind, argv)
end

---@param a agy.ProcCandidate
---@param b agy.ProcCandidate
---@param prefer_session? string
---@return boolean
local function zellij_better(a, b, prefer_session)
  if prefer_session and prefer_session ~= "" then
    local a_same = a.env.ZELLIJ_SESSION_NAME == prefer_session
    local b_same = b.env.ZELLIJ_SESSION_NAME == prefer_session
    if a_same ~= b_same then
      return a_same
    end
  end
  if a.starttime ~= b.starttime then
    return a.starttime > b.starttime
  end
  return a.pid > b.pid
end

---@param a agy.ProcCandidate
---@param b agy.ProcCandidate
---@param prefer_socket? string
---@return boolean
local function tmux_better(a, b, prefer_socket)
  if prefer_socket and prefer_socket ~= "" then
    local a_same = (a.env.TMUX or ""):match("^([^,]+)") == prefer_socket
    local b_same = (b.env.TMUX or ""):match("^([^,]+)") == prefer_socket
    if a_same ~= b_same then
      return a_same
    end
  end
  if a.starttime ~= b.starttime then
    return a.starttime > b.starttime
  end
  return a.pid > b.pid
end

---查找与当前 cwd 匹配的目标 TUI（按优先级：nvim 内嵌终端 > zellij pane > tmux pane）。
---@param kind agy.Kind
---@param cwd? string
---@param deps? table
---@return agy.Target?
function M.find_tui(kind, cwd, deps)
  deps = deps or {}
  local target_cwd = cwd or vim.fn.getcwd()
  local norm_cwd = (deps.normalize_dir or M.normalize_dir)(target_cwd)
  if not norm_cwd then
    return nil
  end

  local nvim_pid = deps.nvim_pid or vim.fn.getpid()
  local nvim_env = deps.nvim_env or {
    ZELLIJ_SESSION_NAME = vim.env.ZELLIJ_SESSION_NAME,
    ZELLIJ_PANE_ID = vim.env.ZELLIJ_PANE_ID,
    TMUX = vim.env.TMUX,
    TMUX_PANE = vim.env.TMUX_PANE,
  }
  local terms = deps.terminals or collect_nvim_terminals()
  local candidates = deps.candidates or M.list_matching_pids(kind, norm_cwd, deps)

  -- 建立 jobpid -> terminal 索引
  local term_by_jobpid = {}
  for _, t in ipairs(terms) do
    if t.jobpid then
      term_by_jobpid[t.jobpid] = t
    end
  end

  -- 1. 优先匹配运行在当前 Neovim 内嵌终端中的 TUI（包含在 toggleterm/zsh 内手动启动的情况）
  local best_term = nil
  local best_term_cand = nil
  local external_candidates = {}

  for _, cand in ipairs(candidates) do
    local ancestors = deps.ancestors and deps.ancestors(cand.pid)
      or ancestor_pids(cand.pid, cand.ppid, deps.read_file, deps.proc_root)

    local matched_term = nil
    for apid in pairs(ancestors) do
      if term_by_jobpid[apid] then
        matched_term = term_by_jobpid[apid]
        break
      end
    end

    if matched_term then
      local better = not best_term
        or (matched_term.visible and not best_term.visible)
        or (matched_term.visible == best_term.visible and cand.starttime > best_term_cand.starttime)
      if better then
        best_term = matched_term
        best_term_cand = cand
      end
    elseif not ancestors[nvim_pid] then
      -- 排除属于当前 nvim 进程树内的子进程，避免误向 nvim 自身所在的 zellij/tmux pane 注入
      external_candidates[#external_candidates + 1] = cand
    end
  end

  if best_term then
    return {
      kind = kind,
      transport = "nvim_terminal",
      buf = best_term.buf,
      chan = best_term.chan,
      pid = best_term_cand and best_term_cand.pid or nil,
    }
  end

  -- 兜底：若 /proc 未命中（例如非标准环境），尝试按 term:// 缓冲区名匹配直接启动的 TUI
  for _, t in ipairs(terms) do
    local term_dir, cmd = parse_term_buf_name(t.name)
    if term_dir and cmd and term_cmd_matches(kind, cmd) then
      local resolved_dir = (deps.normalize_dir or M.normalize_dir)(vim.fn.expand(term_dir))
      if resolved_dir == norm_cwd then
        return {
          kind = kind,
          transport = "nvim_terminal",
          buf = t.buf,
          chan = t.chan,
          pid = t.jobpid,
        }
      end
    end
  end

  -- 2. 匹配外部 Zellij pane
  local best_zellij = nil
  for _, cand in ipairs(external_candidates) do
    local sess = cand.env.ZELLIJ_SESSION_NAME
    local pane = cand.env.ZELLIJ_PANE_ID
    if sess and sess ~= "" and pane and pane ~= "" then
      local is_self_pane = sess == nvim_env.ZELLIJ_SESSION_NAME and pane == nvim_env.ZELLIJ_PANE_ID
      if not is_self_pane then
        if not best_zellij or zellij_better(cand, best_zellij, nvim_env.ZELLIJ_SESSION_NAME) then
          best_zellij = cand
        end
      end
    end
  end

  if best_zellij then
    return {
      kind = kind,
      transport = "zellij",
      session = best_zellij.env.ZELLIJ_SESSION_NAME,
      pane = best_zellij.env.ZELLIJ_PANE_ID,
      pid = best_zellij.pid,
    }
  end

  -- 3. 匹配外部 tmux pane
  local self_tmux_socket = (nvim_env.TMUX or ""):match("^([^,]+)")
  local best_tmux = nil
  for _, cand in ipairs(external_candidates) do
    local tmux_val = cand.env.TMUX
    local pane = cand.env.TMUX_PANE
    local socket = tmux_val and tmux_val:match("^([^,]+)") or nil
    if socket and socket ~= "" and pane and pane ~= "" then
      local is_self_pane = socket == self_tmux_socket and pane == nvim_env.TMUX_PANE
      if not is_self_pane then
        if not best_tmux or tmux_better(cand, best_tmux, self_tmux_socket) then
          best_tmux = cand
        end
      end
    end
  end

  if best_tmux then
    return {
      kind = kind,
      transport = "tmux",
      socket = best_tmux.env.TMUX:match("^([^,]+)"),
      pane = best_tmux.env.TMUX_PANE,
      pid = best_tmux.pid,
    }
  end

  return nil
end

return M
