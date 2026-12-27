[
  (if_statement)
  (do_statement)
] @match.scope

[
  (while_statement)
  (for_statement)
  (repeat_statement)
] @match.scope.loop

[
  (function_declaration)
  (function_definition)
] @match.scope.function

[
  "function"
  "if"
  "elseif"
  "else"
  "for"
  "while"
  "end"
  "repeat"
  "until"
] @match

(do_statement
  "do" @match)

(comment
  "[[" @match
  "]]" @match) @match.scope

(while_statement
  [
    "while"
    "do"
    "end"
  ] @match.loop)

(for_statement
  [
    "for"
    "do"
    "end"
  ] @match.loop)

(repeat_statement
  [
    "repeat"
    "until"
  ] @match.loop)

(break_statement) @match.loop

(function_declaration
  "end" @match.function)

(function_definition
  "end" @match.function)

[
  "function"
  "return"
] @match.function
