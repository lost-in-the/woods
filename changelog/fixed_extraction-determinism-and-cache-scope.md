- Filter stale pre-reload classes from `ModelExtractor#discoverable_classes` and `ModelNameCache`, exclude `HABTM_*`
  join models from `ModelNameCache`, fall back to real source parsing when `GraphQLExtractor` runtime reflection raises,
  and scope `CacheStoreCalls` local variable bindings lexically per method and block.
