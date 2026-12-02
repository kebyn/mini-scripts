# gh_clean_contributors

基于 `gh` CLI 与 `git` 的 Python 3 零依赖脚本，用于审计 GitHub 账号下所有仓库（含私有仓库）中的 AI Contributors（`claude`、`codex`、`Copilot` 等），清理 Git 历史中的 AI 作者/提交者与 `Co-Authored-By:` 尾注，并刷新 GitHub 仓库主页 `_sidebar` 的 Contributors 缓存。

## 前置条件

- Python 3.10+
- `git`（可选安装 `git-filter-repo` 以加速大仓库历史重写，未安装时自动回退到 `git filter-branch`）
- `gh` CLI 已认证（或已配置包含 `repo`、`workflow` 权限的 `GH_TOKEN` 环境变量）

## 用法

```bash
# 1. 全量审计所有非 Fork / 非归档仓库（含私有仓库）
./clean_contributors.py audit

# 2. 清理指定仓库的 Git 历史（自动改写 AI Author/Committer 并删除匹配 Co-Authored-By 行）
./clean_contributors.py clean --repos owner/repo --author-name kebyn --author-email kebyn@kebyn.cc --backup-dir ./backups

# 3. 仅清理指定邮箱的本地提交（适用于包含上游历史的仓库，避免改写上游提交）
./clean_contributors.py clean --repos owner/repo --only-author-emails codex@local --backup-dir ./backups

# 4. 刷新 GitHub 主页 _sidebar Contributors 缓存（默认采用临时重命名默认分支并恢复的方式）
./clean_contributors.py refresh --repos owner/repo1 owner/repo2 --mode rename --wait 10
```
