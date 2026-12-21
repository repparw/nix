-- Minimal Neovim for reading diffs and editing Markdown.
-- Plugins are installed by neovim.nix; this file only configures them.

vim.g.mapleader = " "
vim.g.maplocalleader = " "
vim.g.have_nerd_font = true

local o = vim.opt
o.autoread = true
o.splitright = true
o.splitbelow = true
o.termguicolors = true
o.ignorecase = true
o.smartcase = true
o.tabstop = 4
o.shiftwidth = 2
o.number = true
o.relativenumber = true
o.list = true
o.listchars = { tab = "» ", trail = "·", extends = "<", precedes = ">", conceal = "┊", nbsp = "␣" }
o.scrolloff = 10
o.inccommand = "split"
o.background = "dark"
o.mouse = "a"
o.updatetime = 250
o.timeoutlen = 300
o.cursorline = true
o.undofile = true
o.conceallevel = 1
o.swapfile = false

-- Treesitter highlighting for every filetype that has a parser.
vim.api.nvim_create_autocmd("FileType", {
  callback = function(args)
    pcall(vim.treesitter.start, args.buf)
  end,
})

require("gitsigns").setup()
require("nvim-surround").setup()

require("snacks").setup({
  input = { enabled = true },
  picker = {
    ui_select = true,
    matcher = { frecency = true, cwd_bonus = true },
    win = {
      input = {
        keys = {
          ["<C-c>"] = false,
          ["<Esc>"] = { function(self) self:close() end, mode = { "n", "i" } },
        },
      },
      list = { wo = { conceallevel = 2, concealcursor = "nvc" } },
    },
    icons = { files = { enabled = false } },
    formatters = { file = { filename_first = true, truncate = 80 } },
    layout = { preset = "telescope", cycle = true },
    sources = {
      files = { hidden = true, follow = true },
      git_files = { untracked = true },
    },
  },
  styles = {
    input = { backdrop = false, position = "float", border = "rounded", title_pos = "left" },
  },
})

if vim.fn.isdirectory(vim.fn.expand("~/Documents/obsidian")) == 1 then
  require("obsidian").setup({
    legacy_commands = false,
    workspaces = { { name = "obsidian", path = "~/Documents/obsidian" } },
    checkbox = { order = { " ", "x" } },
  })
end

local map = vim.keymap.set

-- nixd only, for jumping around Nix code. Config comes from nvim-lspconfig.
vim.lsp.enable("nixd")
vim.api.nvim_create_autocmd("LspAttach", {
  callback = function(args)
    local opts = { buffer = args.buf, silent = true }
    map("n", "gd", function() Snacks.picker.lsp_definitions() end, vim.tbl_extend("force", opts, { desc = "[G]oto [D]efinition" }))
    map("n", "gD", function() Snacks.picker.lsp_declarations() end, vim.tbl_extend("force", opts, { desc = "[G]oto [D]eclaration" }))
  end,
})
vim.diagnostic.config({ virtual_lines = { current_line = true } })

-- <C-p>: files and live grep in one picker.
map("n", "<C-p>", function()
  local file_source = "files"
  if vim.fn.system("git rev-parse --is-inside-work-tree"):find("true") then
    file_source = "git_files"
  end

  Snacks.picker.pick({
    title = "Find files and grep",
    live = true,
    supports_live = true,
    format = "file",
    filter = {
      transform = function(_, filter)
        filter.pattern = filter.search
      end,
    },
    finder = function(opts, ctx)
      local files = require("snacks.picker.source.files")
      local git = require("snacks.picker.source.git")
      local grep = require("snacks.picker.source.grep")

      local file_opts = Snacks.config.merge({}, opts, opts.sources[file_source])
      local grep_opts = Snacks.config.merge({}, opts, opts.sources.grep)
      local file_filter = ctx.filter:clone()
      file_filter.search = ""

      local file_ctx = ctx:clone(file_opts)
      file_ctx.filter = file_filter

      local results = {
        file_source == "git_files" and git.files(file_opts, file_ctx) or files.files(file_opts, file_ctx),
        grep.grep(grep_opts, ctx),
      }

      return function(cb)
        for source_id, result in ipairs(results) do
          if type(result) == "table" then
            for _, item in ipairs(result) do
              item.source_id = source_id
              cb(item)
            end
          elseif type(result) == "function" then
            result(function(item)
              item.source_id = source_id
              cb(item)
            end)
          end
        end
      end
    end,
  })
end, { desc = "Find files and grep" })

map("n", "<leader>fh", function() Snacks.picker.help() end, { desc = "[F]ind [H]elp" })
map("n", "<leader>fk", function() Snacks.picker.keymaps() end, { desc = "[F]ind [K]eymaps" })
map("n", "<leader>fg", function() Snacks.picker.grep() end, { desc = "[F]ind by [G]rep" })
map("n", "<leader>fd", function() Snacks.picker.zoxide() end, { desc = "[F]ind by [D]irectory" })
map("n", "<leader><space>", function() Snacks.picker.resume() end, { desc = "Resume last search" })

map("n", "<C-q>", "<cmd>cw<CR>", { desc = "Toggle quickfix window" })
map("n", "<C-l>", "<cmd>lw<CR>", { desc = "Toggle location window" })

-- Centre the cursor after scrolling.
map("n", "<C-d>", "<C-d>zz")
map("n", "<C-u>", "<C-u>zz")
map("n", "<C-f>", "<C-f>zz")
map("n", "<C-b>", "<C-b>zz")

-- Deleting or changing text doesn't overwrite the unnamed register.
map("n", "x", '"_x')
map("n", "X", '"_X')
map("n", "s", '"_s')
map("n", "c", '"_c')

-- System clipboard.
map("n", "<leader>p", '"+p', { desc = "Paste from clipboard" })
map({ "n", "v" }, "<leader>y", '"+y', { desc = "Yank to clipboard" })
map("n", "<leader>Y", '"+Y', { desc = "Yank lines to clipboard" })
map("n", "Y", "y$", { desc = "[Y]ank to end of line", silent = true })

-- Move by display line unless a count is given.
map("n", "j", "v:count == 0 ? 'gj' : 'j'", { expr = true })
map("n", "k", "v:count == 0 ? 'gk' : 'k'", { expr = true })

-- Move the selection up or down.
map("v", "J", ":m '>+1<CR>gv=gv", { silent = true })
map("v", "K", ":m '<-2<CR>gv=gv", { silent = true })

map("n", "Q", "<Nop>", { desc = "Disable Ex mode" })
map({ "n", "v" }, "<leader>s", "<cmd>update<CR>", { desc = "[S]ave", silent = true })
