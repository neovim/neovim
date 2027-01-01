; Variables
(identifier) @variable

((identifier) @constant
  (#lua-match? @constant "^_*[A-Z][A-Z%d_]+$"))

(scope) @module

((scoped_identifier
  (scope) @module
  (identifier) @boolean)
  (#eq? @module "v:")
  (#any-of? @boolean "true" "false"))

((scoped_identifier
  (scope) @module
  (identifier) @constant.builtin)
  (#eq? @module "v:")
  (#any-of? @constant.builtin "null" "none"))

(parameters
  (identifier) @variable.parameter)

(default_parameter
  name: (identifier) @variable.parameter)

(lambda_expression
  (identifier) @variable.parameter
  .
  [
    ","
    "->"
  ])

[
  (option)
  (env_variable)
  (register)
] @variable.builtin

(field_expression
  field: (identifier) @variable.member)

; Functions
(function_declaration
  name: (identifier) @function)

(function_declaration
  name: (scoped_identifier
    (identifier) @function))

(function_declaration
  name: (field_expression
    field: (identifier) @function.method))

(call_expression
  function: (identifier) @function.call)

(call_expression
  function: (scoped_identifier
    (identifier) @function.call))

(call_expression
  function: (field_expression
    field: (identifier) @function.method.call))

(method_expression
  function: (identifier) @function.method.call)

(method_expression
  function: (scoped_identifier
    (identifier) @function.method.call))

; Commands
(command_name) @keyword

; Arguments of some commands
((command
  name: (command_name) @keyword
  arguments: (arguments) @constant)
  (#any-of? @keyword "norm" "norma" "normal"))

((command
  name: (command_name) @keyword
  arguments: (arguments) @string)
  (#any-of? @keyword
    "colo" "color" "colors" "colorsc" "colorsch" "colorsche" "colorschem" "colorscheme"))

((command
  name: (command_name) @keyword
  arguments: (arguments) @string.special)
  (#any-of? @keyword
    "scripte" "scripten" "scriptenc" "scriptenco" "scriptencod" "scriptencodi" "scriptencodin"
    "scriptencoding"))

((command
  name: (command_name) @keyword
  arguments: (arguments) @type)
  (#any-of? @keyword "echoh" "echohl"))

((command
  name: (command_name) @keyword
  arguments: (arguments) @string.special.path)
  (#any-of? @keyword
    "e" "ed" "edi" "edit" "ex" "fin" "find" "vi" "vis" "visu" "visua" "visual" "vie" "view" "so"
    "sou" "sour" "sourc" "source" "ru" "run" "runt" "runti" "runtim" "runtime"))

; `:filetype plugin on`, and `:augroup END` outside of a block. The argument has a
; capture of its own, since tools disagree on whether `#any-of?` checks all nodes.
((command
  name: (command_name) @keyword
  arguments: (arguments) @keyword.modifier)
  (#any-of? @keyword "filet" "filety" "filetyp" "filetype" "aug" "augr" "augro" "augrou" "augroup")
  (#any-of? @keyword.modifier
    "on" "off" "detect" "plugin on" "plugin off" "indent on" "indent off" "plugin indent on"
    "plugin indent off" "indent plugin on" "indent plugin off" "END" "End" "end"))

; Commands that are keywords in other languages, with their abbreviations
((command
  name: (command_name) @keyword.return)
  (#any-of? @keyword.return "retu" "retur" "return" "fini" "finis" "finish"))

((command
  name: (command_name) @keyword.exception)
  (#any-of? @keyword.exception "th" "thr" "thro" "throw"))

((command
  name: (command_name) @keyword.repeat)
  (#any-of? @keyword.repeat "brea" "break" "con" "cont" "conti" "contin" "continu" "continue"))

(command_statement
  defined: (command_name) @function.macro)

(command_statement
  replacement: (arguments) @string)

(command_attribute
  name: (attribute_name) @property)

(command_modifier
  name: (command_name) @keyword.modifier)

(user_command
  name: (command_name) @function.macro)

; Blocks
[
  "if"
  "elseif"
  "else"
  "endif"
] @keyword.conditional

[
  "while"
  "endwhile"
  "for"
  "endfor"
  "in"
] @keyword.repeat

[
  "try"
  "catch"
  "finally"
  "endtry"
] @keyword.exception

[
  "function"
  "endfunction"
] @keyword.function

[
  "augroup"
  "END"
] @keyword

(augroup_name) @module

[
  "range"
  "abort"
  "dict"
  "closure"
] @keyword

(heredoc
  (parameter) @keyword)

; Highlight groups
[
  "clear"
  "default"
  "link"
] @keyword

(hl_group) @type

(hl_key) @property

(hl_value) @constant

"NONE" @constant.builtin

; Syntax
[
  "keyword"
  "match"
  "region"
  "cluster"
  "sync"
  "list"
  "include"
  "case"
  "spell"
  "conceal"
  "foldlevel"
  "iskeyword"
  "on"
  "off"
  "enable"
  "manual"
  "reset"
  "fromstart"
  "ccomment"
  "linecont"
  "grouphere"
  "groupthere"
] @keyword

[
  "minlines"
  "maxlines"
  "lines"
  "linebreaks"
] @property

(syntax_argument
  name: _ @property)

(syntax_region_pattern
  name: _ @property)

(keyword) @string

(pattern_offset) @string.special

(filename) @string.special.path

(value) @constant

; Mappings
(map_argument) @constant.builtin

(keycode) @character.special

(menu_priority) @number

; Autocommands
(au_event) @constant

(au_pattern) @string.special

(au_option) @keyword.modifier

; Options
(option_name) @variable.builtin

(set_value) @string

((set_value) @number
  (#lua-match? @number "^%d+$"))

((set_item
  option: (option_name) @variable.builtin
  value: [
    (identifier) @function
    (scoped_identifier
      (identifier) @function)
    (field_expression
      field: (identifier) @function)
  ])
  (#any-of? @variable.builtin
    "tagfunc" "tfu" "completefunc" "cfu" "omnifunc" "ofu" "operatorfunc" "opfunc" "findfunc" "ffu"
    "thesaurusfunc" "tsrfu" "quickfixtextfunc" "qftf"))

[
  (marker_definition)
  (endmarker)
] @label

[
  (bang)
  "%!"
] @punctuation.special

(range) @constant

(pattern) @string.regexp

(replacement) @string

(flags) @character.special

; Literals
[
  (string_literal)
  (interpolated_string)
] @string

(heredoc
  (body) @string)

(integer_literal) @number

(float_literal) @number.float

(blob_literal) @number

(literal_key) @property

(spread) @punctuation.special

; Operators
; Without their parents: chains like `a .. b .. c` nest deeply, which makes
; patterns for `binary_operation` slow.
[
  "="
  "+="
  "-="
  "*="
  "/="
  "%="
  ".="
  "..="
  "^="
  "+"
  "-"
  "*"
  "/"
  "%"
  "."
  ".."
  "&&"
  "||"
  "??"
  "!"
  "?"
  "&"
  "&vi"
  "&vim"
  "=="
  "==#"
  "==?"
  "!="
  "!=#"
  "!=?"
  ">"
  ">#"
  ">?"
  ">="
  ">=#"
  ">=?"
  "<"
  "<#"
  "<?"
  "<="
  "<=#"
  "<=?"
  "=~"
  "=~#"
  "=~?"
  "!~"
  "!~#"
  "!~?"
] @operator

":" @punctuation.delimiter

(set_item
  ":" @operator)

[
  "is"
  "is#"
  "is?"
  "isnot"
  "isnot#"
  "isnot?"
] @keyword.operator

(ternary_expression
  [
    "?"
    ":"
  ] @keyword.conditional.ternary)

; Punctuation
[
  "("
  ")"
  "["
  "]"
  "{"
  "}"
  "#{"
] @punctuation.bracket

(interpolation
  [
    "{"
    "%{"
    "}"
    "%}"
  ] @punctuation.special)

[
  ","
  ";"
  "|"
] @punctuation.delimiter

(field_expression
  "." @punctuation.delimiter)

; The arrows of a method call and of a lambda separate parts of a construct
"->" @punctuation.delimiter

; Comments
[
  (comment)
  (line_continuation_comment)
] @spell @comment

(shebang) @keyword.directive
