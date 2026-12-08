# Packed Generation Format (`units.pack`, WDS-155)

Woods 2.3 introduces an optional single-file packed unit archive (`units.pack`) inside each published generation payload (`payloads/gen-<n>/units.pack`). Packing eliminates thousands of per-unit `open`/`stat`/`rename` syscalls during full extraction and reader scans — especially over FUSE and container bind mounts — while preserving O(1) random access to any unit.

## Rollout modes (`WOODS_UNIT_PACK`)

- `files` (default in 2.3): writes per-unit `<type>/<unit>.json` and `<type>/_index.json` files as in 2.2, keeping full compatibility with `woods-map` and external tools.
- `dual`: writes both per-unit files and `units.pack` in the same generation so mixed readers (`woods` + older `woods-map`) can transition smoothly.
- `packed`: writes `units.pack` directly on full extraction with zero per-unit JSON files on disk.

`Woods::MCP::IndexReader` and `Woods::PublishedIndex` automatically detect `units.pack` on any generation and read units via thread-safe `pread`, falling back to per-unit files when `units.pack` is absent.

## Binary specification (`WDSPACK1`)

All integers are unsigned 64-bit big-endian (`Q>`). All text payloads are strict UTF-8.

```text
+---------------------------------------------------------------+
| Offset 0..7                    Header magic: "WDSPACK1" (8 B) |
+---------------------------------------------------------------+
| Offset 8..footer_offset-1      Concatenated unit JSON bytes   |
|                                (sorted by "<dir>/<filename>") |
+---------------------------------------------------------------+
| Offset footer_offset..         Footer JSON document           |
|   footer_offset+footer_len-1   (UTF-8)                        |
+---------------------------------------------------------------+
| Offset eof-24..eof-17          footer_offset (uint64 BE)      |
| Offset eof-16..eof-9           footer_length (uint64 BE)      |
| Offset eof-8..eof-1            Trailer magic: "1KCAPSDW"      |
+---------------------------------------------------------------+
```

### Footer JSON schema

```json
{
  "version": 1,
  "entries": {
    "models/Post_a1b2c3d4.json": [8, 1420, "9f86d081884c7d65"]
  },
  "indexes": {
    "models": [
      { "identifier": "Post", "type": "model", "file_path": "app/models/post.rb", "namespace": null }
    ]
  }
}
```

- `entries[key]`: `[byte_offset, byte_length, sha256_prefix_16]` where `8 <= byte_offset` and `byte_offset + byte_length <= footer_offset`.
- `indexes[dir]`: exact `_index.json` entry array for each extractor directory.
- Readers must reject symlinks (`O_NOFOLLOW` / `lstat`), verify both magics, verify `footer_offset + footer_length + 24 == file_size`, and verify every span falls inside `[8, footer_offset]`.
