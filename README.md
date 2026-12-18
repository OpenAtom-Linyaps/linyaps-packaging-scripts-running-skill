English | **[中文](README.zh-CN.md)**

# linyaps Packaging Runner

Automated task orchestration for [linyaps](https://www.linyaps.org.au/) packaging. Reads task definitions from **JSON** or **CSV** files and dispatches them to the appropriate sub-skill — **binary** tasks use `pak_linyaps.sh` for pre-adapted projects; **source** tasks use `ll-builder build` + `ll-builder export` for source-compiled projects.

## Table of Contents

- [Prerequisites](#prerequisites)
- [Architecture Overview](#architecture-overview)
- [Project Structure](#project-structure)
- [Quick Start](#quick-start)
- [Task File Formats](#task-file-formats)
  - [JSON Format](#json-format)
  - [CSV Format](#csv-format)
- [Task Types](#task-types)
  - [Binary (default)](#binary-default)
  - [Source](#source)
- [Command-Line Reference](#command-line-reference)
  - [csv_to_json.sh](#csv_to_jsonsh)
- [Execution Flow](#execution-flow)
- [Architecture Validation](#architecture-validation)
- [Troubleshooting](#troubleshooting)
- [Notes](#notes)

---

## Prerequisites

| Dependency | Purpose |
|------------|---------|
| `bash` ≥ 4.0 | Script execution |
| `python3` | JSON parsing, CSV conversion, architecture validation |
| `curl` | Downloading upstream source packages |
| `rclone` | S3 artifact upload (credentials via `LINYAPS_S3_*` env) |
| `jq` (optional) | Human-readable JSON inspection |
| `ll-builder` | Source-compiled tasks only |
| `python3-ruamel.yaml` | Source tasks: linglong.yaml update |
| `python3-yaml` | Source tasks: YAML validation |

S3 artifacts are uploaded with credentials supplied **only via session environment
variables** — never committed, never written to `rclone.conf` or `agent-config.json`:

| Variable | Required | Purpose |
|----------|:---:|---------|
| `LINYAPS_S3_ENDPOINT` | ✅ | S3 API endpoint, e.g. `http://s3.example.org:8333` |
| `LINYAPS_S3_ACCESS_KEY_ID` | ✅ | Access key ID |
| `LINYAPS_S3_SECRET_ACCESS_KEY` | ✅ | Secret access key |
| `LINYAPS_S3_BUCKET` | ✅ | Target bucket |
| `LINYAPS_S3_REGION` | — | Defaults to `us-east-1` |
| `LINYAPS_S3_ACL` | — | Object ACL, defaults to `public-read` |
| `LINYAPS_S3_REMOTE_NAME` | — | In-process rclone remote name, defaults to `s3pkg` |
| `LINYAPS_PROJECTS_GIT_REPO` | ✅ | Packaging scripts git repo SSH URL for `<pack_repo_dir>` sync (blocks if unset) |

`report_endpoints.sh` translates these into in-process `RCLONE_CONFIG_<REMOTE>_*`
variables when sourced. It also sets `RCLONE_CONFIG=/dev/null` so a host `rclone.conf`
cannot contribute residual keys (`env_auth`, `session_token`, `acl`, …) to the same-named
remote — with the tradeoff that other remotes from that file are invisible to `rclone`
in the sourcing shell. `LINYAPS_S3_REMOTE_NAME` must match `[A-Za-z0-9_]+`; an invalid
name disables S3 rather than producing an unusable remote. Missing any required variable
marks the upload `upload-failed`.

## Architecture Overview

```
User Task (JSON/CSV)
    │
    ▼
┌─────────────────────────────────────┐
│  agents/linyaps-packaging-runner    │  ← Agent entry (dispatch logic)
│  ├─ reads agent-config.json         │
│  ├─ groups tasks by type            │
│  └─ dispatches to sub-skill         │
└──────────┬──────────────────────────┘
       type│                    type
    ┌──────┴──────┐      ┌──────┴──────┐
    │ binary      │      │ source      │
    │ (or unset)  │      │             │
    ▼             ▼      ▼             ▼
┌──────────────────┐ ┌──────────────────────┐
│ linglong-binary- │ │ linglong-source-     │
│ runner           │ │ updater              │
│                  │ │                      │
│ pak_linyaps.sh   │ │ ll-builder build     │
│                  │ │ ll-builder export    │
└──────────────────┘ └──────────────────────┘
```

## Project Structure

```
.
├── agents/
│   └── linyaps-packaging-runner.agent.md   # Agent entry point
├── agent-config.json                       # Global configuration
├── scripts/
│   ├── common.sh                           # Shared library (15 functions + build constraints)
│   └── check-agent-status.sh               # Agent health check
├── scripts-manifest.json                    # Script distribution map
├── skills/
│   ├── config/
│   │   └── arch_mapping.json               # URL arch keyword → linyaps arch
│   ├── linglong-binary-runner/             # Binary packaging sub-skill
│   │   ├── SKILL.md
│   │   └── scripts/
│   │       ├── common.sh                   # Shared library (copy)
│   │       ├── run_tasks.sh                # Binary task executor
│   │       └── validate_projects.sh        # Pre-flight check
│   ├── linglong-source-updater/            # Source compilation sub-skill
│       ├── SKILL.md
│       ├── scripts/
│       │   ├── common.sh                   # Shared library (copy)
│       │   ├── run_tasks.sh                # Source task executor (6 steps)
│       │   ├── download-and-checksum.sh    # Download + sha256 + analysis
│       │   ├── update-linglong-yaml.py     # Insert sources/build rules
│       │   └── validate-linglong-yaml.py   # Dual-mode YAML validator
│       └── references/
│           └── manifests-for-yaml.md       # linglong.yaml field spec
│   ├── linyaps-packaging-precheck/          # Pre-flight environment check skill
│   │   ├── SKILL.md
│   │   └── scripts/
│   │       ├── common.sh                   # Shared library (copy)
│   │       ├── precheck.sh                 # Unified pre-flight checker
│   │       └── query_upstream.sh           # Upstream info lookup
│   ├── linyaps-packaging-report/            # Artifact upload & status reporting
│   │   ├── SKILL.md
│   │   └── scripts/
│   │       ├── common.sh                   # Shared library (copy)
│   │       ├── status_upload.sh            # Upload + status report (regular)
│   │       ├── status_upload_initOnly.sh   # Upload + status report (init-only)
│   │       ├── verify_upload.sh            # S3 upload verification
│   │       └── report_endpoints.sh         # Endpoint/storage resolution (env-injected)
│   └── linyaps-multica-packer-dispatch/     # Multica dispatch sub-skill
│       ├── SKILL.md
│       └── scripts/
│           ├── common.sh                   # Shared library (copy)
│           ├── check-agent-status.sh        # Agent health check (copy)
│           ├── csv_to_json.sh              # CSV-to-JSON converter & unified entry
│           ├── detect_init_source.sh        # Init source detection
│           └── dispatch.sh                 # Dispatch orchestrator
├── for-multica/
│   ├── agent.md                            # Multica platform adapter
│   └── agent-config.json                   # Multica config
├── example/                                # Example projects & generators
├── task-example.json                       # Reference JSON (binary + source)
└── REFACTOR-PLAN.md                        # Architecture design doc
```

### Key Files Explained

| File | Description |
|------|-------------|
| `agents/linyaps-packaging-runner.agent.md` | **Agent entry** — reads config, groups tasks by `type`, dispatches to sub-skills |
| `agent-config.json` | Global config: `pack_repo_dir`, `projects_repo`, `output_dir`, `build_tmp_dir`, `src_dir` |
| `skills/linyaps-multica-packer-dispatch/scripts/csv_to_json.sh` | **Unified entry point** — accepts CSV or JSON, converts CSV to JSON, triggers agent dispatch |
| `scripts/common.sh` | Shared library used by all sub-skill scripts (colored output, parse_json, download, arch validation, build retry + timeout, `sync_projects_root`, etc.) |
| `skills/linglong-binary-runner/scripts/run_tasks.sh` | **Binary executor** — downloads sources, validates arch, runs `pak_linyaps.sh` per task |
| `skills/linglong-source-updater/scripts/run_tasks.sh` | **Source executor** — 6-step pipeline (validate → download+checksum → update YAML → build → export) |
| `skills/config/arch_mapping.json` | Maps URL arch keywords (`amd64`, `x64`, `aarch64`) to linyaps arch identifiers (`x86_64`, `arm64`) |
| `scripts-manifest.json` | Script distribution map — tracks which skills carry copies of which root `scripts/` files |
| `task-example.json` | Reference JSON task file with both binary and source task examples |

---

## Script Distribution

The root [`scripts/`](scripts/) directory contains only **shared library** scripts
(`common.sh`, `check-agent-status.sh`). Business scripts are organized by skill
according to their workflow phase:

- **Pre-flight** (`linyaps-packaging-precheck`): environment checks + upstream data lookup
- **Packaging** (`linglong-binary-runner` / `linglong-source-updater`): build execution
- **Reporting** (`linyaps-packaging-report`): artifact upload + status reporting
- **Dispatch** (`linyaps-multica-packer-dispatch`): Multica platform assignment logic

> **Maintenance rule**: Each skill's scripts directory is the single source of truth
> for its scripts. See [`scripts-manifest.json`](scripts-manifest.json) for the complete mapping.

| Script | Root (authoritative) | linglong-binary-runner | linglong-source-updater | linyaps-packaging-precheck | linyaps-packaging-report | linyaps-multica-packer-dispatch |
|--------|:---:|:---:|:---:|:---:|:---:|:---:|
| `common.sh` | ✅ | ✅ | ✅ | ✅ | ✅ | ✅ |
| `check-agent-status.sh` | ✅ | — | — | — | — | ✅ |
| `csv_to_json.sh` | — | — | — | — | — | ✅ |
| `precheck.sh` | — | — | — | ✅ | — | — |
| `query_upstream.sh` | — | — | — | ✅ | — | — |
| `status_upload.sh` | — | — | — | — | ✅ | — |
| `status_upload_initOnly.sh` | — | — | — | — | ✅ | — |
| `verify_upload.sh` | — | — | — | — | ✅ | — |
| `report_endpoints.sh` | — | — | — | — | ✅ | — |
| `detect_init_source.sh` | — | — | — | — | — | ✅ |
| `dispatch.sh` | — | — | — | — | — | ✅ |

### Per-Skill Script Inventory

| Skill Path | Shared (copied from `scripts/`) | Private (skill-specific) |
|------------|--------------------------------|--------------------------|
| `skills/linglong-binary-runner/scripts/` | `common.sh` | `run_tasks.sh`, `validate_projects.sh` |
| `skills/linglong-source-updater/scripts/` | `common.sh` | `run_tasks.sh`, `download-and-checksum.sh`, `update-linglong-yaml.py`, `validate-linglong-yaml.py` |
| `skills/linyaps-packaging-precheck/scripts/` | `common.sh` | `precheck.sh`, `query_upstream.sh` |
| `skills/linyaps-packaging-report/scripts/` | `common.sh` | `status_upload.sh`, `status_upload_initOnly.sh`, `verify_upload.sh`, `report_endpoints.sh` |
| `skills/linyaps-multica-packer-dispatch/scripts/` | `common.sh`, `check-agent-status.sh` | `csv_to_json.sh`, `detect_init_source.sh`, `dispatch.sh` |

---

## Quick Start

### Using a CSV file

```bash
# 1. Prepare a CSV file with headers: 记录ID,包名,架构,版本,网站地址,下载地址

# 2. Preview the generated JSON (dry-run mode)
./skills/linyaps-multica-packer-dispatch/scripts/csv_to_json.sh my-tasks.csv --dry-run

# 3. Execute packaging with your adapted projects
./skills/linyaps-multica-packer-dispatch/scripts/csv_to_json.sh my-tasks.csv \
  --pack_repo_dir=/path/to/adapted/projects
```

### Using a JSON file

```bash
# Direct execution with a JSON task file containing type=binary tasks
./skills/linyaps-multica-packer-dispatch/scripts/csv_to_json.sh task-example.json
```

> **Note:** Starting directly with `csv_to_json.sh` is backward compatible — it detects JSON files and passes them through.

---

## Task File Formats

### JSON Format

A JSON task file contains a `global` configuration block and a `tasks` array:

```json
{
  "global": {
    "pack_repo_dir": "/path/to/projects",
    "output_dir": "./output",
    "build_tmp_dir": "./build_cache",
    "src_dir": "./src"
  },
  "tasks": [
    {
      "pkgName": "com.opera.browser",
      "type": "binary",
      "src_url": "https://download3.operacdn.com/pub/opera/desktop/130.0.5847.92/linux/opera-stable_130.0.5847.92_amd64.deb",
      "arch": "x86_64",
      "orig_version": "130.0.5847.92"
    },
    {
      "pkgName": "com.example.sourceapp",
      "type": "source",
      "src_url": "https://example.com/sourceapp-2.0.tar.gz",
      "arch": "x86_64",
      "orig_version": "2.0",
      "kind": "archive",
      "name": "src"
    }
  ]
}
```

#### Global Configuration

| Field | Required | Default | Description |
|-------|----------|---------|-------------|
| `pack_repo_dir` | **Yes** | — | Root directory containing adapted packaging projects |
| `projects_repo` | No | *(deprecated)* | Unused — repo URL now via `LINYAPS_PROJECTS_GIT_REPO` env var only |
| `output_dir` | No | `./output` | Directory for build outputs |
| `build_tmp_dir` | No | `./build_cache` | Writable temporary-directory root; each binary task gets a random `mktemp -d` child |
| `src_dir` | No | `./src` | Directory for downloaded source packages |

#### Task Entry Fields

| Field | Required | Description |
|-------|----------|-------------|
| `pkgName` | **Yes** | Package name, used to locate project directory (e.g., `com.opera.browser`) |
| `type` | No | Task type: `binary` (default) or `source` |
| `export_type` | No | Export mode: `uab` (default) or `layer`; any other value fails the task before build |
| `src_url` | **Yes** | Upstream source download URL |
| `arch` | **Yes** | Target architecture: `x86_64` or `arm64` |
| `orig_version` | No | Upstream version string; auto-extracted from `src_url` if empty |
| `kind` | Source only | Source kind: `archive`, `git`, `file`, `dsc` (default: `archive`) |
| `name` | Source only | Source name field in linglong.yaml `sources` entry (default: `src`) |

**Optional: Version Extraction Patterns** (top-level `version_extract_examples`):

When `orig_version` is empty, the script matches `src_url` against these regex patterns to extract the version automatically. See `agent-config.json` for examples.

---

### CSV Format

CSV files must use UTF-8 encoding with the following header row:

```csv
记录ID,包名,架构,版本,网站地址,下载地址
```

#### Field Mapping

| CSV Column | JSON Field | Required | Description |
|------------|------------|----------|-------------|
| `记录ID` | *(ignored)* | No | Reference ID, not used |
| `包名` | `pkgName` | **Yes** | Package name for project directory lookup |
| `架构` | `arch` | **Yes** | Target architecture (`x86_64` / `arm64`) |
| `版本` | `orig_version` | No | Upstream version; auto-extracted from URL if empty |
| `网站地址` | *(ignored)* | No | Project homepage, not used |
| `下载地址` | `src_url` | **Yes** | Upstream source download URL |

> **Note:** CSV tasks are treated as `type=binary` by default. For source tasks, use JSON format with `"type": "source"`.

#### Data Cleaning

The converter automatically handles:
- **Whitespace trimming**: Leading/trailing spaces and tabs removed
- **Header aliases**: Both simplified (下载地址) and traditional (下載地址) Chinese headers accepted
- **Row skipping**: Rows missing required fields silently skipped

#### Global Configuration for CSV

Since CSV files have no `global` section, configuration is provided via:

1. **Command-line arguments** (highest priority):
   ```bash
   ./skills/linyaps-multica-packer-dispatch/scripts/csv_to_json.sh tasks.csv \
     --pack_repo_dir=/path/to/projects \
     --output_dir=./output
   ```

2. **JSON config file** (`--config`):
   ```bash
   ./skills/linyaps-multica-packer-dispatch/scripts/csv_to_json.sh tasks.csv --config=global_config.json
   ```

3. **Default values** (lowest priority):
   | Parameter | Default |
   |-----------|---------|
   | `pack_repo_dir` | `./projects` |
   | `output_dir` | `./output` |
   | `build_tmp_dir` | *(auto-generated)* |
   | `src_dir` | `./src` |

---

## Task Types

### Binary (default)

- **Entry point**: `pak_linyaps.sh`
- **Scope**: Pre-adapted packaging projects (project directory contains `pak_linyaps.sh` + `templates/linglong.yaml`)
- **Sub-skill**: `linglong-binary-runner`
- **Execution**: Download source → validate arch → locate project → run `pak_linyaps.sh` (passing `--export_type=<uab|layer>` when supported; legacy scripts omit it) → default UAB `<pkgName>_<version>_<arch>_main.uab`, `export_type=layer` → `_binary.layer`
- **Constraint**: Must NOT modify `linglong.yaml` or call `ll-builder` directly. Binary success reporting is gated on the exec-proof written by `run_tasks.sh` — bypassed builds are blocked as `blocked:pak_linyaps_bypass` (constraints §6)

### Source

- **Entry point**: `ll-builder build` + `ll-builder export` (default UAB `<id>_<version>_<arch>_main.uab`; `export_type=layer` → `ll-builder export --no-develop --layer -z zstd`, exact `_binary.layer`)
- **Scope**: Source projects with a `linglong.yaml` (but no `pak_linyaps.sh`)
- **Sub-skill**: `linglong-source-updater`
- **Execution**: 6-step pipeline — validate → download+checksum → update YAML → validate output → build → export (with retry + timeout on build/export)
- **Constraint**: Input `linglong.yaml` must pass pre-validation (no `sources` section); build rules must use `${PREFIX}` paths

---

## Command-Line Reference

### csv_to_json.sh

**Unified entry point** — accepts both CSV and JSON files, converts CSV to JSON, then triggers the agent dispatch flow.

```
./skills/linyaps-multica-packer-dispatch/scripts/csv_to_json.sh <task.csv|task.json> [options]
```

| Option | Default | Description |
|--------|---------|-------------|
| `--pack_repo_dir=<path>` | `./projects` | Root directory of adapted packaging projects |
| `--output_dir=<path>` | `./output` | Output directory for build artifacts |
| `--build_tmp_dir=<path>` | *(auto)* | Build cache directory |
| `--src_dir=<path>` | `./src` | Directory for downloaded source packages |
| `--config=<file.json>` | *(none)* | JSON config file providing `global` settings |
| `--output=<file.json>` | *(auto)* | Output path for the generated JSON task file |
| `--dry-run` | `false` | Generate JSON only; do not execute packaging |
| `--help` | — | Show usage information |

**Behavior by file type:**
- **CSV input** → Converts to JSON → Agent dispatches tasks by type
- **JSON input** → Passes through directly to agent dispatch

---

## Execution Flow

```
┌──────────────────────────────────────────────────────────────┐
│  1. Load Configuration                                       │
│     agent-config.json → global settings + version patterns   │
├──────────────────────────────────────────────────────────────┤
│  2. Parse & Initialize                                       │
│     CSV → csv_to_json.sh → JSON                              │
│     JSON → direct use                                        │
│     Create: src_dir, output_dir, build_tmp_dir               │
├──────────────────────────────────────────────────────────────┤
│  3. Dispatch by Type (Agent Phase)                           │
│     ┌──────────────────────────────────────────────────┐     │
│     │ Group tasks by tasks[].type (default: "binary")   │     │
│     │ Write subtask JSON for each group                  │     │
│     │ Call sub-skill:                                     │     │
│     │   binary → linglong-binary-runner                  │     │
│     │   source → linglong-source-updater                 │     │
│     └──────────────────────────────────────────────────┘     │
├──────────────────────────────────────────────────────────────┤
│  4. Binary Execution (per task)                              │
│     ┌──────────────────────────────────────────────────┐     │
│     │ a. Extract version from URL (if empty)            │     │
│     │ b. Validate architecture (URL vs declared arch)   │     │
│     │ c. Download source package                        │     │
│     │ d. Locate project (CI_ll_<pkgName> / <pkgName>)  │     │
│     │ e. Detect --build_tmp_dir support                 │     │
│     │ f. Execute pak_linyaps.sh                         │     │
│     └──────────────────────────────────────────────────┘     │
├──────────────────────────────────────────────────────────────┤
│  5. Source Execution (6 steps per task)                      │
│     ┌──────────────────────────────────────────────────┐     │
│     │ S-1: Validate input linglong.yaml (no sources)    │     │
│     │ S-2: Download + sha256 + directory analysis       │     │
│     │ S-3: Insert sources + fix build rules in YAML     │     │
│     │ S-4: Validate output linglong.yaml (has sources)  │     │
│     │ S-5: ll-builder build                             │     │
│     │ S-6: ll-builder export → move .uab/.layer to output│     │
│     └──────────────────────────────────────────────────┘     │
├──────────────────────────────────────────────────────────────┤
│  6. Output Summary                                           │
│     Total / Success / Fail counts + per-task details         │
└──────────────────────────────────────────────────────────────┘
```

Each task produces a log file at `<output_dir>/<pkgName>.log`.

### Build Constraints

Both binary and source builds apply automatic retry and build-progress detection, configurable via environment variables:

| Variable | Default | Description |
|----------|---------|-------------|
| `MAX_BUILD_ATTEMPTS` | `2` | Max execution attempts per build task (first try + 1 retry) |
| `BUILD_TIMEOUT_SEC` | `1800` | Initial wait window in seconds per attempt (30 minutes) |

- **Build-progress detection**: When the initial window expires, do **not** judge timeout solely by exit code 124. Every 10 minutes invoke `scripts/check-build-active.sh`; if a `ll-builder` / `fuse-overlayfs` / `erofsfuse` process is still detected, the build is still in progress — keep waiting (avoids misjudging long builds as timed out).
- **Binary**: The entire `pak_linyaps.sh` invocation is wrapped with retry + initial wait window.
- **Source**: Steps S-5 (`ll-builder build`) and S-6 (`ll-builder export`) each have an individual window; if S-6 fails, the retry restarts from S-5.
- **pack_repo_dir sync**: Before any build, `run_tasks.sh` calls `sync_projects_root` to keep `<pack_repo_dir>` in sync with its upstream repo (`LINYAPS_PROJECTS_GIT_REPO` env var, external inject). It runs `git fetch` → detects behind count → `git stash push -u` → `git rebase --autostash` → `git stash pop`. On rebase/stash conflict it exits `1` and **blocks** the run; local changes are preserved in the stash/worktree and are never force-pushed. Missing `LINYAPS_PROJECTS_GIT_REPO` = block (exit 1).
- **Cache-reuse boundary (Issue-60)**: Only the ll-builder dependency cache (base/runtime/build_depends) is reused. The `version`/`sources` of `linglong.yaml` and the artifacts (default UAB `<id>_<version>_<arch>_main.uab`; `_binary.layer` when `export_type=layer`) must be **from the current round**; an empty/failed `orig_version` extraction → **block**, never fall back to a historical version; only take the artifact produced by the current-round `export`, never substitute a stale `.uab`/`.layer` as this round's success.
- Failed attempts wait 10 seconds before retrying.
- Failed attempts wait 10 seconds before retrying.

---

## Architecture Validation

Before downloading, the script validates that the architecture declared in the task matches the architecture implied by the download URL.

### How It Works

1. **Token matching**: Scans the URL for known architecture keywords from `arch_mapping.json`
   - `amd64`, `x64`, `x86_64`, `intel` → `x86_64`
   - `arm64`, `aarch64`, `armv8` → `arm64`
   - `i386`, `i686`, `armhf`, `armv7` → unsupported (triggers mismatch)

2. **Regex matching**: Applies URL-pattern-specific rules
   - `linux-deb-x64/stable` → `x86_64` (VS Code style)
   - `_amd64.deb` → `x86_64` (Debian package suffix)

3. **Result handling**:

   | Result | Behavior |
   |--------|----------|
   | **MATCH** | ✅ Proceed with packaging |
   | **MISMATCH** | ❌ Skip task, count as failure |
   | **UNKNOWN** | ⚠️ Print LLM analysis prompt, continue execution |

### Example

```
[OK] 架構驗證通過: URL 含架構(x86_64) → 宣告 arch(x86_64) ✓
[ERROR] 架構不匹配: URL 含架構(x86_64)，但宣告 arch 為 arm64
```

---

## Troubleshooting

### "找不到項目目錄" (Project directory not found)

The script looks for project directories under `pack_repo_dir` in this order:
1. `CI_ll_<pkgName>/pak_linyaps.sh`
2. `<pkgName>/pak_linyaps.sh`
3. Fuzzy match: any directory containing `<pkgName>` with a `pak_linyaps.sh`

**Solution**: Ensure your adapted projects are in `pack_repo_dir` and follow the `CI_ll_<pkgName>` naming convention.

### "架構不匹配" (Architecture mismatch)

The URL contains architecture keywords that contradict the declared `arch` field.

**Solution**: Verify the `arch` field in your task file matches the actual package architecture. Check `skills/config/arch_mapping.json` for supported mappings.

### "無法從 URL 提取版本號" (Cannot extract version from URL)

The `orig_version` field is empty and the URL doesn't match any known version pattern.

**Solution**: Explicitly set `orig_version` in your task file, or add a new pattern to `version_extract_examples` in `agent-config.json`.

### "CSV 缺少必要欄位" (CSV missing required columns)

The CSV file is missing one or more of: `包名`, `下载地址`, `架构`.

**Solution**: Ensure your CSV file includes the header row with all required columns.

### Download fails for redirect URLs

Some URLs (e.g., VS Code's `update.code.visualstudio.com/latest/...`) require redirect following.

**Solution**: The script automatically handles redirects via `curl -L`. If issues persist, pre-download the file and use a direct URL.

---

## Notes

- **`--build_tmp_dir` support is not universal**: The script auto-detects whether a project's `pak_linyaps.sh` supports this parameter. If unsupported, the parameter is silently omitted.
- **Execution permissions**: Ensure `pak_linyaps.sh` scripts have execute permission (`chmod +x`).
- **UTF-8 encoding**: CSV files must be UTF-8 encoded. Both simplified and traditional Chinese headers are supported.
- **Concurrent execution**: Tasks run sequentially. Each binary task receives a random temporary directory below configured `build_tmp_dir`; parallel instances should use separate roots.
- **Backward compatibility**: `csv_to_json.sh` transparently handles JSON files as a single unified entry point.
- **Symbolic link setup**: When using this repo as an opencode skill, create a symlink: `ln -s ../skills .opencode/skills` (or individually link `.opencode/skills/linyaps-packaging.constraints/` → `skills/linyaps-packaging.constraints/`).
