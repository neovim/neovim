[
  (if_statement)
  (try_statement)
] @match.scope

[
  (while_loop)
  (for_loop)
] @match.scope.loop

(function_definition) @match.scope.function

[
  "if"
  "elseif"
  "else"
  "endif"
  "while"
  "endwhile"
  "for"
  "endfor"
  "try"
  "catch"
  "finally"
  "endtry"
  "function"
  "endfunction"
] @match

(augroup_statement
  "augroup" @match
  .
  name: (_)
  "END" @match) @match.scope

(heredoc
  (marker_definition) @match
  (endmarker) @match) @match.scope

[
  "while"
  "endwhile"
  "for"
  "endfor"
] @match.loop

((command_name) @match.loop
  (#any-of? @match.loop "brea" "break" "con" "cont" "conti" "contin" "continu" "continue"))

[
  "function"
  "endfunction"
] @match.function

((command_name) @match.function
  (#any-of? @match.function "retu" "retur" "return"))
