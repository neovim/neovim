[
  (preproc_if)
  (preproc_ifdef)
] @match.scope

[
  "#if"
  "#ifdef"
  "#ifndef"
  "#elif"
  "#elifdef"
  "#elifndef"
  "#else"
  "#endif"
] @match

(switch_statement) @match.scope.case

(case_statement
  [
    "case"
    "default"
  ] @match.case)
