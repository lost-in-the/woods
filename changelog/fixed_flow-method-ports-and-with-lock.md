- Preserve `method: 'with_lock'` on `:transaction` flow operations and render `with_lock` accurately in `FlowDocument`,
  and key `FlowAssembler` visited/cycle tracking by `(unit_id, method_name)` so distinct methods on the same unit are
  expanded rather than dropped or reported as false cycles (while preserving every explicit model-event callback step).
  Users with `precompute_flows` enabled should run one full `woods:extract` after upgrading so untouched controllers
  do not carry forward pre-upgrade flow artifacts.
