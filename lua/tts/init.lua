-- tts.lua: 优先使用免费的 edge-tts（在线），失败时回退本地 RapidTTS（tools/tts_speak_rapid.py）

-- 默认配置
-- Windows: 优先使用环境变量 RAPIDTTS_PYTHON，其次 PATH 中的 python
-- Linux/WSL: 保留原来的虚拟环境路径
local function default_python()
    if vim.env.RAPIDTTS_PYTHON and vim.env.RAPIDTTS_PYTHON ~= "" then
        return vim.env.RAPIDTTS_PYTHON
    end
    if vim.fn.has("win32") == 1 then
        return "python"
    end
    return "/root/test/tts/.venv/bin/python"
end

local config = {
    -- "kokoro" (default) or "moss", see BACKENDS in tools/tts_speak_rapid.py
    backend = "kokoro",
    -- backend = "moss",
    -- python interpreter with rapidtts installed
    python = default_python(),
    -- 优先使用的 edge-tts 命令（免费在线 TTS），失败自动回退本地 backend
    edge_tts = "edge-tts",
    edge_voice = "zh-CN-XiaoxiaoNeural",
    edge_rate = "+20%",
    -- edge-tts 合成超时时间（毫秒），超时视为失败并回退本地 TTS
    edge_timeout = 30000,
}

local rapid_script = vim.fn.stdpath("config") .. "/tools/tts_speak_rapid.py"
local cache_dir = vim.fn.stdpath("cache") .. "/tts"
local last_wav = cache_dir .. "/last_audio.wav"
local edge_mp3 = cache_dir .. "/last_audio.mp3"
local edge_input = cache_dir .. "/edge_input.txt"
local current_job = nil
local stopped_jobs = {} -- 已被主动 jobstop 的 job id，退出时不报警

-- 设置配置
local function setup(opts)
    config = vim.tbl_extend("force", config, opts or {})
end

local function stop_job()
    if current_job then
        -- 标记为主动停止，on_exit 时跳过报警（jobstop 会导致非零退出码）
        stopped_jobs[current_job] = true
        vim.fn.jobstop(current_job)
        current_job = nil
    end
end

local function start_job(cmd, text, opts)
    opts = opts or {}
    if vim.fn.executable(cmd[1]) ~= 1 then
        if opts.on_unavailable then
            opts.on_unavailable("命令不可用: " .. cmd[1])
        else
            vim.notify("tts: Python not found: " .. cmd[1] .. " (set RAPIDTTS_PYTHON to a python with rapidtts installed)", vim.log.levels.WARN)
        end
        return nil
    end
    stop_job()
    local stderr_lines = {}
    current_job = vim.fn.jobstart(cmd, {
        on_stdout = function(_, data)
            for _, line in ipairs(data or {}) do
                -- 脚本用 [tts] 前缀报告阶段(生成/播放), 覆盖式回显不刷屏
                local msg = line:match("^%[tts%] (.+)$")
                if msg then
                    vim.api.nvim_echo({ { "tts: " .. msg, "Normal" } }, false, {})
                end
            end
        end,
        on_stderr = function(_, data)
            for _, line in ipairs(data or {}) do
                if line ~= "" then
                    -- 滑动窗口只保留末尾 5 行：真实错误在 stderr 末尾，前面是库的日志噪音
                    if #stderr_lines >= 5 then
                        table.remove(stderr_lines, 1)
                    end
                    -- 去掉 colorlog 的 ANSI 颜色码，避免通知里出现 ^[[32m 乱码
                    local clean = line:gsub("\27%[[%d;]*m", "")
                    table.insert(stderr_lines, clean)
                end
            end
        end,
        on_exit = function(job_id, exit_code)
            local stopped = stopped_jobs[job_id] ~= nil
            if stopped then
                stopped_jobs[job_id] = nil
            end
            if current_job == job_id then
                current_job = nil
            end
            if opts.on_exit then
                opts.on_exit(job_id, exit_code, stderr_lines, stopped)
            elseif not stopped and exit_code ~= 0 then
                -- surface script diagnostics (e.g. missing backend install hints)
                local detail = #stderr_lines > 0 and table.concat(stderr_lines, "\n")
                    or ("exited with code " .. exit_code)
                vim.notify("tts: " .. detail, vim.log.levels.WARN)
            end
        end,
    })
    if current_job <= 0 then
        local err = "启动失败: " .. cmd[1]
        current_job = nil
        if opts.on_unavailable then
            opts.on_unavailable(err)
        else
            vim.notify("tts: " .. err, vim.log.levels.WARN)
        end
        return nil
    end
    if text then
        vim.fn.chansend(current_job, text)
        vim.fn.chanclose(current_job, "stdin")
    end
    return current_job
end

local function play_file(path)
    start_job({ "ffplay", "-nodisp", "-autoexit", "-loglevel", "error", path })
end

local function start_local_tts(text)
    start_job({ config.python, rapid_script, config.backend }, text)
end

-- 优先 edge-tts 合成，失败（不可用/非零退出/空文件/超时）时回退本地 TTS
local function start_edge_tts(text)
    stop_job()
    vim.fn.mkdir(cache_dir, "p")
    vim.fn.delete(edge_mp3) -- 清掉旧文件，避免把上一次的残留当作本次成功

    if vim.fn.writefile(vim.split(text, "\n", { plain = true }), edge_input) ~= 0 then
        vim.notify("tts: edge-tts 临时文件写入失败，切换到本地 TTS", vim.log.levels.WARN)
        start_local_tts(text)
        return
    end

    local timer = nil
    local finished = false
    local job_id = start_job({
        config.edge_tts,
        "--voice", config.edge_voice,
        "--rate=" .. config.edge_rate,
        "--file", edge_input,
        "--write-media", edge_mp3,
    }, nil, {
        on_unavailable = function(reason)
            vim.notify("tts: edge-tts " .. reason .. "，切换到本地 TTS", vim.log.levels.WARN)
            start_local_tts(text)
        end,
        on_exit = function(_, exit_code, stderr_lines, stopped)
            finished = true
            if timer then
                vim.fn.timer_stop(timer)
                timer = nil
            end
            if stopped then
                return
            end
            if exit_code == 0 and vim.fn.getfsize(edge_mp3) > 0 then
                vim.api.nvim_echo({ { "tts: 正在播放...", "Normal" } }, false, {})
                play_file(edge_mp3)
            else
                vim.fn.delete(edge_mp3)
                local detail = #stderr_lines > 0 and table.concat(stderr_lines, " | ")
                    or ("exited with code " .. exit_code)
                vim.notify("tts: edge-tts 失败(" .. detail .. ")，切换到本地 TTS", vim.log.levels.WARN)
                start_local_tts(text)
            end
        end,
    })

    if job_id and config.edge_timeout and config.edge_timeout > 0 then
        timer = vim.fn.timer_start(config.edge_timeout, function()
            if not finished and current_job == job_id and not stopped_jobs[job_id] then
                -- 不加入 stopped_jobs，让 on_exit 走失败分支触发本地回退
                vim.fn.jobstop(job_id)
            end
        end)
    end
end

-- 定义插件功能
local function text_to_speech()
    -- 获取当前选中的文本
    local start_line, start_col = unpack(vim.api.nvim_buf_get_mark(0, "<"))
    local end_line, end_col = unpack(vim.api.nvim_buf_get_mark(0, ">"))
    local lines = vim.api.nvim_buf_get_lines(0, start_line - 1, end_line, false)

    -- 处理选中文本
    if #lines == 0 then
        print("No text selected!")
        return
    end

    -- 将多行文本合并为一行
    local text = table.concat(lines, " ")
    -- text = string.gsub(text, "%s+", " ") -- 去除多余的空格
    -- text = string.gsub(text, "_", " ")
    -- text = string.gsub(text, "//", " ")
    -- text = string.gsub(text, "*", " ")
    -- text = string.gsub(text, "`", " ")
    -- text = string.gsub(text, "#", " ")
    -- text = string.gsub(text, "%[", " ")
    -- text = string.gsub(text, "%]", " ")
    -- text = string.gsub(text, "<", " ")
    -- text = string.gsub(text, ">", " ")
    -- text = string.gsub(text, "/", " ")
    -- text = string.gsub(text, "\"", " ")

    start_edge_tts(text)
    print("tts: 正在生成音频...")
end

-- 停止当前音频播放
local function stop_audio()
    if current_job then
        stop_job()
        print("tts: 已停止")
    else
        print("tts: 没有正在播放的音频")
    end
end

-- 重新播放最近的音频（edge-tts 的 mp3 或本地 TTS 的 wav，取修改时间最新者）
local function replay_audio()
    local target = nil
    local best_mtime = -1
    for _, path in ipairs({ edge_mp3, last_wav }) do
        if vim.fn.filereadable(path) == 1 then
            local mtime = vim.fn.getftime(path)
            if mtime > best_mtime then
                best_mtime = mtime
                target = path
            end
        end
    end
    if target then
        play_file(target)
        print("tts: 正在播放...")
    else
        print("tts: 没有最近的音频文件")
    end
end

vim.api.nvim_set_keymap("v", "<leader>tts", ":lua require('tts').text_to_speech()<CR>", { noremap = true, silent = true, desc = "Text To Speech" })
vim.api.nvim_set_keymap("n", "<leader>tts", ":lua require('tts').stop_audio()<CR>", { noremap = true, silent = true , desc = "TTS Stop" })
vim.api.nvim_set_keymap("n", "<leader>ttr", ":lua require('tts').replay_audio()<CR>", { noremap = true, silent = true, desc = "TTS Replay" })

-- 导出模块
return {
    setup = setup,
    text_to_speech = text_to_speech,
    stop_audio = stop_audio,
    replay_audio = replay_audio,
}
