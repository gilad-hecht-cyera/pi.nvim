local M = {}

local USER_VAR = 'pi_state'
local DIALOG_METHODS = { select = true, confirm = true, input = true, editor = true }
local PROGRESS_EVENTS = {
  turn_start = true,
  message_start = true,
  message_update = true,
  tool_execution_start = true,
  tool_execution_end = true,
}
local PRIORITY = { working = 1, idle = 2, attention = 3 }

---@class PiTerminalSignalState
---@field state 'working'|'idle'|'attention'
---@field message? string
---@field dialog? boolean

---@type table<integer, PiTerminalSignalState>
local states = {}
---@type table<integer, fun()>
local watchers = {}
local seq = 0
local generation = 0
local last_key = nil
local leave_registered = false

local function default_send(data)
  if vim.api.nvim_ui_send then
    pcall(vim.api.nvim_ui_send, data)
  end
end

local send = default_send

local function enabled()
  return require('pi.config').ui.terminal_signal ~= false
end

local function encode(payload)
  local value = payload and vim.base64.encode(vim.json.encode(payload)) or ''
  return string.format('\27]1337;SetUserVar=%s=%s\7', USER_VAR, value)
end

local function outranks(id, entry, best)
  local rank, best_rank = PRIORITY[entry.state], PRIORITY[best.entry.state]
  return rank > best_rank or (rank == best_rank and id < best.id)
end

local function aggregate()
  local best = nil
  for id, entry in pairs(states) do
    if not best or outranks(id, entry, best) then
      best = { id = id, entry = entry }
    end
  end
  return best and best.entry
end

local function publish()
  if not enabled() then
    return
  end
  local entry = aggregate()
  local key = entry and table.concat({ entry.state, entry.message or '', tostring(entry.generation or 0) }, '\0') or ''
  if key == last_key then
    return
  end
  last_key = key
  if not entry then
    send(encode(nil))
    return
  end
  seq = seq + 1
  send(encode({ state = entry.state, message = entry.message, seq = seq }))
end

local function set(id, state, opts)
  opts = opts or {}
  local entry = { state = state, message = opts.message, dialog = opts.dialog }
  if state == 'attention' then
    generation = generation + 1
    entry.generation = generation
  end
  states[id] = entry
end

---@param id integer
---@param event table
function M.handle_event(id, event)
  local current = states[id]
  local type_ = event.type
  if type_ == 'process_exit' then
    states[id] = nil
  elseif type_ == 'agent_start' then
    set(id, 'working')
  elseif type_ == 'agent_settled' then
    if not (current and current.state == 'attention' and not current.dialog) then
      set(id, 'idle')
    end
  elseif type_ == 'tool_execution_start' and event.toolName == 'notify_user' then
    local args = event.args or {}
    set(id, 'attention', { message = args.message })
  elseif type_ == 'extension_ui_request' and DIALOG_METHODS[event.method] then
    set(id, 'attention', { message = event.title or event.message, dialog = true })
  elseif PROGRESS_EVENTS[type_] and current and current.state == 'attention' and current.dialog then
    set(id, 'working')
  else
    return
  end
  publish()
end

local function register_leave()
  if leave_registered then
    return
  end
  leave_registered = true
  vim.api.nvim_create_autocmd('VimLeavePre', {
    group = vim.api.nvim_create_augroup('PiTerminalSignal', { clear = true }),
    callback = function()
      M.clear()
    end,
  })
end

---@param id integer
---@param process table
function M.track(id, process)
  if watchers[id] then
    return
  end
  register_leave()
  watchers[id] = process:on_event(function(event)
    M.handle_event(id, event)
  end)
end

---@param id integer
function M.untrack(id)
  if watchers[id] then
    watchers[id]()
    watchers[id] = nil
  end
  if states[id] then
    states[id] = nil
    publish()
  end
end

---Unset the user var, e.g. before Neovim exits so the pane does not stay flagged.
function M.clear()
  states = {}
  publish()
end

---@param fn fun(data: string)|nil
function M._set_sender(fn)
  send = fn or default_send
end

function M._reset()
  for id in pairs(watchers) do
    watchers[id]()
  end
  watchers = {}
  states = {}
  seq = 0
  generation = 0
  last_key = nil
  send = default_send
end

return M
