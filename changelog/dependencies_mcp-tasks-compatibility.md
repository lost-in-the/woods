- Narrow the `mcp` runtime dependency from `>= 1.2, < 2.0` to `>= 1.2, < 1.14`.
  `mcp` 1.14 routes `tasks/get`, `tasks/update`, and `tasks/cancel` through native SDK dispatch before
  `define_custom_method`, bypassing Woods's durable Tasks extension and raising on a nil native `task_manager`.
  Retaining the `>= 1.2` floor while capping `< 1.14` preserves compatibility until native Tasks dispatch integration
  is independently validated.
