- One full `bin/rails woods:extract` after upgrading to 2.2.0 refreshes all extraction improvements that an
  incremental run applies only to re-extracted units (individual details follow below where schemas change):
  - Model callback `side_effects`/`analysis_status` and state machine `transition_callbacks` now follow the
    method body Ruby dispatches, including prepended overrides and `super` chains (#1118, #1140).
  - Compact class and module declarations inside their own namespace module publish their real constant
    identifiers (#1120).
  - Controller `action_sources` record `super_source` and `column` so request flows follow dispatched action
    bodies and `super` calls (#1121).
  - Model `scopes` entries record `confidence` and verified scope ownership (#1122).
  - Method tables (`metadata.methods`) include wrapped, conditional and block definitions with `candidate`
    markers for path-dependent definitions (#1126).
  - Normalized AST traversal keeps every evaluated child expression and nested enqueue operation, refreshing
    precomputed flows, callback `operations`, method effects and call graphs (#1133).
  - Controller and mailer `metadata.filters` publish the narrowed `only` scope of stacked filters and the later
    `line` of redeclared filters, keeping request flows aligned with Rails (#1153).
