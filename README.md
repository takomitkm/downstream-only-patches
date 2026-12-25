没合进上游的diff，0BSD发布，欢迎cherry pick，代我提交都可以，随意，我只是想减少重复劳动
archive-downstream.sh 是自动从repo提取出diff上传的脚本

仓库的命名规则：`owner/repo` → `owner|repo`

每个上游仓库对应一个目录，目录内按 fork 分支保存独立的 downstream-only patch：

```text
owner|repo/
├── main.diff
├── dev.diff
└── feature/
    └── example.diff
```

| 收容物（时间顺序）（附链接） | PR（如有） | 收容原因 |
| --- | --- | --- |
| [`clash-verge-rev\|clash-verge-rev/main.diff`](https://github.com/takomitkm/downstream-only-patches/blob/main/clash-verge-rev%7Cclash-verge-rev/main.diff) | [#8827](https://github.com/clash-verge-rev/clash-verge-rev/pull/8827) | 我怕喝茶，不想留名 |
