- A controller filter declared unconditionally twice in one file, for example `before_action :x` and later
  `prepend_before_action :x, only: :show`, now records the later declaration's `line`, the one Rails keeps,
  in `metadata[:filters]` and in request flows; when a declaration of that kind and name is conditional or
  deferred (such as an inactive `if false` redeclaration), `file` and `line` are omitted instead of guessing.
