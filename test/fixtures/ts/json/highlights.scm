; Duplicate of ../highlights.scm: same fixture, json/ directory layout; keep both in sync.
[
  (true)
  (false)
] @boolean

(null) @constant.builtin
(number) @number
(pair key: (string) @property)
(pair value: (string) @string)
(array (string) @string)

[
  ","
  ":"
] @punctuation.delimiter

[
  "["
  "]"
  "{"
  "}"
] @punctuation.bracket

(escape_sequence) @string.escape
