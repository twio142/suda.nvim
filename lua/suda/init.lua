local M = {}

---@class suda.Config
---@field prompt string Prompt shown when asking for the password.
---@field executable string Privilege escalation command. Only "sudo" gets sudo-specific flags.
---@field noninteractive boolean Never ask for a password (e.g. NOPASSWD or an askpass helper).
---@field smart_edit boolean Reopen unreadable/unwritable files as suda:// buffers automatically.
M.config = {
  prompt = 'Password: ',
  executable = 'sudo',
  noninteractive = false,
  smart_edit = false,
}

local function is_sudo()
  return M.config.executable == 'sudo'
end

-- {opts} are sudo-specific flags (dropped for other executables), {cmd} is the argv to run.
local function build(opts, cmd)
  local argv = { M.config.executable }
  if is_sudo() then
    vim.list_extend(argv, opts)
    argv[#argv + 1] = '--'
  end
  return vim.list_extend(argv, cmd)
end

local function spawn(argv, stdin)
  if vim.o.verbose > 0 then
    vim.api.nvim_echo({ { '[suda] ' .. table.concat(argv, ' ') } }, true, {})
  end
  return vim.system(argv, { stdin = stdin or false, text = false }):wait()
end

local pam_tid_configured
-- True when sudo's PAM stack on macOS includes pam_tid.so (Touch ID).
local function touch_id_available()
  if not (is_sudo() and vim.fn.has('mac') == 1) then
    return false
  end
  if pam_tid_configured == nil then
    pam_tid_configured = false
    for _, file in ipairs({ '/etc/pam.d/sudo_local', '/etc/pam.d/sudo' }) do
      local ok, lines = pcall(vim.fn.readfile, file)
      for _, line in ipairs(ok and lines or {}) do
        if line:match('^%s*auth%s+%S+%s+pam_tid%.so') then
          pam_tid_configured = true
        end
      end
    end
  end
  return pam_tid_configured
end

local function ask_password()
  vim.fn.inputsave()
  vim.cmd.redraw()
  local ok, password = pcall(vim.fn.inputsecret, M.config.prompt)
  vim.fn.inputrestore()
  if not ok then
    error('cancelled', 0)
  end
  return password
end

--- Run {cmd} with elevated privileges, asking for a password if needed.
--- The password only ever lives in a local and is sent on the child's stdin.
---@param cmd string[]
---@return vim.SystemCompleted
function M.run(cmd)
  if M.config.noninteractive then
    return spawn(build({}, cmd))
  end
  if is_sudo() then
    -- A still-valid sudo timestamp (timestamp_type=global) means no password is needed.
    if spawn(build({ '-n' }, { 'true' })).code == 0 then
      return spawn(build({ '-n' }, cmd))
    end
    if touch_id_available() then
      -- pam_tid shows the Touch ID dialog itself. With -S and empty stdin, a cancelled
      -- dialog falls through to a password read that hits EOF instead of the terminal.
      vim.cmd.redraw()
      vim.api.nvim_echo({ { '[suda] Waiting for Touch ID...' } }, false, {})
      local result = spawn(build({ '-S', '-p', '' }, cmd), '')
      -- A "sudo:" line means authentication failed; anything else came from {cmd}.
      -- sudo -S may print a newline before its message, so look at every line.
      if result.code == 0 or not ('\n' .. (result.stderr or '')):find('\nsudo: ') then
        return result
      end
    end
  else
    local result = spawn(build({}, cmd))
    if result.code == 0 then
      return result
    end
  end
  -- Nothing else is written to stdin, so on a wrong password sudo -S hits EOF and stops.
  return spawn(build({ '-S', '-p', '' }, cmd), ask_password() .. '\n')
end

local function check(result)
  if result.code ~= 0 then
    local msg = vim.trim(result.stderr ~= '' and result.stderr or result.stdout or '')
    error(msg ~= '' and msg or ('exited with code ' .. result.code), 0)
  end
  return result
end

local function strip_prefix(name)
  while name:sub(1, 7) == 'suda://' do
    name = name:sub(8)
  end
  return name
end

local function resolve(expr)
  return vim.fn.fnamemodify(strip_prefix(vim.fn.expand(expr)), ':p')
end

local function exec(cmd)
  return vim.api.nvim_exec2(cmd, { output = true }).output
end

-- Make Vim's ":read"/":write" message name the real file instead of the tempfile.
local function fix_message(msg, tempfile, path)
  local shown = vim.fn.fnamemodify(path, ':~')
  msg = msg:gsub(vim.pesc(tempfile), function()
    return shown
  end)
  return (msg:gsub('^\r?\n', ''))
end

local function with_tempfile(fn)
  local tempfile = vim.fn.tempname()
  local ok, result = pcall(fn, tempfile)
  os.remove(tempfile)
  if not ok then
    error(result, 0)
  end
  return result
end

---@param expr string Filename expression, e.g. "<afile>"
---@param opts? { range?: string, cmdarg?: string }
---@return string message
function M.read(expr, opts)
  local path = resolve(expr)
  opts = vim.tbl_extend('force', { range = '', cmdarg = vim.v.cmdarg }, opts or {})
  local function read(file)
    return exec(('%sread %s %s'):format(opts.range, opts.cmdarg, vim.fn.fnameescape(file)))
  end

  if vim.fn.filereadable(path) == 1 then
    return (read(path):gsub('^\r?\n', ''))
  end
  return with_tempfile(function(tempfile)
    local result = check(M.run({ 'cat', path }))
    local f = assert(io.open(tempfile, 'wb'))
    f:write(result.stdout)
    f:close()
    return fix_message(read(tempfile), tempfile, path)
  end)
end

---@param expr string Filename expression, e.g. "<afile>"
---@param opts? { range?: string, cmdarg?: string, cmdbang?: integer }
---@return string message
function M.write(expr, opts)
  local path = resolve(expr)
  opts = vim.tbl_extend('force', { range = '', cmdarg = vim.v.cmdarg, cmdbang = vim.v.cmdbang }, opts or {})
  return with_tempfile(function(tempfile)
    local path_exists = vim.fn.getftype(path) ~= ''
    local msg = exec(('%swrite%s %s %s'):format(
      opts.range,
      opts.cmdbang == 1 and '!' or '',
      opts.cmdarg,
      vim.fn.fnameescape(tempfile)
    ))
    -- dd truncates in place, so the target keeps its owner and mode.
    -- bs=1048576 because bs=1M (GNU) and bs=1m (BSD) are not portable.
    check(M.run({ 'dd', 'if=' .. tempfile, 'of=' .. path, 'bs=1048576' }))
    msg = fix_message(msg, tempfile, path)
    if path_exists then
      msg = msg:gsub('%[New%] ', '')
    end
    return msg
  end)
end

local function echo(msg)
  vim.cmd.redraw()
  vim.api.nvim_echo({ { msg } }, false, {})
end

local function echo_error(err)
  vim.cmd.redraw()
  for _, line in ipairs(vim.split(tostring(err), '\n', { trimempty = true })) do
    vim.api.nvim_echo({ { '[suda] ' .. line, 'ErrorMsg' } }, true, {})
  end
end

local function fire(event, name)
  vim.api.nvim_exec_autocmds(event, { pattern = name, modeline = false })
end

function M.BufReadCmd(ev)
  fire('BufReadPre', ev.match)
  local undolevels = vim.o.undolevels
  vim.o.undolevels = -1
  local ok, err = pcall(function()
    vim.bo[ev.buf].swapfile = false
    vim.bo[ev.buf].undofile = false
    local msg = M.read('<afile>', { range = '1' })
    vim.cmd('silent lockmarks 0delete _')
    vim.bo[ev.buf].buftype = 'acwrite'
    vim.bo[ev.buf].modified = false
    vim.cmd('filetype detect')
    echo(msg)
  end)
  if not ok then
    echo_error(err)
  end
  vim.o.undolevels = undolevels
  fire('BufReadPost', ev.match)
end

function M.FileReadCmd(ev)
  fire('FileReadPre', ev.match)
  -- The '[ mark is 1 even for ":0read", so look at the last command to detect a 0 range.
  local range = vim.regex([[^0r\%[ead]\>]]):match_str(vim.fn.histget('cmd', -1)) and '0' or "'["
  local ok, err = pcall(function()
    echo(M.read('<afile>', { range = range }))
  end)
  if not ok then
    echo_error(err)
  end
  fire('FileReadPost', ev.match)
end

function M.BufWriteCmd(ev)
  fire('BufWritePre', ev.match)
  local ok, err = pcall(function()
    local msg = M.write('<afile>', { range = "'[,']" })
    local current = vim.fn.expand('%:p')
    local target = vim.fn.expand('<afile>')
    if current == target or target:gsub('^suda://', '') == current then
      vim.bo[ev.buf].modified = false
    end
    echo(msg)
  end)
  if not ok then
    echo_error(err)
  end
  fire('BufWritePost', ev.match)
end

function M.FileWriteCmd(ev)
  fire('FileWritePre', ev.match)
  local ok, err = pcall(function()
    echo(M.write('<afile>', { range = "'[,']" }))
  end)
  if not ok then
    echo_error(err)
  end
  fire('FileWritePost', ev.match)
end

-- Smart edit: swap a buffer for its suda:// twin when the file can't be read or written.
function M.BufEnter(ev)
  if vim.b[ev.buf].suda_smart_edit_checked then
    return
  end
  vim.b[ev.buf].suda_smart_edit_checked = true
  local name = ev.file
  if vim.bo[ev.buf].buftype ~= '' or name == '' or name:match('^%l+:/') or vim.fn.isdirectory(name) == 1 then
    return
  end
  if vim.fn.filereadable(name) == 1 and vim.fn.filewritable(name) == 1 then
    return
  end
  if vim.fn.getftype(name) == '' then
    -- New file: fine without sudo if the nearest existing ancestor directory is writable.
    local parent = vim.fn.fnamemodify(name, ':p')
    while parent ~= vim.fn.fnamemodify(parent, ':h') do
      parent = vim.fn.fnamemodify(parent, ':h')
      if vim.fn.filewritable(parent) == 2 then
        return
      elseif vim.fn.isdirectory(parent) == 1 then
        break
      end
    end
  end
  vim.cmd('keepalt keepjumps edit ' .. vim.fn.fnameescape('suda://' .. vim.fn.fnamemodify(name, ':p')))
  vim.cmd(('silent! %dbwipeout'):format(ev.buf))
end

---@param opts? suda.Config|{}
function M.setup(opts)
  M.config = vim.tbl_extend('force', M.config, opts or {})
  local group = vim.api.nvim_create_augroup('suda_smart_edit', { clear = true })
  if M.config.smart_edit then
    vim.api.nvim_create_autocmd('BufEnter', {
      group = group,
      nested = true,
      callback = M.BufEnter,
    })
  end
end

return M
