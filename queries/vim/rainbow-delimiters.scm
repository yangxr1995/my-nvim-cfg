;;; Local override for rainbow-delimiters.nvim's queries/vim/rainbow-delimiters.scm.
;;; Newer tree-sitter-vim fixed `dictionnary` -> `dictionary` (`dictionnary_entry`
;;; -> `dictionary_entry`) and introduced proper `parenthesized_expression` nodes
;;; (removing bare `"("` / `")"` children from unary/binary/ternary operations),
;;; breaking rainbow-delimiters.nvim's older vim query.
;;; Safe to remove once upstream rainbow-delimiters.nvim updates its vim query.

(list
  "[" @delimiter
  "]" @delimiter) @container

(dictionary
  "{" @delimiter
  (dictionary_entry
    ":" @delimiter)?
  "}" @delimiter) @container

(literal_dictionary
  "#{" @delimiter
  (dictionary_entry
    ":" @delimiter)?
  "}" @delimiter) @container

(call_expression
  "(" @delimiter
  ")" @delimiter) @container

(parenthesized_expression
  "(" @delimiter
  ")" @delimiter) @container

(parameters
  "(" @delimiter
  ")" @delimiter) @container

(lambda_expression
  "{" @delimiter
  "}" @delimiter) @container

(index_expression
  "[" @delimiter
  "]" @delimiter) @container

(slice_expression
  "[" @delimiter
  "]" @delimiter) @container
