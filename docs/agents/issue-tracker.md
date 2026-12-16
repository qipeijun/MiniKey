# 本地Markdown任务跟踪

每个功能使用独立目录 `.scratch/<feature-slug>/`。

- 需求规格存放在 `spec.md`。
- 实施任务存放在 `issues/<NN>-<slug>.md`，从 `01` 开始编号，每个任务一个文件。
- 在任务文件顶部用 `Status:` 记录分流状态，取值见 [分流标签](triage-labels.md)。
- 在文件末尾的 `## Comments` 下追加讨论记录。

发布时按需创建目录和对应文件。读取时按文件路径或当前功能下的任务编号查找。

## Wayfinder

- 在 `.scratch/<effort>/map.md` 中维护 Notes、Decisions-so-far 和 Fog。
- 每个子任务使用 `issues/NN-<slug>.md`，正文写明待解决的问题。
- `Type:` 使用 `research`、`prototype`、`grilling` 或 `task`。
- Wayfinder子任务单独使用 `Status: claimed` 表示已认领，`Status: resolved` 表示已解决。
- 用 `Blocked by: 01, 02` 列出前置任务。全部前置任务已解决后才能开始。
- 按编号选择首个未解决、未认领且无阻塞的任务，先保存认领状态再开始工作。
- 完成后将答案追加到 `## Answer`，标记为已解决，并将摘要和链接写回地图的 Decisions-so-far。
