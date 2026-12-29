; Only code blocks which are closed with "<".
(block
  (line
    (codeblock
      ">" @match))
  .
  "<" @match) @match.scope

(line_li
  [
    (codeblock
      ">" @match)
    (line
      (codeblock
        ">" @match))
  ]
  .
  "<" @match) @match.scope
