-- checkhealth entry for the tts module (`:checkhealth tts`)
local is_win = vim.fn.has("win32") == 1

local function rapidtts_python()
    if vim.env.RAPIDTTS_PYTHON and vim.env.RAPIDTTS_PYTHON ~= "" then
        return vim.env.RAPIDTTS_PYTHON
    end
    if is_win then
        return "python"
    end
    return "/root/test/tts/.venv/bin/python"
end

local M = {}

function M.check()
    vim.health.start("tts")

    if vim.fn.executable("ffplay") == 1 then
        vim.health.ok("ffplay found (audio playback)")
    else
        local hint = is_win and "Install: scoop install ffmpeg" or "Install: sudo apt install ffmpeg"
        vim.health.warn("ffplay not found (audio playback unavailable)", hint)
    end

    -- rapidtts backends (kokoro / moss, default)
    local python = rapidtts_python()
    if vim.fn.executable(python) ~= 1 then
        vim.health.warn("rapidtts python not found: " .. python, {
            "Set RAPIDTTS_PYTHON to a python interpreter with rapidtts installed",
            is_win and "Example: $env:RAPIDTTS_PYTHON = 'C:\\path\\to\\venv\\Scripts\\python.exe'"
                or "Example: /root/test/tts/.venv/bin/python",
        })
        return
    end

    vim.health.ok("python: " .. python .. " (" .. vim.fn.exepath(python) .. ")")
    vim.fn.system({ python, "-c", "import rapidtts" })
    if vim.v.shell_error == 0 then
        vim.health.ok("rapidtts (python library) found")
    else
        local hint = is_win
            and 'Install: pip install "rapidtts[kokoro]" "rapidtts[moss_nano]"'
            or 'Run inside /root/test/tts: .venv/bin/pip install "rapidtts[kokoro]" "rapidtts[moss_nano]"'
        vim.health.warn("rapidtts (python library) not installed", hint)
    end
end

return M
