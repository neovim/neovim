; Embedded scripts, as a heredoc or on one line.
; The commands (and their abbreviations) are a closed list.
(command
  name: (command_name) @_name
  [
    (heredoc
      (body) @injection.content)
    (arguments) @injection.content
  ]
  (#any-of? @_name "lua" "=")
  (#set! injection.language "lua"))

(command
  name: (command_name) @_name
  [
    (heredoc
      (body) @injection.content)
    (arguments) @injection.content
  ]
  (#any-of? @_name "py" "pyt" "pyth" "pytho" "python" "py3" "python3" "pyx" "pythonx")
  (#set! injection.language "python"))

(command
  name: (command_name) @_name
  [
    (heredoc
      (body) @injection.content)
    (arguments) @injection.content
  ]
  (#any-of? @_name "rub" "ruby")
  (#set! injection.language "ruby"))

(command
  name: (command_name) @_name
  [
    (heredoc
      (body) @injection.content)
    (arguments) @injection.content
  ]
  (#any-of? @_name "pe" "per" "perl")
  (#set! injection.language "perl"))
