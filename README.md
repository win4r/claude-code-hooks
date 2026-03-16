# Claude Code Stop Hook — 任务完成自动回调 + Codex 代码评审

当 Claude Code（含 Agent Teams）完成任务后，自动：
1. 将结果写入 JSON 文件
2. 可选：启动 Codex 多轮代码评审循环（评审→修复→测试→重评）
3. 发送 Telegram 通知（含评审结果）
4. 写入 pending-wake 文件供 AGI 主会话读取

## 架构

### 基础模式（无评审）

```
dispatch-claude-code.sh
  │
  ├─ 写入 task-meta.json
  ├─ 启动 Claude Code（via claude_code_run.py）
  │   └─ Agent Teams lead + sub-agents 运行
  │
  └─ Claude Code 完成 → Stop Hook 自动触发
      └─ notify-agi.sh：写 latest.json → 发 Telegram → 写 pending-wake.json
```

### Codex 评审模式（--codex-review）

```
dispatch-claude-code.sh --codex-review
  │
  ├─ 写入 task-meta.json（含 codex_review: true）
  ├─ 启动 Claude Code 执行主任务（via claude_code_run.py）
  │
  └─ 主任务完成 → Stop Hook 触发
      └─ notify-agi.sh：看到 codex_review=true → 只写文件，跳过 Telegram
          │
          ↓ 回到 dispatch，进入评审循环
          │
          ├─ Round 1:
          │   ├─ Phase A: claude_code_run.py → 调用 mcp__codex__codex 评审代码
          │   │           写 REVIEW_STATE.json（score、verdict、threadId、pending_fixes）
          │   ├─ Phase B: dispatch 读 REVIEW_STATE.json
          │   │           verdict == "ready" → 跳出循环
          │   └─ Phase C: claude_code_run.py → 实施 pending_fixes，运行测试
          │
          ├─ Round 2:
          │   ├─ Phase A: claude_code_run.py → 调用 mcp__codex__codex-reply（续 threadId）
          │   ├─ Phase B: verdict == "ready" → 跳出循环 ✅
          │   └─ （无需 Phase C）
          │
          └─ 发送 Telegram 通知（任务摘要 + 评审轮数 + 最终分数）
```

### task-meta.json 状态流转

```
running → main_done → reviewing → completed
```

每轮评审后实时更新 `current_round`、`last_score`、`last_verdict`，可随时查看进度。

---

## 安装

### 1. 安装 Codex MCP（评审功能依赖）

Codex MCP 由 `@openai/codex` npm 包提供，作为 Claude Code 的 MCP Server 运行。

```bash
# 安装 codex CLI
npm install -g @openai/codex

# 配置 OpenAI API Key
export OPENAI_API_KEY="sk-..."

# 注册 Codex MCP 到 Claude Code（user 级别，所有项目可用）
claude mcp add codex -s user -- codex mcp-server

# 验证连接
claude mcp list
# 应看到: codex: codex mcp-server - ✓ Connected
```

Codex MCP 提供两个工具：
- `mcp__codex__codex` — 发起新对话
- `mcp__codex__codex-reply` — 续接已有对话（通过 threadId）

评审循环中第 1 轮用 `codex`，第 2 轮起用 `codex-reply` 保持上下文，让 Codex 能看到上轮问题是否已修复。

### 2. 安装 Hook 脚本

```bash
# 复制 hook 脚本
mkdir -p ~/.claude/hooks
cp hooks/notify-agi.sh ~/.claude/hooks/
chmod +x ~/.claude/hooks/notify-agi.sh

# 注册 hook（合并到已有 settings.json，或直接复制）
cp hooks/claude-settings.json ~/.claude/settings.json
```

### 3. 配置路径

所有路径均自动获取，无需手动修改：

| 变量 | 自动取值 |
|------|---------|
| `RESULT_DIR` | `$HOME/clawd/data/claude-code-results` |
| `RUNNER` | 与 `dispatch-claude-code.sh` 同目录的 `claude_code_run.py` |
| `OPENCLAW_BIN` | `which openclaw`（未安装则跳过 Telegram）|
| `claude` binary | `which claude`（或通过 `CLAUDE_CODE_BIN` 环境变量覆盖）|

---

## 文件说明

| 文件 | 位置 | 作用 |
|------|------|------|
| `hooks/notify-agi.sh` | `~/.claude/hooks/` | Stop Hook 脚本 |
| `hooks/claude-settings.json` | `~/.claude/settings.json` | Claude Code 配置（注册 hook）|
| `scripts/dispatch-claude-code.sh` | 任意位置 | 一键派发任务，含评审循环 |
| `scripts/claude_code_run.py` | 任意位置 | Claude Code PTY 运行器（所有调用统一走这里）|

---

## 使用方法

### 基础任务

```bash
dispatch-claude-code.sh \
  -p "实现一个 Python 爬虫" \
  -n "my-scraper" \
  -g "-5189558203" \
  --permission-mode "bypassPermissions" \
  --workdir "/home/ubuntu/projects/scraper"
```

### 带 Codex 评审（推荐）

```bash
dispatch-claude-code.sh \
  -p "重构 auth 模块，提取 JWT 验证逻辑" \
  -n "auth-refactor" \
  -g "-5189558203" \
  --codex-review \
  --max-rounds 4 \
  --permission-mode "bypassPermissions" \
  --workdir "/home/ubuntu/projects/myapp"
```

主任务完成后自动进入评审循环：Codex 评审 → Claude Code 修复 → 重评，直到通过或达到最大轮数。

### Agent Teams + Codex 评审

```bash
dispatch-claude-code.sh \
  -p "重构整个项目的测试" \
  -n "test-refactor" \
  -g "-5189558203" \
  --agent-teams \
  --teammate-mode auto \
  --codex-review \
  --max-rounds 3 \
  --permission-mode "bypassPermissions" \
  --workdir "/home/ubuntu/projects/myapp"
```

### 参数说明

| 参数 | 说明 | 默认值 |
|------|------|--------|
| `-p, --prompt` | 任务提示（必需）| — |
| `-n, --name` | 任务名称（用于跟踪）| `adhoc-<timestamp>` |
| `-g, --group` | Telegram 群组 ID | — |
| `-w, --workdir` | 工作目录 | `/home/ubuntu/clawd` |
| `--agent-teams` | 启用 Agent Teams | 关闭 |
| `--teammate-mode` | Agent Teams 模式 (auto/in-process/tmux) | — |
| `--permission-mode` | 权限模式 | — |
| `--allowed-tools` | 允许的工具列表 | — |
| `--model` | 模型覆盖 | — |
| `--codex-review` | 启用 Codex 评审循环 | 关闭 |
| `--max-rounds` | 最大评审轮数 | `4` |
| `--coverage-threshold` | 最低覆盖率要求 (%) | `80` |

---

## Hook 配置

在 `~/.claude/settings.json` 中注册：

```json
{
  "hooks": {
    "Stop": [{"hooks": [{"type": "command", "command": "~/.claude/hooks/notify-agi.sh", "timeout": 10}]}],
    "SessionEnd": [{"hooks": [{"type": "command", "command": "~/.claude/hooks/notify-agi.sh", "timeout": 10}]}]
  }
}
```

---

## 防重复机制

Hook 在 Stop 和 SessionEnd 都会触发。脚本使用 `.hook-lock` 文件去重：
- 30 秒内重复触发自动跳过
- 只处理第一个事件（通常是 Stop）

---

## 结果文件

| 文件 | 说明 |
|------|------|
| `latest.json` | 任务完整结果（session_id、output、status）|
| `task-meta.json` | 任务元数据 + 评审进度（实时更新）|
| `task-output.txt` | Claude Code 原始输出（所有轮次累积）|
| `pending-wake.json` | AGI heartbeat 读取的唤醒标记 |
| `REVIEW_STATE.json` | 评审状态（round、threadId、score、verdict、pending_fixes）|
| `AUTO_REVIEW.md` | 完整评审历史日志（每轮追加）|

### task-meta.json 示例（评审完成后）

```json
{
  "task_name": "auth-refactor",
  "telegram_group": "-5189558203",
  "status": "completed",
  "codex_review": true,
  "max_rounds": 4,
  "current_round": 2,
  "last_score": "9",
  "last_verdict": "ready",
  "final_score": "9",
  "final_verdict": "ready",
  "total_rounds": 2,
  "started_at": "2026-03-16T10:00:00+00:00",
  "completed_at": "2026-03-16T10:45:00+00:00"
}
```

### Telegram 通知示例（评审模式）

```
🤖 Claude Code 任务完成
📋 任务: auth-refactor
📝 结果摘要:
  ...代码输出摘要...
🔍 Codex 评审结果: 2 轮
   评分: 9/10 — ready
```
