# linyaps-packaging.constraints 主动加载修复计划

> **状态**：计划已批准并实施完成（implemented），三层防线均已落地。

## 问题摘要

`linyaps-packaging.constraints` 是 linyaps 打包全流程的**单一权威约束集** skill，设计意图为：agent 在 Phase 1 初始化末尾通过 `skill("linyaps-packaging.constraints", {})` 一次载入，后续所有子 skill 和步骤仅引用该 skill，不重复展开约束内容。

**实际运行时该 skill 可能未被主动加载**，导致子 skill 中大量 `constraints §X`、`skill("linyaps-packaging.constraints")` 引用成为悬空引用——LLM 上下文中缺失约束内容，打包流程的 `${PREFIX}` 规范、重试/超时规则、exec-proof 门禁等关键约束无法生效。

生产环境已观测到该问题：multica workspace 的 precheck `script_integrity` 检查报告 `missing 1 scripts: .../workdir/.omp/skills/linyaps-packaging.constraints/SKILL.md`，表明 constraints skill 文件在 `.omp/skills/` 路径下不存在。

根因分为三类共 7 项：

| 类别 | 根因 | 影响 |
|------|------|------|
| A. 主动加载机制缺失 | RC1: agent frontmatter 无 `autoloadSkills` | omp 运行时不主动注入 constraints 内容 |
| A. 主动加载机制缺失 | RC6: 系统提示 skill 列表暴露依赖 `readsSkillUris: true` | skill 列表可能不暴露给模型 |
| B. frontmatter 字段非标准/缺失 | RC2: `user-invocable: false` 非任何运行时识别字段 | 预期效果（阻止模型随意调用）未实现 |
| B. frontmatter 字段非标准/缺失 | RC3: constraints skill 无 `hide: true` | skill 出现在系统提示列表，模型可能在非预期时机调用 |
| C. 跨运行时发现路径缺失 | RC4: 无 opencode 兼容发现路径 | opencode 运行时无法发现 constraints skill |
| C. 跨运行时发现路径缺失 | RC5: 无 Pi 兼容主动加载机制 | Pi 运行时仅靠 prose 指令，无主动注入 |
| C. 跨运行时发现路径缺失 | RC7: 约束引用碎片化，无加载校验回退 | constraints 未加载时引用全部悬空，无检测机制 |

---

## 根因分析

### RC1 — agent frontmatter 无 `autoloadSkills`（omp 原生主动注入缺失）

**证据：**
- `agents/linyaps-packaging-runner.agent.md` 第 1-18 行 frontmatter 包含 `tools: skill: true` 和 `permission.skill."*": "allow"`，但**无 `autoloadSkills` 字段**
- `for-multica/agent.md` 第 1-3 行 frontmatter 仅有 `agent_config_path: "for-multica/agent-config.json"`，**无 tools、无 autoloadSkills、无 permission**
- `omp://skills.md` 文档明确：`autoloadSkills` agent frontmatter 字段通过 `autoload.md` 提示模板在子 agent 首条 prompt 之前注入 skill 内容——这是 provenance-only 注入，不依赖模型自行发起 `skill()` 调用
- 无 `autoloadSkills` 时，LLM 必须根据 prose 指令（"通过 skill() 一次载入"）自行发起 `skill()` 工具调用，在上下文压力或模型差异下不可靠

**影响：** 两个 agent 均不会主动注入 constraints 内容到子 agent 上下文。

### RC2 — `user-invocable: false` 非识别字段

**证据：**
- `skills/linyaps-packaging.constraints/SKILL.md` 第 9 行：`user-invocable: false`
- `omp://skills.md` 文档列出受支持的 frontmatter 字段：`name`、`description`、`globs`、`alwaysApply`、`hide`、`disableModelInvocation`、`enabled`——**不包含 `user-invocable`**
- omp 将未知 frontmatter 键保留为元数据（"additional keys are preserved as unknown metadata"），不产生任何效果
- opencode 和 Pi 同样不识别此字段

**影响：** 预期效果（阻止模型在非预期时机调用 skill）完全未实现。字段被静默忽略。

### RC3 — constraints skill 无 `hide: true`

**证据：**
- `skills/linyaps-packaging.constraints/SKILL.md` frontmatter 有 `description` 字段 → 该 skill 出现在系统提示的 skill 发现列表中
- 该 skill 设计为"加载一次、后续引用"，不是按需调用的 skill——应从系统提示列表中隐藏
- `omp://skills.md` 文档明确：`hide: true` 从系统提示发现列表中移除 skill，但保持通过 `skill://<name>` URL 和 `/skill:<name>` 命令可达
- 无 `hide: true` 时，模型看到 skill 列表中的 constraints 描述，可能在非预期时机调用，或忽略"仅加载一次"的指令

**影响：** constraints skill 暴露在系统提示列表中，与"加载一次、仅引用"的设计意图冲突。

### RC4 — 无 opencode 兼容 skill 发现路径

**证据：**
- skills 位于 `skills/<name>/SKILL.md`（omp/Claude/agents 约定路径）
- `omp://skills.md` 文档列出 opencode provider（priority 55）从 opencode 专用目录发现 skills
- `README.md` 第 537 行提及"When using this repo as an opencode skill, set up `.opencode/` symlinks as described in `REFACTOR-PLAN.md`"——但 `REFACTOR-PLAN.md` 在仓库中不存在（已确认 `Path 'REFACTOR-PLAN.md' not found`）
- bash 确认仓库中无 `.opencode/` 目录、无 `.omp/` 目录、无 `.pi/` 目录
- 生产环境日志显示 multica workspace 查找 `.omp/skills/linyaps-packaging.constraints/SKILL.md` 失败（`script_integrity` 检查报告 missing）

**影响：** opencode 运行时和 multica workspace 的 `.omp/skills/` 复制流程均无法发现 constraints skill。

### RC5 — 无 Pi 兼容主动加载机制

**证据：**
- `omp://skills/authoring-extensions.md` 文档：`pi.extensions` 是 omp 接受的遗留 manifest 键，作为 `omp.extensions` 的回退
- `omp://extension-loading.md` 文档：原生发现基于 `.omp`；Pi 遗留仅在 package manifests 中
- Pi 是 omp 的前身，`autoloadSkills` 是 omp 时代的 agent frontmatter 功能——Pi 可能不支持
- 当前唯一的 Pi 兼容机制是 prose `skill()` 调用指令（"通过 skill() 一次载入"），但这是被动机制，依赖模型自行执行

**影响：** Pi 运行时无主动注入机制，constraints 加载完全依赖 prose 指令的可靠性。

### RC6 — 系统提示 skill 列表暴露依赖 `readsSkillUris: true`

**证据：**
- `omp://skills.md` 文档明确：系统提示构造在 `src/system-prompt.ts` 中，仅当某个活跃 tool 声明 `readsSkillUris: true` 时才包含已发现 skills 列表（排除 hidden skills）；无 tool 元数据时以 `read` tool 存在作为兼容回退
- agent frontmatter 未显式配置此 flag，依赖 `read` tool 存在
- 若 tool 配置变更（如子 agent 受限 toolset），skill 列表暴露可能静默失效
- `autoloadSkills` 完全绕过此依赖（直接注入内容，不经过系统提示列表）

**影响：** skill 列表暴露是隐式依赖，tool 配置变更时可能静默中断。

### RC7 — 约束引用碎片化，无加载校验回退

**证据：**
- `agents/linyaps-packaging-runner.agent.md` 第 35 行："加载 `linyaps-packaging.constraints` 一次，后续只引用其规范"
- `agents/linyaps-packaging-runner.agent.md` 第 36 行："结果必须经 run_tasks.sh 的 exec-proof 门禁上报（constraints §6）"
- `agents/linyaps-packaging-runner.agent.md` 第 43 行：引用 `skills/linyaps-packaging.constraints/SKILL.md`
- `agents/linyaps-packaging-runner.agent.md` 第 52 行："詳見統一約束 SKILL（... 第 5 節）"
- `for-multica/agent.md` 第 6 行："后续引用 `skills/linyaps-packaging.constraints/SKILL.md`"
- `for-multica/agent.md` 第 8 行："constraints §6"
- `skills/linglong-binary-runner/SKILL.md` 第 27-28 行："见 linyaps-packaging.constraints §6"、"只引用 `skills/linyaps-packaging.constraints/SKILL.md`"
- `skills/linglong-source-updater/SKILL.md` 第 28 行："只引用 `linyaps-packaging.constraints`"
- **以上所有引用在 constraints 未加载时均为悬空引用**——LLM 上下文中无约束内容
- `for-multica/skills/linyaps-packaging-precheck/scripts/precheck.sh` 第 232-254 行有 `find_constraints_skill()` 函数检查文件存在性，但这仅检查**文件是否存在**，不检查**LLM 是否已加载内容到上下文**
- `docs/skill.design.md` 和 `docs/20260909-agent-skills-token-workflow-analysis.md` 确认设计意图为通过 `skill()` 调用单次加载，但无运行时强制机制

**影响：** constraints 未加载时无检测和回退机制，所有约束引用静默失效。

---

## 修复方案

采用**三层防线策略**（belt-and-suspenders），三层互不冲突，逐层降级：

### 第一层：omp 原生主动注入（主机制）

**目标：** omp 运行时通过 `autoloadSkills` 在子 agent 首条 prompt 之前自动注入 constraints 内容。

**变更：**

1. **`agents/linyaps-packaging-runner.agent.md` frontmatter** 添加 `autoloadSkills`：
   ```yaml
   autoloadSkills:
     - linyaps-packaging.constraints
   ```

2. **`for-multica/agent.md` frontmatter** 添加 `autoloadSkills`、`tools`、`permission`：
   ```yaml
   agent_config_path: "for-multica/agent-config.json"
   autoloadSkills:
     - linyaps-packaging.constraints
   tools:
     read: true
     edit: true
     search: true
     execute: true
     todo: true
     skill: true
   permission:
     skill:
       "*": "allow"
   ```

3. **`skills/linyaps-packaging.constraints/SKILL.md` frontmatter** 替换非标准字段：
   - 删除 `user-invocable: false`（RC2）
   - 添加 `hide: true`（RC3）
   ```yaml
   hide: true
   ```

**原理：**
- `autoloadSkills` 通过 `autoload.md` 模板注入 skill body + `Skill: <path>` provenance，不声称用户调用，在子 agent 首条 prompt 之前完成（`omp://skills.md` 确认）
- `hide: true` 从系统提示 skill 列表移除 constraints，避免模型在非预期时机调用，但保持 `skill://linyaps-packaging.constraints` URL 可达
- 同时解决 RC1（主动注入）、RC2（非标准字段）、RC3（列表暴露）、RC6（绕过 `readsSkillUris` 依赖）

### 第二层：opencode 兼容发现路径

**目标：** opencode 运行时和 multica workspace 的 `.omp/skills/` 复制流程能发现 constraints skill。

**变更：**

1. **创建 `.opencode/skills/` → `skills/` 符号链接**：
   ```bash
   ln -s ../skills .opencode/skills
   ```
   使 opencode provider 能从 `.opencode/skills/<name>/SKILL.md` 发现所有 skills。

2. **在 `README.md` Notes 部分补充 `.opencode/` 设置说明**，替换当前指向不存在的 `REFACTOR-PLAN.md` 的引用：
   ```markdown
   - **Symbolic link setup**: When using this repo as an opencode skill,
     create a symlink: `ln -s ../skills .opencode/skills` (or individually
     link `.opencode/skills/linyaps-packaging.constraints/` →
     `skills/linyaps-packaging.constraints/`).
   ```

3. **确保 multica workspace 复制流程包含 constraints skill**：`for-multica/skills/linyaps-packaging-precheck/scripts/precheck.sh` 的 `find_constraints_skill()` 已有 `.omp/skills/` 候选路径，但需确保 multica workspace 初始化时将 constraints skill 复制到 `.omp/skills/` 下。检查 `for-multica/agent-config.json` 的 workspace 初始化逻辑是否包含 constraints skill 文件复制。

**原理：**
- opencode provider（priority 55）从 opencode 专用目录发现 skills（`omp://skills.md` 确认）
- 符号链接避免文件复制，保持单一来源
- 解决 RC4（opencode 发现路径缺失）

### 第三层：Pi 兼容 + prose 回退 + 加载校验

**目标：** Pi 运行时通过 prose 指令加载 constraints；所有运行时增加加载校验机制。

**变更：**

1. **保留 prose `skill()` 调用指令**（不删除）：
   - `skills/linyaps-packaging.constraints/SKILL.md` 第 14-16 行的 prose 指令
   - `agents/linyaps-packaging-runner.agent.md` 第 35 行的 prose 指令
   - 这些是 Pi 运行时的唯一加载机制（Pi 不支持 `autoloadSkills`），也是 omp/opencode 的回退

2. **在 `for-multica/skills/linyaps-packaging-precheck/scripts/precheck.sh` 的 `check_script_integrity()` 中增加 constraints 加载校验**：
   - 当前 `find_constraints_skill()` 仅检查文件存在性
   - 增加一个输出行，在 precheck 结果中明确报告 constraints skill 文件路径，供 agent 确认加载目标
   - 可选：在 agent SKILL.md 中增加"Phase 1 末尾执行 precheck 后，若 `script_integrity` 通过，则立即通过 `skill("linyaps-packaging.constraints", {})` 加载约束"的显式指令

3. **可选：添加 `package.json` with `pi.extensions` manifest**（如果 Pi 环境需要扩展注册）：
   ```json
   {
     "name": "linyaps-packaging-scripts-running-skill",
     "pi": {
       "extensions": ["./skills/linyaps-packaging.constraints"]
     }
   }
   ```
   注：prose 回退在 Pi 支持 `skill://` URL 解析时已足够，`pi.extensions` 仅在需要扩展注册时添加。

**原理：**
- `omp://skills/authoring-extensions.md` 确认 `pi.extensions` 为遗留兼容键
- prose 指令是跨运行时的通用回退机制
- 加载校验解决 RC7（悬空引用无检测）
- 解决 RC5（Pi 兼容）和 RC7（加载校验）

---

## 兼容性矩阵

| 修复层 | 机制 | omp | opencode | Pi |
|--------|------|:---:|:---:|:---:|
| 第一层 | `autoloadSkills` frontmatter | ✅ 主动注入 | ⚠️ 忽略（不识别） | ⚠️ 忽略（不识别） |
| 第一层 | `hide: true` frontmatter | ✅ 从列表隐藏 | ⚠️ 忽略 | ⚠️ 忽略 |
| 第二层 | `.opencode/skills/` 符号链接 | ⚠️ 无害（omp 不从此路径发现） | ✅ 发现 skills | ⚠️ 无害 |
| 第三层 | prose `skill()` 指令 | ✅ 回退机制 | ✅ 回退机制 | ✅ 主机制 |
| 第三层 | precheck 加载校验 | ✅ 文件存在性确认 | ✅ 文件存在性确认 | ✅ 文件存在性确认 |
| 第三层 | `pi.extensions` manifest（可选） | ⚠️ 回退到 `omp.extensions` | ⚠️ 忽略 | ✅ 扩展注册 |

**关键特性：**
- 每层独立有效，不依赖其他层
- omp 运行时：第一层（主）+ 第三层 prose（回退）+ precheck（校验）
- opencode 运行时：第二层（发现）+ 第三层 prose（回退）+ precheck（校验）
- Pi 运行时：第三层 prose（主）+ precheck（校验）+ 可选 `pi.extensions`

---

## 验证方法

### 第一层验证（omp）

1. **`autoloadSkills` 注入验证**：
   - 启动 omp agent（`linyaps-packaging-runner` 或 `for-multica` agent）
   - 检查子 agent 首条 prompt 之前是否注入了 constraints skill body（通过 `autoload.md` 模板格式识别：body + `Skill: <path>`）
   - 验证子 agent 上下文中包含 constraints §1-§7 的约束内容

2. **`hide: true` 验证**：
   - 检查系统提示中的 skill 列表是否不再包含 `linyaps-packaging.constraints`
   - 验证 `skill://linyaps-packaging.constraints` URL 仍然可达（`read skill://linyaps-packaging.constraints` 返回内容）

3. **`user-invocable: false` 移除验证**：
   - 确认 frontmatter 中无 `user-invocable` 字段
   - 确认 `hide: true` 已添加

### 第二层验证（opencode）

1. **符号链接验证**：
   ```bash
   ls -la .opencode/skills/linyaps-packaging.constraints/SKILL.md
   ```
   确认符号链接指向 `skills/linyaps-packaging.constraints/SKILL.md`

2. **opencode 发现验证**：
   - 在 opencode 运行时中启动 agent
   - 检查 skill 列表是否包含 `linyaps-packaging.constraints`
   - 验证 `skill("linyaps-packaging.constraints", {})` 调用可返回内容

3. **multica workspace 复制验证**：
   - 在 multica workspace 中执行 precheck
   - 确认 `script_integrity` 检查通过（constraints skill 文件存在于 `.omp/skills/` 或 `skills/` 路径下）

### 第三层验证（Pi + 回退）

1. **prose 指令验证**：
   - 在 Pi 运行时中启动 agent
   - 验证 LLM 在 Phase 1 末尾执行 `skill("linyaps-packaging.constraints", {})` 调用
   - 验证后续步骤中 `constraints §X` 引用能正确解析

2. **precheck 加载校验验证**：
   - 执行 `precheck.sh`
   - 确认 `script_integrity` 检查结果中包含 constraints skill 路径信息
3. **文档导出验证**：
   - 确认 `docs/plan/20261125-constraints-skill-load-fix-plan.md` 文件存在
   - 确认内容与本计划 `local://constraints-skill-load-fix-plan.md` 一致
   - 确认文件名遵循 `docs/plan/` 目录现有命名约定（`YYYYMMDD-<slug>-plan.md`）
   - 确认首行标题和状态行格式与 `docs/plan/20261028-webhook-n8n-migration-plan.md` 等现有文件一致

---

## 风险评估

| 修复项 | 风险 | 等级 | 缓解措施 |
|--------|------|:----:|----------|
| 添加 `autoloadSkills` | constraints 内容注入每个子 agent 上下文，增加 token 消耗 | 低 | constraints SKILL.md 已设计为精简约束集（118 行），`autoload.md` 模板为 minimal provenance 格式；`hide: true` 防止重复出现在 skill 列表 |
| `hide: true` | 模型无法通过 skill 列表发现 constraints | 低 | `autoloadSkills` 已主动注入内容，无需列表发现；`skill://` URL 仍可达；prose 指令保留 |
| 删除 `user-invocable: false` | 无风险（字段本就无效） | 无 | — |
| `.opencode/skills/` 符号链接 | 符号链接在某些文件系统/部署环境中可能不可用 | 低 | 退化方案：改为文件复制或 `.opencode/skills/linyaps-packaging.constraints/` 单个符号链接 |
| `for-multica/agent.md` 添加 tools/permission | 与 multica 平台约束可能冲突 | 中 | 需确认 multica 平台是否允许 agent frontmatter 中的 tools/permission 字段；若不允许，仅保留 `autoloadSkills` |
| precheck 加载校验增强 | 增加 precheck 执行时间 | 低 | 仅增加一行输出，无额外 I/O |
| `pi.extensions` manifest（可选） | 引入 `package.json` 可能与现有构建流程冲突 | 低 | 仅在需要时添加；prose 回退已足够 |

---

## 变更文件清单

| 文件 | 变更类型 | 变更内容 |
|------|----------|----------|
| `agents/linyaps-packaging-runner.agent.md` | 编辑 | frontmatter 添加 `autoloadSkills: ["linyaps-packaging.constraints"]` |
| `for-multica/agent.md` | 编辑 | frontmatter 添加 `autoloadSkills`、`tools`、`permission` |
| `skills/linyaps-packaging.constraints/SKILL.md` | 编辑 | 删除 `user-invocable: false`，添加 `hide: true` |
| `.opencode/skills` | 新建（符号链接） | → `../skills` |
| `README.md` | 编辑 | 第 537 行 `.opencode/` 设置说明更新 |
| `for-multica/skills/linyaps-packaging-precheck/scripts/precheck.sh` | 编辑（可选） | `check_script_integrity()` 增加_constraints 路径输出 |
| `package.json`（可选） | 新建 | `pi.extensions` manifest（仅 Pi 需要时） |
| `docs/plan/20261125-constraints-skill-load-fix-plan.md` | 新建 | 将本计划导出到仓库 docs/plan/ 目录，命名遵循现有 `YYYYMMDD-<slug>-plan.md` 约定 |

---

## 实施顺序

1. **第一层**（omp 原生）：编辑三个 frontmatter 文件 → 立即对 omp 运行时生效
2. **第二层**（opencode）：创建符号链接 + 更新 README → 对 opencode 运行时生效
3. **第三层**（Pi + 校验）：保留 prose 指令（无变更）+ 增强 precheck 输出 → 对 Pi 运行时生效
4. **第四步**（文档落地）：将本计划导出到 `docs/plan/20261125-constraints-skill-load-fix-plan.md`，便于团队评审和实施追溯。

每层独立可验证，可分批实施。
