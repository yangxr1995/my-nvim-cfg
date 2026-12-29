-- `go` / `goo` 位置引用追加已统一迁移到 `lua/plugins/agy.lua`（默认优先尝试 opencode，
-- 未命中同目录 opencode 时自动回退到 agy），避免快捷键冲突。

return {
  "nickjvandyke/opencode.nvim",
  -- v2 默认支持 OpenCode v2（service.json + /api/*）。
  -- 如需 v1 兼容，取消注释下一行：
  -- version = "*",
  dependencies = {
    -- `ask()` 和 `select()` 推荐使用。
    -- `snacks` provider 必需。
    ---@module 'snacks' <- 加载 `snacks.nvim` 类型以提供配置智能提示。
    { "folke/snacks.nvim", opts = { input = {}, picker = {}, terminal = {} } },
  },
  keys = {
    { "<leader>oa", function() require("opencode").ask("@this: ") end, mode = { "n", "x" }, desc = "Ask opencode…" },
    { "<leader>os", function() require("opencode").select() end,       mode = { "n", "x" }, desc = "Execute opencode action…" },
    { "+",           "<C-a>",                                          mode = "n",          desc = "Increment under cursor", noremap = true },
    { "-",           "<C-x>",                                          mode = "n",          desc = "Decrement under cursor", noremap = true },
  },
  config = function()
    ---@type opencode.Opts
    vim.g.opencode_opts = {
      events = {
        -- 权限请求只在 OpenCode TUI 中确认：
        -- nvim 与 TUI 是同一服务的两个客户端，双端都会弹审批框；
        -- 在 TUI 已授权后，nvim 残留的旧弹窗再点确认会 404（PermissionNotFoundError）。
        -- 关闭 nvim 端权限询问，避免重复弹窗。
        permissions = {
          enabled = false,
        },
      },
    }

    -- `opts.events.reload` 所必需。
    vim.o.autoread = true
  end,
}
