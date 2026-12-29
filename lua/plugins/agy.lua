-- 将选中范围/当前行的文件路径与行号引用快速追加到同目录 TUI 输入框（不自动发送）。
-- 快捷键 `go` / `goo` 自动按顺序适配：优先尝试 opencode，未找到同目录实例时自动回退到 agy。
return {
  {
    "agy",
    virtual = true,
    event = "VeryLazy",
    cmd = { "AgyStatus", "AgyMention" },
    keys = {
      {
        "go",
        function()
          return require("agy").operator()
        end,
        mode = { "n", "x" },
        expr = true,
        desc = "Append range to opencode/agy input",
      },
      {
        "goo",
        function()
          return require("agy").operator() .. "_"
        end,
        mode = "n",
        expr = true,
        desc = "Append line to opencode/agy input",
      },
    },
    opts = {
      -- 优先尝试 opencode，未命中同目录实例时自动回退到 agy
      targets = { "opencode", "agy" },
      focus_terminal = true,
      notify = true,
      autoread = true,
    },
    config = function(_, opts)
      local agy = require("agy")
      agy.setup(opts)

      vim.api.nvim_create_user_command("AgyStatus", function()
        local st = agy.status()
        local lines = {
          "cwd: " .. st.cwd,
          "opencode: " .. agy.describe_target(st.targets.opencode),
          "agy: " .. agy.describe_target(st.targets.agy),
          "active (go/goo): " .. agy.describe_target(st.active),
        }
        vim.notify(table.concat(lines, "\n"), vim.log.levels.INFO, { title = "agy" })
      end, { desc = "Show matched opencode/agy TUI for current cwd" })

      vim.api.nvim_create_user_command("AgyMention", function(cmd_opts)
        local buf = vim.api.nvim_get_current_buf()
        local path = vim.api.nvim_buf_get_name(buf)
        if path == "" or vim.bo[buf].buftype ~= "" then
          vim.notify("当前 buffer 不是文件，无法发送位置引用", vim.log.levels.WARN, { title = "agy" })
          return
        end
        if cmd_opts.range > 0 then
          agy.mention(path, cmd_opts.line1, cmd_opts.line2, { targets = { "agy" } })
        else
          agy.mention(path, nil, nil, { targets = { "agy" } })
        end
      end, { range = true, desc = "Append file or line range reference directly to agy input" })
    end,
  },
}
