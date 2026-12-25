local M = {}

local API_URL = "https://amr-link.open-design.ai/v1/chat/completions"
local MODEL = "deepseek-v4.1-flash"
local MAX_MAN_CHARS = 12000

-- C/C++ 文件回退查 man 时优先查库函数(3)与系统调用(2)，避免 printf 等优先命中 shell 命令(1)
local C_LIKE_FT = {
    c = true,
    cpp = true,
    objc = true,
    objcpp = true,
    cuda = true,
}

local cache_trans = {}
local cache_guide = {}
local request_seq = 0

function M.clear_cache()
    cache_trans = {}
    cache_guide = {}
end

---构造左屏「原文翻译」提示词
---@param raw_text string
---@return string
function M.build_translate_prompt(raw_text)
    return table.concat({
        "将以下函数文档/手册翻译为简体中文。",
        "严格保留原有的 Markdown 格式、代码块、函数签名、类型名、参数名、命令行选项和标识符不翻译，仅翻译英文说明文字。",
        "直接输出翻译结果，不要附加任何解释或开场白：",
        "",
        raw_text,
    }, "\n")
end

---构造右屏「通俗解释 + 使用用例 + 注意事项」提示词
---@param raw_text string
---@return string
function M.build_guide_prompt(raw_text)
    return table.concat({
        "根据以下函数文档/手册，用简体中文输出实用指南，严格按以下三个 Markdown 二级标题的顺序组织，不要调整顺序，不要照抄整篇原文，不要添加开场白或结语：",
        "",
        "## 通俗解释",
        "用简明直观的大白话说明它的作用、关键参数和返回值。",
        "",
        "## 使用用例",
        "给出 1~2 个简短、可直接参考的典型代码示例，并附简洁中文注释。",
        "",
        "## 注意事项",
        "列出使用时的常见坑点、边界条件、内存/线程安全或错误处理要点（条目精炼）。",
        "",
        "原文文档：",
        raw_text,
    }, "\n")
end

---判断 LSP hover contents 是否非空（对齐 Neovim 内置 5 种返回形态）
---@param contents any
---@return boolean
local function is_valid_hover_contents(contents)
    if type(contents) == "string" then
        return #contents > 0
    end
    if type(contents) == "table" then
        local val = vim.tbl_get(contents, "value")
            or vim.tbl_get(contents, 1, "value")
            or contents[1]
            or ""
        return type(val) == "string" and #val > 0
    end
    return false
end

---从 vim.lsp.buf_request_all('textDocument/hover') 的结果提取 Markdown 文本
---@param results table<integer, { err?: table, result?: table }>
---@param get_client_name? fun(client_id: integer): string
---@return string|nil
function M.extract_hover_markdown(results, get_client_name)
    if type(results) ~= "table" then
        return nil
    end

    local client_ids = {}
    for client_id, resp in pairs(results) do
        if type(resp) == "table" and not resp.err and resp.result and is_valid_hover_contents(resp.result.contents) then
            table.insert(client_ids, client_id)
        end
    end

    if #client_ids == 0 then
        return nil
    end
    table.sort(client_ids)

    local lines = {}
    local multi = #client_ids > 1
    for idx, client_id in ipairs(client_ids) do
        local result = results[client_id].result
        if multi then
            local name = get_client_name and get_client_name(client_id)
            if not name then
                local client = vim.lsp.get_client_by_id(client_id)
                name = client and client.name or tostring(client_id)
            end
            table.insert(lines, "# " .. name)
        end

        local converted = vim.lsp.util.convert_input_to_markdown_lines(result.contents)
        vim.list_extend(lines, converted)

        if idx < #client_ids then
            table.insert(lines, "---")
        end
    end

    local text = vim.trim(table.concat(lines, "\n"))
    if text == "" then
        return nil
    end
    return text
end

---清洗 man 输出中的退格覆写与 ANSI 控制符，并在超长时按行边界截断
---@param raw string
---@param max_chars? integer
---@return string, boolean
function M.clean_man_text(raw, max_chars)
    local limit = max_chars or MAX_MAN_CHARS
    local text = (raw or ""):gsub("\r", "")

    -- 清除加粗/下划线使用的退格覆写序列（如 N\bN、_\bp）
    while text:find("\b", 1, true) do
        local next_text = text:gsub("[^\n\b]\b", "")
        if next_text == text then
            text = text:gsub("\b", "")
            break
        end
        text = next_text
    end

    -- 清除 ANSI 转义码
    text = text:gsub("\27%[[%d;]*[A-Za-z]", "")
    text = vim.trim(text)

    if #text <= limit then
        return text, false
    end

    local cut = text:sub(1, limit)
    local last_nl = cut:match(".*\n()")
    if last_nl and last_nl > 1 then
        cut = cut:sub(1, last_nl - 2)
    end
    cut = vim.trim(cut) .. "\n\n...（手册过长，已截断仅翻译前部内容；完整英文请按 K 查看）"
    return cut, true
end

---解析 OpenDesign (OpenAI 兼容) 响应体
---@param body string
---@return string|nil, string|nil
function M.parse_translation_response(body)
    local ok, resp = pcall(vim.json.decode, body)
    if not ok or type(resp) ~= "table" then
        return nil, "解析 AI 响应失败"
    end
    if resp.error then
        local msg = type(resp.error) == "table" and (resp.error.message or vim.inspect(resp.error))
            or tostring(resp.error)
        return nil, msg
    end
    local content = vim.tbl_get(resp, "choices", 1, "message", "content")
    if type(content) ~= "string" or vim.trim(content) == "" then
        return nil, "未获取到 AI 返回内容"
    end
    return vim.trim(content), nil
end

---默认 LSP hover 抓取
local function default_fetch_lsp_hover(bufnr, winid, cb)
    local clients = vim.lsp.get_clients({ bufnr = bufnr, method = "textDocument/hover" })
    if #clients == 0 then
        cb(nil)
        return
    end

    vim.lsp.buf_request_all(bufnr, "textDocument/hover", function(client)
        return vim.lsp.util.make_position_params(winid, client.offset_encoding)
    end, function(results)
        vim.schedule(function()
            cb(M.extract_hover_markdown(results))
        end)
    end)
end

---默认 man 手册抓取（异步）
local function default_fetch_man(word, ft, cb)
    if not word or word == "" or vim.fn.executable("man") ~= 1 then
        cb(nil)
        return
    end

    local cmd = C_LIKE_FT[ft] and { "man", "-S", "3:2:3posix:3p:1", word } or { "man", word }
    vim.system(cmd, {
        text = true,
        env = { MANWIDTH = "80", MANPAGER = "cat", PAGER = "cat" },
    }, function(res)
        vim.schedule(function()
            if res.code == 0 and res.stdout and vim.trim(res.stdout) ~= "" then
                local cleaned = M.clean_man_text(res.stdout)
                cb(cleaned)
            else
                cb(nil)
            end
        end)
    end)
end

---通用 OpenDesign 异步请求
---@param prompt string
---@param cb fun(content: string|nil, err: string|nil)
local function call_opendesign_async(prompt, cb)
    local api_key = os.getenv("OPENDESIGN_API_KEY")
    if not api_key or api_key == "" then
        cb(nil, "OPENDESIGN_API_KEY 未设置")
        return
    end

    local payload = vim.json.encode({
        model = MODEL,
        messages = { { role = "user", content = prompt } },
        stream = false,
        -- 关闭思考模式，显著降低手册查阅等待时间
        thinking = { type = "disabled" },
    })

    vim.system({
        "curl", "-sS", "--max-time", "60",
        "-H", "Content-Type: application/json",
        "-H", "Authorization: Bearer " .. api_key,
        "-d", payload,
        API_URL,
    }, { text = true }, function(res)
        vim.schedule(function()
            if res.code ~= 0 then
                local err_msg = vim.trim((res.stderr or "") ~= "" and res.stderr or (res.stdout or "curl 请求失败"))
                cb(nil, err_msg)
                return
            end
            local content, err = M.parse_translation_response(res.stdout or "")
            cb(content, err)
        end)
    end)
end

local function default_translate(raw_text, cb)
    call_opendesign_async(M.build_translate_prompt(raw_text), cb)
end

local function default_explain(raw_text, cb)
    call_opendesign_async(M.build_guide_prompt(raw_text), cb)
end

---窗口可用文本宽度（对齐 lua/plugins/markdown.lua 的 <leader>mr 宽度算法）
---@param win integer
---@return integer
local function usable_win_width(win)
    local wininfo = vim.fn.getwininfo(win)[1]
    local textoff = wininfo and wininfo.textoff or 0
    return math.max(1, vim.api.nvim_win_get_width(win) - textoff)
end

---扫描 Markdown 表格起始行，默认全部展开（对齐 lua/plugins/markdown.lua）
---@param bufnr integer
---@return table<integer, boolean>
local function table_expand_state(bufnr)
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local state = {}
    for i = 1, #lines - 1 do
        if lines[i]:match("^%s*|") and lines[i + 1]:match("^%s*|?%s*[%-:|%s]+$") and lines[i + 1]:find("%-%-") then
            state[i] = true
        end
    end
    return state
end

---按角色查找当前 tab 页内正在展示中文手册的分屏窗口
---同时兼容原始 markdown buffer 与 md-render 渲染后的 buffer；若用户切去编辑普通文件则不覆写。
---@param role "trans" | "guide"
---@return integer|nil
local function find_role_win(role)
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_is_valid(win) then
            local buf = vim.api.nvim_win_get_buf(win)
            if vim.b[buf].hover_translate_role == role then
                return win
            end
        end
    end
    return nil
end

---判断窗口当前是否仍归属于指定手册 source_buf（无论处于渲染视图还是源码视图）
---@param win integer
---@param source_buf integer
---@return boolean
local function pane_owns_source(win, source_buf)
    if not vim.api.nvim_win_is_valid(win) or not vim.api.nvim_buf_is_valid(source_buf) then
        return false
    end
    local cur = vim.api.nvim_win_get_buf(win)
    return cur == source_buf or vim.b[cur].hover_translate_source_buf == source_buf
end

---关闭当前 tab 页内所有手册分屏并清理底层 source_buf（连带触发 md-render 回收 render_buf），尽量切回原代码窗
---@param origin_win? integer
local function close_manual_panes(origin_win)
    local manual_wins = {}
    local source_bufs = {}
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        if vim.api.nvim_win_is_valid(win) then
            local buf = vim.api.nvim_win_get_buf(win)
            if vim.b[buf].hover_translate_buf == true then
                table.insert(manual_wins, win)
                local sbuf = vim.b[buf].hover_translate_source_buf or buf
                source_bufs[sbuf] = true
            end
        end
    end

    for _, win in ipairs(manual_wins) do
        if vim.api.nvim_win_is_valid(win) then
            local ok = pcall(vim.api.nvim_win_close, win, false)
            if not ok then
                pcall(vim.cmd, "bdelete")
            end
        end
    end

    -- 删除底层 source_buf 会触发 md-render 的 BufWipeout 清理对应 session 与 render_buf
    for sbuf in pairs(source_bufs) do
        if vim.api.nvim_buf_is_valid(sbuf) and #vim.fn.win_findbuf(sbuf) == 0 then
            pcall(vim.api.nvim_buf_delete, sbuf, { force = true })
        end
    end

    if origin_win and vim.api.nvim_win_is_valid(origin_win) then
        vim.api.nvim_set_current_win(origin_win)
    end
end

---为手册的 source_buf / render_buf 绑定一致的元数据与阅读键位
---@param buf integer
---@param meta { role: "trans"|"guide", source_ft: string, origin_win: integer, source_buf: integer }
local function attach_pane_meta_and_keys(buf, meta)
    if not vim.api.nvim_buf_is_valid(buf) then
        return
    end
    vim.b[buf].hover_translate_buf = true
    vim.b[buf].hover_translate_role = meta.role
    vim.b[buf].hover_translate_source_ft = meta.source_ft
    vim.b[buf].hover_translate_origin_win = meta.origin_win
    vim.b[buf].hover_translate_source_buf = meta.source_buf

    vim.keymap.set("n", "j", "gj", { buffer = buf, silent = true })
    vim.keymap.set("n", "k", "gk", { buffer = buf, silent = true })
    vim.keymap.set("n", "q", function()
        close_manual_panes(vim.b[buf].hover_translate_origin_win)
    end, { buffer = buf, silent = true, nowait = true, desc = "关闭中文手册双栏窗口" })
end

---为手册 buffer 生成不冲突的名称
---@param label string
---@param suffix string
---@return string
local function unique_buf_name(label, suffix)
    local safe = (label ~= "" and label or "doc"):gsub("[%s/\\]", "_")
    local base = string.format("manual://%s[%s]", safe, suffix)
    if vim.fn.bufexists(base) == 0 then
        return base
    end
    for i = 1, 100 do
        local candidate = string.format("%s#%d", base, i)
        if vim.fn.bufexists(candidate) == 0 then
            return candidate
        end
    end
    return base .. "#" .. tostring(vim.uv.hrtime())
end

---将手册分屏切入或刷新 md-render 渲染视图（与 <leader>mr 行为一致，且不抢占其他窗口焦点）
---@param win integer
---@param source_buf integer
---@param meta { role: "trans"|"guide", source_ft: string, origin_win: integer, source_buf: integer }
---@param enter_render boolean
local function sync_md_render(win, source_buf, meta, enter_render)
    if not pane_owns_source(win, source_buf) then
        return
    end

    local ok, md_render = pcall(require, "md-render")
    if not ok or not md_render or not md_render.preview then
        return
    end

    local preview = md_render.preview
    local width = usable_win_width(win)
    local state = vim.w[win].md_render_state
    local same_source = state and state.source_buf == source_buf

    if not same_source then
        if enter_render then
            vim.api.nvim_win_call(win, function()
                preview.toggle({ max_width = width })
            end)
        end
    elseif state.mode == "source" then
        -- 用户主动按 <leader>mr 切回源码时尊重用户视图，只标记脏状态
        local session = preview._toggle_sessions and preview._toggle_sessions[source_buf]
        if session then
            session.dirty = true
        end
        return
    end

    local session = preview._toggle_sessions and preview._toggle_sessions[source_buf]
    if not session or not vim.api.nvim_buf_is_valid(session.buf) then
        return
    end

    session.opts.max_width = width
    session:refresh_source()
    for id in pairs(table_expand_state(source_buf)) do
        session.expand_state[id] = true
    end
    session:rebuild()

    attach_pane_meta_and_keys(session.buf, meta)
    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == session.buf then
        vim.api.nvim_win_set_cursor(win, { 1, 0 })
    end
end

---更新手册底层 Markdown buffer，并同步刷新 md-render 渲染视图
---@param source_buf integer
---@param win integer
---@param meta { role: "trans"|"guide", source_ft: string, origin_win: integer, source_buf: integer }
---@param text string
---@param enter_render boolean
local function set_manual_lines(source_buf, win, meta, text, enter_render)
    if not vim.api.nvim_buf_is_valid(source_buf) then
        return
    end
    local lines = vim.split(text, "\n", { plain = true })
    vim.bo[source_buf].modifiable = true
    vim.api.nvim_buf_set_lines(source_buf, 0, -1, false, lines)
    vim.bo[source_buf].modifiable = false

    sync_md_render(win, source_buf, meta, enter_render)

    if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == source_buf then
        vim.api.nvim_win_set_cursor(win, { 1, 0 })
    end
end

---为指定分屏装配只读 Markdown 手册 buffer 与阅读选项，并回收旧手册 buffer
---@param win integer
---@param label string
---@param role "trans" | "guide"
---@param source_ft string
---@param origin_win integer
---@return integer buf, table meta
local function setup_manual_pane(win, label, role, source_ft, origin_win)
    local old_buf = vim.api.nvim_win_get_buf(win)
    local old_src = vim.b[old_buf].hover_translate_buf and (vim.b[old_buf].hover_translate_source_buf or old_buf) or nil
    pcall(vim.api.nvim_win_del_var, win, "md_render_state")

    local suffix = role == "trans" and "译文" or "解读"
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_win_set_buf(win, buf)
    pcall(vim.api.nvim_buf_set_name, buf, unique_buf_name(label, suffix))

    -- 必须用 hide 而非 wipe：md-render 切换渲染视图时会隐藏 source_buf；
    -- 关闭或复用窗口时由 close_manual_panes / setup_manual_pane 显式回收。
    vim.bo[buf].buftype = "nofile"
    vim.bo[buf].bufhidden = "hide"
    vim.bo[buf].swapfile = false
    vim.bo[buf].filetype = "markdown"

    local meta = {
        role = role,
        source_ft = source_ft,
        origin_win = origin_win,
        source_buf = buf,
    }
    attach_pane_meta_and_keys(buf, meta)

    -- 对齐 runtime/ftplugin/man.vim 的阅读窗口选项
    vim.wo[win].wrap = true
    vim.wo[win].linebreak = true
    vim.wo[win].breakindent = true
    vim.wo[win].foldenable = false
    vim.wo[win].number = false
    vim.wo[win].relativenumber = false
    vim.wo[win].foldcolumn = "0"
    vim.wo[win].signcolumn = "auto"
    vim.wo[win].list = false

    -- 回收上一次查询遗留的 source_buf 与 md-render session
    if old_src and old_src ~= buf and vim.api.nvim_buf_is_valid(old_src) and #vim.fn.win_findbuf(old_src) == 0 then
        pcall(vim.api.nvim_buf_delete, old_src, { force = true })
    end

    return buf, meta
end

---打开或复用「先上下分屏，下屏再左右分屏」的双栏手册布局
---左下：原文翻译（trans），右下：通俗解释/使用用例/注意事项（guide）
---@param label string
---@param source_ft string
---@param origin_win integer
---@return integer trans_win, integer trans_buf, table trans_meta, integer guide_win, integer guide_buf, table guide_meta
local function open_manual_panes(label, source_ft, origin_win)
    local trans_win = find_role_win("trans")
    local guide_win = find_role_win("guide")

    if not trans_win and not guide_win then
        vim.cmd("belowright split")
        trans_win = vim.api.nvim_get_current_win()
        vim.cmd("rightbelow vsplit")
        guide_win = vim.api.nvim_get_current_win()
    elseif trans_win and not guide_win then
        vim.api.nvim_set_current_win(trans_win)
        vim.cmd("rightbelow vsplit")
        guide_win = vim.api.nvim_get_current_win()
    elseif guide_win and not trans_win then
        vim.api.nvim_set_current_win(guide_win)
        vim.cmd("leftabove vsplit")
        trans_win = vim.api.nvim_get_current_win()
    end

    local trans_buf, trans_meta = setup_manual_pane(trans_win, label, "trans", source_ft, origin_win)
    local guide_buf, guide_meta = setup_manual_pane(guide_win, label, "guide", source_ft, origin_win)

    -- 焦点停留在左下原文翻译窗，方便直接阅读
    vim.api.nvim_set_current_win(trans_win)
    return trans_win, trans_buf, trans_meta, guide_win, guide_buf, guide_meta
end

---单侧分屏填充（命中缓存秒开，否则先显示占位再异步原地更新并重渲染）
local function fill_pane(win, source_buf, meta, cache_tbl, raw_text, placeholder, fetch_fn, err_prefix, seq)
    local cached = cache_tbl[raw_text]
    if cached then
        set_manual_lines(source_buf, win, meta, cached, true)
        return
    end

    set_manual_lines(source_buf, win, meta, placeholder, true)
    fetch_fn(raw_text, function(result, err)
        if err or not result then
            if seq == request_seq then
                local msg = err_prefix .. ": " .. tostring(err or "未知错误")
                vim.notify(msg, vim.log.levels.WARN)
                if pane_owns_source(win, source_buf) then
                    set_manual_lines(source_buf, win, meta, msg, false)
                end
            end
            return
        end

        cache_tbl[raw_text] = result
        if seq == request_seq and pane_owns_source(win, source_buf) then
            set_manual_lines(source_buf, win, meta, result, false)
        end
    end)
end

---查看光标处函数手册的中文双栏视图（优先 LSP hover，回退 man 手册；自动 md-render 渲染）
---@param deps? { fetch_lsp_hover?: function, fetch_man?: function, translate?: function, explain?: function }
function M.hover(deps)
    deps = deps or {}

    local cur_win = vim.api.nvim_get_current_win()
    local src_buf = vim.api.nvim_get_current_buf()
    local origin_pos = vim.api.nvim_win_get_cursor(cur_win)
    local cword = vim.fn.expand("<cword>")
    local source_ft = vim.b[src_buf].hover_translate_source_ft or vim.bo[src_buf].filetype
    local origin_win = vim.b[src_buf].hover_translate_origin_win or cur_win
    local label = (cword ~= "" and cword) or "doc"

    request_seq = request_seq + 1
    local seq = request_seq

    local function is_origin_valid()
        if seq ~= request_seq then
            return false
        end
        if not vim.api.nvim_win_is_valid(cur_win) or not vim.api.nvim_buf_is_valid(src_buf) then
            return false
        end
        if vim.api.nvim_get_current_win() ~= cur_win or vim.api.nvim_get_current_buf() ~= src_buf then
            return false
        end
        local pos = vim.api.nvim_win_get_cursor(cur_win)
        return pos[1] == origin_pos[1] and pos[2] == origin_pos[2]
    end

    local fetch_lsp_hover = deps.fetch_lsp_hover or default_fetch_lsp_hover
    local fetch_man = deps.fetch_man or default_fetch_man
    local translate = deps.translate or default_translate
    local explain = deps.explain or default_explain

    local function present_dual(raw_text)
        if not is_origin_valid() then
            return
        end

        local trans_win, trans_buf, trans_meta, guide_win, guide_buf, guide_meta =
            open_manual_panes(label, source_ft, origin_win)

        fill_pane(
            trans_win,
            trans_buf,
            trans_meta,
            cache_trans,
            raw_text,
            "正在翻译 " .. label .. " 原文手册，请稍候...",
            translate,
            "手册翻译失败",
            seq
        )
        fill_pane(
            guide_win,
            guide_buf,
            guide_meta,
            cache_guide,
            raw_text,
            "正在生成 " .. label .. " 通俗解释、使用用例与注意事项，请稍候...",
            explain,
            "AI 解读生成失败",
            seq
        )
    end

    fetch_lsp_hover(src_buf, cur_win, function(lsp_md)
        if not is_origin_valid() then
            return
        end
        if lsp_md and lsp_md ~= "" then
            present_dual(lsp_md)
            return
        end

        fetch_man(cword, source_ft, function(man_text)
            if not is_origin_valid() then
                return
            end
            if man_text and man_text ~= "" then
                present_dual(man_text)
            else
                vim.notify("未找到当前符号的文档或 man 手册", vim.log.levels.INFO)
            end
        end)
    end)
end

return M
