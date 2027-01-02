- If your index predates route action evidence, run a full `woods:extract` to populate `target_member`.
  Incremental extraction can leave unchanged routes without this field.
  An absent `target_member` on a legacy edge means the action was not captured.
  It does not mean `missing_action`.
