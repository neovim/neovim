(h1
  (delimiter) @markup.heading.1.delimiter
  (heading) @markup.heading.1)

(h2
  (delimiter) @markup.heading.2.delimiter
  (heading) @markup.heading.2)

(h3
  (heading) @markup.heading.3)

(h4
  (heading) @markup.heading.4)

(column_heading
  (heading) @markup.heading.5)

; Table header: block starting with a tab-separated column_heading (see tree-sitter-vimdoc README).
(block
  .
  (line
    (column_heading
      (heading) @markup.underline
      (#lua-match? @markup.underline "%S\t")))
  .
  (line))

(column_heading
  (delimiter) @markup.heading.5
  (#set! conceal ""))

(tag
  "*" @label
  (#set! conceal ""))

(tag
  text: (_) @label)

(taglink
  "|" @markup.link
  (#set! conceal ""))

(taglink
  text: (_) @markup.link)

(optionlink
  text: (_) @markup.link)

(codespan
  "`" @markup.raw
  (#set! conceal ""))

(codespan
  text: (_) @markup.raw)

((codeblock) @markup.raw.block
  (#set! priority 90))

(codeblock
  ">" @markup.raw
  (#set! conceal ""))

(codeblock
  (language) @label
  (#set! conceal ""))

(block
  "<" @markup.raw
  (#set! conceal ""))

(line_li
  "<" @markup.raw
  (#set! conceal ""))

(argument) @variable.parameter

(optional) @variable.parameter

(keycode) @string.special

((url) @string.special.url
  (#set! @string.special.url url @string.special.url))

(modeline) @keyword.directive

((note) @comment.note
  (#any-of? @comment.note "Note:" "NOTE:" "Notes:"))

((note) @comment.warning
  (#any-of? @comment.warning "Warning:" "WARNING:"))

((note) @comment.error
  (#any-of? @comment.error "Deprecated:" "DEPRECATED:"))
