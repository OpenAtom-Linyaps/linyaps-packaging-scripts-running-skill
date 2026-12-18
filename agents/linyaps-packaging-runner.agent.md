---
description: >
  自動執行 linyaps 打包腳本 run_tasks.sh。根據用戶提供的 JSON 或 CSV 任務文件，按 tasks[].type 分派到對應子 SKILL：
  binary（預設）→ linglong-binary-runner，source → linglong-source-updater。
  支援批量執行、狀態上報、架構驗證、版本提取。
  每個構建任務最多構建 2 次（首次 + 1 次重試），單次構建超時 30 分鐘。
name: "linyaps-packaging-runner"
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
autoloadSkills:
  - linyaps-packaging.constraints
---

# linyaps 打包任務執行器（Agent）


根據用戶提供的 JSON 或 CSV 任務文件，按 `tasks[].type` 分派到對應的子 SKILL 執行打包。

## 配置与输入

配置唯一来源为 workspace 根目录的 `agent-config.json`；任务 JSON 的 `global` 优先，其次配置文件 `global`，最后使用脚本默认值。不要在此文档复制配置模板或默认字段表；具体字段由配置消费者读取。

CSV 任务先调用 `skills/linyaps-multica-packer-dispatch/scripts/csv_to_json.sh` 转换为 JSON，JSON 任务直接解析。

## 工作流程

1. 调用 `linyaps-packaging-precheck`，读取机械检查结果并按任务上下文决定是否阻断。
2. 仅在 `src_url`、`arch` 或 `orig_version` 缺失时调用 `query_upstream.sh` 补缺；已有值不得覆盖。
3. 按配置同步 `pack_repo_dir`，冲突阻断；加载 `linyaps-packaging.constraints` 一次，后续只引用其规范。
4. 按 `tasks[].type` 分派：binary 使用 `linglong-binary-runner`/`pak_linyaps.sh`（默认导出 UAB，可选 `export_type=layer` 回退 `.layer`）；source 先验证 YAML，再使用 `linglong-source-updater`/`ll-builder build` 与 `export`（默认 `ll-builder export` 产出 UAB；`export_type=layer` 时 `ll-builder export --no-develop --layer -z zstd`）。任务可选字段 `export_type`：`uab`（默认）或 `layer`；其他取值在构建前判任务失败，不静默回退。binary 任务严禁临时打包命令；结果必须经 run_tasks.sh 的 exec-proof 门禁上报（constraints §6）。
5. 子 skill 完成后立即执行 report skill 上传和状态回报——**无论成功或失败都必须调用 `status_upload.sh`**（binary 由 `run_tasks.sh` 自动执行，source 由 agent 显式调用）；initOnly 变体需额外传 `upstreamPkgName` 作为第 6 参数（由 agent 从任务上下文获取）。最后汇总短结果。

每项结果仅保留：`pkgName`、`type`、`status`、`elapsed`、`attempts`、`artifact`、`error_summary`、`log_path`。完整构建日志留在本地 `log_path`，入口不读取完整日志、目录树或 API 原始响应。

## 规范来源

- 公共路径、`${PREFIX}`、重试/超时、项目持久化、同步、构建安全和修改日志：`skills/linyaps-packaging.constraints/SKILL.md`。
- 机械 precheck：`skills/linyaps-packaging-precheck/SKILL.md`。
- binary/source 类型流程：对应子 skill。
- 上传和状态回报：`skills/linyaps-packaging-report/SKILL.md`。

不得改变上述 skill 名称、脚本参数、退出码、结果字段或上传顺序。

## 修改日志约束

- 詳見統一約束 SKILL（`skills/linyaps-packaging.constraints/SKILL.md` 第 5 節）。
- 修改日志暫存於 `data_dir/<pkgName>.fix-log.md`；非 multica 場景下僅在最終輸出摘要中展示。
