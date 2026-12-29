---agy.nvim (local): 将 Neovim 中的文件与行号范围引用快速追加到同目录的 opencode / agy TUI 输入框。
local proc = require("agy.proc")

local M = {}

---@class agy.Config
---@field targets agy.Kind[] 目标匹配顺序，默认优先 opencode 再回退 agy
---@field focus_terminal boolean 当目标在 nvim 内嵌终端时是否切过去并进入终端插入模式
---@field notify boolean 是否显示结果通知
---@field autoread boolean 是否开启 vim.o.autoread 以便自动重载外部修改
---@field format? fun(path: string, from?: integer, to?: integer, cwd?: string): string 自定义引用格式函数

---@type agy.Config
local config = {
  targets = { "opencode", "agy" },
  focus_terminal = true,
  notify = true,
  autoread = true,
  format = nil,
}

---@type table?
local pending_operator_opts = nil

---@param msg string
---@param level integer
---@param title? string
local function notify(msg, level, title)
  if not config.notify and level == vim.log.levels.INFO then
    return
  end
  vim.notify(msg, level, { title = title or "agy" })
end

---配置插件选项。
---@param opts? table
function M.setup(opts)
  config = vim.tbl_deep_extend("force", config, opts or {})
  if config.autoread then
    vim.o.autoread = true
  end
end

---获取当前配置副本。
---@return agy.Config
function M.get_config()
  return vim.deepcopy(config)
end

---将文件路径解析为绝对规范路径（即使文件尚未写入磁盘也能正确解析父目录符号链接）。
---@param path string
---@return string
local function normalize_file_path(path)
  local abs = vim.fn.fnamemodify(path, ":p")
  local real = (vim.uv or vim.loop).fs_realpath(abs)
  if real then
    return real
  end
  local dir = vim.fn.fnamemodify(abs, ":h")
  local name = vim.fn.fnamemodify(abs, ":t")
  local norm_dir = proc.normalize_dir(dir)
  if norm_dir and name ~= "" then
    if norm_dir == "/" then
      return "/" .. name
    end
    return norm_dir .. "/" .. name
  end
  return abs
end

---格式化位置引用，例如 `@lua/plugins/agy.lua#L10-L20 `（单行 `@lua/plugins/agy.lua#L10 `）。
---@param path string
---@param from? integer 起始行（1-based）
---@param to? integer 结束行（1-based，含）
---@param cwd? string
---@return string?
function M.format_ref(path, from, to, cwd)
  if type(path) ~= "string" or path == "" then
    return nil
  end

  local norm_path = normalize_file_path(path)
  local norm_cwd = proc.normalize_dir(cwd or vim.fn.getcwd())

  local display = norm_path
  if norm_cwd and norm_cwd ~= "/" then
    local prefix = norm_cwd .. "/"
    if norm_path:sub(1, #prefix) == prefix then
      display = norm_path:sub(#prefix + 1)
    end
  end

  local suffix = ""
  if from ~= nil then
    local line_start = tonumber(from)
    local line_end = tonumber(to or from)
    if line_start then
      line_end = line_end or line_start
      if line_start > line_end then
        line_start, line_end = line_end, line_start
      end
      if line_start == line_end then
        suffix = ("#L%d"):format(line_start)
      else
        suffix = ("#L%d-L%d"):format(line_start, line_end)
      end
    end
  end

  local ref = ("@%s%s "):format(display, suffix)
  return (ref:gsub("[\r\n]+", " "))
end

---尝试通过已加载且已连接的 opencode.nvim WebSocket 通道发送原生 mention。
---@param path string
---@param from? integer
---@param to? integer
---@return boolean
local function try_opencode_editor_mention(path, from, to)
  local editor = package.loaded["opencode.editor"]
  if type(editor) ~= "table" or type(editor.has_client) ~= "function" or not editor.has_client() then
    return false
  end
  local ok_m, mention_mod = pcall(require, "opencode.mention")
  if not ok_m or type(mention_mod.validate) ~= "function" then
    return false
  end
  local mention = mention_mod.validate(path, from, to)
  if not mention then
    return false
  end
  return editor.send_mention(mention) > 0
end

---向已定位的终端目标注入文本（不自动发送回车）。
---@param target agy.Target
---@param text string
---@param opts? { focus_terminal?: boolean, system?: fun(cmd: string[], opts: table, cb: fun(res: table)) }
---@return boolean
local function deliver_to_target(target, text, opts)
  opts = opts or {}
  local focus_terminal = opts.focus_terminal
  if focus_terminal == nil then
    focus_terminal = config.focus_terminal
  end
  local sys = opts.system or vim.system

  if target.transport == "nvim_terminal" then
    vim.fn.chansend(target.chan, text)
    local focused = false
    if focus_terminal and target.buf then
      for _, win in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == target.buf then
          vim.api.nvim_set_current_win(win)
          vim.cmd("startinsert")
          focused = true
          break
        end
      end
    end
    if not focused then
      notify(("已追加到 %s 内嵌终端"):format(target.kind), vim.log.levels.INFO, target.kind)
    end
    return true
  end

  if target.transport == "zellij" then
    sys({
      "zellij",
      "--session",
      target.session,
      "action",
      "write-chars",
      "-p",
      target.pane,
      "--",
      text,
    }, { text = true }, function(res)
      vim.schedule(function()
        if res.code == 0 then
          notify(
            ("已追加到 %s（zellij `%s` pane %s）"):format(target.kind, target.session, target.pane),
            vim.log.levels.INFO,
            target.kind
          )
        else
          notify(
            ("zellij write-chars 失败(code %d): %s"):format(res.code, vim.trim(res.stderr or "")),
            vim.log.levels.ERROR,
            target.kind
          )
        end
      end)
    end)
    return true
  end

  if target.transport == "tmux" then
    sys({
      "tmux",
      "-S",
      target.socket,
      "send-keys",
      "-l",
      "-t",
      target.pane,
      "--",
      text,
    }, { text = true }, function(res)
      vim.schedule(function()
        if res.code == 0 then
          notify(
            ("已追加到 %s（tmux pane %s）"):format(target.kind, target.pane),
            vim.log.levels.INFO,
            target.kind
          )
        else
          notify(
            ("tmux send-keys 失败(code %d): %s"):format(res.code, vim.trim(res.stderr or "")),
            vim.log.levels.ERROR,
            target.kind
          )
        end
      end)
    end)
    return true
  end

  return false
end

---查找单个目标类型对应的同目录 TUI。
---@param kind agy.Kind
---@param cwd? string
---@param deps? table
---@return agy.Target?
function M.find_target(kind, cwd, deps)
  return proc.find_tui(kind, cwd, deps)
end

---直接向同目录的 TUI 输入框追加任意文本（默认仅针对 agy，可通过 opts.targets 覆写）。
---@param text string
---@param opts? { targets?: agy.Kind[], cwd?: string, preserve_newlines?: boolean, focus_terminal?: boolean, proc_deps?: table, system?: function }
---@return boolean ok, agy.Target? target
function M.send(text, opts)
  opts = opts or {}
  if type(text) ~= "string" or text == "" then
    return false, nil
  end
  local payload = opts.preserve_newlines and text or text:gsub("[\r\n]+", " ")
  local targets = opts.targets or { "agy" }
  local cwd = opts.cwd or vim.fn.getcwd()

  for _, kind in ipairs(targets) do
    local target = proc.find_tui(kind, cwd, opts.proc_deps)
    if target and deliver_to_target(target, payload, opts) then
      return true, target
    end
  end

  notify(
    ("未找到同目录运行中的 %s TUI（cwd: %s；需运行在 nvim 内嵌终端、zellij 或 tmux 中）"):format(
      table.concat(targets, " / "),
      cwd
    ),
    vim.log.levels.WARN,
    targets[#targets] or "agy"
  )
  return false, nil
end

---将指定文件与行号范围引用追加到同目录 TUI 输入框（按 targets 顺序自动适配，默认 opencode -> agy）。
---@param path string
---@param from? integer
---@param to? integer
---@param opts? { targets?: agy.Kind[], cwd?: string, focus_terminal?: boolean, proc_deps?: table, system?: function }
---@return boolean ok, table? target
function M.mention(path, from, to, opts)
  opts = opts or {}
  local cwd = opts.cwd or vim.fn.getcwd()
  local formatter = config.format or M.format_ref
  local ref = formatter(path, from, to, cwd)
  if type(ref) ~= "string" or ref == "" then
    notify("当前 buffer 不是有效文件，无法生成位置引用", vim.log.levels.WARN, "agy")
    return false, nil
  end

  local targets = opts.targets or config.targets
  for _, kind in ipairs(targets) do
    if kind == "opencode" and try_opencode_editor_mention(path, from, to) then
      notify("已追加到 opencode", vim.log.levels.INFO, "opencode")
      return true, { kind = "opencode", transport = "editor_ws" }
    end

    local target = proc.find_tui(kind, cwd, opts.proc_deps)
    if target and deliver_to_target(target, ref, opts) then
      return true, target
    end
  end

  notify(
    ("未找到同目录运行中的 %s TUI（cwd: %s；需运行在 nvim 内嵌终端、zellij 或 tmux 中）"):format(
      table.concat(targets, " / "),
      cwd
    ),
    vim.log.levels.WARN,
    "agy"
  )
  return false, nil
end

---Operator 入口：配合 expr 键位 `go` / `goo` 使用，支持 motion、可视选择与 `.` 重复。
---@param opts? { targets?: agy.Kind[] }
---@return string
function M.operator(opts)
  pending_operator_opts = opts

  _G.__agy_mention_operator = function(_kind)
    local buf = vim.api.nvim_get_current_buf()
    local path = vim.api.nvim_buf_get_name(buf)
    if path == "" or vim.bo[buf].buftype ~= "" then
      notify("当前 buffer 不是文件，无法发送位置引用", vim.log.levels.WARN, "agy")
      return
    end
    local from = vim.api.nvim_buf_get_mark(buf, "[")[1]
    local to = vim.api.nvim_buf_get_mark(buf, "]")[1]
    if from > to then
      from, to = to, from
    end
    M.mention(path, from, to, pending_operator_opts)
  end

  vim.o.operatorfunc = "v:lua.__agy_mention_operator"
  return "g@"
end

---检查当前 cwd 下可协作的 opencode / agy 目标状态。
---@param cwd? string
---@return { cwd: string, targets: table<string, table?>, active?: table }
function M.status(cwd)
  local cur_cwd = cwd or vim.fn.getcwd()
  local found = {}

  local editor = package.loaded["opencode.editor"]
  if type(editor) == "table" and type(editor.has_client) == "function" and editor.has_client() then
    found.opencode = { kind = "opencode", transport = "editor_ws" }
  else
    found.opencode = proc.find_tui("opencode", cur_cwd)
  end
  found.agy = proc.find_tui("agy", cur_cwd)

  local active = nil
  for _, kind in ipairs(config.targets) do
    if found[kind] then
      active = found[kind]
      break
    end
  end

  return {
    cwd = cur_cwd,
    targets = found,
    active = active,
  }
end

---将目标信息格式化为可读摘要。
---@param target? table
---@return string
function M.describe_target(target)
  if not target then
    return "未检测到"
  end
  if target.transport == "editor_ws" then
    return ("%s (opencode.nvim WebSocket)"):format(target.kind)
  end
  if target.transport == "nvim_terminal" then
    return ("%s (nvim 内嵌终端 buf=%s pid=%s)"):format(target.kind, tostring(target.buf), tostring(target.pid))
  end
  if target.transport == "zellij" then
    return ("%s (zellij session=`%s` pane=%s pid=%s)"):format(
      target.kind,
      tostring(target.session),
      tostring(target.pane),
      tostring(target.pid)
    )
  end
  if target.transport == "tmux" then
    return ("%s (tmux pane=%s pid=%s)"):format(target.kind, tostring(target.pane), tostring(target.pid))
  end
  return vim.inspect(target)
end

return M
