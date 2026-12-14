if vim.g.loaded_suda then
  return
end
vim.g.loaded_suda = true

local group = vim.api.nvim_create_augroup('suda_plugin', { clear = true })
for _, event in ipairs({ 'BufReadCmd', 'FileReadCmd', 'BufWriteCmd', 'FileWriteCmd' }) do
  vim.api.nvim_create_autocmd(event, {
    group = group,
    pattern = 'suda://*',
    callback = function(ev)
      require('suda')[event](ev)
    end,
  })
end

local function target(args)
  return 'suda://' .. (args ~= '' and args or vim.fn.expand('%:p'))
end

vim.api.nvim_create_user_command('SudaRead', function(o)
  vim.cmd('edit ' .. vim.fn.fnameescape(target(o.args)))
end, { nargs = '?', complete = 'file', desc = 'Read a file with sudo' })

vim.api.nvim_create_user_command('SudaWrite', function(o)
  vim.cmd('write ' .. vim.fn.fnameescape(target(o.args)))
end, { nargs = '?', complete = 'file', desc = 'Write a file with sudo' })
