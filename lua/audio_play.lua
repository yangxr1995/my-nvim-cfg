-- audio_play.lua: 播放光标下 Obsidian 音频嵌入（![[...mp3]]）指向的音频

local current_job = nil

-- 在光标所在行取音频相对路径；若该行没有，则向上下各找几行
local function audio_path_near_cursor()
    local bufnr = vim.api.nvim_get_current_buf()
    local row = vim.api.nvim_win_get_cursor(0)[1] - 1
    local line_count = vim.api.nvim_buf_line_count(bufnr)
    for offset = 0, 3 do
        for _, r in ipairs({ row - offset, row + offset }) do
            if r >= 0 and r < line_count then
                local line = vim.api.nvim_buf_get_lines(bufnr, r, r + 1, false)[1] or ""
                -- Obsidian 嵌入：![[音频讲稿/xx.mp3]]
                local rel = line:match("!%[%[(.-%.mp3)%]%]")
                -- 兜底：渲染后的文本形如 "📎 音频讲稿/xx.mp3"
                -- 用非空白字符匹配，兼容中文路径（%w 只认 ASCII）
                if not rel then
                    rel = line:match("([^%s%[%]%(%)]-%.mp3)")
                end
                if rel then
                    return rel
                end
            end
        end
    end
    return nil
end

-- 相对路径先按当前文件所在目录解析，再按工作目录兜底
local function resolve_audio_path(rel)
    if rel:sub(1, 1) == "/" then
        return rel
    end
    local dir = vim.fn.expand("%:p:h")
    local candidates = {
        dir .. "/" .. rel,
        vim.fn.getcwd() .. "/" .. rel,
    }
    for _, p in ipairs(candidates) do
        local abs = vim.fn.fnamemodify(p, ":p")
        if vim.fn.filereadable(abs) == 1 then
            return abs
        end
    end
    return vim.fn.fnamemodify(candidates[1], ":p")
end

-- 优先 mpv（纯音频、无窗口），找不到再回退 ffplay
local function player_cmd(path)
    if vim.fn.executable("mpv") == 1 then
        return { "mpv", "--no-video", "--force-window=no", path }
    elseif vim.fn.executable("ffplay") == 1 then
        return { "ffplay", "-nodisp", "-autoexit", path }
    end
    return nil
end

-- 停掉当前 job（内部用，播放下一条时也调用）
local function stop_job()
    if current_job then
        vim.fn.jobstop(current_job)
        current_job = nil
    end
end

-- 手动停止播放
local function stop()
    if not current_job then
        vim.notify("audio_play: 当前没有播放", vim.log.levels.WARN)
        return
    end
    stop_job()
    vim.notify("audio_play: 已停止", vim.log.levels.INFO)
end

local function play()
    local rel = audio_path_near_cursor()
    if not rel then
        vim.notify("audio_play: 当前行没有找到 .mp3 路径", vim.log.levels.WARN)
        return
    end

    local path = resolve_audio_path(rel)
    if vim.fn.filereadable(path) ~= 1 then
        vim.notify("audio_play: 文件不存在: " .. path, vim.log.levels.WARN)
        return
    end

    local cmd = player_cmd(path)
    if not cmd then
        vim.notify("audio_play: 未找到 mpv 或 ffplay", vim.log.levels.WARN)
        return
    end

    -- 再播下一条前先停掉上一条，避免多个播放器同时出声
    stop_job()

    current_job = vim.fn.jobstart(cmd, {
        on_exit = function(job_id)
            if current_job == job_id then
                current_job = nil
            end
        end,
    })
    vim.notify("audio_play: 正在播放 " .. vim.fn.fnamemodify(path, ":t"), vim.log.levels.INFO)
end

vim.api.nvim_set_keymap("n", "<leader>ap", ":lua require('audio_play').play()<CR>",
    { noremap = true, silent = true, desc = "播放光标下的音频" })
vim.api.nvim_set_keymap("n", "<leader>as", ":lua require('audio_play').stop()<CR>",
    { noremap = true, silent = true, desc = "停止音频播放" })

return {
    play = play,
    stop = stop,
}
