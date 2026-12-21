- Add `Extractors::StateAccessScanner` and emit sparse `metadata[:state_access]` on service and job units to capture
  `initialize_ivars`, `initialize_reads`, `transactions`, `locks`, `reloads`, `database_read_shapes` (`point_lookup` vs
  `scan_or_aggregate`), and `callback_bypassing_writes`.
