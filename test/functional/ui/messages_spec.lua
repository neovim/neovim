local t = require('test.testutil')
local n = require('test.functional.testnvim')()
local Screen = require('test.functional.ui.screen')

local describe, it, before_each, after_each, pending, finally =
  t.describe, t.it, t.before_each, t.after_each, t.pending, t.finally
local clear, feed = n.clear, n.feed
local eval = n.eval
local eq = t.eq
local neq = t.neq
local command = n.command
local set_method_error = n.set_method_error
local api = n.api
local async_meths = n.async_meths
local nvim_prog = n.nvim_prog
local testprg = n.testprg
local exec = n.exec
local exec_capture = n.exec_capture
local exec_lua = n.exec_lua
local poke_eventloop = n.poke_eventloop
local assert_alive = n.assert_alive
local retry = t.retry
local is_os = t.is_os
local fn = n.fn
local skip = t.skip

describe('ui/ext_messages', function()
  local screen
  local fname = 'Xtest_functional_ui_messages_spec'

  before_each(function()
    clear()
    screen = Screen.new(25, 5, { rgb = true, ext_messages = true, ext_popupmenu = true })
    screen:add_extra_attr_ids {
      [100] = { undercurl = true, special = Screen.colors.Red },
      [101] = { foreground = Screen.colors.Magenta1, bold = true },
    }
  end)
  after_each(function()
    os.remove(fname)
  end)

  it('msg_show kinds', function()
    feed('iline 1\nline 2<esc>')

    -- confirm is now cmdline prompt
    feed(':echo confirm("test")<cr>')
    screen:expect({
      grid = [[
        line 1                   |
        line ^2                   |
        {1:~                        }|*3
      ]],
      cmdline = { { content = { { '' } }, hl = 'MoreMsg', pos = 0, prompt = '[O]k: ' } },
      messages = { { content = { { 'test', 6, 'MoreMsg' } }, kind = 'confirm' } },
    })
    feed('<cr>')
    screen:expect({
      grid = [[
        line 1                   |
        line ^2                   |
        {1:~                        }|*3
      ]],
      messages = { { content = { { '1' } }, kind = 'echo' } },
    })

    -- :substitute confirm is now cmdline prompt
    feed(':%s/i/X/gc<cr>')
    screen:expect({
      grid = [[
        l{2:i}ne 1                   |
        l{10:i}ne ^2                   |
        {1:~                        }|*3
      ]],
      cmdline = {
        {
          content = { { '' } },
          hl = 'Question',
          pos = 0,
          prompt = 'replace with X? (y)es/(n)o/(a)ll/(q)uit/(l)ast/scroll up(^E)/down(^Y)',
        },
      },
    })
    feed('nq')

    -- kind=wmsg (editing readonly file)
    local byte = t.is_os('win') and 16 or 14
    local writemsg = ('"Xtest_functional_ui_messages_spec" [New] 2L, %dB written'):format(byte)
    command('write ' .. fname)
    command('set readonly nohls')
    feed('G$x')
    screen:expect({
      grid = [[
        line 1                   |
        line^                     |
        {1:~                        }|*3
      ]],
      messages = {
        {
          content = { { writemsg } },
          history = true,
          id = 'nvim.bufwrite "Xtest_functional_ui_messages_spec"',
          kind = 'bufwrite',
        },
        {
          content = { { 'W10: Warning: Changing a readonly file', 19, 'WarningMsg' } },
          history = true,
          kind = 'wmsg',
        },
      },
    })

    -- kind=wmsg ('wrapscan' after search reaches EOF)
    command('silent undo')
    feed('G$/i<CR>G$')
    screen:expect {
      grid = [[
        line 1                   |
        line ^2                   |
        {1:~                        }|*3
      ]],
      messages = {
        { content = { { '/i ' } }, kind = 'search_cmd' },
        {
          content = { { 'search hit BOTTOM, continuing at TOP', 19, 'WarningMsg' } },
          kind = 'wmsg',
        },
      },
    }

    -- kind=emsg after :throw
    feed(':throw "foo"<cr>')
    screen:expect {
      grid = [[
        line 1                   |
        line ^2                   |
        {1:~                        }|*3
      ]],
      messages = {
        {
          content = { { 'Error in :\nE605: Exception not caught: foo', 9, 'ErrorMsg' } },
          history = true,
          kind = 'emsg',
        },
      },
    }

    -- kind=quickfix after :cnext
    command("caddexpr [expand('%').':1:line1',expand('%').':2:line2']")
    feed(':cnext<CR>$')
    screen:expect {
      grid = [[
        line 1                   |
        line ^2                   |
        {1:~                        }|*3
      ]],
      messages = {
        { content = { { '(2 of 2): line2' } }, history = true, kind = 'quickfix' },
      },
    }

    -- search_cmd
    feed('?line<CR>G$')
    screen:expect({
      grid = [[
        line 1                   |
        line ^2                   |
        {1:~                        }|*3
      ]],
      messages = { { content = { { '?line ' } }, kind = 'search_cmd' } },
    })

    -- highlight
    feed('G$:filter character highlight<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        line ^2                   |
        {1:~                        }|*3
      ]],
      messages = {
        {
          content = {
            { '@character     ' },
            { 'xxx', 26, '@character' },
            { ' ' },
            { 'links to', 18, 'Directory' },
            { ' Character\n@character.special ' },
            { 'xxx', 16, '@character.special' },
            { ' ' },
            { 'links to', 18, 'Directory' },
            { ' SpecialChar' },
          },
          kind = 'list_cmd',
        },
      },
    })

    -- undo
    feed('u')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      condition = function()
        local msg = screen.messages[1].content[1][2]:gsub('%d seconds?', '0 seconds')
        eq('2 fewer lines; before #1  0 seconds ago', msg)
        eq('undo', screen.messages[1].kind)
        screen.messages = {}
      end,
    })
    feed('u')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        { content = { { 'Already at oldest change' } }, history = true, kind = 'undo' },
      },
    })

    command('silent redo | silent redo | redo')
    screen:expect({
      grid = [[
        line 1                   |
        line^                     |
        {1:~                        }|*3
      ]],
      messages = {
        { content = { { 'Already at newest change' } }, history = true, kind = 'undo' },
      },
    })

    -- kind=completion
    command('set noshowmode')
    feed('i<C-n>')
    screen:expect({
      grid = [[
        line 1                   |
        line^                     |
        {1:~                        }|*3
      ]],
      messages = { { content = { { 'The only match' } }, kind = 'completion' } },
    })
    feed('<Esc>l')
    command('set showmode')

    -- kind=echoerr for nvim_echo() err
    feed(':call nvim_echo([["Error"], ["Message", "Special"]], 1, #{ err:1 })<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        line^                     |
        {1:~                        }|*3
      ]],
      messages = {
        {
          content = { { 'Error', 9, 'ErrorMsg' }, { 'Message', 16, 'Special' } },
          history = true,
          kind = 'echoerr',
        },
      },
    })

    -- kind=verbose for nvim_echo() verbose
    feed(':call nvim_echo([["Verbose Message"]], 1, #{ verbose:1 })<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        line^                     |
        {1:~                        }|*3
      ]],
      messages = {
        { content = { { 'Verbose Message' } }, history = true, kind = 'verbose' },
      },
    })

    feed(':call nvim_echo([["Foo"]], 1, #{ kind:"list_cmd" })<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        line^                     |
        {1:~                        }|*3
      ]],
      messages = { { content = { { 'Foo' } }, history = true, kind = 'list_cmd' } },
    })

    -- kind=verbose for :verbose messages
    feed(':1verbose filter Diff[AC] hi<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        line^                     |
        {1:~                        }|*3
      ]],
      messages = {
        {
          content = {
            { 'DiffAdd        ' },
            { 'xxx', 22, 'DiffAdd' },
            { ' ' },
            { 'ctermbg=', 18, 'Directory' },
            { '81 ' },
            { 'guibg=', 18, 'Directory' },
            {
              'LightBlue\n\tLast set from Lua (run Nvim with -V1 for more details)\nDiffChange     ',
            },
            { 'xxx', 4, 'DiffChange' },
            { ' ' },
            { 'ctermbg=', 18, 'Directory' },
            { '225 ' },
            { 'guibg=', 18, 'Directory' },
            { 'LightMagenta\n\tLast set from Lua (run Nvim with -V1 for more details)' },
          },
          kind = 'list_cmd',
        },
      },
    })

    exec([[
      set verbose=9
      augroup group1
        autocmd BufEnter * echoh "BufEnter"
        autocmd BufWinEnter * bdelete
        autocmd ExitPre pat1 foo
        autocmd ExitPre pat2 bar
      augroup END
      augroup group2
        autocmd ExitPre pat1 foo
        autocmd ExitPre pat2 bar
      augroup END
    ]])
    feed(':edit! foo<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        ^line                     |
        {1:~                        }|*3
      ]],
      messages = {
        { content = { { 'finished sourcing nvim_exec2()' } }, history = true, kind = 'verbose' },
        {
          content = { { 'Executing BufEnter Autocommands for "*"' } },
          history = true,
          kind = 'verbose',
        },
        { content = { { 'autocommand echoh "BufEnter"' } }, history = true, kind = 'verbose' },
        { content = { { '\n' } }, kind = '' },
        {
          content = { { 'Executing BufWinEnter Autocommands for "*"' } },
          history = true,
          kind = 'verbose',
        },
        { content = { { 'autocommand bdelete' } }, history = true, kind = 'verbose' },
        { content = { { '\n' } }, kind = '' },
      },
    })
    feed(':au ExitPre<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        ^line                     |
        {1:~                        }|*3
      ]],
      messages = {
        {
          content = {
            { '--- Autocommands ---', 101, 'Title' },
            { '\n' },
            { 'group1', 101, 'Title' },
            { '  ' },
            { 'ExitPre', 101, 'Title' },
            {
              '\n    pat1      foo\n\tLast set from anonymous :source line 5\n    pat2      bar\n\tLast set from anonymous :source line 6\n',
            },
            { 'group2', 101, 'Title' },
            { '  ' },
            { 'ExitPre', 101, 'Title' },
            {
              '\n    pat1      foo\n\tLast set from anonymous :source line 9\n    pat2      bar\n\tLast set from anonymous :source line 10',
            },
          },
          kind = 'list_cmd',
        },
      },
    })
    command('autocmd! group1')
    command('autocmd! group2')
    command('augroup! group1')
    command('augroup! group2')
    command('set verbose=0')

    n.add_builddir_to_rtp()
    feed(':help<CR>:tselect<CR>')
    screen:expect({
      grid = [[
        ^*help.txt*      Nvim     |
                                 |
        {3:help.txt [Help][-][RO]   }|
        line                     |
        {2:<i_messages_spec [+][RO] }|
      ]],
      cmdline = {
        {
          content = { { '' } },
          pos = 0,
          -- Default vim.ui.select uses this prompt.
          prompt = 'Type number and <Enter> (q or empty cancels): ',
        },
      },
      -- Message depends on runtimepath, only test the static text...
      condition = function()
        for _, msg in ipairs(screen.messages) do
          eq(false, msg.history)
          eq('confirm', msg.kind)
          local text = '' -- Concatenate all chunks.
          for _, chunk in ipairs(msg.content) do
            text = text .. (#chunk >= 2 and chunk[2] or chunk[1])
          end
          t.matches('^Select a tag:\n', text)
          t.matches('1: > F%s+help%.txt%s+', text)
        end
        screen.messages = {}
      end,
    })
    feed('<CR>:bdelete<CR>$')

    -- kind=shell for :!cmd messages
    local cmd = t.is_os('win') and 'echo stdout& echo stderr>&2& exit 3'
      or '{ echo stdout; echo stderr >&2; exit 3; }'
    feed((':!%s<CR>'):format(cmd))
    screen:expect({
      grid = [[
        line 1                   |
        line^                     |
        {1:~                        }|*3
      ]],
      messages = {
        {
          content = { { (':!%s\r\n[No write since last change]\n'):format(cmd) } },
          kind = 'shell_cmd',
        },
        {
          content = { { ('stdout%s\n'):format(t.is_os('win') and '\r' or ''), 'StdoutMsg' } },
          kind = 'shell_out',
          append = true,
        },
        {
          content = { { ('stderr%s\n'):format(t.is_os('win') and '\r' or ''), 9, 'StderrMsg' } },
          kind = 'shell_err',
          append = true,
        },
        { content = { { 'shell returned 3' } }, kind = 'shell_ret' },
      },
    })

    feed(':registers .<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        line^                     |
        {1:~                        }|*3
      ]],
      messages = {
        {
          content = { { 'Type Name Content', 101, 'Title' }, { '\n  c  ".   ' } },
          kind = 'list_cmd',
        },
      },
    })

    feed(':au ChanInfo * foo<CR>:au ChanInfo<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        line^                     |
        {1:~                        }|*3
      ]],
      messages = {
        {
          content = {
            { '--- Autocommands ---', 101, 'Title' },
            { '\n' },
            { 'ChanInfo', 101, 'Title' },
            { '\n    *         foo' },
          },
          kind = 'list_cmd',
        },
      },
    })

    feed(':1,2p<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        ^line                     |
        {1:~                        }|*3
      ]],
      messages = { { content = { { 'line 1\nline ' } }, kind = 'list_cmd' } },
    })

    -- single message for :global command #37726
    feed(':g/line<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        ^line                     |
        {1:~                        }|*3
      ]],
      messages = { { content = { { 'line 1\nline ' } }, kind = 'list_cmd' } },
    })

    command('command Foo Bar')
    feed(':command<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        ^line                     |
        {1:~                        }|*3
      ]],
      messages = {
        {
          content = {
            { '    Name              Args Address Complete    Definition', 101, 'Title' },
            { '\n    ' },
            { 'Foo', 18, 'Directory' },
            { '               0                        Bar' },
          },
          kind = 'list_cmd',
        },
      },
    })

    feed(':colorscheme<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        ^line                     |
        {1:~                        }|*3
      ]],
      messages = { { content = { { 'default' } }, history = true, kind = 'list_cmd' } },
    })

    feed(':version<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        ^line                     |
        {1:~                        }|*3
      ]],
      condition = function()
        eq('list_cmd', screen.messages[1].kind)
        screen.messages = {} -- Ignore build dependent :version content
      end,
    })

    -- 3 empty message events, not for an empty chunk after a non-printable character
    feed(':echo "foo\\n" | echo | echom "" | lua print()<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        ^line                     |
        {1:~                        }|*3
      ]],
      messages = {
        { content = { { 'foo\n' } }, kind = 'echo' },
        { content = {}, kind = 'empty' },
        { content = {}, kind = 'empty' },
        { content = {}, kind = 'empty' },
      },
    })

    -- No empty message event for empty option value, no "history" from previous empty message
    feed(':set foldclose<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        ^line                     |
        {1:~                        }|*3
      ]],
      messages = { { content = { { '  foldclose=' } }, kind = 'list_cmd' } },
    })

    -- No empty message event for an empty chunk of a non-empty message
    feed(':lua vim.api.nvim_echo({ { "foo\\n" }, { "" } }, false, {})<CR>')
    screen:expect({
      grid = [[
        line 1                   |
        ^line                     |
        {1:~                        }|*3
      ]],
      messages = { { content = { { 'foo\n' } }, kind = 'echo' } },
    })

    -- Indent message
    feed('A2\nline 3<Esc>gg=G')
    screen:expect({
      grid = [[
        ^line 1                   |
        line 2                   |
        line 3                   |
        {1:~                        }|*2
      ]],
      messages = {
        {
          content = { { '3 lines indented ' } },
          kind = 'progress',
          id = 'nvim.indent',
          history = true,
        },
      },
    })
  end)

  it(':echoerr', function()
    feed(':echoerr "raa"<cr>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = { { content = { { 'raa', 9, 'ErrorMsg' } }, history = true, kind = 'echoerr' } },
    }

    -- cmdline in a later input cycle clears error message
    feed(':')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      cmdline = { { firstc = ':', content = { { '' } }, pos = 0 } },
    }

    feed('echoerr "bork" | echoerr "fail"<cr>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        { content = { { 'bork', 9, 'ErrorMsg' } }, history = true, kind = 'echoerr' },
        { content = { { 'fail', 9, 'ErrorMsg' } }, history = true, kind = 'echoerr' },
      },
    }

    feed(':echoerr "extrafail"<cr>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = { { 'extrafail', 9, 'ErrorMsg' } },
          history = true,
          kind = 'echoerr',
        },
      },
    }

    -- cmdline without interleaving wait/display keeps the error message
    feed(':echoerr "problem" | let x = input("foo> ")<cr>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        { content = { { 'problem', 9, 'ErrorMsg' } }, history = true, kind = 'echoerr' },
      },
      cmdline = { { prompt = 'foo> ', content = { { '' } }, pos = 0 } },
    }

    feed('solution<cr>')
    screen:expect_unchanged()
    eq('solution', eval('x'))

    feed(':messages<cr>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      msg_history = {
        { kind = 'echoerr', content = { { 'raa', 9, 'ErrorMsg' } } },
        { kind = 'echoerr', content = { { 'bork', 9, 'ErrorMsg' } } },
        { kind = 'echoerr', content = { { 'fail', 9, 'ErrorMsg' } } },
        { kind = 'echoerr', content = { { 'extrafail', 9, 'ErrorMsg' } } },
        { kind = 'echoerr', content = { { 'problem', 9, 'ErrorMsg' } } },
      },
    }
  end)

  it(':echoerr multiline', function()
    exec_lua([[vim.g.multi = table.concat({ "bork", "fail" }, "\n")]])
    feed(':echoerr g:multi<cr>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = { { 'bork\nfail', 9, 'ErrorMsg' } },
          history = true,
          kind = 'echoerr',
        },
      },
    }

    feed(':messages<cr>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      msg_history = { { content = { { 'bork\nfail', 9, 'ErrorMsg' } }, kind = 'echoerr' } },
    }
  end)

  it('shortmess-=S', function()
    command('set shortmess-=S')
    feed('iline 1\nline 2<esc>')

    feed('/line<cr>')
    screen:expect {
      grid = [[
        {10:^line} 1                   |
        {10:line} 2                   |
        {1:~                        }|*3
      ]],
      messages = { { content = { { '/line          W [1/2]' } }, kind = 'search_count' } },
    }

    feed('n')
    screen:expect {
      grid = [[
        {10:line} 1                   |
        {10:^line} 2                   |
        {1:~                        }|*3
      ]],
      messages = { { content = { { '/line            [2/2]' } }, kind = 'search_count' } },
    }
  end)

  it("doesn't crash with column adjustment #10069", function()
    feed(':let [x,y] = [1,2]<cr>')
    feed(':let x y<cr>')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = { { 'x                     #1\ny                     #2' } },
          kind = 'list_cmd',
        },
      },
    })
  end)

  it('&showmode', function()
    command('imap <f2> <cmd>echomsg "stuff"<cr>')
    feed('i')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      showmode = { { '-- INSERT --', 5, 'ModeMsg' } },
    }

    feed('alphpabet<cr>alphanum<cr>')
    screen:expect {
      grid = [[
        alphpabet                |
        alphanum                 |
        ^                         |
        {1:~                        }|*2
      ]],
      showmode = { { '-- INSERT --', 5, 'ModeMsg' } },
    }

    feed('<c-x>')
    screen:expect {
      grid = [[
        alphpabet                |
        alphanum                 |
        ^                         |
        {1:~                        }|*2
      ]],
      showmode = { { '-- ^X mode (^]^D^E^F^I^K^L^N^O^P^Rs^U^V^Y)', 5, 'ModeMsg' } },
    }

    feed('<c-p>')
    screen:expect {
      grid = [[
        alphpabet                |
        alphanum                 |
        alphanum^                 |
        {1:~                        }|*2
      ]],
      popupmenu = {
        anchor = { 1, 2, 0 },
        items = { { 'alphpabet', '', '', '' }, { 'alphanum', '', '', '' } },
        pos = 1,
      },
      showmode = {
        { '-- Keyword Local completion (^N^P) ', 5, 'ModeMsg' },
        { 'match 1 of 2', 6, 'Question' },
      },
    }

    -- echomsg and showmode don't overwrite each other, this is the same
    -- as the TUI behavior with cmdheight=2 or larger.
    feed('<f2>')
    screen:expect {
      grid = [[
        alphpabet                |
        alphanum                 |
        alphanum^                 |
        {1:~                        }|*2
      ]],
      popupmenu = {
        anchor = { 1, 2, 0 },
        items = { { 'alphpabet', '', '', '' }, { 'alphanum', '', '', '' } },
        pos = 1,
      },
      messages = { { content = { { 'stuff' } }, history = true, kind = 'echomsg' } },
      showmode = {
        { '-- Keyword Local completion (^N^P) ', 5, 'ModeMsg' },
        { 'match 1 of 2', 6, 'Question' },
      },
    }

    feed('<c-p>')
    screen:expect {
      grid = [[
        alphpabet                |
        alphanum                 |
        alphpabet^                |
        {1:~                        }|*2
      ]],
      popupmenu = {
        anchor = { 1, 2, 0 },
        items = { { 'alphpabet', '', '', '' }, { 'alphanum', '', '', '' } },
        pos = 0,
      },
      showmode = {
        { '-- Keyword Local completion (^N^P) ', 5, 'ModeMsg' },
        { 'match 2 of 2', 6, 'Question' },
      },
    }

    feed('<esc>:messages<cr>')
    screen:expect {
      grid = [[
        alphpabet                |
        alphanum                 |
        alphpabe^t                |
        {1:~                        }|*2
      ]],
      msg_history = { { content = { { 'stuff' } }, kind = 'echomsg' } },
    }
  end)

  it('&showmode with macro-recording message', function()
    feed('qq')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      showmode = { { 'recording @q', 5, 'ModeMsg' } },
    }

    feed('i')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      showmode = { { '-- INSERT -- recording @q', 5, 'ModeMsg' } },
    }

    feed('<esc>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      showmode = { { 'recording @q', 5, 'ModeMsg' } },
    }

    feed('q')
    screen:expect([[
      ^                         |
      {1:~                        }|*4
    ]])
  end)

  it('shows macro-recording message with &noshowmode', function()
    command('set noshowmode')
    feed('qq')
    -- also check mode to avoid immediate success
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      showmode = { { 'recording @q', 5, 'ModeMsg' } },
      mode = 'normal',
    }

    feed('i')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      showmode = { { 'recording @q', 5, 'ModeMsg' } },
      mode = 'insert',
    }

    feed('<esc>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      showmode = { { 'recording @q', 5, 'ModeMsg' } },
      mode = 'normal',
    }

    feed('q')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      mode = 'normal',
    }
  end)

  it("supports 'showcmd' and 'ruler(format)'", function()
    command('set showcmd ruler rulerformat=%12(%l,%c%V%=%P%)')
    command('hi link MsgArea ErrorMsg')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      ruler = { { '0,0-1    All', 9, 'MsgArea' } },
    })
    command('hi clear MsgArea')
    feed('i')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      showmode = { { '-- INSERT --', 5, 'ModeMsg' } },
      ruler = { { '0,1      All', 'MsgArea' } },
    }
    feed('abcde<cr>12345<esc>')
    screen:expect {
      grid = [[
        abcde                    |
        1234^5                    |
        {1:~                        }|*3
      ]],
      ruler = { { '2,5      All', 'MsgArea' } },
    }
    feed('d')
    screen:expect {
      grid = [[
        abcde                    |
        1234^5                    |
        {1:~                        }|*3
      ]],
      showcmd = { { 'd' } },
      ruler = { { '2,5      All', 'MsgArea' } },
    }
    feed('<esc>^')
    screen:expect {
      grid = [[
        abcde                    |
        ^12345                    |
        {1:~                        }|*3
      ]],
      ruler = { { '2,1      All', 'MsgArea' } },
    }
    feed('<c-v>k2l')
    screen:expect({
      grid = [[
        {17:ab^c}de                    |
        {17:123}45                    |
        {1:~                        }|*3
      ]],
      showmode = { { '-- VISUAL BLOCK --', 5, 'ModeMsg' } },
      showcmd = { { '2x3' } },
      ruler = { { '1,3      All', 'MsgArea' } },
    })
    feed('o<esc>d')
    screen:expect {
      grid = [[
        abcde                    |
        ^12345                    |
        {1:~                        }|*3
      ]],
      showcmd = { { 'd' } },
      ruler = { { '2,1      All', 'MsgArea' } },
    }
    feed('i')
    screen:expect {
      grid = [[
        abcde                    |
        ^12345                    |
        {1:~                        }|*3
      ]],
      showcmd = { { 'di' } },
      ruler = { { '2,1      All', 'MsgArea' } },
    }
    feed('w')
    screen:expect {
      grid = [[
        abcde                    |
        ^                         |
        {1:~                        }|*3
      ]],
      ruler = { { '2,0-1    All', 'MsgArea' } },
    }
    command('set rulerformat=Foo%#ErrorMsg#Bar')
    screen:expect({
      grid = [[
        abcde                    |
        ^                         |
        {1:~                        }|*3
      ]],
      ruler = { { 'Foo', 'MsgArea' }, { 'Bar', 9, 'ErrorMsg' } },
    })
    command('set rulerformat=')

    -- when ruler is part of statusline it is not externalized.
    -- this will be added as part of future ext_statusline support
    command('set laststatus=2')
    screen:expect([[
      abcde                    |
      ^                         |
      {1:~                        }|*2
      {3:<] [+] 2,0-1          All}|
    ]])
    -- ruler of float is not part of statusline and is cleared when leaving the float #37649.
    command('set rulerformat=foo')
    api.nvim_open_win(0, true, { relative = 'editor', row = 1, col = 1, width = 10, height = 10 })
    screen:expect({
      grid = [[
        a{4:abcde     }              |
         {4:^          }              |
        {1:~}{11:~         }{1:              }|*2
        {2:[}{11:~         }{2:+]         foo}|
      ]],
      ruler = { { 'foo', 'MsgArea' } },
    })
    command('wincmd p')
    screen:expect([[
      a{4:abcde     }              |
      ^ {4:          }              |
      {1:~}{11:~         }{1:              }|*2
      {3:[}{11:~         }{3:+]         foo}|
    ]])
  end)

  it("'showcmd' does not split a multibyte char when truncating", function()
    command('set showcmd notimeout')

    -- 2-byte UTF-8: 19*2 + 1 + 2 = 41 > SHOWCMD_BUFLEN - 1 (40), drops first 'β'
    local lhs = ('β'):rep(19) .. 'xβ'
    command('nnoremap ' .. lhs .. 'a x')
    feed(lhs)
    screen:expect { showcmd = { { ('β'):rep(18) .. 'xβ' } } }
    feed('a')

    -- 3-byte UTF-8: 13*3 + 1 + 3 = 43 > 40, drops first 'あ' (12*3 + 1 + 3 = 40 bytes)
    lhs = ('あ'):rep(13) .. 'xあ'
    command('nnoremap ' .. lhs .. 'a x')
    feed(lhs)
    screen:expect { showcmd = { { ('あ'):rep(12) .. 'xあ' } } }
    feed('a')

    -- 4-byte UTF-8: 10*4 + 1 + 4 = 45 > 40, drops first two '😂' (37 bytes)
    lhs = ('😂'):rep(10) .. 'x😂'
    command('nnoremap ' .. lhs .. 'a x')
    feed(lhs)
    screen:expect { showcmd = { { ('😂'):rep(8) .. 'x😂' } } }
    feed('a')
  end)

  it('keeps history of message of different kinds', function()
    feed(':echomsg "howdy"<cr>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = { { content = { { 'howdy' } }, history = true, kind = 'echomsg' } },
    }

    -- always test a message without kind. If this one gets promoted to a
    -- category, add a new message without kind.
    feed('<c-c>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = { { 'Type  :qa  and press <Enter> to exit Nvim' } },
          history = true,
          kind = '',
        },
      },
    }

    feed(':echoerr "bork"<cr>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        { content = { { 'bork', 9, 'ErrorMsg' } }, history = true, kind = 'echoerr' },
      },
    }

    feed(':echo "xyz"<cr>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = { { content = { { 'xyz' } }, kind = 'echo' } },
    }

    feed(':call nosuchfunction()<cr>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = { { 'E117: Unknown function: nosuchfunction', 9, 'ErrorMsg' } },
          history = true,
          kind = 'emsg',
        },
      },
    }

    feed(':messages<cr>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      msg_history = {
        { kind = 'echomsg', content = { { 'howdy' } } },
        { kind = '', content = { { 'Type  :qa  and press <Enter> to exit Nvim' } } },
        { kind = 'echoerr', content = { { 'bork', 9, 'ErrorMsg' } } },
        {
          kind = 'emsg',
          content = { { 'E117: Unknown function: nosuchfunction', 9, 'ErrorMsg' } },
        },
      },
    }
  end)

  it("implies ext_cmdline but allows changing 'cmdheight'", function()
    eq(0, eval('&cmdheight'))
    feed(':set cmdheight=1')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      cmdline = { { content = { { 'set cmdheight=1' } }, firstc = ':', pos = 15 } },
    }

    feed('<cr>')
    screen:expect([[
      ^                         |
      {1:~                        }|*3
                               |
    ]])
    eq(1, eval('&cmdheight'))

    feed(':set cmdheight=0')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*3
                                 |
      ]],
      cmdline = { { content = { { 'set cmdheight=0' } }, firstc = ':', pos = 15 } },
    }
    feed('<cr>')
    screen:expect([[
      ^                         |
      {1:~                        }|*4
    ]])
    eq(0, eval('&cmdheight'))
  end)

  it('supports multiline messages from lua', function()
    feed(':lua error("such\\nmultiline\\nerror")<cr>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = {
            {
              [[E5108: Lua: [string ":lua"]:1: such
multiline
error
stack traceback:
	[C]: in function 'error'
	[string ":lua"]:1: in main chunk]],
              9,
              'ErrorMsg',
            },
          },
          history = true,
          kind = 'lua_error',
        },
      },
    }
  end)

  it('supports multiline messages from rpc', function()
    feed(':call rpcrequest(1, "test_method")<cr>')

    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = {
            {
              "Invoking 'test_method' on channel 1:\ncomplete\nerror\n\nmessage",
              9,
              'ErrorMsg',
            },
          },
          history = true,
          kind = 'rpc_error',
        },
      },
      request_cb = function(name)
        if name == 'test_method' then
          set_method_error('complete\nerror\n\nmessage')
        end
      end,
    }
  end)

  it('supports multiline messages for :map', function()
    command('mapclear')
    command('nmap Y y$')
    command('nmap Q @@')
    command('nnoremap j k')
    feed(':map<cr>')

    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = {
            { 'n  Q             @@\nn  Y             y$\nn  j           ' },
            { '*', 18, 'SpecialKey' },
            { ' k' },
          },
          kind = 'list_cmd',
        },
      },
    }
  end)

  it('wildmode=list', function()
    screen:try_resize(25, 7)
    screen:set_option('ext_popupmenu', false)

    command('set wildmenu wildmode=list')
    feed(':set wildm<tab>')
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*6
      ]],
      messages = { { content = { { 'wildmenu  wildmode\n' } }, kind = 'wildlist' } },
      cmdline = { { firstc = ':', content = { { 'set wildm' } }, pos = 9 } },
    }
  end)

  it('hides prompt_for_number messages', function()
    command('set spell')
    feed('ihelllo<esc>')

    feed('z=')
    screen:expect({
      grid = [[
        {100:helll^o}                   |
        {1:~                        }|*4
      ]],
      cmdline = {
        {
          content = { { '' } },
          pos = 0,
          prompt = 'Type number and <Enter> (q or empty cancels): ',
        },
      },
      messages = {
        {
          content = { { 'Change "helllo" to:\n1: "Hello"\n2: "Hallo"\n3: "Hullo"' } },
          kind = 'confirm',
        },
      },
    })

    feed('1')
    screen:expect({
      grid = [[
        {100:helll^o}                   |
        {1:~                        }|*4
      ]],
      cmdline = {
        {
          content = { { '1' } },
          pos = 1,
          prompt = 'Type number and <Enter> (q or empty cancels): ',
        },
      },
    })

    feed('<cr>')
    screen:expect([[
      ^Hello                    |
      {1:~                        }|*4
    ]])

    async_meths.nvim_command("let g:n = inputlist(['input0', 'input1'])")
    screen:expect({
      grid = [[
        ^Hello                    |
        {1:~                        }|*4
      ]],
      cmdline = {
        {
          content = { { '' } },
          pos = 0,
          prompt = 'Type number and <Enter> (q or empty cancels): ',
        },
      },
      messages = { { content = { { 'input0\ninput1' } }, kind = 'confirm' } },
    })

    feed('42<CR>')
    screen:expect({
      grid = [[
        ^Hello                    |
        {1:~                        }|*4
      ]],
      unchanged = true,
    })
    eq(42, eval('g:n'))
  end)

  it('supports nvim_echo messages with multiple attrs', function()
    local chunks = { { 'wow, ', 'Search' }, { 'such\n\nvery ', 'ErrorMsg' }, { 'color', 'LineNr' } }
    async_meths.nvim_echo(chunks, true, {})
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = {
            { 'wow, ', 10, 'Search' },
            { 'such\n\nvery ', 9, 'ErrorMsg' },
            { 'color', 8, 'LineNr' },
          },
          history = true,
          kind = 'echomsg',
        },
      },
    }

    feed ':ls<cr>'
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        { content = { { '  1 %a   "[No Name]"                    line 1' } }, kind = 'list_cmd' },
      },
    }

    feed ':messages<cr>'
    screen:expect {
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      msg_history = {
        {
          content = {
            { 'wow, ', 10, 'Search' },
            { 'such\n\nvery ', 9, 'ErrorMsg' },
            { 'color', 8, 'LineNr' },
          },
          kind = 'echomsg',
        },
      },
    }
  end)

  it('does not truncate messages', function()
    command('write ' .. fname)
    screen:expect({
      messages = {
        {
          content = { { string.format('"%s" [New] 0L, 0B written', fname) } },
          kind = 'bufwrite',
          id = 'nvim.bufwrite "Xtest_functional_ui_messages_spec"',
          history = true,
        },
      },
    })
  end)

  it('does not do showmode unnecessarily #29086', function()
    local screen_showmode = screen._handle_msg_showmode
    local showmode = 0
    screen._handle_msg_showmode = function(...)
      screen_showmode(...)
      showmode = showmode + 1
    end
    screen:expect([[
      ^                         |
      {1:~                        }|*4
    ]])
    eq(0, showmode)
    feed('i')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      showmode = { { '-- INSERT --', 5, 'ModeMsg' } },
    })
    eq(2, showmode)
    command('set noshowmode')
    feed('<Esc>')
    screen:expect([[
      ^                         |
      {1:~                        }|*4
    ]])
    eq(3, showmode)
    feed('i')
    screen:expect_unchanged()
    eq(3, showmode)
  end)

  it('emits single message for multiline print())', function()
    exec_lua([[print("foo\nbar\nbaz")]])
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = { { content = { { 'foo\nbar\nbaz' } }, history = true, kind = 'lua_print' } },
    })
    exec_lua([[print(vim.inspect({ foo = "bar" }))]])
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        { content = { { '{\n  foo = "bar"\n}' } }, history = true, kind = 'lua_print' },
      },
    })
    exec_lua([[vim.print({ foo = "bar" })]])
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        { content = { { '{\n  foo = "bar"\n}' } }, history = true, kind = 'lua_print' },
      },
    })
  end)

  it('ruler redraw does not crash due to double grid_line_start()', function()
    exec_lua([[
      local ns = vim.api.nvim_create_namespace('')
      vim.ui_attach(ns, { ext_messages = true }, function(event, ...)
        if event == 'msg_ruler' then
          vim.api.nvim__redraw({ flush = true })
        end
      end)
      vim.o.ruler = true
      vim.o.laststatus = 0
    ]])
    feed('i')
    n.assert_alive()
  end)

  it(':digraph contains newlines', function()
    command('digraph')
    screen:expect({
      condition = function()
        local nl = 0
        eq('list_cmd', screen.messages[1].kind)
        for _, chunk in ipairs(screen.messages[1].content) do
          nl = nl + (chunk[2]:find('\n') and 1 or 0)
        end
        eq(683, nl)
        screen.messages = {}
      end,
    })
  end)

  it('g< mapping shows recent messages', function()
    feed(':echo "foo" | echo "bar" | echon "baz"<CR>')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        { content = { { 'foo' } }, kind = 'echo' },
        { content = { { 'bar' } }, kind = 'echo' },
        { content = { { 'baz' } }, kind = 'echo', append = true },
      },
    })
    feed('g<lt>')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      msg_history = {
        prev_cmd = true,
        { content = { { 'foo' } }, kind = 'echo' },
        { content = { { 'bar' } }, kind = 'echo' },
        { content = { { 'baz' } }, kind = 'echo', append = true },
      },
    })
    feed('@@')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = { { 'E748: No previously used register', 9, 'ErrorMsg' } },
          history = true,
          kind = 'emsg',
        },
      },
    })
    feed('g<lt>')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      msg_history = {
        prev_cmd = true,
        { content = { { 'E748: No previously used register', 9, 'ErrorMsg' } }, kind = 'emsg' },
      },
    })
  end)

  it('single event for multiple :set options', function()
    command('set sw ts sts')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        { content = { { '  shiftwidth=8\n  tabstop=8\n  softtabstop=0' } }, kind = 'list_cmd' },
      },
    })
  end)

  it('clears showmode after insert_expand mode', function()
    feed('i<C-N>')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      showmode = {
        { '-- Keyword completion (^N^P) ', 5, 'ModeMsg' },
        { 'Pattern not found', 9, 'ErrorMsg' },
      },
    })
    feed('<Esc>')
    screen:expect([[
      ^                         |
      {1:~                        }|*4
    ]])
  end)

  it(':echon sets append', function()
    command('echo "foo" | echon " bar" | echon " baz"')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        { content = { { 'foo' } }, kind = 'echo' },
        { content = { { ' bar' } }, kind = 'echo', append = true },
        { content = { { ' baz' } }, kind = 'echo', append = true },
      },
    })
  end)

  it('can capture execute("messages"))', function()
    feed('@@')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = { { 'E748: No previously used register', 9, 'ErrorMsg' } },
          history = true,
          kind = 'emsg',
        },
      },
    })
    feed(':let msg = execute("messages")<CR>')
    screen:expect_unchanged()
    eq('E748: No previously used register', eval('msg'):gsub('\n', ''))
  end)

  it('single event for multi-expr :echo', function()
    command('echo 1 2 | echon 1 2')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        { content = { { '1 2' } }, kind = 'echo' },
        { content = { { '12' } }, kind = 'echo', append = true },
      },
    })
  end)

  it('completion message overwrites previous', function()
    command('set shortmess-=C | edit foo | edit bar | edit baz')
    feed('i<C-N>')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = { { 'Scanning tags.', 6, 'Question' } },
          kind = 'progress',
          id = 'nvim.completion',
        },
      },
      showmode = {
        { '-- Keyword completion (^N^P) ', 5, 'ModeMsg' },
        { 'Pattern not found', 9, 'ErrorMsg' },
      },
    })
  end)

  it('trigger', function()
    command('echo "foo"')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = { { content = { { 'foo' } }, kind = 'echo', trigger = '' } },
    })
    command('map Q :echo "foo"<CR>')
    feed('Q')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = { { content = { { 'foo' } }, kind = 'echo', trigger = '' } },
    })
    feed(':echo "foo"<CR>')
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = { { content = { { 'foo' } }, kind = 'echo', trigger = 'typed_cmd' } },
    })
  end)
end)

describe('ui/builtin messages', function()
  local screen
  before_each(function()
    clear()
    screen = Screen.new(60, 7, { rgb = true, ext_popupmenu = true })
    screen:add_extra_attr_ids {
      [100] = { background = Screen.colors.LightRed },
      [101] = { background = Screen.colors.Grey20 },
      [102] = { foreground = Screen.colors.Magenta1, bold = true },
    }
  end)

  it("'showcmd' truncates to SHOWCMD_COLS cells without splitting multibyte chars", function()
    command('set showcmd notimeout')
    command('nnoremap ' .. ('β'):rep(11) .. 'a x')
    feed(('β'):rep(11))
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*5
                                                       ββββββββββ |
    ]])
    feed('a')

    -- UTF-8 char containing 0x80 (K_SPECIAL, escaped in typebuf)
    command('nnoremap ' .. ('À'):rep(11) .. 'a x')
    feed(('À'):rep(11))
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*5
                                                       ÀÀÀÀÀÀÀÀÀÀ |
    ]])
    feed('a')

    command('nnoremap ' .. ('あ'):rep(5) .. 'xa x')
    feed(('あ'):rep(5) .. 'x')
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*5
                                                       ああああx  |
    ]])
    feed('a')
  end)

  it('supports multiline messages from rpc', function()
    feed(':call rpcrequest(1, "test_method")<cr>')

    screen:expect {
      grid = [[
        {3:                                                            }|
        {9:Invoking 'test_method' on channel 1:}                        |
        {9:complete}                                                    |
        {9:error}                                                       |
                                                                    |
        {9:message}                                                     |
        {6:Press ENTER or type command to continue}^                     |
      ]],
      request_cb = function(name)
        if name == 'test_method' then
          set_method_error('complete\nerror\n\nmessage')
        end
      end,
    }
  end)

  it('hides cursor during :write #25974', function()
    local fname = 'Xtest_write_busy'
    finally(function()
      os.remove(fname)
    end)
    local busy_start = 0
    screen._handle_busy_start = (function(orig)
      return function()
        orig(screen)
        busy_start = busy_start + 1
      end
    end)(screen._handle_busy_start)
    -- Cursor ever shown in the cmdline ("writing"/"written" messages).
    local cmdline_cursor = false
    screen._handle_flush = function()
      cmdline_cursor = cmdline_cursor or (not screen._busy and screen._cursor.row == 7)
    end
    command('write ' .. fname)
    screen:expect({ any = '^.*written' })
    eq({ 1, false }, { busy_start, cmdline_cursor })

    -- No message/busy if :silent.
    command('silent write')
    screen:expect({ any = '^.*written', unchanged = true })
    eq(1, busy_start)
  end)

  it(':write message not clobbered by v:lua in statusline redraw #40616', function()
    local fname = 'Xtest_write_progress'
    finally(function()
      os.remove(fname)
    end)
    exec_lua(function()
      -- The Progress event fired by the ":write" message (since ff68fd6b8a84)
      -- evaluates statusline mid-message.
      _G.Statusline = function()
        return 'STL'
      end
      vim.o.laststatus = 2
      vim.o.statusline = '%{v:lua.Statusline()}'
      vim.api.nvim_create_autocmd('Progress', {
        callback = function()
          vim.cmd('redrawstatus!')
        end,
      })
    end)
    command('write ' .. fname)
    -- Should not be overwritten by "return Statusline(...)").
    screen:expect({ any = ('"%s".*written'):format(fname) })
  end)

  it(':hi Group output', function()
    screen:try_resize(70, 7)
    feed(':hi ErrorMsg<cr>')
    screen:expect([[
                                                                            |
      {1:~                                                                     }|*2
      {3:                                                                      }|
      :hi ErrorMsg                                                          |
      ErrorMsg       {9:xxx} {18:ctermfg=}15 {18:ctermbg=}1 {18:guifg=}White {18:guibg=}Red         |
      {6:Press ENTER or type command to continue}^                               |
    ]])

    feed('<cr>')
    screen:try_resize(30, 7)
    feed(':hi ErrorMsg<cr>')
    screen:expect([[
      :hi ErrorMsg                  |
      ErrorMsg       {9:xxx} {18:ctermfg=}15 |
                         {18:ctermbg=}1  |
                         {18:guifg=}White|
                         {18:guibg=}Red  |
      {6:Press ENTER or type command to}|
      {6: continue}^                     |
    ]])

    -- screen size doesn't affect internal output #10285
    eq('ErrorMsg       xxx ctermfg=15 ctermbg=1 guifg=White guibg=Red', exec_capture('hi ErrorMsg'))
  end)

  it(':syntax list langGroup output', function()
    command('syntax on')
    exec([[
      syn match	vimComment	excludenl +\s"[^\-:.%#=*].*$+lc=1	contains=@vimCommentGroup,vimCommentString
      syn match	vimComment	+\<endif\s\+".*$+lc=5	contains=@vimCommentGroup,vimCommentString
      syn match	vimComment	+\<else\s\+".*$+lc=4	contains=@vimCommentGroup,vimCommentString
      hi link vimComment Comment
    ]])
    screen:try_resize(110, 7)
    feed(':syntax list vimComment<cr>')
    screen:expect([[
      {102:--- Syntax items ---}                                                                                          |
      vimComment     {18:xxx} {18:match} /\s"[^\-:.%#=*].*$/ms=s+1,lc=1  {18:excludenl} {18:contains}=@vimCommentGroup,vimCommentString |
                                                                                                                    |
                         {18:match} /\<endif\s\+".*$/ms=s+5,lc=5  {18:contains}=@vimCommentGroup,vimCommentString             |
                         {18:match} /\<else\s\+".*$/ms=s+4,lc=4  {18:contains}=@vimCommentGroup,vimCommentString              |
                         {18:links to} Comment                                                                           |
      {6:Press ENTER or type command to continue}^                                                                       |
    ]])

    feed('<cr>')
    screen:try_resize(55, 7)
    feed(':syntax list vimComment<cr>')
    screen:expect([[
                                                             |
                         {18:match} /\<endif\s\+".*$/ms=s+5,lc=5  |
      {18:contains}=@vimCommentGroup,vimCommentString             |
                         {18:match} /\<else\s\+".*$/ms=s+4,lc=4  {18:c}|
      {18:ontains}=@vimCommentGroup,vimCommentString              |
                         {18:links to} Comment                    |
      {6:Press ENTER or type command to continue}^                |
    ]])

    -- ignore final whitespace inside string
    -- luacheck: push ignore
    eq(
      t.dedent [[
        --- Syntax items ---
        vimComment     xxx match /\s"[^\-:.%#=*].*$/ms=s+1,lc=1  excludenl contains=@vimCommentGroup,vimCommentString 
                           match /\<endif\s\+".*$/ms=s+5,lc=5  contains=@vimCommentGroup,vimCommentString 
                           match /\<else\s\+".*$/ms=s+4,lc=4  contains=@vimCommentGroup,vimCommentString 
                           links to Comment]],
      exec_capture('syntax list vimComment')
    )
    -- luacheck: pop
  end)

  it('no empty line after :silent #12099', function()
    exec([[
      func T1()
        silent !echo
        echo "message T1"
      endfunc
      func T2()
        silent lua print("lua message")
        echo "message T2"
      endfunc
      func T3()
        silent call nvim_out_write("api message\n")
        echo "message T3"
      endfunc
    ]])
    feed(':call T1()<CR>')
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*5
      message T1                                                  |
    ]])
    feed(':call T2()<CR>')
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*5
      message T2                                                  |
    ]])
    feed(':call T3()<CR>')
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*5
      message T3                                                  |
    ]])
  end)

  it('supports ruler with laststatus=0', function()
    command('set laststatus=0 ruler rulerformat=%-15(%c%V\\ %p%%%)')
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*5
                                                   0-1 100%       |
    ]])

    -- Ruler is cleared when it is no longer drawn.
    command('set noruler')
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*5
                                                                  |
    ]])

    command('set ruler rulerformat&')
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*5
                                                0,0-1          All|
    ]])

    command('hi MsgArea guibg=#333333')
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*5
      {101:                                          0,0-1          All}|
    ]])
  end)

  it('supports echo with CRLF line separators', function()
    feed(':echo "line 1\\r\\nline 2"<cr>')
    screen:expect([[
                                                                  |
      {1:~                                                           }|*2
      {3:                                                            }|
      line 1                                                      |
      line 2                                                      |
      {6:Press ENTER or type command to continue}^                     |
    ]])

    feed('<cr>:echo "abc\\rz"<cr>')
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*5
      zbc                                                         |
    ]])
  end)

  it('redraws UPD_NOT_VALID correctly after message', function()
    -- edge case: only one window was set UPD_NOT_VALID. Original report
    -- used :make, but fake it using one command to set the current
    -- window UPD_NOT_VALID and another to show a long message.
    command('set more')
    feed(':new<cr><c-w><c-w>')
    screen:expect([[
                                                                  |
      {1:~                                                           }|
      {2:[No Name]                                                   }|
      ^                                                            |
      {1:~                                                           }|
      {3:[No Name]                                                   }|
      :new                                                        |
    ]])

    feed(':set colorcolumn=10 | digraphs<cr>')
    screen:expect([[
      :set colorcolumn=10 | digraphs                              |
      NU {18:^@}  10    SH {18:^A}   1    SX {18:^B}   2    EX {18:^C}   3            |
      ET {18:^D}   4    EQ {18:^E}   5    AK {18:^F}   6    BL {18:^G}   7            |
      BS {18:^H}   8    HT {18:^I}   9    LF {18:^@}  10    VT {18:^K}  11            |
      FF {18:^L}  12    CR {18:^M}  13    SO {18:^N}  14    SI {18:^O}  15            |
      DL {18:^P}  16    D1 {18:^Q}  17    D2 {18:^R}  18    D3 {18:^S}  19            |
      {6:-- More --}^                                                  |
    ]])

    feed('q')
    screen:expect([[
                                                                  |
      {1:~                                                           }|
      {2:[No Name]                                                   }|
      ^         {100: }                                                  |
      {1:~                                                           }|
      {3:[No Name]                                                   }|
                                                                  |
    ]])

    -- edge case: just covers statusline
    feed(':set colorcolumn=5 | lua error("x\\n\\nx")<cr>')
    screen:expect([[
      {9:E5108: Lua: [string ":lua"]:1: x}                            |
                                                                  |
      {9:x}                                                           |
      {9:stack traceback:}                                            |
      {9:        [C]: in function 'error'}                            |
      {9:        [string ":lua"]:1: in main chunk}                    |
      {6:Press ENTER or type command to continue}^                     |
    ]])

    feed('<cr>')
    screen:expect([[
                                                                  |
      {1:~                                                           }|
      {2:[No Name]                                                   }|
      ^    {100: }                                                       |
      {1:~                                                           }|
      {3:[No Name]                                                   }|
                                                                  |
    ]])

    -- edge case: just covers lowest window line
    feed(':set colorcolumn=5 | lua error("x\\n\\n\\nx")<cr>')
    screen:expect([[
      {9:E5108: Lua: [string ":lua"]:1: x}                            |
                                                                  |*2
      {9:x}                                                           |
      {9:stack traceback:}                                            |
      {9:        [C]: in function 'error'}                            |
      {6:-- More --}^                                                  |
    ]])

    feed('<cr>')
    screen:expect([[
                                                                  |*2
      {9:x}                                                           |
      {9:stack traceback:}                                            |
      {9:        [C]: in function 'error'}                            |
      {9:        [string ":lua"]:1: in main chunk}                    |
      {6:Press ENTER or type command to continue}^                     |
    ]])
  end)

  it('supports nvim_echo messages with multiple attrs', function()
    local chunks = { { 'wow, ', 'Search' }, { 'such\n\nvery ', 'ErrorMsg' }, { 'color', 'LineNr' } }
    async_meths.nvim_echo(chunks, true, {})
    screen:expect([[
                                                                  |
      {1:~                                                           }|
      {3:                                                            }|
      {10:wow, }{9:such}                                                   |
                                                                  |
      {9:very }{8:color}                                                  |
      {6:Press ENTER or type command to continue}^                     |
    ]])

    feed '<cr>'
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*5
                                                                  |
    ]])

    feed ':messages<cr>'
    screen:expect([[
                                                                  |
      {1:~                                                           }|
      {3:                                                            }|
      {10:wow, }{9:such}                                                   |
                                                                  |
      {9:very }{8:color}                                                  |
      {6:Press ENTER or type command to continue}^                     |
    ]])
  end)

  it('supports nvim_echo messages with emoji', function()
    -- stylua: ignore
    async_meths.nvim_echo({ { 'wow, 🏳️‍⚧️🧑‍🌾❤️😂🏴‍☠️\nvariant ❤️ one\nvariant ❤ two' } }, true, {})

    screen:expect([[
                                                                  |
      {1:~                                                           }|
      {3:                                                            }|
      wow, 🏳️‍⚧️🧑‍🌾❤️😂🏴‍☠️                                             |
      variant ❤️ one                                              |
      variant ❤ two                                               |
      {6:Press ENTER or type command to continue}^                     |
    ]])

    feed '<cr>'
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*5
                                                                  |
    ]])

    feed ':messages<cr>'
    screen:expect([[
                                                                  |
      {1:~                                                           }|
      {3:                                                            }|
      wow, 🏳️‍⚧️🧑‍🌾❤️😂🏴‍☠️                                             |
      variant ❤️ one                                              |
      variant ❤ two                                               |
      {6:Press ENTER or type command to continue}^                     |
    ]])
  end)

  it('prints lines in Ex mode correctly with a burst of carriage returns #19341', function()
    command('set number')
    api.nvim_buf_set_lines(0, 0, 0, true, { 'aaa', 'bbb', 'ccc' })
    -- Empty lines advance the cursor and print; a bare address moves and prints.
    feed('gg1q:<CR><CR>1<CR><CR>')
    screen:expect({ any = vim.pesc('" bbb') })
    feed('vi<CR>')
    screen:expect([[
      {8:  2 }^bbb                                                     |
      {8:  3 }ccc                                                     |
      {8:  4 }                                                        |
      {1:~                                                           }|*3
                                                                  |
    ]])
  end)

  describe('echo messages are shown when immediately followed by', function()
    --- @param to_block  string           command to cause a blocking wait
    --- @param to_unblock  number|string  number: timeout for blocking screen
    ---                                   string: keys to stop the blocking wait
    local function test_flush_before_block(to_block, to_unblock)
      local timeout = type(to_unblock) == 'number' and to_unblock or nil
      exec(([[
        func PrintAndWait()
          echon "aaa\nbbb"
          %s
          echon "\nccc"
        endfunc
      ]]):format(to_block))
      feed(':call PrintAndWait()')
      screen:expect([[
                                                                    |
        {1:~                                                           }|*5
        :call PrintAndWait()^                                        |
      ]])
      feed('<CR>')
      screen:expect {
        grid = [[
                                                                      |
          {1:~                                                           }|*3
          {3:                                                            }|
          aaa                                                         |
          bbb^                                                         |
        ]],
        timeout = timeout,
      }
      if type(to_unblock) == 'string' then
        feed(to_unblock)
      end
      screen:expect([[
                                                                    |
        {1:~                                                           }|
        {3:                                                            }|
        aaa                                                         |
        bbb                                                         |
        ccc                                                         |
        {6:Press ENTER or type command to continue}^                     |
      ]])
    end

    it('getchar()', function()
      test_flush_before_block([[call getchar()]], 'k')
    end)

    it('wait()', function()
      test_flush_before_block([[call wait(300, '0')]], 100)
    end)

    it('lua vim.wait()', function()
      test_flush_before_block([[lua vim.wait(300, function() end)]], 100)
    end)
  end)

  it('consecutive calls to win_move_statusline() work after multiline message #21014', function()
    async_meths.nvim_exec(
      [[
      echo "\n"
      call win_move_statusline(0, -4)
      call win_move_statusline(0, 4)
    ]],
      false
    )
    screen:expect([[
                                                                  |
      {1:~                                                           }|*3
      {3:                                                            }|
                                                                  |
      {6:Press ENTER or type command to continue}^                     |
    ]])
    feed('<CR>')
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*5
                                                                  |
    ]])
    eq(1, api.nvim_get_option_value('cmdheight', {}))
  end)

  it('hit-enter prompt processes events', function()
    exec_lua(function()
      vim.schedule(function()
        vim.api.nvim_echo({ { 'line1\nline2\nline3\nline4\nline5\nline6' } }, true, {})
        vim.rpcnotify(1, 'echo-done')
      end)
    end)
    screen:expect([[
      line1                                                       |
      line2                                                       |
      line3                                                       |
      line4                                                       |
      line5                                                       |
      line6                                                       |
      {6:Press ENTER or type command to continue}^                     |
    ]])
    -- Not blocked: RPC requests and `vim.schedule()` callbacks are processed.
    eq({ mode = 'r', blocking = false }, api.nvim_get_mode())
    exec_lua(function()
      vim.schedule(function()
        vim.api.nvim_echo({ { 'from event' } }, true, {}) -- Shown below, then the prompt again.
        vim.cmd.redraw() -- Postponed: doesn't clear the messages.
      end)
    end)
    screen:expect([[
      line2                                                       |
      line3                                                       |
      line4                                                       |
      line5                                                       |
      line6                                                       |
      from event                                                  |
      {6:Press ENTER or type command to continue}^                     |
    ]])
    feed('<CR>')
    eq({ 'notification', 'echo-done', {} }, n.next_msg(1000))
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*5
                                                                  |
    ]])
  end)

  it('does not repeat the hit-enter prompt when a message UI attaches #43448', function()
    feed([[:echo "one\ntwo\nthree"<CR>]])
    screen:expect({ any = 'Press ENTER' })
    exec_lua(function()
      _G.messages = {}
      local ns = vim.api.nvim_create_namespace('')
      vim.ui_attach(ns, { ext_messages = true }, function(event, _, content)
        if event == 'msg_show' then
          table.insert(_G.messages, content[#content][2])
        end
      end)
      vim.schedule(function()
        print('from event')
      end)
    end)
    poke_eventloop()
    eq('r', api.nvim_get_mode().mode)
    feed('<CR>')
    eq('n', api.nvim_get_mode().mode)
    eq({ 'from event' }, exec_lua('return _G.messages'))
  end)

  it('pending hit-enter prompt is not cleared by a forced redraw', function()
    command('normal! ix')
    command('enew | au BufUnload <buffer> redrawstatus')
    feed(':q<CR>')
    screen:expect([[
                                                                  |
      {1:~                                                           }|*2
      {3:                                                            }|
      {9:E37: No write since last change}                             |
      {9:E162: No write since last change for buffer "[No Name]"}     |
      {6:Press ENTER or type command to continue}^                     |
    ]])
    feed('<CR>')
    screen:expect([[
      ^x                                                           |
      {1:~                                                           }|*5
                                                                  |
    ]])
  end)

  it('using nvim_echo in VimResized does not cause hit-enter prompt #26139', function()
    command([[au VimResized * lua vim.api.nvim_echo({ { '123456' } }, true, {})]])
    screen:try_resize(60, 5)
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*3
                                                                  |
    ]])
    eq({ mode = 'n', blocking = false }, api.nvim_get_mode())
  end)

  it('bottom of screen is cleared after increasing &cmdheight #20360', function()
    command('set laststatus=2')
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*4
      {3:[No Name]                                                   }|
                                                                  |
    ]])
    command('set cmdheight=4')
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|
      {3:[No Name]                                                   }|
                                                                  |*4
    ]])
  end)

  it('supports :intro with cmdheight=0 #26505', function()
    screen:try_resize(80, 24)
    command('set cmdheight=0')
    feed(':intro<CR>')
    screen:expect([[
                                                                                      |*3
                                           {16:│} {26:╲} {26:││}                                     |
                                           {16:││}{26:╲╲││}                                     |
                                           {16:││} {26:╲} {26:│}                                     |
                                                                                      |
      {MATCH:.*}|
                        {1:────────────────────────────────────────────}                  |
                        Nvim is open source and freely distributable                  |
                                  https://neovim.io/#chat                             |
                        {1:────────────────────────────────────────────}                  |
                        type  {18::}{25:help nvim}{18:<Enter>}     if you are new!                   |
                        type  {18::}{25:checkhealth}{18:<Enter>}   to optimize Nvim                  |
                        type  {18::}{25:q}{18:<Enter>}             to exit                           |
                        type  {18::}{25:help}{18:<Enter>}          for help                          |
                        {1:────────────────────────────────────────────}                  |
                        type  {18::}{25:help news}{18:<Enter>}     for v{MATCH:%d+%.%d+} notes{MATCH: *}|
                        {1:────────────────────────────────────────────}                  |
                               Help poor children in Uganda!                          |
                        type  {18::}{25:help Kuwasha}{18:<Enter>}  for information                   |
                                                                                      |*2
      ^                                                                                |
    ]])
    feed('<CR>')
    assert_alive()
  end)

  it(':intro with small screen #38396', function()
    screen:try_resize(80, 6)
    feed(':intro<CR>')
    screen:expect({ any = 'NVIM' })
    feed('<CR>')
    assert_alive()
  end)

  it('no wait return before delayed exception error message', function()
    screen:try_resize(70, 7)
    feed('ia<esc>:lua vim.cmd.quit()<CR>')
    screen:expect({
      any = {
        '{9:.*Vim:E37: No write since.*}',
        '{6:Press ENTER or type command to continue}^',
      },
    })
  end)
end)

it('calling screenstring() after redrawing between messages without UI #20999', function()
  clear()
  exec([[
    echo repeat('a', 100)
    redraw
    echo "\n"
    call screenstring(1, 1)
  ]])
  assert_alive()
end)

describe('ui/ext_messages', function()
  local screen

  before_each(function()
    clear { args_rm = { '--headless' }, args = { '--cmd', 'set shortmess-=I' } }
    screen = Screen.new(80, 24, { rgb = true, ext_messages = true, ext_popupmenu = true })
  end)

  it('supports intro screen', function()
    -- intro message is not externalized. But check that it still works.
    -- Note parts of it depends on version or is indeterministic. We ignore those parts.
    local introscreen = [[
      ^                                                                                |
      {1:~                                                                               }|*2
      {1:~                                    }{16:│} {26:╲} {26:││}{1:                                     }|
      {1:~                                    }{16:││}{26:╲╲││}{1:                                     }|
      {1:~                                    }{16:││} {26:╲} {26:│}{1:                                     }|
      {1:~                                                                               }|
      {1:~{MATCH: +}}{26:NVIM {MATCH:%S+}}{1:{MATCH: +}}|
      {1:~                 ────────────────────────────────────────────                  }|
      {1:~                 }Nvim is open source and freely distributable{1:                  }|
      {1:~                           }https://neovim.io/#chat{1:                             }|
      {1:~                 ────────────────────────────────────────────                  }|
      {1:~                 }type  {18::}{25:help nvim}{18:<Enter>}     if you are new! {1:                  }|
      {1:~                 }type  {18::}{25:checkhealth}{18:<Enter>}   to optimize Nvim{1:                  }|
      {1:~                 }type  {18::}{25:q}{18:<Enter>}             to exit         {1:                  }|
      {1:~                 }type  {18::}{25:help}{18:<Enter>}          for help        {1:                  }|
      {1:~                 ────────────────────────────────────────────                  }|
      {1:~                 }type  {18::}{25:help news}{18:<Enter>}     for v{MATCH:%d+%.%d+} notes {1:{MATCH: +}}|
      {1:~                 ────────────────────────────────────────────                  }|
      {1:~                        }Help poor children in Uganda!{1:                          }|
      {1:~                 }type  {18::}{25:help Kuwasha}{18:<Enter>}  for information {1:                  }|
      {1:~                                                                               }|*3
    ]]
    local showmode = { { '-- INSERT --', 5, 'ModeMsg' } }
    screen:expect(introscreen)

    -- <c-l> (same as :mode) does _not_ clear intro message
    feed('<c-l>i')
    screen:expect { grid = introscreen, showmode = showmode }

    -- opening a float without focus also does not
    local win = api.nvim_open_win(api.nvim_create_buf(false, false), false, {
      relative = 'editor',
      height = 1,
      width = 5,
      row = 1,
      col = 5,
    })
    screen:expect {
      grid = [[
        ^                                                                                |
        {1:~    }{4:     }{1:                                                                      }|
        {1:~                                                                               }|
        {1:~                                    }{16:│} {26:╲} {26:││}{1:                                     }|
        {1:~                                    }{16:││}{26:╲╲││}{1:                                     }|
        {1:~                                    }{16:││} {26:╲} {26:│}{1:                                     }|
        {1:~                                                                               }|
        {1:~{MATCH: +}}{26:NVIM {MATCH:%S+}}{1:{MATCH: +}}|
        {1:~                 ────────────────────────────────────────────                  }|
        {1:~                 }Nvim is open source and freely distributable{1:                  }|
        {1:~                           }https://neovim.io/#chat{1:                             }|
        {1:~                 ────────────────────────────────────────────                  }|
        {1:~                 }type  {18::}{25:help nvim}{18:<Enter>}     if you are new! {1:                  }|
        {1:~                 }type  {18::}{25:checkhealth}{18:<Enter>}   to optimize Nvim{1:                  }|
        {1:~                 }type  {18::}{25:q}{18:<Enter>}             to exit         {1:                  }|
        {1:~                 }type  {18::}{25:help}{18:<Enter>}          for help        {1:                  }|
        {1:~                 ────────────────────────────────────────────                  }|
        {1:~                 }type  {18::}{25:help news}{18:<Enter>}     for v{MATCH:%d+%.%d+} notes {1:{MATCH: +}}|
        {1:~                 ────────────────────────────────────────────                  }|
        {1:~                        }Help poor children in Uganda!{1:                          }|
        {1:~                 }type  {18::}{25:help Kuwasha}{18:<Enter>}  for information {1:                  }|
        {1:~                                                                               }|*3
      ]],
      showmode = showmode,
    }

    api.nvim_win_close(win, true)
    screen:expect { grid = introscreen, showmode = showmode }

    -- but editing text does..
    feed('x')
    screen:expect {
      grid = [[
        x^                                                                               |
        {1:~                                                                               }|*23
      ]],
      showmode = showmode,
    }

    feed('<esc>:intro<cr>')
    screen:expect {
      grid = [[
        ^                                                                                |
                                                                                        |*2
                                             {16:│} {26:╲} {26:││}                                     |
                                             {16:││}{26:╲╲││}                                     |
                                             {16:││} {26:╲} {26:│}                                     |
                                                                                        |
        {MATCH: +}{26:NVIM {MATCH:%S+}}{MATCH: +}|
                          {1:────────────────────────────────────────────}                  |
                          Nvim is open source and freely distributable                  |
                                    https://neovim.io/#chat                             |
                          {1:────────────────────────────────────────────}                  |
                          type  {18::}{25:help nvim}{18:<Enter>}     if you are new!                   |
                          type  {18::}{25:checkhealth}{18:<Enter>}   to optimize Nvim                  |
                          type  {18::}{25:q}{18:<Enter>}             to exit                           |
                          type  {18::}{25:help}{18:<Enter>}          for help                          |
                          {1:────────────────────────────────────────────}                  |
                          type  {18::}{25:help news}{18:<Enter>}     for v{MATCH:%d+%.%d+} notes {MATCH: +}|
                          {1:────────────────────────────────────────────}                  |
                                 Help poor children in Uganda!                          |
                          type  {18::}{25:help Kuwasha}{18:<Enter>}  for information                   |
                                                                                        |*3
      ]],
    }

    feed('<cr>')
    screen:expect([[
      ^x                                                                               |
      {1:~                                                                               }|*23
    ]])
  end)

  it('clears intro screen when new buffer is active', function()
    api.nvim_set_current_buf(api.nvim_create_buf(true, false))
    screen:expect([[
      ^                                                                                |
      {1:~                                                                               }|*23
    ]])
  end)

  it('clears intro screen when new buffer is active in floating window', function()
    local win_opts = { relative = 'editor', height = 1, width = 5, row = 1, col = 5 }
    api.nvim_open_win(api.nvim_create_buf(false, false), true, win_opts)
    screen:expect([[
                                                                                      |
      {1:~    }{4:^     }{1:                                                                      }|
      {1:~                                                                               }|*22
    ]])
  end)

  it('clears intro screen when initial buffer is active in floating window', function()
    local win_opts = { relative = 'editor', height = 1, width = 5, row = 1, col = 5 }
    api.nvim_open_win(api.nvim_get_current_buf(), true, win_opts)
    screen:expect([[
                                                                                      |
      {1:~    }{4:^     }{1:                                                                      }|
      {1:~                                                                               }|*22
    ]])
  end)

  it('clears intro screen when initial window is converted to be floating', function()
    exec_lua([[
      local init_win_id = vim.api.nvim_get_current_win()
      vim.cmd('split')
      local win_opts = { relative = 'editor', height = 1, width = 5, row = 1, col = 5 }
      vim.api.nvim_win_set_config(init_win_id, win_opts)
      vim.api.nvim_set_current_win(init_win_id)
    ]])
    screen:expect([[
                                                                                      |
      {1:~    }{4:^     }{1:                                                                      }|
      {1:~                                                                               }|*22
    ]])
  end)

  it('supports global statusline', function()
    feed(':set laststatus=3<cr>')
    feed(':sp<cr>')
    feed(':set cmdheight<cr>')
    screen:expect({
      grid = [[
        ^                                                                                |
        {1:~                                                                               }|*10
        ────────────────────────────────────────────────────────────────────────────────|
                                                                                        |
        {1:~                                                                               }|*10
        {3:[No Name]                                                                       }|
      ]],
      messages = { { content = { { '  cmdheight=0' } }, kind = 'list_cmd' } },
    })

    feed('<c-w>+')
    feed(':set laststatus<cr>')
    screen:expect({
      grid = [[
        ^                                                                                |
        {1:~                                                                               }|*11
        ────────────────────────────────────────────────────────────────────────────────|
                                                                                        |
        {1:~                                                                               }|*9
        {3:[No Name]                                                                       }|
      ]],
      messages = { { content = { { '  laststatus=3' } }, kind = 'list_cmd' } },
    })

    feed(':set mouse=a<cr>')
    api.nvim_input_mouse('left', 'press', '', 0, 12, 10)
    poke_eventloop()
    api.nvim_input_mouse('left', 'drag', '', 0, 11, 10)
    feed('<c-l>')
    feed(':set cmdheight<cr>')
    screen:expect({
      grid = [[
        ^                                                                                |
        {1:~                                                                               }|*10
        ────────────────────────────────────────────────────────────────────────────────|
                                                                                        |
        {1:~                                                                               }|*10
        {3:[No Name]                                                                       }|
      ]],
      messages = { { content = { { '  cmdheight=0' } }, kind = 'list_cmd' } },
    })
  end)
end)

it('ui/ext_multigrid supports intro screen', function()
  clear { args_rm = { '--headless' }, args = { '--cmd', 'set shortmess-=I' } }
  local screen = Screen.new(80, 24, { rgb = true, ext_multigrid = true })

  screen:expect {
    grid = [[
    ## grid 1
      [2:--------------------------------------------------------------------------------]|*23
      [3:--------------------------------------------------------------------------------]|
    ## grid 2
      ^                                                                                |
      {1:~                                                                               }|*2
      {1:~                                    }{16:│} {26:╲} {26:││}{1:                                     }|
      {1:~                                    }{16:││}{26:╲╲││}{1:                                     }|
      {1:~                                    }{16:││} {26:╲} {26:│}{1:                                     }|
      {1:~                                                                               }|
      {1:~{MATCH: +}}{26:NVIM {MATCH:%S+}}{1:{MATCH: +}}|
      {1:~                 ────────────────────────────────────────────                  }|
      {1:~                 }Nvim is open source and freely distributable{1:                  }|
      {1:~                           }https://neovim.io/#chat{1:                             }|
      {1:~                 ────────────────────────────────────────────                  }|
      {1:~                 }type  {18::}{25:help nvim}{18:<Enter>}     if you are new! {1:                  }|
      {1:~                 }type  {18::}{25:checkhealth}{18:<Enter>}   to optimize Nvim{1:                  }|
      {1:~                 }type  {18::}{25:q}{18:<Enter>}             to exit         {1:                  }|
      {1:~                 }type  {18::}{25:help}{18:<Enter>}          for help        {1:                  }|
      {1:~                 ────────────────────────────────────────────                  }|
      {1:~                 }type  {18::}{25:help news}{18:<Enter>}     for v{MATCH:%d+%.%d+} notes {1:{MATCH: +}}|
      {1:~                 ────────────────────────────────────────────                  }|
      {1:~                        }Help poor children in Uganda!{1:                          }|
      {1:~                 }type  {18::}{25:help Kuwasha}{18:<Enter>}  for information {1:                  }|
      {1:~                                                                               }|*2
    ## grid 3
                                                                                      |
    ]],
    win_viewport = {
      [2] = {
        win = 1000,
        topline = 0,
        botline = 2,
        curline = 0,
        curcol = 0,
        linecount = 1,
        sum_scroll_delta = 0,
      },
    },
  }

  feed 'ix'
  screen:expect {
    grid = [[
    ## grid 1
      [2:--------------------------------------------------------------------------------]|*23
      [3:--------------------------------------------------------------------------------]|
    ## grid 2
      x^                                                                               |
      {1:~                                                                               }|*22
    ## grid 3
      {5:-- INSERT --}                                                                    |
    ]],
    win_viewport = {
      [2] = {
        win = 1000,
        topline = 0,
        botline = 2,
        curline = 0,
        curcol = 1,
        linecount = 1,
        sum_scroll_delta = 0,
      },
    },
  }
end)

describe('ui/msg_puts_printf', function()
  it('output multibyte characters correctly', function()
    skip(not t.translations_enabled(), 'N/A: Nvim not built with ENABLE_TRANSLATIONS')
    local screen
    local cmd = ''
    local build_dir = t.paths.test_build_dir
    local locale_dir = build_dir .. '/share/locale/ja/LC_MESSAGES'

    clear({ env = { LANG = 'ja_JP.UTF-8' } })
    screen = Screen.new(25, 5)

    if is_os('win') then
      if os.execute('chcp 932 > NUL 2>&1') ~= 0 then
        pending('missing japanese language features', function() end)
        return
      else
        cmd = 'chcp 932 > NUL & '
      end
    else
      if not pcall(n.command, 'lang ja_JP.UTF-8') then
        pending('Locale ja_JP.UTF-8 not supported', function() end)
        return
      end
    end

    fn.mkdir(locale_dir, 'p')
    fn.filecopy(build_dir .. '/src/nvim/po/ja.mo', locale_dir .. '/nvim.mo')
    -- "-Es" doesn't read stdin as commands, and the "Entering Ex mode" banner was removed, so
    -- ":print" a translated message via "-S" (silent mode suppresses ":echo" output). #40966
    t.write_file(
      'Xes_ja.vim',
      [[call setline(1, gettext("Entering Ex mode.  Type \"visual\" to go to Normal mode."))]]
        .. '\n'
        .. '.print\n'
    )
    finally(function()
      os.remove('Xes_ja.vim')
      n.rmdir(vim.fs.dirname(locale_dir))
    end)

    cmd = cmd .. '"' .. nvim_prog .. '" -u NONE -i NONE -Es -S Xes_ja.vim'
    command([[call jobstart(']] .. cmd .. [[',{'term':v:true})]])
    screen:expect([[
      ^Exモードに入ります。ノー |
      マルモードに戻るには "vis|
      ual" と入力してください。|
      [Process exited 0]       |
                               |
    ]])
  end)
end)

describe('pager', function()
  local screen

  before_each(function()
    clear()
    screen = Screen.new(35, 8)
    screen:set_default_attr_ids({
      [1] = { bold = true, foreground = Screen.colors.Blue1 },
      [2] = { foreground = Screen.colors.Grey100, background = Screen.colors.Red },
      [3] = {
        foreground = Screen.colors.Grey100,
        background = Screen.colors.Red,
        special = Screen.colors.Yellow,
      },
      [4] = { bold = true, foreground = Screen.colors.SeaGreen4 },
      [5] = { special = Screen.colors.Yellow },
      [6] = { special = Screen.colors.Yellow, bold = true, foreground = Screen.colors.SeaGreen4 },
      [7] = { foreground = Screen.colors.Grey0, background = Screen.colors.Grey100 },
      [8] = { foreground = Screen.colors.Gray90, background = Screen.colors.Grey100 },
      [9] = { foreground = tonumber('0x00000c'), background = Screen.colors.Grey100 },
      [10] = { background = Screen.colors.Grey100, bold = true, foreground = tonumber('0xe5e5ff') },
      [11] = { background = Screen.colors.Grey100, bold = true, foreground = tonumber('0x2b8452') },
      [12] = { bold = true, reverse = true },
      [13] = { foreground = Screen.colors.Grey0 },
      [14] = { foreground = Screen.colors.Grey90 },
      [15] = { foreground = tonumber('0x00000c') },
      [16] = { bold = true, foreground = tonumber('0xe5e5ff') },
      [17] = { bold = true, foreground = tonumber('0x2b8452') },
    })
    command('set more')

    exec_lua(
      '_G.x = ...',
      t.dedent [[
        Lorem ipsum dolor sit amet, consectetur
        adipisicing elit, sed do eiusmod tempor
        incididunt ut labore et dolore magna aliqua.
        Ut enim ad minim veniam, quis nostrud xercitation
        ullamco laboris nisi ut
        aliquip ex ea commodo consequat.
      ]]
    )
  end)

  it('can be quit with echon', function()
    screen:try_resize(25, 5)
    feed(':echon join(map(range(0, &lines*10), "v:val"), "\\n")<cr>')
    screen:expect([[
      0                        |
      1                        |
      2                        |
      3                        |
      {4:-- More --}^               |
    ]])
    feed('q')
    screen:expect([[
      ^                         |
      {1:~                        }|*3
                               |
    ]])
  end)

  it('can be quit with Lua #11224 #16537', function()
    screen:try_resize(40, 5)
    feed(':lua for i=0,10 do print(i) end<cr>')
    screen:expect([[
      0                                       |
      1                                       |
      2                                       |
      3                                       |
      {4:-- More --}^                              |
    ]])
    feed('q')
    screen:expect([[
      ^                                        |
      {1:~                                       }|*3
                                              |
    ]])
    feed(':mess<cr>')
    screen:expect([[
      0                                       |
      1                                       |
      2                                       |
      3                                       |
      {4:-- More --}^                              |
    ]])
    feed('G')
    screen:expect([[
      7                                       |
      8                                       |
      9                                       |
      10                                      |
      {4:Press ENTER or type command to continue}^ |
    ]])
    feed('<cr>')
  end)

  it('handles wrapped lines with line scroll', function()
    feed(':lua error(_G.x)<cr>')
    screen:expect([[
      {2:E5108: Lua: [string ":lua"]:1: Lore}|
      {2:m ipsum dolor sit amet, consectetur}|
                                         |
      {2:adipisicing elit, sed do eiusmod te}|
      {2:mpor}                               |
      {2:incididunt ut labore et dolore magn}|
      {2:a aliqua.}                          |
      {4:-- More --}^                         |
    ]])

    feed('j')
    screen:expect([[
      {2:m ipsum dolor sit amet, consectetur}|
                                         |
      {2:adipisicing elit, sed do eiusmod te}|
      {2:mpor}                               |
      {2:incididunt ut labore et dolore magn}|
      {2:a aliqua.}                          |
      {2:Ut enim ad minim veniam, quis nostr}|
      {4:-- More --}^                         |
    ]])

    feed('k')
    screen:expect([[
      {2:E5108: Lua: [string ":lua"]:1: Lore}|
      {2:m ipsum dolor sit amet, consectetur}|
                                         |
      {2:adipisicing elit, sed do eiusmod te}|
      {2:mpor}                               |
      {2:incididunt ut labore et dolore magn}|
      {2:a aliqua.}                          |
      {4:-- More --}^                         |
    ]])

    feed('j')
    screen:expect([[
      {2:m ipsum dolor sit amet, consectetur}|
                                         |
      {2:adipisicing elit, sed do eiusmod te}|
      {2:mpor}                               |
      {2:incididunt ut labore et dolore magn}|
      {2:a aliqua.}                          |
      {2:Ut enim ad minim veniam, quis nostr}|
      {4:-- More --}^                         |
    ]])
  end)

  it('handles wrapped lines with page scroll', function()
    feed(':lua error(_G.x)<cr>')
    screen:expect([[
      {2:E5108: Lua: [string ":lua"]:1: Lore}|
      {2:m ipsum dolor sit amet, consectetur}|
                                         |
      {2:adipisicing elit, sed do eiusmod te}|
      {2:mpor}                               |
      {2:incididunt ut labore et dolore magn}|
      {2:a aliqua.}                          |
      {4:-- More --}^                         |
    ]])
    feed('d')
    screen:expect([[
      {2:mpor}                               |
      {2:incididunt ut labore et dolore magn}|
      {2:a aliqua.}                          |
      {2:Ut enim ad minim veniam, quis nostr}|
      {2:ud xercitation}                     |
      {2:ullamco laboris nisi ut}            |
      {2:aliquip ex ea commodo consequat.}   |
      {4:-- More --}^                         |
    ]])
    feed('u')
    screen:expect([[
      {2:E5108: Lua: [string ":lua"]:1: Lore}|
      {2:m ipsum dolor sit amet, consectetur}|
                                         |
      {2:adipisicing elit, sed do eiusmod te}|
      {2:mpor}                               |
      {2:incididunt ut labore et dolore magn}|
      {2:a aliqua.}                          |
      {4:-- More --}^                         |
    ]])
    feed('d')
    screen:expect([[
      {2:mpor}                               |
      {2:incididunt ut labore et dolore magn}|
      {2:a aliqua.}                          |
      {2:Ut enim ad minim veniam, quis nostr}|
      {2:ud xercitation}                     |
      {2:ullamco laboris nisi ut}            |
      {2:aliquip ex ea commodo consequat.}   |
      {4:-- More --}^                         |
    ]])
  end)

  it('handles wrapped lines with line scroll and MsgArea highlight', function()
    command('hi MsgArea guisp=Yellow')

    feed(':lua error(_G.x)<cr>')
    screen:expect([[
      {3:E5108: Lua: [string ":lua"]:1: Lore}|
      {3:m ipsum dolor sit amet, consectetur}|
      {5:                                   }|
      {3:adipisicing elit, sed do eiusmod te}|
      {3:mpor}{5:                               }|
      {3:incididunt ut labore et dolore magn}|
      {3:a aliqua.}{5:                          }|
      {6:-- More --}{5:^                         }|
    ]])

    feed('j')
    screen:expect([[
      {3:m ipsum dolor sit amet, consectetur}|
      {5:                                   }|
      {3:adipisicing elit, sed do eiusmod te}|
      {3:mpor}{5:                               }|
      {3:incididunt ut labore et dolore magn}|
      {3:a aliqua.}{5:                          }|
      {3:Ut enim ad minim veniam, quis nostr}|
      {6:-- More --}{5:^                         }|
    ]])

    feed('k')
    screen:expect([[
      {3:E5108: Lua: [string ":lua"]:1: Lore}|
      {3:m ipsum dolor sit amet, consectetur}|
      {5:                                   }|
      {3:adipisicing elit, sed do eiusmod te}|
      {3:mpor}{5:                               }|
      {3:incididunt ut labore et dolore magn}|
      {3:a aliqua.}{5:                          }|
      {6:-- More --}{5:^                         }|
    ]])

    feed('j')
    screen:expect([[
      {3:m ipsum dolor sit amet, consectetur}|
      {5:                                   }|
      {3:adipisicing elit, sed do eiusmod te}|
      {3:mpor}{5:                               }|
      {3:incididunt ut labore et dolore magn}|
      {3:a aliqua.}{5:                          }|
      {3:Ut enim ad minim veniam, quis nostr}|
      {6:-- More --}{5:^                         }|
    ]])
  end)

  it('handles wrapped lines with page scroll and MsgArea highlight', function()
    command('hi MsgArea guisp=Yellow')
    feed(':lua error(_G.x)<cr>')
    screen:expect([[
      {3:E5108: Lua: [string ":lua"]:1: Lore}|
      {3:m ipsum dolor sit amet, consectetur}|
      {5:                                   }|
      {3:adipisicing elit, sed do eiusmod te}|
      {3:mpor}{5:                               }|
      {3:incididunt ut labore et dolore magn}|
      {3:a aliqua.}{5:                          }|
      {6:-- More --}{5:^                         }|
    ]])
    feed('d')
    screen:expect([[
      {3:mpor}{5:                               }|
      {3:incididunt ut labore et dolore magn}|
      {3:a aliqua.}{5:                          }|
      {3:Ut enim ad minim veniam, quis nostr}|
      {3:ud xercitation}{5:                     }|
      {3:ullamco laboris nisi ut}{5:            }|
      {3:aliquip ex ea commodo consequat.}{5:   }|
      {6:-- More --}{5:^                         }|
    ]])
    feed('u')
    screen:expect([[
      {3:E5108: Lua: [string ":lua"]:1: Lore}|
      {3:m ipsum dolor sit amet, consectetur}|
      {5:                                   }|
      {3:adipisicing elit, sed do eiusmod te}|
      {3:mpor}{5:                               }|
      {3:incididunt ut labore et dolore magn}|
      {3:a aliqua.}{5:                          }|
      {6:-- More --}{5:^                         }|
    ]])
    feed('d')
    screen:expect([[
      {3:mpor}{5:                               }|
      {3:incididunt ut labore et dolore magn}|
      {3:a aliqua.}{5:                          }|
      {3:Ut enim ad minim veniam, quis nostr}|
      {3:ud xercitation}{5:                     }|
      {3:ullamco laboris nisi ut}{5:            }|
      {3:aliquip ex ea commodo consequat.}{5:   }|
      {6:-- More --}{5:^                         }|
    ]])
  end)

  it('preserves MsgArea highlighting after more prompt', function()
    screen:try_resize(70, 6)
    command('hi MsgArea guisp=Yellow')
    command('map x Lorem ipsum labore et dolore magna aliqua')
    command('map y adipisicing elit')
    command('map z incididunt ut')
    command('map a labore et dolore')
    command('map b ex ea commodo')
    command('map xx yy')
    command('map xy yz')
    feed(':map<cr>')
    screen:expect([[
      {5:   a             labore et dolore                                     }|
      {5:   b             ex ea commodo                                        }|
      {5:   xy            yz                                                   }|
      {5:   xx            yy                                                   }|
      {5:   x             Lorem ipsum labore et dolore magna aliqua            }|
      {6:-- More --}{5:^                                                            }|
    ]])
    feed('j')
    screen:expect([[
      {5:   b             ex ea commodo                                        }|
      {5:   xy            yz                                                   }|
      {5:   xx            yy                                                   }|
      {5:   x             Lorem ipsum labore et dolore magna aliqua            }|
      {5:   y             adipisicing elit                                     }|
      {6:-- More --}{5:^                                                            }|
    ]])
    feed('j')
    screen:expect([[
      {5:   xy            yz                                                   }|
      {5:   xx            yy                                                   }|
      {5:   x             Lorem ipsum labore et dolore magna aliqua            }|
      {5:   y             adipisicing elit                                     }|
      {5:   z             incididunt ut                                        }|
      {6:Press ENTER or type command to continue}{5:^                               }|
    ]])
  end)

  it('clears "-- more --" message', function()
    command('hi MsgArea guisp=Yellow blend=10')
    feed(':echon join(range(20), "\\n")<cr>')
    screen:expect([[
      {13:0}{14:                                  }|
      {15:1}{16:                                  }|
      {15:2}{16:                                  }|
      {15:3}{16:                                  }|
      {15:4}{16:                                  }|
      {15:5}{16:                                  }|
      {15:6}{16:                                  }|
      {17:--}{14: }{17:More}{14: }{17:--}{14:^                         }|
    ]])

    feed('j')
    screen:expect([[
      {13:1}{14:                                  }|
      {15:2}{16:                                  }|
      {15:3}{16:                                  }|
      {15:4}{16:                                  }|
      {15:5}{16:                                  }|
      {15:6}{16:                                  }|
      {15:7}{16:                                  }|
      {17:--}{14: }{17:More}{14: }{17:--}{14:^                         }|
    ]])

    feed('k')
    screen:expect([[
      {13:0}{14:                                  }|
      {15:1}{16:                                  }|
      {15:2}{16:                                  }|
      {15:3}{16:                                  }|
      {15:4}{16:                                  }|
      {15:5}{16:                                  }|
      {15:6}{16:                                  }|
      {17:--}{14: }{17:More}{14: }{17:--}{14:^                         }|
    ]])

    feed('j')
    screen:expect([[
      {13:1}{14:                                  }|
      {15:2}{16:                                  }|
      {15:3}{16:                                  }|
      {15:4}{16:                                  }|
      {15:5}{16:                                  }|
      {15:6}{16:                                  }|
      {15:7}{16:                                  }|
      {17:--}{14: }{17:More}{14: }{17:--}{14:^                         }|
    ]])
  end)

  it('with :!cmd does not crash on resize', function()
    skip(fn.executable('sleep') == 0, 'missing "sleep" command')
    feed(':!sleep 1<cr>')
    screen:expect([[
                                         |
      {1:~                                  }|*4
      {12:                                   }|
      :!sleep 1                          |
                                         |
    ]])

    -- not processed while command is executing
    async_meths.nvim_ui_try_resize(35, 5)

    -- TODO(bfredl): ideally it should be processed just
    -- before the "press ENTER" prompt though
    screen:expect([[
                                         |
      {1:~                                  }|*2
      {12:                                   }|
      :!sleep 1                          |
                                         |
      {4:Press ENTER or type command to cont}|
      {4:inue}^                               |
    ]])

    feed('<cr>')
    screen:expect([[
      ^                                   |
      {1:~                                  }|*3
                                         |
    ]])
  end)

  it('can be resized', function()
    feed(':lua error(_G.x)<cr>')
    screen:expect([[
      {2:E5108: Lua: [string ":lua"]:1: Lore}|
      {2:m ipsum dolor sit amet, consectetur}|
                                         |
      {2:adipisicing elit, sed do eiusmod te}|
      {2:mpor}                               |
      {2:incididunt ut labore et dolore magn}|
      {2:a aliqua.}                          |
      {4:-- More --}^                         |
    ]])

    -- responds to resize, but text is not reflowed
    screen:try_resize(45, 5)
    screen:expect([[
      {2:adipisicing elit, sed do eiusmod te}          |
      {2:mpor}                                         |
      {2:incididunt ut labore et dolore magn}          |
      {2:a aliqua.}                                    |
      {4:-- More --}^                                   |
    ]])

    -- can create empty space, as the command hasn't output the text below yet.
    -- text is not reflowed; existing lines get cut
    screen:try_resize(30, 12)
    screen:expect([[
      :lua error(_G.x)              |
      {2:E5108: Lua: [string ":lua"]:1:}|
      {2:m ipsum dolor sit amet, consec}|
      {2:tetur}                         |
      {2:adipisicing elit, sed do eiusm}|
      {2:mpore}                         |
      {2:incididunt ut labore et dolore}|
      {2:a aliqua.}                     |
                                    |*3
      {4:-- More --}^                    |
    ]])

    -- continues in a mostly consistent state, but only new lines are
    -- wrapped at the new screen size.
    feed('<cr>')
    screen:expect([[
      {2:E5108: Lua: [string ":lua"]:1:}|
      {2:m ipsum dolor sit amet, consec}|
      {2:tetur}                         |
      {2:adipisicing elit, sed do eiusm}|
      {2:mpore}                         |
      {2:incididunt ut labore et dolore}|
      {2:a aliqua.}                     |
      {2:Ut enim ad minim veniam, quis }|
      {2:nostrud xercitation}           |
      {2:ullamco laboris nisi ut}       |
      {2:aliquip ex ea commodo consequa}|
      {4:-- More --}^                    |
    ]])

    feed('<cr>')
    screen:expect([[
      {2:m ipsum dolor sit amet, consec}|
      {2:tetur}                         |
      {2:adipisicing elit, sed do eiusm}|
      {2:mpore}                         |
      {2:incididunt ut labore et dolore}|
      {2:a aliqua.}                     |
      {2:Ut enim ad minim veniam, quis }|
      {2:nostrud xercitation}           |
      {2:ullamco laboris nisi ut}       |
      {2:aliquip ex ea commodo consequa}|
      {2:t.}                            |
      {4:-- More --}^                    |
    ]])

    feed('q')
    screen:expect([[
      ^                              |
      {1:~                             }|*10
                                    |
    ]])
  end)

  it('with cmdheight=0 does not crash with g<', function()
    command('set cmdheight=0')
    feed(':ls<cr>')
    screen:expect([[
                                         |
      {1:~                                  }|
      {12:                                   }|
      :ls                                |
        1 %a   "[No Name]"               |
           line 1                        |
      {4:Press ENTER or type command to cont}|
      {4:inue}^                               |
    ]])

    feed('<cr>')
    screen:expect([[
      ^                                   |
      {1:~                                  }|*7
    ]])

    feed('g<lt>')
    screen:expect([[
                                         |
      {1:~                                  }|
      {12:                                   }|
      :ls                                |
        1 %a   "[No Name]"               |
           line 1                        |
      {4:Press ENTER or type command to cont}|
      {4:inue}^                               |
    ]])

    feed('<cr>')
    screen:expect([[
      ^                                   |
      {1:~                                  }|*7
    ]])
  end)

  it('g< shows blank line from :echo properly', function()
    screen:try_resize(60, 8)
    feed([[:echo 1 | echo "\n" | echo 2<CR>]])
    screen:expect([[
                                                                  |
      {1:~                                                           }|*2
      {12:                                                            }|
      1                                                           |
                                                                  |
      2                                                           |
      {4:Press ENTER or type command to continue}^                     |
    ]])

    feed('<CR>')
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*6
                                                                  |
    ]])

    feed('g<lt>')
    screen:expect([[
                                                                  |
      {1:~                                                           }|
      {12:                                                            }|
      :echo 1 | echo "\n" | echo 2                                |
      1                                                           |
                                                                  |
      2                                                           |
      {4:Press ENTER or type command to continue}^                     |
    ]])

    feed('<CR>')
    screen:expect([[
      ^                                                            |
      {1:~                                                           }|*6
                                                                  |
    ]])
  end)

  it('scrolling works properly when :echo output ends with newline', function()
    screen:try_resize(60, 6)
    feed([[:echo range(100)->join("\n") .. "\n"<CR>]])
    screen:expect([[
      0                                                           |
      1                                                           |
      2                                                           |
      3                                                           |
      4                                                           |
      {4:-- More --}^                                                  |
    ]])
    feed('G')
    screen:expect([[
      96                                                          |
      97                                                          |
      98                                                          |
      99                                                          |
                                                                  |
      {4:Press ENTER or type command to continue}^                     |
    ]])
    for _ = 1, 3 do
      feed('k')
      screen:expect([[
        95                                                          |
        96                                                          |
        97                                                          |
        98                                                          |
        99                                                          |
        {4:-- More --}^                                                  |
      ]])
      feed('k')
      screen:expect([[
        94                                                          |
        95                                                          |
        96                                                          |
        97                                                          |
        98                                                          |
        {4:-- More --}^                                                  |
      ]])
      feed('j')
      screen:expect([[
        95                                                          |
        96                                                          |
        97                                                          |
        98                                                          |
        99                                                          |
        {4:-- More --}^                                                  |
      ]])
      feed('j')
      screen:expect([[
        96                                                          |
        97                                                          |
        98                                                          |
        99                                                          |
                                                                    |
        {4:-- More --}^                                                  |
      ]])
      feed('j')
      screen:expect([[
        96                                                          |
        97                                                          |
        98                                                          |
        99                                                          |
                                                                    |
        {4:Press ENTER or type command to continue}^                     |
      ]])
    end
  end)

  it('scrolling works properly when :!cmd output ends with newline #27902', function()
    screen:try_resize(60, 6)
    api.nvim_set_option_value('shell', testprg('shell-test'), {})
    api.nvim_set_option_value('shellcmdflag', 'REP 100', {})
    api.nvim_set_option_value('shellxquote', '', {}) -- win: avoid extra quotes
    feed([[:!foo<CR>]])
    screen:expect([[
      96: foo                                                     |
      97: foo                                                     |
      98: foo                                                     |
      99: foo                                                     |
                                                                  |
      {4:Press ENTER or type command to continue}^                     |
    ]])
    for _ = 1, 3 do
      feed('k')
      screen:expect([[
        95: foo                                                     |
        96: foo                                                     |
        97: foo                                                     |
        98: foo                                                     |
        99: foo                                                     |
        {4:-- More --}^                                                  |
      ]])
      feed('k')
      screen:expect([[
        94: foo                                                     |
        95: foo                                                     |
        96: foo                                                     |
        97: foo                                                     |
        98: foo                                                     |
        {4:-- More --}^                                                  |
      ]])
      feed('j')
      screen:expect([[
        95: foo                                                     |
        96: foo                                                     |
        97: foo                                                     |
        98: foo                                                     |
        99: foo                                                     |
        {4:-- More --}^                                                  |
      ]])
      feed('j')
      screen:expect([[
        96: foo                                                     |
        97: foo                                                     |
        98: foo                                                     |
        99: foo                                                     |
                                                                    |
        {4:-- More --}^                                                  |
      ]])
      feed('j')
      screen:expect([[
        96: foo                                                     |
        97: foo                                                     |
        98: foo                                                     |
        99: foo                                                     |
                                                                    |
        {4:Press ENTER or type command to continue}^                     |
      ]])
    end
  end)
end)

it('pager works in headless mode with UI attached', function()
  clear()
  local child_server = assert(n.new_pipename())
  fn.jobstart({ nvim_prog, '--clean', '--headless', '--listen', child_server })
  retry(nil, nil, function()
    neq(nil, vim.uv.fs_stat(child_server))
  end)

  local child_session = n.connect(child_server)
  local child_screen = Screen.new(40, 6, nil, child_session)
  child_screen._default_attr_ids = nil -- TODO: unskip with new color scheme

  child_session:notify('nvim_command', [[echo range(100)->join("\n")]])
  child_screen:expect([[
    0                                       |
    1                                       |
    2                                       |
    3                                       |
    4                                       |
    -- More --^                              |
  ]])

  child_session:request('nvim_input', 'G')
  child_screen:expect([[
    95                                      |
    96                                      |
    97                                      |
    98                                      |
    99                                      |
    Press ENTER or type command to continue^ |
  ]])

  child_session:request('nvim_input', 'g')
  child_screen:expect([[
    0                                       |
    1                                       |
    2                                       |
    3                                       |
    4                                       |
    -- More --^                              |
  ]])
end)

describe('progress-message', function()
  local screen

  local function setup_autocmd(pattern)
    exec_lua(function()
      local grp = vim.api.nvim_create_augroup('ProgressListener', { clear = true })
      _G.progress_autocmd_result = nil
      vim.api.nvim_create_autocmd('Progress', {
        pattern = pattern,
        group = grp,
        callback = function(ev)
          _G.progress_autocmd_result = ev.data
        end,
      })
    end)
  end

  local function assert_progress_autocmd(expected, context)
    local progress_autocmd_result = exec_lua(function()
      return _G.progress_autocmd_result
    end)
    eq(expected, progress_autocmd_result, context)
    exec_lua(function()
      _G.progress_autocmd_result = nil
    end)
  end

  local function setup_screen(with_ext_msg)
    if with_ext_msg then
      screen = Screen.new(25, 5, { ext_messages = true })
      screen:add_extra_attr_ids {
        [100] = { undercurl = true, special = Screen.colors.Red },
        [101] = { foreground = Screen.colors.Magenta1, bold = true },
        [102] = { foreground = Screen.colors.NvimDarkGreen },
      }
    else
      screen = Screen.new(40, 5)
    end
  end

  before_each(function()
    clear()
    setup_screen(true)
    setup_autocmd()
  end)

  it('emitted by nvim_echo', function()
    local id = api.nvim_echo(
      { { 'test-message' } },
      true,
      { kind = 'progress', title = 'testsuit', percent = 10, status = 'running', source = 'tests' }
    )

    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = {
            { 'testsuit', 6, 'MoreMsg' },
            { ': ' },
            { ' 10% ', 19, 'WarningMsg' },
            { 'test-message' },
          },
          history = true,
          id = 1,
          kind = 'progress',
        },
      },
    })
    assert_progress_autocmd({
      text = { 'test-message' },
      percent = 10,
      source = 'tests',
      status = 'running',
      title = 'testsuit',
      id = 1,
      data = {},
    }, 'progress autocmd receives progress messages')

    -- can update progress messages
    api.nvim_echo({ { 'test-message-updated' } }, true, {
      id = id,
      kind = 'progress',
      source = 'tests',
      title = 'TestSuit',
      percent = 50,
      status = 'running',
    })
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = {
            { 'TestSuit', 6, 'MoreMsg' },
            { ': ' },
            { ' 50% ', 19, 'WarningMsg' },
            { 'test-message-updated' },
          },
          history = true,
          id = 1,
          kind = 'progress',
        },
      },
    })

    assert_progress_autocmd({
      text = { 'test-message-updated' },
      percent = 50,
      source = 'tests',
      status = 'running',
      title = 'TestSuit',
      id = 1,
      data = {},
    }, 'Progress autocmd receives progress update')

    -- success status
    api.nvim_echo(
      { { 'test-message (success)' } },
      true,
      { kind = 'progress', source = 'tests', title = 'TestSuit', percent = 100, status = 'success' }
    )
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = {
            { 'TestSuit', 102, 'OkMsg' },
            { ': ' },
            { '100% ', 19, 'WarningMsg' },
            { 'test-message (success)' },
          },
          history = true,
          id = 2,
          kind = 'progress',
        },
      },
    })

    -- failed status
    api.nvim_echo(
      { { 'test-message (fail)' } },
      true,
      { kind = 'progress', source = 'tests', title = 'TestSuit', percent = 35, status = 'failed' }
    )
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = {
            { 'TestSuit', 9, 'ErrorMsg' },
            { ': ' },
            { ' 35% ', 19, 'WarningMsg' },
            { 'test-message (fail)' },
          },
          history = true,
          id = 3,
          kind = 'progress',
        },
      },
    })

    -- cancel status
    api.nvim_echo(
      { { 'test-message (cancel)' } },
      true,
      { kind = 'progress', source = 'tests', title = 'TestSuit', percent = 30, status = 'cancel' }
    )
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = {
            { 'TestSuit', 19, 'WarningMsg' },
            { ': ' },
            { ' 30% ', 19, 'WarningMsg' },
            { 'test-message (cancel)' },
          },
          history = true,
          id = 4,
          kind = 'progress',
        },
      },
    })

    -- without title and percent
    api.nvim_echo(
      { { 'test-message (no-tile or percent)' } },
      true,
      { kind = 'progress', source = 'tests', status = 'cancel' }
    )
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = { { 'test-message (no-tile or percent)' } },
          history = true,
          id = 5,
          kind = 'progress',
        },
      },
    })

    -- progress event can filter by source
    setup_autocmd('Tests')
    api.nvim_echo(
      { { 'test-message-updated' } },
      true,
      { id = id, kind = 'progress', source = 'other_source', percent = 80, status = 'running' }
    )
    assert_progress_autocmd(nil, 'No progress message with Tests source yet')

    api.nvim_echo({ { 'test-message-updated' } }, true, {
      id = id,
      kind = 'progress',
      title = 'Title',
      percent = 100,
      status = 'success',
      source = 'Tests',
    })
    assert_progress_autocmd({
      text = { 'test-message-updated' },
      percent = 100,
      source = 'Tests',
      status = 'success',
      title = 'Title',
      id = 1,
      data = {},
    }, 'Progress autocmd receives progress update')
  end)

  it('user-defined data', function()
    api.nvim_echo({ { 'test-message' } }, true, {
      kind = 'progress',
      title = 'TestSuit',
      percent = 10,
      source = 'tests',
      status = 'running',
      data = { test_attribute = 1 },
    })

    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = {
            { 'TestSuit', 6, 'MoreMsg' },
            { ': ' },
            { ' 10% ', 19, 'WarningMsg' },
            { 'test-message' },
          },
          history = true,
          id = 1,
          kind = 'progress',
        },
      },
    })
    assert_progress_autocmd({
      text = { 'test-message' },
      percent = 10,
      source = 'tests',
      status = 'running',
      title = 'TestSuit',
      id = 1,
      data = { test_attribute = 1 },
    }, 'Progress autocmd receives progress messages')
  end)

  it('validation', function()
    -- throws error if title, status, percent, data is used in non progress message
    eq(
      "Conflict: title/source/status/percent/data not allowed with kind='echo'",
      t.pcall_err(api.nvim_echo, { { 'test-message' } }, false, { title = 'TestSuit' })
    )

    eq(
      "Conflict: title/source/status/percent/data not allowed with kind='echo'",
      t.pcall_err(api.nvim_echo, { { 'test-message' } }, false, { status = 'running' })
    )

    eq(
      "Conflict: title/source/status/percent/data not allowed with kind='echo'",
      t.pcall_err(api.nvim_echo, { { 'test-message' } }, false, { percent = 0 })
    )

    eq(
      "Conflict: title/source/status/percent/data not allowed with kind='echo'",
      t.pcall_err(api.nvim_echo, { { 'test-message' } }, false, { data = { tag = 'test' } })
    )

    eq(
      "Conflict: title/source/status/percent/data not allowed with kind='echo'",
      t.pcall_err(api.nvim_echo, { { 'test-message' } }, false, { source = 'tests' })
    )

    -- throws error if anything other then running/success/failed/cancel is used in status
    eq(
      "Invalid 'status': expected success|failed|running|cancel, got live",
      t.pcall_err(
        api.nvim_echo,
        { { 'test-message' } },
        false,
        { kind = 'progress', source = 'tests', status = 'live' }
      )
    )

    -- throws error if parcent is not in 0-100
    eq(
      "Invalid 'percent': out of range",
      t.pcall_err(
        api.nvim_echo,
        { { 'test-message' } },
        false,
        { kind = 'progress', source = 'tests', status = 'running', percent = -1 }
      )
    )

    eq(
      "Invalid 'percent': out of range",
      t.pcall_err(
        api.nvim_echo,
        { { 'test-message' } },
        false,
        { kind = 'progress', source = 'tests', status = 'running', percent = 101 }
      )
    )

    -- throws error if data is not a dictionary
    eq(
      "Invalid 'data': expected Dict, got String",
      t.pcall_err(api.nvim_echo, { { 'test-message' } }, false, {
        kind = 'progress',
        source = 'tests',
        title = 'TestSuit',
        percent = 10,
        status = 'running',
        data = 'test',
      })
    )

    -- throws error if source is not given
    eq(
      "Required: 'opts.source'",
      t.pcall_err(
        api.nvim_echo,
        { { 'test-message' } },
        false,
        { kind = 'progress', status = 'running' }
      )
    )
  end)

  it('gets placed in history', function()
    local id = api.nvim_echo(
      { { 'test-message 10' } },
      true,
      { kind = 'progress', source = 'tests', title = 'TestSuit', percent = 10, status = 'running' }
    )
    eq('TestSuit:  10% test-message 10', exec_capture('messages'))

    api.nvim_echo({ { 'test-message 20' } }, true, {
      id = id,
      kind = 'progress',
      source = 'tests',
      title = 'TestSuit',
      percent = 20,
      status = 'running',
    })
    eq('TestSuit:  10% test-message 10\nTestSuit:  20% test-message 20', exec_capture('messages'))

    api.nvim_echo({ { 'middle msg' } }, true, {})
    eq(
      'TestSuit:  10% test-message 10\nTestSuit:  20% test-message 20\nmiddle msg',
      exec_capture('messages')
    )
    api.nvim_echo({ { 'test-message 30' } }, true, {
      id = id,
      kind = 'progress',
      source = 'tests',
      title = 'TestSuit',
      percent = 30,
      status = 'running',
    })
    eq(
      'TestSuit:  10% test-message 10\nTestSuit:  20% test-message 20\nmiddle msg\nTestSuit:  30% test-message 30',
      exec_capture('messages')
    )

    api.nvim_echo({ { 'test-message 50' } }, true, {
      id = id,
      kind = 'progress',
      source = 'tests',
      title = 'TestSuit',
      percent = 50,
      status = 'running',
    })
    eq(
      'TestSuit:  10% test-message 10\nTestSuit:  20% test-message 20\nmiddle msg\nTestSuit:  30% test-message 30\nTestSuit:  50% test-message 50',
      exec_capture('messages')
    )
  end)

  it('sets msg-id correctly', function()
    local id1 = api.nvim_echo(
      { { 'test-message 10' } },
      true,
      { kind = 'progress', source = 'tests', title = 'TestSuit', percent = 10, status = 'running' }
    )
    eq(1, id1)

    local id2 = api.nvim_echo(
      { { 'test-message 20' } },
      true,
      { kind = 'progress', source = 'tests', title = 'TestSuit', percent = 20, status = 'running' }
    )
    eq(2, id2)

    local id3 = api.nvim_echo({ { 'normal message' } }, true, {})
    eq(3, id3)

    local id4 = api.nvim_echo({ { 'without history' } }, false, {})
    eq(4, id4)

    local id5 = api.nvim_echo(
      { { 'test-message 30' } },
      true,
      { kind = 'progress', source = 'tests', title = 'TestSuit', percent = 30, status = 'running' }
    )
    eq(5, id5)

    -- updating progress message does not create new msg-id
    local id5_update = api.nvim_echo({ { 'test-message 40' } }, true, {
      id = id5,
      kind = 'progress',
      source = 'tests',
      title = 'TestSuit',
      percent = 40,
      status = 'running',
    })
    eq(id5, id5_update)

    local id6 = api.nvim_echo(
      { { 'test-message 30' } },
      true,
      { kind = 'progress', source = 'tests', title = 'TestSuit', percent = 30, status = 'running' }
    )
    eq(6, id6)

    local id7 = api.nvim_echo({ { 'supports str-id' } }, true, {
      id = 'str-id',
      kind = 'progress',
      source = 'tests',
      title = 'TestSuit',
      percent = 30,
      status = 'running',
    })
    eq('str-id', id7)

    -- internal messages are also assigned an ID (and thus advance the next progress ID)
    feed('@@')
    local id8 = api.nvim_echo(
      { { 'test-message 30' } },
      true,
      { kind = 'progress', source = 'tests', title = 'TestSuit', percent = 30, status = 'running' }
    )
    eq(8, id8)
  end)

  it('msg-id is not inherited by the next message #41417', function()
    local fname = 'Xtest_progress_msgid'
    finally(function()
      os.remove(fname)
    end)
    -- The write emits nothing ('msg_silent'), but must still release its msg-id.
    command('silent write ' .. fname)
    feed(':echoerr "boom"<CR>')
    screen:expect({
      messages = {
        {
          content = { { 'boom', 9, 'ErrorMsg' } },
          history = true,
          id = 1,
          kind = 'echoerr',
        },
      },
    })
  end)

  it('accepts caller-defined id (string)', function()
    -- string id works
    local id = api.nvim_echo({ { 'supports str-id' } }, true, {
      id = 'str-id',
      kind = 'progress',
      source = 'tests',
      title = 'TestSuit',
      percent = 30,
      status = 'running',
    })
    eq('str-id', id)

    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = {
            { 'TestSuit', 6, 'MoreMsg' },
            { ': ' },
            { ' 30% ', 19, 'WarningMsg' },
            { 'supports str-id' },
          },
          history = true,
          id = 'str-id',
          kind = 'progress',
        },
      },
    })

    local id_update = api.nvim_echo({ { 'supports str-id updated' } }, true, {
      id = id,
      kind = 'progress',
      source = 'tests',
      title = 'testsuit',
      percent = 40,
      status = 'running',
    })
    eq(id, id_update)
    assert_progress_autocmd({
      text = { 'supports str-id updated' },
      percent = 40,
      source = 'tests',
      status = 'running',
      title = 'testsuit',
      id = 'str-id',
      data = {},
    })
  end)

  it('emitted by slow :write/:read/:edit #41193 #41713', function()
    local fname = 'Xtest_progress_bufwrite'
    finally(function()
      os.remove(fname)
    end)

    -- ":write" faster than `slow_io_ns` does not emit a progress-msg.
    command('write ' .. fname)
    assert_progress_autocmd(nil)

    -- ":read" faster than `slow_io_ns` does not emit a progress-msg.
    command('read ' .. fname)
    assert_progress_autocmd(nil)

    --- Slow :read/:edit (decided by `slow_io_ns()`).
    local function slow_read(cmd)
      return exec_lua(function(fname_, cmd_)
        local out = {}
        vim.api.nvim_create_autocmd('Progress', {
          group = vim.api.nvim_create_augroup('test_slow_read', {}),
          callback = function(ev)
            table.insert(out, ev.data.status)
            out.id = ev.data.id
            -- :bwipeout disallowed (E937) while reading.
            out.wiped = out.wiped or pcall(vim.cmd.bwipe, { bang = true })
          end,
        })

        -- XXX: $NVIM_TEST + v:testing = slow_io_ns() treats all file I/O as "slow".
        vim.v.testing = 1
        vim.cmd[cmd_](fname_)
        vim.v.testing = 0

        return { out[1], out[#out], out.wiped, out.id }
      end, fname, cmd)
    end

    fn.writefile({ 'a', 'b' }, fname)
    local read_id = ('nvim.bufread "%s"'):format(fname)
    eq({ 'running', 'success', false, read_id }, slow_read('edit')) -- Despite 'shortmess' F.
    eq({ 'running', 'success', false, read_id }, slow_read('read'))

    --- Slow :write (decided by `slow_io_ns()`). Writes to a fifo read by `cmd`, if given.
    local function slow_write(cmd, edit_on)
      return exec_lua(function(fname_, cmd_, edit_on_)
        local out = {}
        vim.api.nvim_create_autocmd('Progress', {
          group = vim.api.nvim_create_augroup('test_slow_write', {}),
          callback = function(ev)
            table.insert(out, ev.data.status)
            -- :bwipeout disallowed (E937) while writing.
            out.wiped = out.wiped or pcall(vim.cmd.bwipe, { bang = true })
            if ev.data.status == edit_on_ and not out.edited then
              out.edited = true
              -- Progress handler (naughty) edits the buffer DURING :write.
              vim.api.nvim_buf_set_lines(0, -1, -1, true, { 'not written' })
            end
          end,
        })
        vim.api.nvim_buf_set_lines(0, 0, -1, true, vim.fn['repeat']({ ('x'):rep(99) }, 2000))
        local proc = cmd_
          and vim.system({ 'sh', '-c', ('%s "$1" >/dev/null'):format(cmd_), 'sh', fname_ })

        -- XXX: $NVIM_TEST + v:testing = slow_io_ns() treats all file I/O as "slow".
        vim.v.testing = 1
        local ok, err = pcall(vim.cmd.write, { fname_, bang = true })
        vim.v.testing = 0

        if proc then
          proc:wait()
        end
        return { out[1], out[#out], out.wiped, ok and 'ok' or err:match('E%d+') }
      end, fname, cmd or false, edit_on or false)
    end

    eq({ 'running', 'success', false, 'ok' }, slow_write(nil, 'success'))
    -- Buffer changed after writing: still 'modified'.
    eq(true, api.nvim_get_option_value('modified', {}))
    -- Buffer changed while writing: abort, restore the original file.
    fn.writefile({ 'original' }, fname)
    eq({ 'running', 'failed', false, 'E787' }, slow_write(nil, 'running'))
    eq({ 'original' }, fn.readfile(fname))

    t.skip(t.is_os('win'), 'N/A for Windows') -- Using mkfifo to simulate a write error.
    os.remove(fname)
    fn.system({ 'mkfifo', fname })
    eq({ 'running', 'failed', false, 'E514' }, slow_write('head -c 100000')) -- Write error (EPIPE).
  end)

  it('emitted by ins-completion scan', function()
    fn.writefile({ 'foobar', 'foobaz' }, 'Xdict')
    finally(function()
      os.remove('Xdict')
    end)
    exec_lua(function()
      _G.events = {}
      vim.api.nvim_create_autocmd('Progress', {
        callback = function(ev)
          table.insert(_G.events, ('%s %s'):format(ev.data.id, ev.data.status))
        end,
      })
    end)
    command('set shortmess-=C complete=kXdict')
    -- Ends when scanning ends, regardless of whether popupmenu is open.
    feed('ifoo<C-n>')
    eq({ 'nvim.completion running', 'nvim.completion success' }, exec_lua('return _G.events'))
  end)

  it('tui displays progress message in proper format', function()
    clear()
    setup_screen(false)
    api.nvim_echo(
      { { 'test-message' } },
      true,
      { kind = 'progress', source = 'tests', title = 'TestSuit', percent = 10, status = 'running' }
    )
    screen:expect([[
      ^                                        |
      {1:~                                       }|*3
      {6:TestSuit}: {19: 10% }test-message             |
    ]])
  end)

  it('works with history off', function()
    api.nvim_echo({ { 'test-message' } }, false, {
      kind = 'progress',
      title = 'TestSuit',
      percent = 10,
      source = 'tests',
      status = 'running',
    })

    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = {
            { 'TestSuit', 6, 'MoreMsg' },
            { ': ' },
            { ' 10% ', 19, 'WarningMsg' },
            { 'test-message' },
          },
          id = 1,
          kind = 'progress',
        },
      },
    })

    assert_progress_autocmd({
      text = { 'test-message' },
      percent = 10,
      source = 'tests',
      status = 'running',
      title = 'TestSuit',
      id = 1,
      data = {},
    }, 'progress autocmd receives progress messages')
  end)

  it('can be hidden from cmdline with messagesopt-=progress:c', function()
    exec('set messagesopt-=progress:c')
    api.nvim_echo(
      { { 'test-message: not shown in cmdline' } },
      true,
      { kind = 'progress', source = 'tests', title = 'TestSuite', percent = 10, status = 'running' }
    )
    screen:expect([[
      ^                         |
      {1:~                        }|*4
    ]])

    assert_progress_autocmd({
      text = { 'test-message: not shown in cmdline' },
      percent = 10,
      source = 'tests',
      status = 'running',
      title = 'TestSuite',
      id = 1,
      data = {},
    }, 'progress autocmd still receives progress even with progress messages hidden from cmd')

    exec('set messagesopt+=progress:c')
    api.nvim_echo(
      { { 'test-message: shown in cmdline' } },
      true,
      { kind = 'progress', source = 'tests', title = 'TestSuite', percent = 10, status = 'running' }
    )
    screen:expect({
      grid = [[
        ^                         |
        {1:~                        }|*4
      ]],
      messages = {
        {
          content = {
            { 'TestSuite', 6, 'MoreMsg' },
            { ': ' },
            { ' 10% ', 19, 'WarningMsg' },
            { 'test-message: shown in cmdline' },
          },
          history = true,
          id = 2,
          kind = 'progress',
        },
      },
    })

    assert_progress_autocmd({
      text = { 'test-message: shown in cmdline' },
      percent = 10,
      source = 'tests',
      status = 'running',
      title = 'TestSuite',
      id = 2,
      data = {},
    }, 'progress autocmd still receives progresswith progress messages shown in cmd')
  end)
end)
