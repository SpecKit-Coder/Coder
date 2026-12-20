" /etc/xdg/nvim/sysinit.vim - the system-wide Neovim config for this image.
"
" WHY HERE: XDG_CONFIG_DIRS is unset, so the XDG Base Directory spec's default
" of /etc/xdg applies, and Neovim sources $XDG_CONFIG_DIRS/nvim/sysinit.vim
" before anything else.
" /etc/xdg is IMAGE state. ~/.config is the coder-config NAMED VOLUME
" (docker-compose.yml:44), so a config written there would be masked the moment
" a container mounted it - AGENTS.md:66-70. This is the Neovim equivalent of
" $PSHOME/profile.ps1, and it is here for exactly the same reason.
"
" Neovim sources sysinit.vim ONLY as Vimscript; there is no sysinit.lua. The
" Lua further down is a :lua heredoc, which is the supported way in.
"
" The user's ~/.config/nvim/init.lua still loads AFTER this file and wins on
" every option set here. It does NOT win on lazy.nvim - see the guard.

scriptencoding utf-8

" -------------------------------------------------------------- encodings ---
" Neovim is internally UTF-8 always and 'encoding' is not meaningfully settable,
" so there is nothing to fix there. What DOES need saying: new files are written
" UTF-8, and whether the TERMINAL renders UTF-8 comes from LANG, which is
" docs/tool-prerequisites.md Task 1. Without that task this image runs in the
" POSIX locale and every box-drawing character is mojibake.
setglobal fileencoding=utf-8
set fileencodings=ucs-bom,utf-8,default,latin1

" ------------------------------------------------------------------- view ---
set number
" 'signcolumn=yes' rather than 'auto': with 'auto' the whole buffer shifts one
" column sideways the first time a diagnostic appears, which over SSH reads as
" a redraw glitch.
set signcolumn=yes
set cursorline
set scrolloff=4
set sidescrolloff=8
" COLORTERM=truecolor is set in 10-coder.sh and in the Dockerfile ENV. NOT in
" dep/docker/environment - the pam_env layer reaches only `ssh host 'cmd'`, where no
" TUI draws anyway, and the Dockerfile ENV is inherited by every process in the
" container whatever the login path. So this is safe here.
set termguicolors
set mouse=a
set title
set laststatus=2
set splitbelow
set splitright

" ----------------------------------------------------------------- search ---
set ignorecase
set smartcase
set incsearch
set hlsearch

" ----------------------------------------------------------------- indent ---
" Two spaces globally: this repo is YAML, JSON and Dockerfile more than anything
" else, and those are the files an agent session opens.
set expandtab
set shiftwidth=2
set tabstop=2
set softtabstop=2
set smartindent

augroup coder_ft
  autocmd!
  " YAML's stock indentexpr de-indents a line the moment you type '#' or ':',
  " which makes writing a comment inside a block mapping actively hostile.
  autocmd FileType yaml setlocal indentkeys-=0# indentkeys-=<:>
  " Vim's json ftplugin sets conceallevel=2 and hides every quote character.
  " In a container whose job is editing config files that is a trap, not a
  " feature: what you see is not what jq will parse.
  autocmd FileType json,jsonc setlocal conceallevel=0
  " Four spaces where the language's own convention is four. This is a
  " PowerShell repo; ps1 at two spaces looks wrong to every reviewer.
  autocmd FileType ps1,powershell,sh,bash,c,cpp setlocal shiftwidth=4 tabstop=4 softtabstop=4
  autocmd FileType make setlocal noexpandtab
  autocmd FileType gitcommit setlocal spell textwidth=72
augroup END

" -------------------------------------------------------------- clipboard ---
" There is no X11 or Wayland clipboard tool in this image and there will not be
" one. Over SSH, Neovim falls back to OSC 52: the yank is emitted as an escape
" sequence and the CLIENT terminal is expected to honour it. That is the same
" division of labour as the bundled Nerd Font (AGENTS.md:75-78) - the container
" can only ask, the client decides. Windows Terminal, WezTerm, kitty, iTerm2 and
" recent tmux do; a stock PuTTY does not. Confirm with :checkhealth vim.provider
" and, if your terminal does not support it, remove this line in your own
" ~/.config/nvim/init.lua with `vim.opt.clipboard = ""`.
set clipboard=unnamedplus

" ------------------------------------------------------------- undo/state ---
" stdpath('state') is ~/.local/state/nvim, which is CONTAINER OVERLAY: private
" to this container, and lost on `coder clean`. That is the correct place for
" it, and the loss is documented in docs/tool-neovim.md's known limits.
"
" NOT ~/.local/share - that is the coder-secrets NAMED VOLUME, SHARED by every
" project container on this host, and it has a documented history of
" root-ownership poisoning (dep/docker/entrypoint.sh:76-95). Undo blobs from one
" project do not belong in another project's credential volume.
" NOT ~/.config either - that volume is for configuration, not for data.
let s:undodir = stdpath('state') . '/undo'
if !isdirectory(s:undodir)
  call mkdir(s:undodir, 'p', 0700)
endif
let &undodir = s:undodir
set undofile
set undolevels=1000
set noswapfile
set nobackup
set writebackup

" -------------------------------------------------------------- the guard ---
" A user's ~/.config/nvim/init.lua loads AFTER this file. Anything it `set`s
" wins, which is the intent. lazy.nvim is the exception: calling
" require('lazy').setup() a second time re-registers the whole plugin set
" against lazy's DEFAULT paths - ~/.local/share/nvim/lazy, which is the
" coder-secrets volume - and the two managers then fight over the same names.
"
" Test this from your own config:
"     if vim.g.coder_sysinit then return end
" or export CODER_NVIM_NO_PLUGINS=1 and this file installs nothing at all,
" leaving the entire plugin story to you.
let g:coder_sysinit = 1
let g:coder_nvim_root = '/opt/nvim'

" ------------------------------------------------------------ the plugins ---
" Populated by docs/tool-neovim.md Task 3. Until then fs_stat returns nil, the
" block is skipped, and this file is defaults-only - which is what makes Task 2
" deliverable without Task 3.
if empty($CODER_NVIM_NO_PLUGINS)
lua << EOF
local root = vim.g.coder_nvim_root
local lazypath = root .. '/lazy/lazy.nvim'

-- No bootstrap clone. Upstream's snippet git-clones lazy.nvim on first launch;
-- this image bakes it at build time instead, because a container is expected to
-- come up with no network and self-updates are off for everything else here
-- as a standing policy. If this stat fails the image was built
-- without Task 3 and the editor is defaults-only, which is a valid state.
if vim.uv.fs_stat(lazypath) then
  vim.opt.rtp:prepend(lazypath)

  require('lazy').setup({
    spec = {
      { 'folke/lazy.nvim' },
      {
        'nvim-treesitter/nvim-treesitter',
        -- PINNED TO master. Two reasons, and the second is the important one:
        --   1. master's API is :TSInstallSync and require('nvim-treesitter.configs'),
        --      which is what the build step below drives.
        --   2. master compiles parsers into the PLUGIN directory
        --      (/opt/nvim/lazy/nvim-treesitter/parser) - image state. The
        --      rewrite branch installs them under stdpath('data')/site/parser,
        --      which is the coder-secrets VOLUME. Getting this wrong puts
        --      compiled .so files in a credential volume shared by every
        --      project container.
        -- coder-verify asserts where the parsers actually landed rather than
        -- trusting this comment.
        branch = 'master',
        -- NOT ':TSUpdate'. The stock spec's build step fetches and compiles
        -- parsers, which at runtime means a network call on first launch.
        -- Parsers are compiled at BUILD time instead; see the Dockerfile.
        build = false,
        config = function()
          require('nvim-treesitter.configs').setup({
            -- Both false on purpose: no parser is fetched or compiled at
            -- runtime, ever. An unsupported filetype degrades to regex
            -- highlighting, which is the correct failure.
            auto_install = false,
            ensure_installed = {},
            highlight = { enable = true },
            indent = { enable = true },
          })
        end,
      },
      { 'neovim/nvim-lspconfig' },
    },

    -- The three paths that would otherwise land in ~/.local/share/nvim, which
    -- is the coder-secrets NAMED VOLUME: masked at mount, shared by every
    -- project container, and with a documented root-ownership poisoning
    -- history (dep/docker/entrypoint.sh:76-95).
    root     = root .. '/lazy',
    lockfile = root .. '/lazy-lock.json',
    -- state/ is the ONE thing under /opt/nvim that is written at runtime.
    -- The entrypoint hands the directory to the coder user at every boot;
    -- everything else here is read-only image state.
    state    = root .. '/state/lazy.json',

    -- Every remaining route back into stdpath('data') or the network, closed.
    rocks            = { enabled = false },   -- luarocks writes to stdpath('data')
    readme           = { enabled = false },   -- doc cache under stdpath('state')
    pkg              = { enabled = false },   -- package cache under stdpath('state')
    checker          = { enabled = false },   -- background update check = network
    change_detection = { enabled = false, notify = false },
    install          = { missing = false },   -- never auto-install at startup
    ui               = { border = 'rounded' },
  })

  -- ABSOLUTE paths under /opt/nodetools/bin, not bare names. That directory is
  -- on PATH in all three environment layers today, but an LSP client spawned
  -- from a session that lost PATH would simply never attach, and "the LSP does
  -- not come up" is the least diagnosable failure in this whole setup. The path
  -- is image state and cannot move without a Dockerfile change, so naming it
  -- costs nothing and removes a whole class of silent failure.
  local nodebin = '/opt/nodetools/bin'
  -- typescript-language-server resolves tsserver by walking up from the file
  -- being edited. A globally-installed typescript is NOT on that path, so
  -- without pointing it at tsserver via init_options (below) it attaches and
  -- then does nothing in any project that has no local typescript dependency -
  -- which is most of them here.
  local tslib = '/opt/nodetools/lib/node_modules/typescript/lib'

  -- vim.lsp.config/vim.lsp.enable are core Neovim (0.11+). nvim-lspconfig's job
  -- here is only to supply the per-server defaults - filetypes, root markers -
  -- out of its lsp/<name>.lua files, which vim.lsp.config merges with the
  -- overrides below. The guard is there because a Neovim older than 0.11 has
  -- neither function; confirm with
  --   nvim --headless -c 'lua print(vim.fn.has("nvim-0.11"))' -c 'qa!'
  if vim.lsp.config then
    vim.lsp.config('yamlls', {
      cmd = { nodebin .. '/yaml-language-server', '--stdio' },
      settings = {
        -- Off deliberately: keyOrdering makes the server complain about the key
        -- order of every docker-compose.yml and GitHub workflow in existence.
        yaml = { keyOrdering = false },
      },
    })
    vim.lsp.config('jsonls', {
      cmd = { nodebin .. '/vscode-json-language-server', '--stdio' },
    })
    vim.lsp.config('ts_ls', {
      cmd = { nodebin .. '/typescript-language-server', '--stdio' },
      -- NOT --tsserver-path. MEASURED: typescript-language-server 6.0.0 has no
      -- such flag - --help lists only -V, --stdio, --log-level and -h - and
      -- passing it exits before the server reads stdin at all, with
      -- "error: unknown option '--tsserver-path'". The supported route in 6.x is
      -- initializationOptions.tsserver.path, which is init_options here.
      --
      -- It is still needed, for the reason the flag was: the server resolves
      -- tsserver by walking up from the file being edited, a globally installed
      -- typescript is not on that path, and without this it attaches and then
      -- does nothing in any project with no local typescript dependency - which
      -- is most of them here.
      init_options = { tsserver = { path = tslib } },
    })
    vim.lsp.enable({ 'yamlls', 'jsonls', 'ts_ls' })
  end
end
EOF
endif
