---`:checkhealth agy` 检查入口。
local M = {}

function M.check()
  vim.health.start("agy")

  if vim.fn.executable("agy") == 1 then
    vim.health.ok("agy found: " .. vim.fn.exepath("agy"))
  else
    vim.health.warn("agy not found in PATH")
  end

  if vim.fn.executable("zellij") == 1 then
    vim.health.ok("zellij found: " .. vim.fn.exepath("zellij"))
  elseif vim.fn.executable("tmux") == 1 then
    vim.health.ok("tmux found: " .. vim.fn.exepath("tmux"))
  else
    vim.health.info("Neither zellij nor tmux found in PATH (only nvim embedded terminals can be targeted)")
  end

  if vim.o.autoread then
    vim.health.ok("vim.o.autoread is enabled")
  else
    vim.health.warn("vim.o.autoread is disabled; external edits will not auto-reload")
  end

  local agy = require("agy")
  local st = agy.status()
  vim.health.info("Current cwd: " .. st.cwd)
  vim.health.info("Dispatch order: " .. table.concat(agy.get_config().targets, " -> "))

  for _, kind in ipairs({ "opencode", "agy" }) do
    local t = st.targets[kind]
    if t then
      vim.health.ok(kind .. " matched: " .. agy.describe_target(t))
    else
      vim.health.info(kind .. ": not running in current cwd")
    end
  end

  if st.active then
    vim.health.ok("Active go/goo target: " .. agy.describe_target(st.active))
  else
    vim.health.warn("No active opencode or agy TUI found for current cwd")
  end
end

return M
