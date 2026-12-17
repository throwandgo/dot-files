-- OpenFGA DSL (.fga), module manifests (fga.mod / *.fga.mod), and store tests (*.fga.yaml).
-- Binary and Tree-sitter parser/queries are installed via Nix (home/base.nix -> fga-lsp).

local fga_nvim = vim.fn.expand("~/.local/share/fga-nvim")
if vim.fn.isdirectory(fga_nvim) == 1 then
  vim.opt.rtp:append(fga_nvim)
end

vim.filetype.add({
  extension = { fga = "fga" },
  pattern = {
    [".*%.fga%.ya?ml"] = "yaml",
    [".*%.fga%.mod"] = "yaml",
    [".*/fga%.mod"] = "yaml",
    ["fga%.mod"] = "yaml",
  },
})

local function is_fga_yaml(name)
  if name == "" then
    return false
  end
  local base = vim.fn.fnamemodify(name, ":t")
  return base == "fga.mod" or base:match("%.fga%.mod$") ~= nil or base:match("%.fga%.ya?ml$") ~= nil
end

-- Anchor on the nearest fga.mod / *.fga.mod before .git so fga-lsp scans only the schema
-- directory rather than an entire monorepo.
local function find_fga_root(bufnr)
  if vim.bo[bufnr].buftype ~= "" then
    return nil
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return nil
  end
  local mod_root = vim.fs.root(bufnr, function(fname)
    return fname == "fga.mod" or fname:match("%.fga%.mod$") ~= nil
  end)
  if mod_root then
    return mod_root
  end
  return vim.fs.root(bufnr, ".git") or vim.fs.dirname(name)
end

local function fga_lsp_bin()
  local found = vim.fn.exepath("fga-lsp")
  if found ~= "" then
    return found
  end
  return vim.fn.expand("~/.nix-profile/bin/fga-lsp")
end

vim.api.nvim_create_autocmd("FileType", {
  group = vim.api.nvim_create_augroup("fga_treesitter", { clear = true }),
  pattern = "fga",
  callback = function(ev)
    vim.bo[ev.buf].commentstring = "# %s"
    pcall(vim.treesitter.start, ev.buf, "fga")
  end,
})

return {
  {
    "neovim/nvim-lspconfig",
    opts = {
      servers = {
        fga_lsp = {
          mason = false,
          cmd = { fga_lsp_bin() },
          filetypes = { "fga" },
          root_dir = function(bufnr, on_dir)
            local root = find_fga_root(bufnr)
            if root then
              on_dir(root)
            end
          end,
        },
      },
      setup = {
        fga_lsp = function()
          local function attach_fga(buf)
            if not vim.api.nvim_buf_is_valid(buf) then
              return
            end
            if #vim.lsp.get_clients({ bufnr = buf, name = "fga_lsp" }) > 0 then
              return
            end
            local root = find_fga_root(buf)
            if not root then
              return
            end
            local cfg = vim.lsp.config.fga_lsp or { cmd = { fga_lsp_bin() } }
            vim.lsp.start(
              vim.tbl_extend("force", cfg, {
                name = "fga_lsp",
                root_dir = root,
              }),
              { bufnr = buf }
            )
          end

          -- Keep fga.mod / *.fga.mod / *.fga.yaml as YAML buffers while attaching them to the
          -- same fga_lsp client so go-to-definition and cross-file validation work from manifests
          -- and store tests too.
          vim.api.nvim_create_autocmd({ "BufReadPost", "BufNewFile" }, {
            group = vim.api.nvim_create_augroup("fga_lsp_yaml", { clear = true }),
            pattern = { "*.fga.yaml", "*.fga.yml", "*.fga.mod", "fga.mod" },
            callback = function(ev)
              if is_fga_yaml(vim.api.nvim_buf_get_name(ev.buf)) then
                attach_fga(ev.buf)
              end
            end,
          })

          -- Attach to any FGA buffer already opened before nvim-lspconfig loaded on LazyFile
          -- (e.g. `nvim entitlement/location.fga` or `nvim metropolis.fga.mod` from the CLI).
          vim.schedule(function()
            for _, buf in ipairs(vim.api.nvim_list_bufs()) do
              if vim.api.nvim_buf_is_loaded(buf) then
                if vim.bo[buf].filetype == "fga" or is_fga_yaml(vim.api.nvim_buf_get_name(buf)) then
                  attach_fga(buf)
                end
              end
            end
          end)

          return false
        end,
      },
    },
  },
}
