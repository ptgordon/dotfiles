-- Live LaTeX preview.
--
--  * While typing: the unsaved buffer is compiled in a cache directory and the
--    preview PDF is swapped in when it succeeds. The .tex file is not saved, and
--    a half-typed command just leaves the last good preview on screen.
--  * On :w the real PDF next to the .tex file is updated as well:
--      - with MATLAB and a latexmk Makefile, by running `make`
--      - otherwise by copying the compiled PDF, unless generated figures/output
--        are missing (that would replace them with placeholder boxes)
--
--  <leader>lv  open the live preview in Okular
--  <leader>ll  toggle live updates (saving still builds)
--  <leader>le  open the log of the last preview build

local DEBOUNCE_MS = 400
local ns = vim.api.nvim_create_namespace 'latex-live'
local group = vim.api.nvim_create_augroup('latex-live', { clear = true })
local live = true
local states = {} ---@type table<integer, table>

local function notify(msg, level) vim.notify('LaTeX: ' .. msg, level or vim.log.levels.INFO) end

local function read(path)
  local f = io.open(path, 'rb')
  if not f then return nil end
  local text = f:read '*a'
  f:close()
  return text
end

-- Copy, then rename, so a viewer never sees a half-written PDF.
local function replace_file(src, dst)
  local tmp = dst .. '.tmp'
  local ok, err = vim.uv.fs_copyfile(src, tmp)
  if ok then
    ok, err = vim.uv.fs_rename(tmp, dst)
  end
  if not ok then notify(('could not write %s: %s'):format(dst, err), vim.log.levels.ERROR) end
  return ok
end

-- Generated files the document uses that do not exist on this machine.
local function missing_assets(st, text)
  local missing = {}
  for line in text:gmatch '[^\n]+' do
    line = line:gsub('\\%%', ''):gsub('%%.*', '')
    for path in line:gmatch '{([^{}]+)}' do
      if (path:match '^figures/' or path:match '^output/') and path:match '%.%w+$' and not vim.uv.fs_stat(st.dir .. '/' .. path) then
        table.insert(missing, path)
      end
    end
  end
  return missing
end

-- Show the first errors from the log on their lines in the buffer.
local function show_errors(st)
  if not vim.api.nvim_buf_is_valid(st.buf) then return end
  local items, last = {}, vim.api.nvim_buf_line_count(st.buf)
  for line in (read(st.log) or ''):gmatch '[^\n]+' do
    local lnum, msg = line:match '%.tex:(%d+): (.+)'
    if lnum then
      table.insert(items, { lnum = math.max(0, math.min(tonumber(lnum), last) - 1), col = 0, message = msg, severity = vim.diagnostic.severity.ERROR, source = 'latex' })
    end
  end
  vim.diagnostic.set(ns, st.buf, items)
  return #items
end

local function run_make(st)
  if st.making then
    st.make_again = true
    return
  end
  local pid = tonumber(read(st.dir .. '/.watch.pid') or '')
  if pid and vim.uv.kill(pid, 0) == 0 then return end -- `make watch` has it covered
  st.making = true
  -- Without .DELETE_ON_ERROR a failed MATLAB run leaves its error text behind as "output".
  vim.system({ 'make', '--eval=.DELETE_ON_ERROR:', st.name .. '.pdf' }, { cwd = st.dir, text = true }, vim.schedule_wrap(function(res)
    st.making = false
    if st.make_again then
      st.make_again = false
      run_make(st)
    elseif res.code ~= 0 then
      notify('make failed:\n' .. vim.trim((res.stdout or '') .. (res.stderr or '')):sub(-600), vim.log.levels.ERROR)
    end
  end))
end

local function uses_make(st)
  return vim.fn.executable 'matlab' == 1 and (read(st.dir .. '/Makefile') or ''):find('latexmk', 1, true) ~= nil
end

local function publish(st, text)
  local missing = missing_assets(st, text)
  if #missing == 0 then
    st.warned = false
    replace_file(st.built, st.dir .. '/' .. st.name .. '.pdf')
  elseif not st.warned then
    st.warned = true
    notify(('%s.pdf left unchanged: %d generated file(s) missing, e.g. %s. The live preview is still updated.'):format(st.name, #missing, missing[1]), vim.log.levels.WARN)
  end
end

local function build(st)
  if st.running then return end
  -- A save goes first: it must publish exactly what was saved.
  local text, saving = st.save_text, st.save_text ~= nil
  if saving then
    st.save_text = nil
  else
    text, st.live_text = st.live_text, nil
  end
  if not text then return end

  if vim.fn.executable 'latexmk' == 0 then
    if not st.no_latexmk then notify('latexmk is not installed', vim.log.levels.ERROR) end
    st.no_latexmk = true
    return
  end

  vim.fn.mkdir(st.cache, 'p')
  local src = st.cache .. '/' .. st.name .. '.tex'
  local f = assert(io.open(src, 'wb'))
  f:write(text)
  f:close()

  st.running = true
  -- Runs in the document's directory so relative paths to figures etc. work.
  vim.system(
    { 'latexmk', '-pdf', '-g', '-silent', '-interaction=nonstopmode', '-halt-on-error', '-file-line-error', '-outdir=' .. st.cache, src },
    { cwd = st.dir, text = true },
    vim.schedule_wrap(function(res)
      st.running = false
      if res.code == 0 then
        if vim.api.nvim_buf_is_valid(st.buf) then vim.diagnostic.reset(ns, st.buf) end
        replace_file(st.built, st.preview)
        if saving and not uses_make(st) then publish(st, text) end
      elseif show_errors(st) == 0 and saving then
        notify('build failed, see <leader>le', vim.log.levels.ERROR)
      end
      if st.open_when_ready and vim.uv.fs_stat(st.preview) then
        st.open_when_ready = false
        st.open()
      end
      build(st)
    end)
  )
end

local function buffer_text(buf) return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), '\n') .. '\n' end

local function attach(buf)
  local path = vim.api.nvim_buf_get_name(buf)
  if states[buf] or path == '' or vim.bo[buf].buftype ~= '' then return end
  path = vim.uv.fs_realpath(path) or path
  local name = vim.fn.fnamemodify(path, ':t:r')
  local cache = vim.fn.stdpath 'cache' .. '/latex-live/' .. vim.fn.sha256(path):sub(1, 16)
  local st = {
    buf = buf,
    dir = vim.fs.dirname(path),
    name = name,
    cache = cache,
    built = cache .. '/' .. name .. '.pdf',
    preview = cache .. '/' .. name .. '-live.pdf',
    log = cache .. '/' .. name .. '.log',
    timer = assert(vim.uv.new_timer()),
  }
  states[buf] = st

  -- Only complete documents can be compiled, not \input fragments.
  local function is_document() return buffer_text(buf):find '\\documentclass' ~= nil end

  local function request_live()
    if not vim.api.nvim_buf_is_valid(buf) or not is_document() then return end
    st.live_text = buffer_text(buf)
    build(st)
  end

  function st.open()
    vim.system({ 'okular', '--unique', st.preview }, { detach = true, stdout = false, stderr = false })
  end

  vim.api.nvim_create_autocmd({ 'TextChanged', 'TextChangedI', 'TextChangedP' }, {
    group = group,
    buffer = buf,
    callback = function()
      if live then st.timer:start(DEBOUNCE_MS, 0, vim.schedule_wrap(request_live)) end
    end,
  })
  vim.api.nvim_create_autocmd('BufWritePost', {
    group = group,
    buffer = buf,
    callback = function()
      if not is_document() then return end
      st.timer:stop()
      st.live_text, st.save_text = nil, buffer_text(buf)
      build(st)
      if uses_make(st) then run_make(st) end
    end,
  })
  vim.api.nvim_create_autocmd('BufWipeout', {
    group = group,
    buffer = buf,
    callback = function()
      st.timer:stop()
      st.timer:close()
      states[buf] = nil
    end,
  })

  local function map(lhs, rhs, desc) vim.keymap.set('n', lhs, rhs, { buffer = buf, desc = desc }) end
  map('<leader>lv', function()
    if vim.fn.executable 'okular' == 0 then return notify('okular is not installed', vim.log.levels.ERROR) end
    st.open_when_ready = true
    request_live()
  end, '[L]aTeX: [V]iew live preview')
  map('<leader>ll', function()
    live = not live
    notify('live updates ' .. (live and 'on' or 'off'))
    if live then request_live() end
  end, '[L]aTeX: toggle [L]ive updates')
  map('<leader>le', function() vim.cmd.split(vim.fn.fnameescape(st.log)) end, '[L]aTeX: show [E]rror log')
end

vim.api.nvim_create_autocmd('FileType', {
  group = group,
  pattern = { 'tex', 'plaintex' },
  callback = function(ev) attach(ev.buf) end,
})
