- Add `Extractors::StateAccessScanner` and emit sparse `metadata[:state_access]` on service and job units to capture
  syntactic `initialize_ivars` and static method-name candidates (`initialize_read_candidates`,
  `transaction_candidates`, `lock_candidates`, `reload_candidates`, `read_shape_candidates`, and
  `callback_bypassing_write_candidates`).
