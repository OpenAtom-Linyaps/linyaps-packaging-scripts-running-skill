# 方案：assign 优先指派 + mention fallback

## 背景

`dispatch_project_not_found`（`linyaps-multica-packer-dispatch` 的 Action 2）当前**同时**发送 mention 评论和 formal assign：

```bash
# dispatch.sh:292-316 — 当前行为
multica issue comment add "$ISSUE_ID" --content "${MENTION} 請為..." --output json   # Step 1: mention（触发 kind=comment run）
multica issue assign "$ISSUE_ID" --to-id "$ASSIGN_TARGET_ID"                          # Step 2: assign（触发 kind=direct run）
```

两步各自触发独立的 agent run——重复工作、浪费 token、潜在竞态。

**用户核心反馈**：comment mention 不可靠——LLM 可能遗漏 `[@name](mention://agent/<uuid>)` 语法，特殊符号可能实际失效。assign 是 API 级触发，可靠。**应基于 assign-first 设计健壮方案，mention 仅作 fallback。**

## CLI 实测结果矩阵（远程 podman 真实环境）

|操作|`run_outcome` / `trigger_outcomes`|`issue runs --active`|说明|
|---|---|---|---|
|`assign --no-start --to-id <uuid>`|`{"status":"deferred","reason_code":"deferred"}`|`[]`|设置 assignee，不触发 run|
|`assign --to-id <uuid>`（首次，issue 未 assign）|`{"status":"queued","reason_code":"queued"}`|有 run（`kind=direct`, `status=running`）|设置 assignee 并触发 direct run|
|`assign --to-id <uuid>`（重复 assign 同一 agent）|`run_outcome: null`|`[]`（若无前序活跃 run）|重复 assign 不触发新 run|
|`comment add`（带 `[@name](mention://agent/<uuid>)`）|`trigger_outcomes: [{"status":"queued","reason_code":"queued"}]`|有 run（`kind=comment`, `status=running`）|mention 评论触发 comment run|
|`issue status <id> in_progress`|无 `run_outcome` 字段|`[]`|**不触发 run**（已实测确认）|

**关键结论**：
- `assign`（无 `--no-start`）的 `run_outcome.status == "queued"` 是可靠的同步触发信号——无需轮询
- `issue status in_progress` 不触发 run——排除 "assign --no-start → status in_progress" 混合方案
- 重复 assign 时 `run_outcome` 为 `null`——需要 `issue runs --active` 检查 agent 是否已在工作
- `comment add` 的 `trigger_outcomes[0].status` 也是同步信号——fallback 路径无需轮询

## 方案

### 核心流程

```
assign --to-id <uuid> --output json
  ├─ run_outcome.status == "queued" → 成功，dispatch_method="assign"
  └─ run_outcome 为 null/缺失 → 检查 issue runs --active
       ├─ 匹配 agent_id 的活跃 run → agent 已在工作，dispatch_method="assign_already_running"
       └─ 无匹配活跃 run → fallback: comment add with mention
            ├─ trigger_outcomes[0].status == "queued" → dispatch_method="mention_fallback"
            └─ 其他/null → dispatch_method=""，ASSIGNED=false

**候选池随机选择不变**：assign-first 仅替换指派执行块（`dispatch.sh:280-322`），不影响候选池选择逻辑（`dispatch.sh:112-239`）。两阶段独立——阶段 1 的 `RANDOM % pick_list`（idle 优先 + 负载感知最小者过滤后随机决胜，line 213）和 id_fallback 路径的 `RANDOM % invalid_uuid_list`（line 226）完全保留。阶段 2 消费阶段 1 产出的 `TARGET_AGENT_UUID` / `TARGET_AGENT_NAME`，仅改变触发机制（assign 优先 → mention fallback），不改变选择哪个 agent。
```

**关键优势**：
1. assign 是 API 级触发，不依赖 LLM 解析 mention 语法——正常路径无需 mention
2. `run_outcome.status` 同步返回，正常路径**零轮询**
3. WebUI 立即显示 assignee
4. 仅在 assign 未触发 run 且 agent 未在工作时才 fallback 到 mention（最小噪音）
5. 消除当前双触发（kind=comment + kind=direct）的重复 run 问题

### 1. `dispatch.sh:280-322` — assign 优先指派执行

将当前"mention + assign 同时执行"的代码块替换为：

```bash
	# 指派执行（assign 优先，mention fallback）
	ASSIGNED=false
	DISPATCH_METHOD=""
	if command -v multica &>/dev/null; then
		if [[ -n "$WORKSPACE" ]]; then
			multica workspace switch "$WORKSPACE" >/dev/null 2>&1 || true
		fi
		if ! ISSUE_ID=$(get_issue_id); then
			log_warn "无法取得精确 ISSUE_ID（issue_id_not_found / cli_unavailable / invalid_uuid），跳过指派"
		elif [[ -n "$ISSUE_ID" ]]; then
			TYPE_TAG=""
			[[ "$TYPE" == "source" ]] && TYPE_TAG="，類型：source"

			# Step 1: assign（主触发）— 设置 assignee + 触发 direct run
			ASSIGN_TARGET_ID="$TARGET_AGENT_UUID"
			if [[ "$ID_FALLBACK" -eq 1 ]]; then
				ASSIGN_TARGET_ID="$TARGET_AGENT_ID"
			fi
			ASSIGN_JSON=""
			ASSIGN_JSON=$(multica issue assign "$ISSUE_ID" --to-id "$ASSIGN_TARGET_ID" \
				--output json 2>/dev/null) || log_warn "multica assign 命令执行失败"

			# 解析 run_outcome.status
			RUN_OUTCOME_STATUS=""
			if [[ -n "$ASSIGN_JSON" ]]; then
				RUN_OUTCOME_STATUS=$(echo "$ASSIGN_JSON" | python3 -c "
import json, sys
try:
    data = json.load(sys.stdin)
    ro = data.get('run_outcome')
    if ro and isinstance(ro, dict):
        print(ro.get('status', ''))
except Exception:
    pass
" 2>/dev/null) || RUN_OUTCOME_STATUS=""
			fi

			if [[ "$RUN_OUTCOME_STATUS" == "queued" ]]; then
				# assign 成功触发 run
				ASSIGNED=true
				DISPATCH_METHOD="assign"
				log_info "目标智能体 ${TARGET_AGENT_NAME}（${ASSIGN_TARGET_ID}）assign 触发成功（run_outcome.status=queued）"
			else
				# assign 未触发 run（重复 assign / deferred / CLI 异常）
				# Step 2: 检查 agent 是否已有活跃 run
				ALREADY_RUNNING=false
				if [[ "$ID_FALLBACK" -eq 0 && -n "$TARGET_AGENT_UUID" ]]; then
					ACTIVE_RUNS=$(multica issue runs "$ISSUE_ID" --active --output json 2>/dev/null) || true
					if [[ -n "$ACTIVE_RUNS" ]]; then
						if echo "$ACTIVE_RUNS" | python3 -c "
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    sys.exit(1)
for r in data:
    if r.get('agent_id') == sys.argv[1]:
        sys.exit(0)
sys.exit(1)" "$TARGET_AGENT_UUID" 2>/dev/null; then
							ALREADY_RUNNING=true
						fi
					fi
				fi

				if [[ "$ALREADY_RUNNING" == "true" ]]; then
					# agent 已有活跃 run（前序 assign 触发的 run 仍在执行）
					ASSIGNED=true
					DISPATCH_METHOD="assign_already_running"
					log_info "目标智能体 ${TARGET_AGENT_NAME} 已有活跃 run，跳过重复触发"
				else
					# Step 3: Fallback — mention 评论触发（仅 id_fallback=false 路径）
					if [[ "$ID_FALLBACK" -eq 0 ]]; then
						MENTION="[@${TARGET_AGENT_NAME}](mention://agent/${TARGET_AGENT_UUID})"
						COMMENT_JSON=""
						COMMENT_JSON=$(multica issue comment add "$ISSUE_ID" \
							--content "${MENTION} 請為 ${PKG_NAME} 進行項目初始化適配工作（${ARCH}）。下載地址：${SRC_URL}${TYPE_TAG}" \
							--output json 2>/dev/null) || log_warn "multica comment 发送失败"

						# 解析 trigger_outcomes[0].status
						TRIGGER_STATUS=""
						if [[ -n "$COMMENT_JSON" ]]; then
							TRIGGER_STATUS=$(echo "$COMMENT_JSON" | python3 -c "
import json, sys
try:
    data = json.load(sys.stdin)
    to = data.get('trigger_outcomes', [])
    if to and isinstance(to, list) and isinstance(to[0], dict):
        print(to[0].get('status', ''))
except Exception:
    pass
" 2>/dev/null) || TRIGGER_STATUS=""
						fi

						if [[ "$TRIGGER_STATUS" == "queued" ]]; then
							ASSIGNED=true
							DISPATCH_METHOD="mention_fallback"
							log_info "assign 未触发 run，mention fallback 成功（trigger_outcomes[0].status=queued）"
						else
							log_warn "assign 和 mention 均未触发 run"
						fi
					else
						# id_fallback 路径：uuid 无效，无法构造 mention URI，无 fallback
						log_warn "id_fallback 路径 assign 未触发 run，且无法 mention fallback（uuid 无效）"
					fi
				fi
			fi
		else
			log_warn "ISSUE_ID 为空，跳过指派"
		fi
	else
		log_warn "multica CLI 不可用，跳过指派"
	fi
```

**与当前逻辑的关键差异**：
1. **assign 先执行**（Step 1）——设置 assignee + 触发 direct run，获取 `--output json` 响应
2. **解析 `run_outcome.status`**：`"queued"` → 成功，跳过 mention（消除重复触发）
3. `run_outcome` 非 queued → **检查 `issue runs --active`**（Step 2）：agent 已有活跃 run → 跳过
4. 无活跃 run → **fallback mention**（Step 3）：发送 `[@name](mention://agent/<uuid>)` 评论，检查 `trigger_outcomes[0].status`
5. id_fallback 路径：assign 用 `cfg_id`，无 mention fallback（uuid 无效无法构造 URI）
6. `DISPATCH_METHOD` 记录哪条路径成功

### 2. `dispatch.sh:336-340` — 输出 JSON 更新

```json
{"assigned":true,"target_agent":"...","target_agent_uuid":"...","reason":"idle_first","id_fallback":false,"dispatch_method":"assign","timestamp":"...","agent_status":"idle"}
```

`dispatch_method` 取值：
- `"assign"` — assign 主触发成功（`run_outcome.status=queued`）
- `"assign_already_running"` — assign 未触发新 run，但 agent 已有活跃 run
- `"mention_fallback"` — assign 未触发，mention fallback 成功
- `""` — 所有触发均失败

### 3. `common.sh` — 无需新增 helper

assign-first 方案利用 `run_outcome.status` 和 `trigger_outcomes[0].status` 的同步返回值，正常路径**零轮询**。`issue runs --active` 仅在 `run_outcome` 非 queued 时执行一次检查（非轮询）。无需新增 `wait_for_agent_response()` 函数。

### 4. `SKILL.md:97-120` — 更新 Action 2 执行逻辑

将 step 4 更新为 assign 优先流程描述：

```
4. **指派执行**（assign 优先，mention fallback）：
   - `ISSUE_ID=$(get_issue_id)` 精确 UUID
   - 正常路径（`id_fallback=false`）：
     1. `multica issue assign --to-id <uuid> --output json` → 解析 `run_outcome.status`
     2. `run_outcome.status == "queued"` → `dispatch_method=assign`，跳过 mention
     3. `run_outcome` 非 queued → 检查 `multica issue runs <ISSUE_ID> --active`，匹配 `agent_id == <uuid>` 的活跃 run：
        - 有活跃 run → `dispatch_method=assign_already_running`（agent 已在工作）
        - 无活跃 run → fallback `multica issue comment add` with `[@name](mention://agent/<uuid>)` → 检查 `trigger_outcomes[0].status == "queued"` → `dispatch_method=mention_fallback`
   - id_fallback 路径（`id_fallback=true`）：`multica issue assign --to-id <cfg_id> --output json`（紧急降级，无 mention fallback——uuid 无效无法构造 URI）
```

同步更新输出 JSON 示例，加入 `dispatch_method` 字段。

### 5. `tests/test_dispatch_uuid.py` — Mock 与测试更新

#### 5a. Mock 更新

**`issue assign` handler** 改为返回 JSON with `run_outcome`：

```python
'    if [ "$2" = "assign" ]; then',
'      if [ -n "$MOCK_ASSIGN_RUN_OUTCOME" ]; then',
'        echo "$MOCK_ASSIGN_RUN_OUTCOME"',
'      else',
'        echo \'{"run_outcome":{"status":"queued","reason_code":"queued"}}\'',
'      fi',
'      exit 0',
'    fi',
```

**`issue runs --active` handler**（新增，注意 `$4` 是 `--active` 因为 `$3` 是 ISSUE_ID）：

```python
'    if [ "$2" = "runs" ] && [ "$4" = "--active" ]; then',
'      if [ -n "$MOCK_ACTIVE_RUNS" ]; then',
'        echo "$MOCK_ACTIVE_RUNS"',
'      else',
'        echo "[]"',
'      fi',
'    fi',
```

**`issue comment add` handler** 增加 `trigger_outcomes`：

```python
'    if [ "$2" = "comment" ] && [ "$3" = "add" ]; then',
'      if [ -n "$MOCK_COMMENT_TRIGGER" ]; then',
'        echo "$MOCK_COMMENT_TRIGGER"',
'      else',
f'      echo \'{{"id":"{COMMENT_UUID}","trigger_outcomes":[{{"status":"queued","reason_code":"queued"}}]}}\'',
'      fi',
'    fi',
```

**`run_dispatch()`** 增加 `mock_assign_run_outcome`、`mock_active_runs`、`mock_comment_trigger` 参数，通过环境变量透传到子进程：

```python
def run_dispatch(tmp_path, extra_args, agents=None, issue_id=ISSUE_UUID,
                 with_multica=True, config_agents=None,
                 mock_assign_run_outcome=None, mock_active_runs=None,
                 mock_comment_trigger=None):
    ...
    if mock_assign_run_outcome is not None:
        env['MOCK_ASSIGN_RUN_OUTCOME'] = mock_assign_run_outcome
    if mock_active_runs is not None:
        env['MOCK_ACTIVE_RUNS'] = mock_active_runs
    if mock_comment_trigger is not None:
        env['MOCK_COMMENT_TRIGGER'] = mock_comment_trigger
    ...
```

#### 5b. 测试更新对照

| 测试 | 当前行为 | 新行为 | Mock 设置 |
|------|---------|--------|-----------|
| `test_dispatch_assign_uses_to_id_and_mention` | 断言 `assign --to-id` + `mention://agent/` in calls | **改名** `test_dispatch_assign_uses_to_id`：assign `run_outcome=queued` → 断言 `assign --to-id` in calls，`comment add` **NOT** in calls | 默认（`run_outcome=queued`） |
| `test_dispatch_comment_uses_mention_uuid` | 断言 `mention://agent/<uuid>` in calls | **改为 fallback 场景**：assign `run_outcome=null` + `active_runs=[]` → mention fallback → 断言 `mention://agent/<uuid>` in calls | `mock_assign_run_outcome='{"run_outcome":null}'`, `mock_active_runs='[]'` |
| `test_no_issue_skips_assign` | `issue assign` not in calls | 不变——指派前已 blocked | — |
| `test_agent_name_not_found_skips` | `assign` not in calls | 不变——uuid 缺失 | — |
| `test_cli_unavailable_reports` | `assigned:false` | 不变——CLI 不可用 | — |
| `test_script_selection_idle_first` | `assign --to-id` + `mention://agent/` in calls | assign `run_outcome=queued` → 断言 `assign --to-id` in calls，`mention://agent/` **NOT** in calls，`dispatch_method=assign` | 默认（`run_outcome=queued`） |
| `test_script_selection_load_aware` | `assign --to-id` in calls | 同上——`dispatch_method=assign` | 默认 |
| `test_id_fallback_when_uuid_invalid` | `assign --to-id init-tracker` + 无 mention | 不变——`dispatch_method=assign`（mock 默认 `run_outcome=queued`） | 默认 |
| `test_no_candidate_reports` | `assign` not in calls | 不变——无候选 | — |

#### 5c. 新增测试

**`test_assign_queued_skips_mention`**：
```python
def test_assign_queued_skips_mention():
    """assign 主触发成功（run_outcome.status=queued）→ 不触发 mention fallback。"""
    with tempfile.TemporaryDirectory() as td:
        p, calls = run_dispatch(td, [],
                                agents={'init-tracker': {'uuid': INIT_TRACKER_UUID,
                                                          'status': 'idle', 'tasks': []}})
        assert p.returncode == 0, p.stderr
        out = json.loads(p.stdout)
        assert out['dispatch_method'] == 'assign'
        assert 'comment add' not in calls
```

**`test_repeat_assign_with_active_run_skips_mention`**：
```python
def test_repeat_assign_with_active_run_skips_mention():
    """assign 未触发新 run，但 agent 已有活跃 run → assign_already_running。"""
    with tempfile.TemporaryDirectory() as td:
        p, calls = run_dispatch(td, [],
                                agents={'init-tracker': {'uuid': INIT_TRACKER_UUID,
                                                          'status': 'busy', 'tasks': []}},
                                mock_assign_run_outcome='{"run_outcome":null}',
                                mock_active_runs=json.dumps([{
                                    'agent_id': INIT_TRACKER_UUID,
                                    'status': 'running'
                                }]))
        assert p.returncode == 0, p.stderr
        out = json.loads(p.stdout)
        assert out['dispatch_method'] == 'assign_already_running'
        assert 'comment add' not in calls
```

**`test_assign_fails_mention_fallback`**：
```python
def test_assign_fails_mention_fallback():
    """assign 未触发 run + 无活跃 run → mention fallback 成功。"""
    with tempfile.TemporaryDirectory() as td:
        p, calls = run_dispatch(td, [],
                                agents={'init-tracker': {'uuid': INIT_TRACKER_UUID,
                                                          'status': 'idle', 'tasks': []}},
                                mock_assign_run_outcome='{"run_outcome":null}',
                                mock_active_runs='[]')
        assert p.returncode == 0, p.stderr
        out = json.loads(p.stdout)
        assert out['dispatch_method'] == 'mention_fallback'
        assert f'mention://agent/{INIT_TRACKER_UUID}' in calls
```

### 6. 导出实施方案到 docs/plan

实施完成后，将本方案文件复制到 `docs/plan/20261208-dispatch-assign-first-plan.md`（遵循 `docs/plan/` 现有命名规范 `YYYYMMDD-<slug>-plan.md`）。

```bash
cp <plan-source-path> docs/plan/20261208-dispatch-assign-first-plan.md
```

源路径即 `local://dispatch-assign-first-plan.md` 对应的会话本地文件。该文件已包含完整的背景、CLI 实测矩阵、assign-first 核心流程、5 个修改步骤的完整代码块、mock 与测试更新对照表、验证步骤和假设——导出后即为独立可读的实施方案文档。

## 关键文件与锚点

| 文件 | 符号/区域 | 说明 |
|------|----------|------|
| `for-multica/skills/linyaps-multica-packer-dispatch/scripts/dispatch.sh` | line 280-322 指派执行块 | 替换为 assign 优先逻辑 |
| `for-multica/skills/linyaps-multica-packer-dispatch/scripts/dispatch.sh` | line 336-340 输出 JSON | 增加 `dispatch_method` 字段 |
| `for-multica/skills/linyaps-multica-packer-dispatch/SKILL.md` | Action 2 step 4（line 112-114）+ 输出 JSON 示例（line 82-92） | 更新执行逻辑描述 + 新增 `dispatch_method` 字段 |
| `tests/test_dispatch_uuid.py` | `_write_multica()` line 114-122 + `run_dispatch()` | 新增 `assign`/`runs --active`/`comment add` mock 返回 JSON + 新增 mock 参数 |
| `tests/test_dispatch_uuid.py` | line 174-341 测试用例 | 更新断言 + 新增 3 个测试 |
| `docs/plan/20261208-dispatch-assign-first-plan.md` | 新建文件 | 导出本方案到 docs/plan/，命名遵循 `YYYYMMDD-<slug>-plan.md` 规范 |

## 验证

1. **单元测试**（`pytest tests/test_dispatch_uuid.py`）：
   - `test_assign_queued_skips_mention`：assign `run_outcome=queued` → `comment add` not in calls，`dispatch_method=assign`
   - `test_repeat_assign_with_active_run_skips_mention`：`run_outcome=null` + active run → `comment add` not in calls，`dispatch_method=assign_already_running`
   - `test_assign_fails_mention_fallback`：`run_outcome=null` + no active run → `mention://agent/<uuid>` in calls，`dispatch_method=mention_fallback`
   - 所有现有测试在更新后通过

2. **远程 podman 冒烟测试**（`ssh linyaps@10.20.50.225 → podman exec linyaps-1.x86`）：
   - 创建测试 issue，对真实 agent 执行 `dispatch.sh dispatch_project_not_found`
   - 观察：assign 触发 direct run（`run_outcome.status=queued`）→ mention 未被调用
   - 验证输出 JSON：`"dispatch_method":"assign"`
   - 重复 assign 测试：对同一 issue 再次 dispatch → `run_outcome=null` → `issue runs --active` 返回匹配 run → `"dispatch_method":"assign_already_running"`


3. **docs 导出验证**（`ls docs/plan/20261208-dispatch-assign-first-plan.md`）：
   - 确认文件存在且内容完整（包含 assign-first 核心流程、6 个修改步骤、mock 与测试更新、验证步骤）

## 假设

- **正常路径零轮询**：assign 的 `run_outcome.status` 和 comment 的 `trigger_outcomes[0].status` 均在 JSON 响应中同步返回，无需轮询等待。`issue runs --active` 仅在 `run_outcome` 非 queued 时执行一次检查。
- **不使用 `--no-start`**：assign 始终不带 `--no-start`，确保默认触发 run。`--no-start` 仅在 CLI help 中存在，本方案不使用。
- **`issue runs --active` 仅匹配 `agent_id`**，不区分 `kind`。理由：目标 agent 在此 issue 上有任何活跃 run 即视为已在工作——区分 direct run vs comment run 增加复杂度但无价值。
- **不修改 `check-agent-status.sh`**：候选池选择阶段的状态检查不变；`issue runs --active` 是活跃 run 检测的权威信号，`check-agent-status.sh` 的 `agent tasks` 只看到终态。
- **id_fallback 路径无 mention fallback**：uuid 无效 → 无法构造 `mention://agent/<uuid>` URI → 无法 mention。此为紧急降级路径，assign 用 `cfg_id` 仍可触发 run（若 multica 接受非 UUID 的 `--to-id`）。
