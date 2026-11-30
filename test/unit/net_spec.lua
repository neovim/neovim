local t = require('test.testutil')
local eq = t.eq

t.describe('vim.net.request', function()
  local original_system = vim.system
  local stdout, exit, close_callback

  t.before_each(function()
    close_callback = nil
    vim.system = function(_, opts, on_exit)
      stdout, exit = opts.stdout, on_exit
      return {
        close = function(_, on_close)
          close_callback = on_close
        end,
        is_closing = function()
          return false
        end,
      }
    end
  end)

  t.after_each(function()
    vim.system = original_system
  end)

  -- curl separates header fields with newlines and writes another before the closing brace.
  local headers = '{"content-length":["4"],\n"set-cookie":["a=1","b=2"]\n}'
  local function metadata(status, size, header_output)
    return ('\nvim.net response: %s\n%d %d\n'):format(header_output or headers, status, size)
  end

  t.it('completes a streamed response with multiline curl metadata', function()
    local chunks, result = {}, nil
    vim.net.request('https://example.test/', {
      verbose = true,
      on_data = function(chunk)
        eq(nil, result)
        chunks[#chunks + 1] = chunk
      end,
    }, function(err, res)
      result = { err = err, response = res }
    end)

    stdout(nil, 'a\0')
    assert(vim.wait(1000, function()
      return #chunks == 1
    end))
    eq({ 'a\0' }, chunks)
    stdout(nil, 'bc')
    stdout(nil, nil)
    exit({ code = 0, signal = 0, stderr = '* Connected\n' .. metadata(200, 4) })
    assert(vim.wait(1000, function()
      return result ~= nil
    end))
    eq({ 'a\0', 'bc' }, chunks)
    eq({
      response = {
        status = 200,
        body = '',
        headers = { ['content-length'] = '4', ['set-cookie'] = { 'a=1', 'b=2' } },
      },
    }, result)
  end)

  t.it('returns the HTTP status and headers on a streamed HTTP error', function()
    local result
    vim.net.request('https://example.test/', {
      on_data = function()
        error('unexpected body data')
      end,
    }, function(err, res)
      result = { err = err, response = res }
    end)

    local stderr = 'curl: (22) The requested URL returned error: 404\n' .. metadata(404, 0)
    exit({ code = 22, signal = 0, stderr = (stderr:gsub('\n', '\r\n')) })
    assert(vim.wait(1000, function()
      return result ~= nil
    end))
    eq({
      err = 'Request failed with status 404',
      response = {
        status = 404,
        body = '',
        headers = { ['content-length'] = '4', ['set-cookie'] = { 'a=1', 'b=2' } },
      },
    }, result)
  end)

  for _, case in ipairs({
    { status = 200, code = 0, chunk = 'body' },
    {
      status = 404,
      code = 22,
      stderr = 'curl: (22) The requested URL returned error: 404\n',
      err = 'Request failed with status 404',
    },
  }) do
    t.it(('returns a streamed HTTP %d response without header JSON'):format(case.status), function()
      local chunks, result = {}, nil
      vim.net.request('https://example.test/', {
        on_data = function(chunk)
          chunks[#chunks + 1] = chunk
        end,
      }, function(err, res)
        result = { err = err, response = res }
      end)

      if case.chunk then
        stdout(nil, case.chunk)
      end
      stdout(nil, nil)
      local warning = "curl: unknown --write-out variable: 'header_json'\n"
      local stderr = (case.stderr or '') .. metadata(case.status, #(case.chunk or ''), warning)
      exit({ code = case.code, signal = 0, stderr = stderr })
      assert(vim.wait(1000, function()
        return result ~= nil
      end))
      eq({ case.chunk }, chunks)
      eq({
        err = case.err,
        response = { status = case.status, body = '', headers = {} },
      }, result)
    end)
  end

  t.it('drops queued body data when closed through the transport', function()
    local chunks, result = {}, nil
    local request
    local closed = false
    request = vim.net.request('https://example.test/', {
      on_data = function(chunk)
        chunks[#chunks + 1] = chunk
        request:close(function()
          closed = true
        end)
      end,
    }, function(err, res)
      result = { err = err, response = res }
    end)

    stdout(nil, 'ab')
    stdout(nil, 'cd')
    assert(vim.wait(1000, function()
      return request:is_closing()
    end))
    eq(false, closed)
    close_callback()
    exit({ code = 0, signal = 15 })
    assert(vim.wait(1000, function()
      return result ~= nil
    end))
    eq({ 'ab' }, chunks)
    eq(true, closed)
    eq({ err = 'Request closed' }, result)
  end)
end)
