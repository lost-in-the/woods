- Scope `SessionTracer::SessionFlowAssembler` async side effects to action-proven jobs and mailers when precomputed
  flows exist (`scope: :action`), and explicitly label fallback controller-wide dependencies (`scope: :controller`) so
  unrelated actions no longer claim another action's side effects.
