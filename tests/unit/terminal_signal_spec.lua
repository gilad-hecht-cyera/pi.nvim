local config = require('pi.config')
local terminal_signal = require('pi.terminal_signal')
local tab_runtimes = require('pi.tab_runtimes')

local function decode(data)
  local value = data:match('^\27%]1337;SetUserVar=pi_state=(.*)\7$')
  assert.is_not_nil(value, 'not a SetUserVar sequence: ' .. vim.inspect(data))
  if value == '' then
    return nil
  end
  return vim.json.decode(vim.base64.decode(value))
end

describe('terminal_signal', function()
  local sent
  local original

  local function last()
    return decode(sent[#sent])
  end

  before_each(function()
    terminal_signal._reset()
    sent = {}
    terminal_signal._set_sender(function(data)
      table.insert(sent, data)
    end)
    original = config.ui.terminal_signal
    config.ui.terminal_signal = true
  end)

  after_each(function()
    config.ui.terminal_signal = original
    terminal_signal._reset()
  end)

  it('reports working on agent_start and idle on agent_settled', function()
    terminal_signal.handle_event(1, { type = 'agent_start' })
    assert.equal('working', last().state)

    terminal_signal.handle_event(1, { type = 'agent_settled' })
    assert.equal('idle', last().state)
    assert.equal(2, #sent)
  end)

  it('ignores unrelated events and does not resend an unchanged state', function()
    terminal_signal.handle_event(1, { type = 'agent_start' })
    terminal_signal.handle_event(1, { type = 'message_update' })
    terminal_signal.handle_event(1, { type = 'agent_start' })
    assert.equal(1, #sent)
  end)

  it('raises attention with the notify_user message and keeps it past agent_settled', function()
    terminal_signal.handle_event(1, { type = 'agent_start' })
    terminal_signal.handle_event(1, {
      type = 'tool_execution_start',
      toolName = 'notify_user',
      args = { message = 'need a decision' },
    })
    assert.same('attention', last().state)
    assert.equal('need a decision', last().message)

    terminal_signal.handle_event(1, { type = 'tool_execution_end', toolName = 'notify_user' })
    terminal_signal.handle_event(1, { type = 'agent_settled' })
    assert.equal('attention', last().state)

    terminal_signal.handle_event(1, { type = 'agent_start' })
    assert.equal('working', last().state)
  end)

  it('resends attention for a repeated identical notify_user call', function()
    local call = { type = 'tool_execution_start', toolName = 'notify_user', args = { message = 'ping' } }
    terminal_signal.handle_event(1, call)
    local first = last().seq
    terminal_signal.handle_event(1, call)
    assert.is_true(last().seq > first)
  end)

  it('ignores other tools', function()
    terminal_signal.handle_event(1, { type = 'tool_execution_start', toolName = 'bash', args = {} })
    assert.equal(0, #sent)
  end)

  it('raises attention for dialogs and drops it once the agent makes progress', function()
    terminal_signal.handle_event(1, { type = 'agent_start' })
    terminal_signal.handle_event(1, { type = 'extension_ui_request', method = 'confirm', title = 'Run rm?' })
    assert.equal('attention', last().state)
    assert.equal('Run rm?', last().message)

    terminal_signal.handle_event(1, { type = 'tool_execution_start', toolName = 'bash' })
    assert.equal('working', last().state)
  end)

  it('drops dialog attention to idle when the run settles', function()
    terminal_signal.handle_event(1, { type = 'extension_ui_request', method = 'select', title = 'Pick' })
    terminal_signal.handle_event(1, { type = 'agent_settled' })
    assert.equal('idle', last().state)
  end)

  it('does not treat fire-and-forget UI requests as attention', function()
    terminal_signal.handle_event(1, { type = 'extension_ui_request', method = 'notify', message = 'hi' })
    terminal_signal.handle_event(1, { type = 'extension_ui_request', method = 'setStatus' })
    assert.equal(0, #sent)
  end)

  it('reports the most urgent state across tabs', function()
    terminal_signal.handle_event(1, { type = 'agent_start' })
    terminal_signal.handle_event(2, { type = 'agent_settled' })
    assert.equal('idle', last().state)

    terminal_signal.handle_event(1, { type = 'extension_ui_request', method = 'input', title = 'Name?' })
    assert.equal('attention', last().state)

    terminal_signal.handle_event(1, { type = 'tool_execution_end' })
    assert.equal('idle', last().state)
  end)

  it('unsets the var when the last tab exits or on clear', function()
    terminal_signal.handle_event(1, { type = 'agent_settled' })
    terminal_signal.handle_event(1, { type = 'process_exit' })
    assert.is_nil(last())

    terminal_signal.handle_event(2, { type = 'agent_start' })
    terminal_signal.clear()
    assert.is_nil(last())
  end)

  it('sends nothing when disabled', function()
    config.ui.terminal_signal = false
    terminal_signal.handle_event(1, { type = 'agent_start' })
    terminal_signal.handle_event(1, { type = 'agent_settled' })
    assert.equal(0, #sent)
  end)

  describe('with tab runtimes', function()
    before_each(function()
      tab_runtimes._reset()
    end)

    after_each(function()
      tab_runtimes._reset()
    end)

    it('follows runtime process events and forgets closed tabs', function()
      local first = tab_runtimes.create()
      local second = tab_runtimes.create()
      first.process.stop = function() end
      second.process.stop = function() end

      first.process:_emit({ type = 'agent_settled' })
      second.process:_emit({ type = 'extension_ui_request', method = 'confirm', title = 'Ok?' })
      assert.equal('attention', last().state)

      tab_runtimes.close(second.id)
      assert.equal('idle', last().state)

      second.process:_emit({ type = 'agent_start' })
      assert.equal('idle', last().state)
    end)
  end)
end)
