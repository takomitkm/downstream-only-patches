仓库的命名规则：`owner/repo` → `owner|repo`

每个上游仓库对应一个目录，目录内按 fork 分支保存独立的 downstream-only patch：

```text
owner|repo/
├── main.patch
├── dev.patch
└── feature/
    └── example.patch
```

| 收容物（时间顺序） | PR（如有） | 收容原因 |
| --- | --- | --- |
| `clash-verge-rev\|clash-verge-rev/main.diff` | [#8827](https://github.com/clash-verge-rev/clash-verge-rev/pull/8827) | 上游 PR 已关闭未合并，保留下游实现 |
