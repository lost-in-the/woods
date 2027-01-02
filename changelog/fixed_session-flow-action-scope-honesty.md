- Scope `SessionTracer::SessionFlowAssembler` async side effects to action-reachable jobs and mailers when precomputed
  flows exist (`scope: :action`, rendered as `possible side effect of <step>`), and explicitly label fallback
  controller-wide dependencies (`scope: :controller`, rendered as `controller-level dependency of <step>`).
