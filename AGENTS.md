## Agent skills

### Issue tracker

需求和任务按功能存放在本地 `.scratch/` 目录，详见 [任务跟踪规则](docs/agents/issue-tracker.md)。

### Triage labels

任务分流使用5个默认状态，详见 [分流标签](docs/agents/triage-labels.md)。

### Domain docs

采用单一上下文，统一使用根目录的 `GLOSSARY.md` 和 `docs/adr/`，详见 [领域文档规则](docs/agents/domain.md)。

## 构建与发布

用户明确要求“提交构建”时，核对目标版本和远端提交，按[发布流程](docs/development/release.md)手动触发 `release.yml`。跟踪双端构建和发布结果，核对Release对应的提交、两份安装包及校验文件。普通提交不触发发布。
