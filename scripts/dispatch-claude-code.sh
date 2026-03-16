#!/bin/bash
# dispatch-claude-code.sh — Dispatch a task to Claude Code with auto-callback
#
# Usage:
#   dispatch-claude-code.sh [OPTIONS] -p "your prompt here"
#
# Options:
#   -p, --prompt TEXT            Task prompt (required)
#   -n, --name NAME              Task name (for tracking)
#   -g, --group ID               Telegram group ID for result delivery
#   -s, --session KEY            Callback session key (AGI session to notify)
#   -w, --workdir DIR            Working directory for Claude Code
#   --agent-teams                Enable Agent Teams (lead + sub-agents)
#   --teammate-mode MODE         Agent Teams display mode (auto/in-process/tmux)
#   --permission-mode MODE       Claude Code permission mode
#   --allowed-tools TOOLS        Allowed tools string
#   --model MODEL                Model override
#   --codex-review               Enable Codex review loop after main task
#   --max-rounds N               Max review rounds (default: 4)
#   --coverage-threshold N       Min coverage % required (default: 80)
#
# The script:
#   1. Writes task metadata to task-meta.json (hook reads this)
#   2. Runs Claude Code via claude_code_run.py
#   3. When Claude Code finishes, Stop hook fires automatically
#   4. If --codex-review: runs Codex review loop (Phase A→B→C→D, up to max-rounds)
#      - Phase A: Codex reviews code via mcp__codex__codex
#      - Phase B: dispatch reads REVIEW_STATE.json, checks verdict
#      - Phase C: Claude Code implements fixes if not ready
#      - Phase D: Claude Code runs tests
#      - Repeats until verdict==ready or max-rounds reached
#   5. Sends Telegram notification (with review results if codex-review enabled)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
RESULT_DIR="${HOME}/clawd/data/claude-code-results"
META_FILE="${RESULT_DIR}/task-meta.json"
OUTPUT_FILE="/tmp/claude-code-output.txt"
TASK_OUTPUT="${RESULT_DIR}/task-output.txt"
RUNNER="${SCRIPT_DIR}/claude_code_run.py"

# Defaults
PROMPT=""
TASK_NAME="adhoc-$(date +%s)"
TELEGRAM_GROUP=""
CALLBACK_SESSION=""
WORKDIR="/home/ubuntu/clawd"
AGENT_TEAMS=""
TEAMMATE_MODE=""
PERMISSION_MODE=""
ALLOWED_TOOLS=""
MODEL=""
CODEX_REVIEW=""
MAX_ROUNDS=4
COVERAGE_THRESHOLD=80

# Parse args
while [[ $# -gt 0 ]]; do
    case "$1" in
        -p|--prompt) PROMPT="$2"; shift 2;;
        -n|--name) TASK_NAME="$2"; shift 2;;
        -g|--group) TELEGRAM_GROUP="$2"; shift 2;;
        -s|--session) CALLBACK_SESSION="$2"; shift 2;;
        -w|--workdir) WORKDIR="$2"; shift 2;;
        --agent-teams) AGENT_TEAMS="1"; shift;;
        --teammate-mode) TEAMMATE_MODE="$2"; shift 2;;
        --permission-mode) PERMISSION_MODE="$2"; shift 2;;
        --allowed-tools) ALLOWED_TOOLS="$2"; shift 2;;
        --model) MODEL="$2"; shift 2;;
        --codex-review) CODEX_REVIEW="1"; shift;;
        --max-rounds) MAX_ROUNDS="$2"; shift 2;;
        --coverage-threshold) COVERAGE_THRESHOLD="$2"; shift 2;;
        *) echo "Unknown option: $1" >&2; exit 1;;
    esac
done

if [ -z "$PROMPT" ]; then
    echo "Error: --prompt is required" >&2
    exit 1
fi

# ---- 1. Write task metadata ----
mkdir -p "$RESULT_DIR"

jq -n \
    --arg name "$TASK_NAME" \
    --arg group "$TELEGRAM_GROUP" \
    --arg session "$CALLBACK_SESSION" \
    --arg prompt "$PROMPT" \
    --arg workdir "$WORKDIR" \
    --arg ts "$(date -Iseconds)" \
    --arg agent_teams "${AGENT_TEAMS:-0}" \
    --argjson codex_review "${CODEX_REVIEW:+true}" \
    --argjson max_rounds "$MAX_ROUNDS" \
    --argjson coverage_threshold "$COVERAGE_THRESHOLD" \
    '{task_name: $name, telegram_group: $group, callback_session: $session, prompt: $prompt, workdir: $workdir, started_at: $ts, agent_teams: ($agent_teams == "1"), codex_review: ($codex_review // false), max_rounds: $max_rounds, coverage_threshold: $coverage_threshold, status: "running", current_round: 0}' \
    > "$META_FILE"

echo "📋 Task metadata written: $META_FILE"
echo "   Task: $TASK_NAME"
echo "   Group: ${TELEGRAM_GROUP:-none}"
echo "   Agent Teams: ${AGENT_TEAMS:-no}"
echo "   Codex Review: ${CODEX_REVIEW:+yes (max $MAX_ROUNDS rounds)}${CODEX_REVIEW:+}${CODEX_REVIEW:-no}"

# ---- 2. Clear previous output ----
> "$OUTPUT_FILE"
> "$TASK_OUTPUT"

# ---- 3. Build runner command ----
CMD=(python3 "$RUNNER" -p "$PROMPT" --cwd "$WORKDIR")

if [ -n "$AGENT_TEAMS" ]; then
    CMD+=(--agent-teams)
fi
if [ -n "$TEAMMATE_MODE" ]; then
    CMD+=(--teammate-mode "$TEAMMATE_MODE")
fi
if [ -n "$PERMISSION_MODE" ]; then
    CMD+=(--permission-mode "$PERMISSION_MODE")
fi
if [ -n "$ALLOWED_TOOLS" ]; then
    CMD+=(--allowedTools "$ALLOWED_TOOLS")
fi

# ---- 4. Set environment ----
export OPENCLAW_GATEWAY_TOKEN="${OPENCLAW_GATEWAY_TOKEN:-477d47934e5f6b02bfb823ba681bb743eae55479b7d260e8}"
export OPENCLAW_GATEWAY="${OPENCLAW_GATEWAY:-http://127.0.0.1:18789}"

if [ -n "$MODEL" ]; then
    export ANTHROPIC_MODEL="$MODEL"
fi

# ---- 5. Run Claude Code (output tee'd for hook) ----
echo "🚀 Launching Claude Code..."
echo "   Command: ${CMD[*]}"
echo ""

# Use tee to capture output while also displaying it
"${CMD[@]}" 2>&1 | tee "$TASK_OUTPUT"
EXIT_CODE=${PIPESTATUS[0]}

echo ""
echo "✅ Claude Code exited with code: $EXIT_CODE"

# Update meta: main task done
jq --arg code "$EXIT_CODE" --arg ts "$(date -Iseconds)" \
    '. + {exit_code: ($code | tonumber), main_task_completed_at: $ts, status: "main_done"}' \
    "$META_FILE" > "${META_FILE}.tmp" && mv "${META_FILE}.tmp" "$META_FILE"

# ---- 6. Codex Review Loop (if enabled) ----
if [ -n "$CODEX_REVIEW" ]; then
    echo ""
    echo "🔍 Starting Codex review loop (max $MAX_ROUNDS rounds)..."

    REVIEW_STATE_FILE="${WORKDIR}/REVIEW_STATE.json"
    THREAD_ID=""
    FINAL_SCORE="N/A"
    FINAL_VERDICT="unknown"
    TOTAL_ROUNDS=0

    # 更新 meta: 进入评审阶段
    jq '. + {status: "reviewing", current_round: 0}' \
        "$META_FILE" > "${META_FILE}.tmp" && mv "${META_FILE}.tmp" "$META_FILE"

    for (( ROUND=1; ROUND<=MAX_ROUNDS; ROUND++ )); do
        echo ""
        echo "── Round $ROUND/$MAX_ROUNDS ──────────────────────────"
        TOTAL_ROUNDS=$ROUND

        # 更新 meta: 当前轮次
        jq --argjson r "$ROUND" '. + {current_round: $r}' \
            "$META_FILE" > "${META_FILE}.tmp" && mv "${META_FILE}.tmp" "$META_FILE"

        # ---- Phase A: Codex 评审 ----
        echo "   Phase A: Codex review..."

        # 构造评审 prompt（第1轮用 codex，第2轮+用 codex-reply 保持 threadId）
        if [ "$ROUND" -eq 1 ]; then
            REVIEW_TOOL="mcp__codex__codex"
            THREAD_HINT=""
        else
            REVIEW_TOOL="mcp__codex__codex,mcp__codex__codex-reply"
            THREAD_HINT="threadId from REVIEW_STATE.json: $THREAD_ID — use mcp__codex__codex-reply to continue the conversation."
        fi

        GIT_DIFF=$(git -C "$WORKDIR" diff HEAD~1 HEAD 2>/dev/null || git -C "$WORKDIR" diff 2>/dev/null || echo "(no git diff available)")

        REVIEW_PROMPT="你正在执行自动化 Codex 评审循环的第 $ROUND 轮（共 $MAX_ROUNDS 轮）。

刚完成的任务：$PROMPT

代码变更（git diff）：
\`\`\`
$(echo "$GIT_DIFF" | head -c 8000)
\`\`\`

$THREAD_HINT

请使用 $REVIEW_TOOL（config: {\"model_reasoning_effort\": \"xhigh\"}），使用multi_agent模式组成6个具有心智模型高级测试工程师的视角（不要使用安全和并发）评审以上代码变更，审核的代码由claude code进行开发：

1. 综合评分 1-10 分（10 分 = 可直接合并上线）
2. 列出关键问题，按严重程度从高到低排序，每条问题注明：
   - 问题描述
   - 影响范围
   - 最小修复方案
3. 明确给出结论：是否可以合并？
   - ready（可合并）
   - almost（小问题，修复后可合并）
   - not ready（存在阻塞性问题，必须修复）

获取 Codex 评审结果后，将以下内容写入 $WORKDIR/REVIEW_STATE.json：
{
  \"round\": $ROUND,
  \"threadId\": \"<Codex 返回的 threadId>\",
  \"status\": \"in_progress\",
  \"last_score\": <数字>,
  \"last_verdict\": \"<ready|almost|not ready>\",
  \"tests_passing\": <true|false>,
  \"coverage\": <覆盖率数字或 null>,
  \"pending_fixes\": [\"<问题1>\", \"<问题2>\"],
  \"timestamp\": \"<ISO 时间戳>\"
}

同时将本轮评审摘要追加写入 ${WORKDIR}/AUTO_REVIEW.md。"

        python3 "$RUNNER" \
            -p "$REVIEW_PROMPT" \
            --cwd "$WORKDIR" \
            --permission-mode bypassPermissions \
            --allowedTools "mcp__codex__codex,mcp__codex__codex-reply,Write,Read,Bash" \
            2>&1 | tee -a "$TASK_OUTPUT"

        # ---- Phase B: 读取 REVIEW_STATE.json 判断 verdict ----
        if [ ! -f "$REVIEW_STATE_FILE" ]; then
            echo "   ⚠️  REVIEW_STATE.json not found, stopping review loop"
            break
        fi

        THREAD_ID=$(jq -r '.threadId // ""' "$REVIEW_STATE_FILE" 2>/dev/null || echo "")
        FINAL_SCORE=$(jq -r '.last_score // "N/A"' "$REVIEW_STATE_FILE" 2>/dev/null || echo "N/A")
        FINAL_VERDICT=$(jq -r '.last_verdict // "unknown"' "$REVIEW_STATE_FILE" 2>/dev/null || echo "unknown")
        PENDING_FIXES=$(jq -r '.pending_fixes // [] | join(", ")' "$REVIEW_STATE_FILE" 2>/dev/null || echo "")

        echo "   Score: $FINAL_SCORE/10 — Verdict: $FINAL_VERDICT"

        # 更新 meta: 本轮评审结果
        jq --arg score "$FINAL_SCORE" --arg verdict "$FINAL_VERDICT" --argjson r "$ROUND" \
            '. + {last_score: $score, last_verdict: $verdict, current_round: $r}' \
            "$META_FILE" > "${META_FILE}.tmp" && mv "${META_FILE}.tmp" "$META_FILE"

        # verdict == "ready" → 退出循环
        if [ "$FINAL_VERDICT" = "ready" ]; then
            echo "   ✅ Verdict: ready — stopping review loop"
            break
        fi

        # 已到最大轮数 → 退出
        if [ "$ROUND" -ge "$MAX_ROUNDS" ]; then
            echo "   ⚠️  Max rounds ($MAX_ROUNDS) reached"
            break
        fi

        # ---- Phase C: Claude Code 实施修复 ----
        echo "   Phase C: Implementing fixes..."

        FIX_PROMPT="你正在执行自动化评审循环的第 $ROUND 轮修复阶段。Codex 评审发现了以下问题需要修复：

待修复问题：$PENDING_FIXES

完整评审上下文见 ${WORKDIR}/AUTO_REVIEW.md 和 ${WORKDIR}/REVIEW_STATE.json。

请立即实施所有待修复问题：
1. 修改代码，解决每一个问题
2. 运行测试，确认修复有效
3. 修复所有 lint 错误
4. 更新 REVIEW_STATE.json：将 status 设为 \"in_progress\"，更新 tests_passing 和 coverage 字段

务必彻底修复，下一轮 Codex 将重新评审你的改动。"

        python3 "$RUNNER" \
            -p "$FIX_PROMPT" \
            --cwd "$WORKDIR" \
            --permission-mode bypassPermissions \
            --allowedTools "Bash,Read,Edit,Write,Grep,Glob" \
            2>&1 | tee -a "$TASK_OUTPUT"

        echo "   Phase C done, proceeding to next review round..."
    done

    # 标记评审完成
    jq --arg verdict "$FINAL_VERDICT" --arg score "$FINAL_SCORE" \
       --argjson rounds "$TOTAL_ROUNDS" --arg ts "$(date -Iseconds)" \
        '. + {status: "completed", final_verdict: $verdict, final_score: $score, total_rounds: $rounds, completed_at: $ts}' \
        "$META_FILE" > "${META_FILE}.tmp" && mv "${META_FILE}.tmp" "$META_FILE"

    # 同步更新 REVIEW_STATE.json status
    if [ -f "$REVIEW_STATE_FILE" ]; then
        jq '. + {status: "completed"}' "$REVIEW_STATE_FILE" \
            > "${REVIEW_STATE_FILE}.tmp" && mv "${REVIEW_STATE_FILE}.tmp" "$REVIEW_STATE_FILE"
    fi

    echo ""
    echo "🔍 Review loop complete: $TOTAL_ROUNDS round(s), score=$FINAL_SCORE/10, verdict=$FINAL_VERDICT"
else
    # 无评审模式：直接标记完成
    jq --arg ts "$(date -Iseconds)" '. + {status: "completed", completed_at: $ts}' \
        "$META_FILE" > "${META_FILE}.tmp" && mv "${META_FILE}.tmp" "$META_FILE"
fi

# ---- 7. Send Telegram notification ----
OPENCLAW_BIN="$(which openclaw 2>/dev/null || echo "")"
if [ -n "$TELEGRAM_GROUP" ] && [ -x "$OPENCLAW_BIN" ]; then
    TASK_SUMMARY=$(tail -c 800 "$TASK_OUTPUT" | tr '\n' ' ')

    if [ -n "$CODEX_REVIEW" ]; then
        REVIEW_SECTION="
🔍 *Codex 评审结果*: $TOTAL_ROUNDS 轮
   评分: ${FINAL_SCORE}/10 — ${FINAL_VERDICT}"
        if [ -n "$PENDING_FIXES" ] && [ "$FINAL_VERDICT" != "ready" ]; then
            REVIEW_SECTION="${REVIEW_SECTION}
   剩余问题: ${PENDING_FIXES:0:200}"
        fi
    else
        REVIEW_SECTION=""
    fi

    MSG="🤖 *Claude Code 任务完成*
📋 任务: ${TASK_NAME}
📝 结果摘要:
\`\`\`
${TASK_SUMMARY:0:600}
\`\`\`${REVIEW_SECTION}"

    "$OPENCLAW_BIN" message send \
        --channel telegram \
        --target "$TELEGRAM_GROUP" \
        --message "$MSG" 2>/dev/null \
        && echo "📨 Telegram notification sent" \
        || echo "⚠️  Telegram send failed"
fi

echo ""
echo "✅ All done. Results: ${RESULT_DIR}/latest.json"
exit $EXIT_CODE
