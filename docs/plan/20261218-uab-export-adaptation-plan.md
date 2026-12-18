# 方案：为打包运行 Agent 适配 UAB 默认导出

> **状态**：计划已批准并实施完成（implemented）。

## Context

两个参考仓库已将默认导出切换为 UAB：
- `linyaps-app-packaging-script-generator.master` 提交 `a4549ec6a145689e72c3b0c1c36c6bc9fe90d9f3`：binary 的 `pak_linyaps.sh` 新增 `--export_type=uab|layer`（默认 `uab`），`uab` 执行 `ll-builder export` 并将 `<ll_id>_<ll_version>_<linyaps_arch>_main.uab` 移到 `output_dir`；`layer` 模式仍产出 `<ll_id>_<ll_version>_<linyaps_arch>_binary.layer`。
- `debian-rules-to-linyaps-rules` 提交 `5382d8974826891f99f84361f127797001e5fe52`：source 调试默认 `ll-builder export`（UAB，精确匹配 `<id>_<version>_<arch>_main.uab`），`export_type=layer` 时使用 `ll-builder export --no-develop --layer -z zstd`；非法 `export_type` 在构建前中止；不回退到旧格式或旧产物；build/export/run 在项目目录下执行。

本仓库（`linyaps-packaging-runner` / `for-multica` agent）需端到端支持 UAB 产物：binary runner 传递/接受 `export_type`、产物流水线发现、exec-proof 门禁、S3 文件名解析、source updater 导出与产物校验，以及 constraints 与 agent 文档。

任务 schema 新增（binary/source 均适用）：可选字段 `export_type`，取值 `uab`（默认）或 `layer`。其他取值在构建前直接判该任务失败（binary 调 `_report_status "null" "failed"` 上报失败；source 直接返回失败不构建），不得静默回退。

## 实施方案

### 1. 任务 JSON 解析：暴露 `export_type`

在 **全部六个** `common.sh` 副本的 `parse_json()` 中，于 `TASK_{i}_COMMIT` 行后新增一行：
`print(f'TASK_{i}_EXPORT_TYPE=' + json.dumps(t.get('export_type', '')))`
文件：
- `scripts/common.sh`
- `skills/linglong-binary-runner/scripts/common.sh`
- `skills/linglong-source-updater/scripts/common.sh`
- `for-multica/skills/linyaps-multica-packer-dispatch/scripts/common.sh`
- `for-multica/skills/linyaps-packaging-precheck/scripts/common.sh`
- `for-multica/skills/linyaps-packaging-report/scripts/common.sh`

### 2. Binary runner：`skills/linglong-binary-runner/scripts/run_tasks.sh`

在 `run_task()` 中：
- 读取 `local export_var="TASK_${idx}_EXPORT_TYPE"`，`export_type=$(json_strip "${!export_var}")`，为空默认 `uab`。
- 校验 `uab|layer`；非法时：`log_err`、`FAIL_COUNT++`、`RESULTS+=(... 失敗 (不支援的 export_type: ...))`、`_report_status "null" "failed" ...`，然后 `return`。
- 在本脚本新增检测函数（无现成等价函数）：
  `supports_export_type() { grep -q -- '--export_type' "$1" 2>/dev/null; }`
  支持则将 `--export_type="$export_type"` 追加到 `cmd`；不支持则记录 INFO 并省略该参数（旧版 `pak_linyaps.sh` 只产出 layer，下方产物检测仍可接受）。
- `pak_linyaps.sh` 成功后，在 `$OUTPUT_DIR` 用 `-maxdepth 1 -type f -newermt "@$start_time"`（开始时间用 epoch `start_time`）查找本轮产物：
  - UAB：`$OUTPUT_DIR/${pkg_name}_*_main.uab`
  - Layer：`$OUTPUT_DIR/${pkg_name}_*_binary.layer`
  - 优先取 UAB；仅当无 UAB 时取 layer。不得选取早于 `start_time` 的文件。
- `write_exec_proof()` 参数注释与 JSON 中把键 `"layers"` 改为 `"artifacts"`（条目仍为 `{"file","sha256"}`）；函数名与参数不变。
- 将所有找到的产物写入 proof；以 `artifacts[0]` 调 `_report_status ... "non-verified"`。找不到任何产物时按现状上报 `null` `failed`。

更新 `skills/linglong-binary-runner/SKILL.md` 类型约束：说明可选 `export_type`、默认 UAB 产物、仅 `export_type=layer` 时为 layer。

### 3. Source updater runner：`skills/linglong-source-updater/scripts/run_tasks.sh`

尽管文件头标注已弃用，`csv_to_json.sh` 仍会把 source 任务分派到该脚本；保持一致：
- 读取 `TASK_${idx}_EXPORT_TYPE`，默认 `uab`，校验 `uab|layer`；非法 → `FAIL_COUNT++`、结果失败、`return`。
- 导出前用内联 python 从 `$project_dir/linglong.yaml` 解析命名要素（PyYAML 已有依赖检查）：
  `ll_id = package.id`，`ll_version = 顶层 version 或 package.version`，`linyaps_arch = package.architecture 或 "x86_64"`。`ll_id` 或 `ll_version` 为空 → 构建阶段判失败。
- Step S-6 按模式导出：
  - `uab`：`ll-builder export`，期望产物 `${ll_id}_${ll_version}_${linyaps_arch}_main.uab`
  - `layer`：`ll-builder export --no-develop --layer -z zstd`，期望产物 `${ll_id}_${ll_version}_${linyaps_arch}_binary.layer`
- 成功后用 `-newermt "@$start_time"` 精确查找 `$project_dir/$artifact_name` 并移到 `$OUTPUT_DIR`。未找到不得判成功：记录错误、`FAIL_COUNT++`、结果失败、`return`。

更新 `skills/linglong-source-updater/SKILL.md` Phase C 契约：
- 输入任务字段 `export_type`（默认 `uab` 或 `layer`；其他取值在构建前判任务失败）。
- 默认：`ll-builder build --skip-output-check` 后 `ll-builder export`（cwd = `<project_dir>`），精确产物 `<package.id>_<version>_<arch>_main.uab`。
- `export_type=layer`：`ll-builder export --no-develop --layer -z zstd`，精确产物 `<package.id>_<version>_<arch>_binary.layer`。
- 仅精确检测（`-maxdepth 1 -type f -name "$artifact_name" -newermt "@$start_time"`），不得回退到另一种格式或旧文件；缺失产物 = 任务失败。
- `ll_id`/`ll_version`/`linyaps_arch` 取自 `linglong.yaml`：`package.id`、顶层 `version`（缺失回退 `package.version`）、`package.architecture`（缺失默认 `x86_64`）。
- 状态上报示例参数改为 `<artifact_file>`（`.uab` 或 `.layer`）。
- 重试/超时与 `TASK_TYPE=source` 上报规则保持不变。

### 4. 上报脚本：接受 UAB 文件名 + `artifacts` proof

同时修改 `for-multica/skills/linyaps-packaging-report/scripts/status_upload.sh` 与 `status_upload_initOnly.sh`：
- 替换后缀剥离逻辑：
  ```bash
  case "$filename" in
      *_binary.layer) no_suffix="${filename%_binary.layer}" ;;
      *_main.uab)     no_suffix="${filename%_main.uab}" ;;
      *) echo "ERROR: unsupported artifact filename (expected *_main.uab or *_binary.layer): $filename" >&2; exit 1 ;;
  esac
  ```
  后续架构/版本/包名提取保持不变。
- exec-proof 门禁 python 改读 `p.get("artifacts")` 而非 `p.get("layers")`。
- 注释/示例从 `_binary.layer` 更新为同时说明 `_main.uab` 默认与 `_binary.layer` layer 模式；`verify_upload.sh` 示例 URL 从 `.layer` 改为 `.uab`（仅注释/文档，行为不变）。

更新 `for-multica/skills/linyaps-packaging-report/SKILL.md`：`<layer_file>` 改为 `<artifact_file>`（默认 `.uab`，layer 模式 `.layer`），文件名解析支持两种后缀。

### 5. Constraints 与 Agent 文档

- `skills/linyaps-packaging.constraints/SKILL.md`：
  - §3 Issue-60 行：将“`.layer` 仅取本轮 `export` 生成的”替换为“产物（默认 UAB `<id>_<version>_<arch>_main.uab`；`export_type=layer` 时 `<id>_<version>_<arch>_binary.layer`）仅取本轮 `export` 生成的”。
  - §6/§7：binary/source 成功上报 filepath 接受 `.uab`（默认）或 `.layer`；增加一句：任务 `export_type` 可选 `uab`/`layer` 默认 `uab`；非法值在构建前判任务失败，不静默回退。
- `for-multica/agent.md` 与 `agents/linyaps-packaging-runner.agent.md`：加入同样的 `export_type` 契约行；binary/source 描述改为默认导出 UAB、可选 layer 回退。
- `README.md` 与 `README.zh-CN.md`：流程图 S-6 改为 `ll-builder export → move .uab/.layer to output`，binary 描述改为默认 UAB（`--export_type=layer` 为 layer），Issue-60 条目同步措辞。

### 6. 导出实施方案到 `docs/plan/`

实现完成后，将本方案全文（从 `# 方案：为打包运行 Agent 适配 UAB 默认导出` 到“假设与意外处理”末尾，含第 6 步本身）写入新文件 `docs/plan/20261218-uab-export-adaptation-plan.md`，并在标题下一行加状态说明 `> **状态**：计划已批准并实施完成（implemented）。`（对齐 `docs/plan/20261208-dispatch-assign-first-plan.md` 的中文标题与 `##`/`###` 层级）。不得修改或覆盖其他已有文件。

## 关键文件与锚点

- `skills/linglong-binary-runner/scripts/run_tasks.sh`：`write_exec_proof()` 与成功产物 glob `"$OUTPUT_DIR/${pkg_name}_"*"_binary.layer"`。
- `for-multica/skills/linyaps-packaging-report/scripts/status_upload.sh`、`status_upload_initOnly.sh`：文件名后缀解析与 exec-proof python 门禁（`for l in p.get("layers")`）。文件跟踪在 `for-multica/skills/linyaps-packaging-report/scripts/`，运行时部署为 `skills/linyaps-packaging-report/scripts/`。本仓库只改 `for-multica/` 副本。
- `skills/linglong-source-updater/SKILL.md` Phase C 与 `skills/linglong-source-updater/scripts/run_tasks.sh` S-6 导出。
- `skills/linyaps-packaging.constraints/SKILL.md` §3/§6/§7。

## 验证

最后编辑完成后，从仓库根目录执行，仅使用临时目录：

1. 语法：对全部修改的 `.sh` 执行 `bash -n`（`skills/linglong-binary-runner/scripts/run_tasks.sh`、`skills/linglong-source-updater/scripts/run_tasks.sh`、两个上报脚本、所有修改的 `common.sh`）。
2. 上报解析与门禁（`status_upload.sh` 与 `status_upload_initOnly.sh`）：临时 `OUTPUT_DIR`，PATH stub `rclone`（exit 0）与 `curl`（把 `-d` body 记录到文件，对 `-I`/`-w` 探测返回 HTTP 200 / `Content-Length: 10`），设置 `LINYAPS_S3_*` 且设 `LINYAPS_WEBHOOK_URL=http://stub`（regular）或 `LINYAPS_WEBHOOK_INIT_URL=http://stub`（initOnly，并传第 6 参数 `upstreamPkgName`）：
   - 文件 `com.example.app_1.0.0_x86_64_main.uab` + 合法 `com.example.app.exec-proof.json`（`"artifacts":[{file,sha256}]`）→ 输出无 `BLOCKED`，webhook JSON 含 `"linyapsPkgName":"com.example.app"`、`"linyapsPkgArch":"x86_64"`、`"linyapsPkgVer":"1.0.0"`，`linyapsPkgUrl` 以 `_main.uab` 结尾。
   - 同文件但 sha256 错误 → 输出含 `BLOCKED: pak_linyaps_bypass`。
   - `_binary.layer` 文件名解析结果一致；未知 `.zip` 文件名以非零退出并提示 unsupported artifact。
3. Binary runner 端到端（临时 workspace）：真实 `git init` 的 `PACK_REPO_DIR`，伪项目 `CI_ll_com.example.app/pak_linyaps.sh` 记录参数并写出 `$output_dir/com.example.app_1.0.0_x86_64_main.uab`（收到 `--export_type=layer` 时写 `_binary.layer`），在 `SRC_DIR/app.deb` 预置源文件跳过下载，PATH stub `rclone`/`curl`，环境变量 `LINYAPS_PROJECTS_GIT_REPO`、`LINYAPS_S3_*`、`LINYAPS_WEBHOOK_URL`。任务 JSON 省略 `export_type`：
   - proof JSON 含 `artifacts[0].file` 以 `_main.uab` 结尾，webhook JSON `linyapsPkgUrl` 以 `_main.uab` 结尾，pak 日志参数含 `--export_type=uab`。
   - 任务 JSON `export_type: "layer"` → 产物/proof/url 以 `_binary.layer` 结尾，参数含 `--export_type=layer`。
   - 任务 JSON `export_type: "zip"` → 任务上报 `failed`，pak 脚本未被调用。
4. Source runner 端到端（临时 workspace）：fixture `linglong.yaml` 能通过 `validate-linglong-yaml.py`（输入无 sources；输出由 `update-linglong-yaml.py` 生成，含 `package.id: com.example.app`、version `1.0.0`、architecture `x86_64`），PATH 上伪 `ll-builder` 记录参数并生成 `com.example.app_1.0.0_x86_64_main.uab`（layer 参数时生成 `_binary.layer`），stub `curl` 提供本地 fixture 归档及已知 sha256。省略 `export_type` 运行 source `run_tasks.sh` → `ll-builder export` 不带 `--layer`，产物移到 `OUTPUT_DIR` 为 `com.example.app_1.0.0_x86_64_main.uab`；`export_type: "layer"` → 参数含 `--no-develop --layer -z zstd` 且 `.layer` 被移动；`export_type: "zip"` → 构建前失败。
5. docs 导出验证：`test -f docs/plan/20261218-uab-export-adaptation-plan.md && grep -q '状态' docs/plan/20261218-uab-export-adaptation-plan.md`，并确认包含第 1–5 步全部改动与验证条目。

## 假设与意外处理

- `export_type` 为可选任务 JSON 字段，不加入 CSV 输入（CSV→JSON 只保留现有列；需要 layer 模式的任务直接传 JSON 或自定义转换）。
- 对于缺少 `--export_type` 的旧版 binary 项目，默认 `uab` 不判失败：不传该参数，产物检测接受其 `.layer` 输出；显式 `export_type=layer` 时其行为本就是 layer。
- Source 产物命名遵循规则仓库算法；`package.architecture` 缺失时默认 `x86_64`（与参考提交一致）。
