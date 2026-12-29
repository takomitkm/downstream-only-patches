# Downstream-only Patches

没合进上游的 diff，0BSD 发布。欢迎 cherry-pick，代我提交都可以，随意，我只是想减少重复劳动。

`archive-downstream.sh` 用于自动从 fork 提取 downstream-only diff 并归档。

## 分支选择规则

- 如果 fork 存在上游没有的分支，只处理这些分支，忽略其他分支（包括 `main`）。
- 如果不存在上游没有的分支，则只处理 fork 的 `main`。
- 所有选中分支均与上游默认分支比较，分别计算 merge-base。
- 如果没有上游独有分支且 fork 没有 `main`，脚本会报错退出。

## 归档结构

目录按 **上游仓库** 的 `owner/repo` 命名，并将 `/` 替换为 `|`。这里的 `owner` 指上游仓库所有者，而非 fork 所有者。

分支名保留原有层级，文件使用 `.diff` 扩展名：

```text
owner|repo/
├── main.diff
└── feature/
    └── example.diff
```

## 收容物（时间顺序）（附链接）

| 收容物 | PR（如有） | 收容原因 |
| --- | --- | --- |
| [`clash-verge-rev\|clash-verge-rev/main.diff`](https://github.com/takomitkm/downstream-only-patches/blob/main/clash-verge-rev%7Cclash-verge-rev/main.diff) | [#8827](https://github.com/clash-verge-rev/clash-verge-rev/pull/8827) | 我怕喝茶，不想留名 |
| [`apache\|couchdb/dirsync-proposal.diff`](https://github.com/takomitkm/downstream-only-patches/blob/main/apache%7Ccouchdb/dirsync-proposal.diff) | — | CouchDB 目录同步（dirsync）提案，尚未合入上游 |
| [`telegramdesktop\|tdesktop/tool-hide-orphan-system-tooltips.py`](https://github.com/takomitkm/downstream-only-patches/blob/main/telegramdesktop%7Ctdesktop/tool-hide-orphan-system-tooltips.py) | — | Win11 系统 caption 按钮 tooltip 残留的免编译清理脚本（配套工具，非 .diff）；telegramdesktop/tdesktop#30465 被维护者关闭为 system bug，无源码修复 |
