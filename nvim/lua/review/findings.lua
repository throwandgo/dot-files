-- Open agent findings in a picker: one row each, the finding and its code in the preview. Local only: GitHub
-- never sees these, so dismissing one just hides it here.
local M = {}

local ICON = { bug = "⚑ ", risk = "▲ ", question = "? " }
local HL = { bug = "DiagnosticWarn", risk = "DiagnosticInfo", question = "DiagnosticHint" }

local function agent()
  return require("review.agent")
end

--- A few lines around the finding, the flagged one marked.
local function snippet(st, f)
  local ok, lines = pcall(vim.fn.readfile, vim.fs.joinpath(st.root, f.path))
  if not ok or #lines == 0 then
    return ""
  end
  local out = {}
  for l = math.max(1, f.lnum - 5), math.min(#lines, f.lnum + 5) do
    out[#out + 1] = ("%s%4d  %s"):format(l == f.lnum and "▶" or " ", l, lines[l])
  end
  local ft = vim.filetype.match({ filename = f.path }) or ""
  return ("```%s\n%s\n```"):format(ft, table.concat(out, "\n"))
end

--- Findings in the agent's order (most important first). Ones in `keep` (dismissed from the picker) stay listed
--- so X can restore them.
local function items(st, keep)
  local ret = {}
  for _, f in ipairs(st.findings or {}) do
    local dismissed = agent().is_dismissed(st, f)
    if not dismissed or keep[agent().key(f)] then
      ret[#ret + 1] = {
        finding = f,
        file = f.path,
        lnum = f.lnum,
        dismissed = dismissed,
        text = ("%s %s:%d %s"):format(f.kind, f.path, f.lnum, f.message),
        preview = {
          ft = "markdown",
          text = ("# %s · %s:%d%s\n\n`%s`\n\n%s\n\n%s"):format(
            f.kind,
            vim.fs.basename(f.path),
            f.lnum,
            dismissed and " · dismissed" or "",
            f.path,
            f.message,
            snippet(st, f)
          ),
        },
      }
    end
  end
  return ret
end

local function format(item)
  local f = item.finding
  return {
    item.dismissed and { "✗ ", "Comment" } or { ICON[f.kind] or "· ", HL[f.kind] },
    { ("%-9s"):format(f.kind), item.dismissed and "Comment" or HL[f.kind] },
    { ("%s:%d "):format(vim.fs.basename(f.path), f.lnum), "Comment" },
    { f.message:gsub("%s+", " "), item.dismissed and "Comment" or nil },
  }
end

local function title(st)
  local total, open = #(st.findings or {}), #agent().pending(st)
  return ("Agent findings · %d to review%s · X dismiss/restore  A re-run"):format(
    open,
    total > open and (" (%d dismissed)"):format(total - open) or ""
  )
end

function M.open()
  local util = require("review.util")
  local st = require("review").active()
  if not st then
    return util.notify("No active review", vim.log.levels.WARN)
  end
  if st.agent_job then
    return util.notify("Agent is still reviewing…")
  end
  if not st.findings then
    return util.notify("The agent hasn't reviewed this PR yet")
  end
  local keep = {}
  Snacks.picker({
    title = title(st),
    finder = function()
      return items(st, keep)
    end,
    format = format,
    preview = "preview",
    focus = "list",
    sort = { fields = { "score:desc", "idx" } },
    matcher = { sort_empty = false },
    confirm = function(picker, item)
      picker:close()
      if item then
        require("review.panel").open(item.file, item.lnum)
      end
    end,
    actions = {
      -- local and instant, so the picker stays open and re-lists
      finding_dismiss = function(picker, item)
        if not item then
          return
        end
        keep[agent().key(item.finding)] = true
        agent().toggle_dismissed(st, item.finding)
        picker.title = title(st)
        picker:refresh()
      end,
      finding_rerun = function(picker)
        picker:close()
        util.run(function()
          if util.select({ "Re-run", "Cancel" }, { prompt = "Re-run the agent review?" }) == "Re-run" then
            agent().start(st, { force = true })
            require("review.panel").render()
          end
        end)
      end,
    },
    win = {
      preview = { wo = { wrap = true, linebreak = true } },
      list = {
        keys = {
          X = { "finding_dismiss", desc = "Dismiss / restore" },
          A = { "finding_rerun", desc = "Re-run agent review" },
        },
      },
    },
  })
end

return M
