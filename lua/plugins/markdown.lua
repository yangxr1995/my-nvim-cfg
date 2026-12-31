-- Skip YAML frontmatter the same way md-render.preview.build_content does,
-- because ContentBuilder indexes table expand_state ids against body_lines.
local function body_start_index(lines)
    if lines[1] and lines[1]:match("^%-%-%-%s*$") then
        for i = 2, #lines do
            if lines[i]:match("^%-%-%-%s*$") then
                return i + 1
            end
        end
    end
    return 1
end

-- Seed expand_state so tables render with wrapped cells instead of
-- truncated ones. Expand ids are the 1-based body line of each table's
-- first row (including tables inside blockquotes and HTML <table> blocks).
local function table_expand_state(bufnr)
    local lines = vim.api.nvim_buf_get_lines(bufnr, 0, -1, false)
    local start_idx = body_start_index(lines)
    local state = {}
    local in_fence = false

    local function strip_quote(s)
        return (s:gsub("^%s*>%s?", ""))
    end

    for i = start_idx, #lines do
        local body_idx = i - start_idx + 1
        local stripped = strip_quote(lines[i])
        if stripped:match("^%s*```") or stripped:match("^%s*~~~") then
            in_fence = not in_fence
        elseif not in_fence then
            if stripped:match("^%s*<table[^>]*>") then
                state[body_idx] = true
            elseif i < #lines and stripped:match("^%s*|") then
                local next_stripped = strip_quote(lines[i + 1])
                if next_stripped:match("^%s*|?%s*[:%-|%s]+$") and next_stripped:find("%-") then
                    state[body_idx] = true
                end
            end
        end
    end
    return state
end

-- Rendered views use a dedicated highlight namespace applied per-window so
-- Bold can be restyled without leaking into source/help buffers (even when
-- source and render are shown side-by-side via :MdRender split).
local render_hl_ns = vim.api.nvim_create_namespace("md-render-style")

local function apply_md_render_highlights()
    vim.api.nvim_set_hl(render_hl_ns, "Bold", { bold = true, fg = "#fab387" })
    -- Eye-catching marker for ==highlight== text: the plugin default (dark
    -- olive bg + pale yellow fg) is near-invisible on dark themes.
    vim.api.nvim_set_hl(0, "MdRenderHighlight", { bold = true, fg = "#1e1e2e", bg = "#f9e2af" })
end

local function usable_win_width(win)
    local wininfo = vim.fn.getwininfo(win)[1]
    local textoff = wininfo and wininfo.textoff or 0
    return math.max(1, vim.api.nvim_win_get_width(win) - textoff)
end

-- Open the source document's treesitter heading outline from any render view
-- (float, split, toggle, or tab).
local function open_source_outline(preview, session)
    local src = session.source_bufnr
    if not (src and vim.api.nvim_buf_is_valid(src)) then
        return
    end
    local cur_win = vim.api.nvim_get_current_win()
    if vim.api.nvim_win_get_config(cur_win).relative ~= "" then
        vim.cmd.close()
    else
        local switched = false
        for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
            if vim.api.nvim_win_get_buf(w) == src then
                vim.api.nvim_set_current_win(w)
                switched = true
                break
            end
        end
        if not switched then
            local state = vim.w[cur_win].md_render_state
            if state and state.mode == "render" then
                preview.toggle()
            else
                local src_wins = vim.fn.win_findbuf(src)
                if #src_wins > 0 and vim.api.nvim_win_is_valid(src_wins[1]) then
                    vim.api.nvim_set_current_win(src_wins[1])
                end
            end
        end
    end
    if vim.api.nvim_get_current_buf() == src then
        require("vim.treesitter._headings").show_toc()
    end
end

local function decorate_render_buffer(preview, buf)
    local session = preview._sessions and preview._sessions[buf]
    if not session or not (session.source_bufnr and vim.api.nvim_buf_is_valid(session.source_bufnr)) then
        return
    end

    -- gO on the render view: stock markdown ftplugin mapping only exists on
    -- source buffers, so mirror it here to show the source document's TOC.
    if not vim.b[buf].md_render_go_mapped then
        vim.b[buf].md_render_go_mapped = true
        vim.keymap.set("n", "gO", function()
            open_source_outline(preview, session)
        end, { buffer = buf, silent = true, desc = "Show an Outline of the source buffer" })
    end

    -- Seed expand_state only for tables not yet touched by the user (nil),
    -- so manually collapsing a table with <CR>/za is preserved.
    local seed = table_expand_state(session.source_bufnr)
    local changed = false
    for id in pairs(seed) do
        if session.expand_state[id] == nil then
            session.expand_state[id] = true
            changed = true
        end
    end
    if not changed then
        return
    end

    -- If bind_window is about to rebuild for a different window width, let it
    -- carry our seeded expand_state in a single pass; otherwise rebuild now so
    -- cursor scroll mapping sees the expanded line numbers immediately.
    local win = vim.api.nvim_get_current_win()
    local cur_max = session.opts.max_width or vim.g.md_render_max_width or 80
    local will_bind_rebuild = session.win == nil
        and not session._explicit_max_width
        and vim.api.nvim_win_is_valid(win)
        and vim.api.nvim_win_get_buf(win) == buf
        and math.min(usable_win_width(win), vim.g.md_render_max_width or 80) ~= cur_max

    if will_bind_rebuild then
        local before_content = session.content
        vim.schedule(function()
            if vim.api.nvim_buf_is_valid(session.buf) and session.content == before_content then
                session:rebuild()
            end
        end)
    else
        session:rebuild()
    end
end

return {
    {
        "delphinus/md-render.nvim",
        version = "*",
        dependencies = {
            { "nvim-tree/nvim-web-devicons", version = "*" },
            { "delphinus/budoux.lua", version = "*" },
        },
        ft = { "markdown" },
        cmd = { "MdRender" },
        keys = {
            { "<leader>mp", "<cmd>MdRender float<CR>", desc = "Markdown preview (float toggle)" },
            { "<leader>mr", "<cmd>MdRender toggle<CR>", desc = "Markdown render toggle (in-place)" },
            { "<leader>ms", "<cmd>vert MdRender split<CR>", desc = "Markdown split preview (live)" },
            { "<leader>mt", "<cmd>MdRender tab<CR>", desc = "Markdown preview in tab (toggle)" },
            { "<leader>ma", "<cmd>MdRender auto toggle<CR>", desc = "Markdown auto-render toggle (Insert/Normal)" },
            { "<leader>md", "<cmd>MdRender demo<CR>", desc = "Markdown render demo" },
        },
        init = function()
            -- Raise the default 80-column cap so all views (float, tab, split,
            -- toggle, pager) follow their window width and adapt natively on
            -- WinResized without explicit max_width overrides.
            local function sync_max_width()
                vim.g.md_render_max_width = math.max(120, vim.o.columns)
            end
            sync_max_width()
            vim.api.nvim_create_autocmd("VimResized", {
                group = vim.api.nvim_create_augroup("md_render_max_width", { clear = true }),
                callback = sync_max_width,
            })
        end,
        config = function()
            local preview = require("md-render").preview
            local group = vim.api.nvim_create_augroup("md_render_user_config", { clear = true })

            apply_md_render_highlights()
            vim.api.nvim_create_autocmd("ColorScheme", {
                group = group,
                callback = apply_md_render_highlights,
            })

            vim.api.nvim_create_autocmd({ "BufWinEnter", "BufEnter" }, {
                group = group,
                callback = function(args)
                    local buf = args.buf
                    if vim.b[buf].md_render then
                        for _, win in ipairs(vim.fn.win_findbuf(buf)) do
                            if vim.api.nvim_win_is_valid(win) then
                                vim.api.nvim_win_set_hl_ns(win, render_hl_ns)
                                vim.w[win].md_render_hl_ns_applied = true
                            end
                        end
                        if args.event == "BufWinEnter" then
                            decorate_render_buffer(preview, buf)
                        end
                    else
                        local win = vim.api.nvim_get_current_win()
                        if vim.api.nvim_win_get_buf(win) == buf and vim.w[win].md_render_hl_ns_applied then
                            vim.api.nvim_win_set_hl_ns(win, 0)
                            vim.w[win].md_render_hl_ns_applied = nil
                        end
                    end
                end,
            })

            -- show_demo() builds once without Session:bind_window(), so clamp
            -- g:md_render_max_width to the centered float's 80% inner width.
            local orig_show_demo = preview.show_demo
            preview.show_demo = function(...)
                local saved = vim.g.md_render_max_width
                local demo_cap = math.max(60, math.floor(vim.o.columns * 0.8) - 4)
                if type(saved) == "number" then
                    vim.g.md_render_max_width = math.min(saved, demo_cap)
                end
                local ok, err = pcall(orig_show_demo, ...)
                vim.g.md_render_max_width = saved
                if not ok then
                    error(err)
                end
            end
        end,
    },
    {
        "folke/snacks.nvim",
        optional = true,
        opts = function(_, opts)
            local md_snacks_preview
            opts.picker = opts.picker or {}
            opts.picker.preview = function(ctx)
                if not md_snacks_preview then
                    local path = Snacks.picker.util.path(ctx.item)
                    if not (path and (path:match("%.md$") or path:match("%.markdown$"))) then
                        return require("snacks.picker.preview").file(ctx)
                    end
                    local ok, mod = pcall(require, "md-render.snacks")
                    if not ok then
                        return require("snacks.picker.preview").file(ctx)
                    end
                    md_snacks_preview = mod.preview()
                end
                return md_snacks_preview(ctx)
            end
            return opts
        end,
    },
    {
        "HakonHarnes/img-clip.nvim",
        -- event = "VeryLazy",
        ft = { "markdown" },
        opts = {
            -- add options here
            -- or leave it empty to use the default settings
            default = {
                extension = "jpg",
            },
        },
        keys = {
            -- suggested keymap
            { "<leader>p", "<cmd>PasteImage<cr>", desc = "Paste image from system clipboard" },
        },
    },
}
