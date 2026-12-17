- Preserve `unless` branch polarity and explicit early returns in `trace_flow`.
  If you use `precompute_flows`, run a full `woods:extract` after upgrading to refresh existing flow documents.
  Incremental extraction can keep old documents for unchanged controllers; on-demand traces do not need this step.
