#!/bin/bash
# [已棄用] linyaps source 打包執行器 — 透過 ll-builder 執行源碼編譯打包
# 此腳本已棄用，不再使用。
# 棄用原因：內部透過 common.sh 引入 find_project_dir() 函數，該函數依賴 pak_linyaps.sh
# 文件存在來定位項目目錄，不適用於源碼項目（源碼項目應以 linglong.yaml 為標識）。
# 請改用 SKILL.md 中描述的 LLM 驅動工作流。
# 用法: ./run_tasks.sh <task.json> [--agent-config-path=<path>]
# 依賴: scripts/common.sh（共享庫）, download-and-checksum.sh, update-linglong-yaml.py, validate-linglong-yaml.py

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

AGENT_CONFIG_PATH=""
TASK_FILE=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --agent-config-path=*) AGENT_CONFIG_PATH="${1#*=}"; shift ;;
    *) TASK_FILE="$1"; shift ;;
  esac
done

if [[ -z "$TASK_FILE" ]]; then
  echo "用法: $0 <task.json> [--agent-config-path=<path>]" >&2
  exit 1
fi

CONFIG_FILE="${AGENT_CONFIG_PATH:-${REPO_ROOT}/agent-config.json}"

source "$SCRIPT_DIR/common.sh"

check_python3

eval "$(parse_json "$TASK_FILE" "$CONFIG_FILE")"

if [[ -z "$PACK_REPO_DIR" || "$PACK_REPO_DIR" == '""' ]]; then
    log_err "JSON 中缺少 global.pack_repo_dir"
    exit 1
fi

PACK_REPO_DIR="$(cd "$PACK_REPO_DIR" 2>/dev/null && pwd || echo "$PACK_REPO_DIR")"
OUTPUT_DIR="$(cd "$(dirname "$OUTPUT_DIR")" 2>/dev/null && pwd)/$(basename "$OUTPUT_DIR")" || OUTPUT_DIR="./output"
SRC_DIR="$(cd "$(dirname "$SRC_DIR")" 2>/dev/null && pwd)/$(basename "$SRC_DIR")" || SRC_DIR="./src"

OUTPUT_DIR=$(json_strip "$OUTPUT_DIR")
SRC_DIR=$(json_strip "$SRC_DIR")
BUILD_TMP_DIR=$(json_strip "$BUILD_TMP_DIR")
DATA_DIR=$(json_strip "$DATA_DIR")

log_info "項目根目錄: $PACK_REPO_DIR"
log_info "輸出目錄:   $OUTPUT_DIR"
log_info "資源目錄:   $SRC_DIR"

PROJECTS_REPO=$(json_strip "$PROJECTS_REPO")
sync_projects_root "$PROJECTS_REPO" "$PACK_REPO_DIR" || exit 1

init_directories

SUCCESS_COUNT=0
FAIL_COUNT=0
declare -a RESULTS=()

# resolve_artifact_name — 從 linglong.yaml 解析精確導出產物名（rules 倉庫算法）
# 参数: $1 project_dir, $2 export_type (uab|layer)
# 输出: <id>_<version>_<arch>_main.uab 或 <id>_<version>_<arch>_binary.layer；缺 id/version 返回 2
resolve_artifact_name() {
    python3 - "$1" "$2" <<'PY'
import sys, yaml
with open(sys.argv[1], encoding="utf-8") as f:
    d = yaml.safe_load(f) or {}
pkg = d.get("package") or {}
ll_id = pkg.get("id") or ""
ll_version = d.get("version") or pkg.get("version") or ""
arch = pkg.get("architecture") or "x86_64"
if not ll_id or not ll_version:
    sys.exit(2)
suffix = "main.uab" if sys.argv[2] == "uab" else "binary.layer"
print(f"{ll_id}_{ll_version}_{arch}_{suffix}")
PY
}

run_source_task() {
    local idx="$1"
    local pkg_name_var="TASK_${idx}_PKGNAME"
    local src_url_var="TASK_${idx}_SRC_URL"
    local arch_var="TASK_${idx}_ARCH"
    local ver_var="TASK_${idx}_ORIG_VERSION"
    local kind_var="TASK_${idx}_KIND"
    local name_var="TASK_${idx}_NAME"
    local commit_var="TASK_${idx}_COMMIT"
    local export_type_var="TASK_${idx}_EXPORT_TYPE"

    local pkg_name="${!pkg_name_var}"
    local src_url="${!src_url_var}"
    local arch="${!arch_var}"
    local orig_version="${!ver_var}"
    local kind="${!kind_var}"
    local sname="${!name_var}"
    local commit="${!commit_var}"
    local export_type="${!export_type_var}"

    pkg_name=$(json_strip "$pkg_name")
    src_url=$(json_strip "$src_url")
    arch=$(json_strip "$arch")
    orig_version=$(json_strip "$orig_version")
    kind=$(json_strip "$kind")
    sname=$(json_strip "$sname")
    commit=$(json_strip "$commit")
    export_type=$(json_strip "$export_type")
    [[ -z "$export_type" ]] && export_type="uab"

    [[ -z "$kind" ]] && kind="auto"

    log_info "=========================================="
    log_info "Source 任務 [$((idx+1))/$TASK_COUNT]: $pkg_name (kind=$kind)"
    log_info "=========================================="

    case "$export_type" in
        uab|layer) ;;
        *)
            log_err "不支援的 export_type: $export_type（僅允許 uab 或 layer）"
            FAIL_COUNT=$((FAIL_COUNT + 1))
            RESULTS+=("$pkg_name: 失敗 (不支援的 export_type: $export_type)")
            return
            ;;
    esac
    if [[ -z "$orig_version" ]]; then
        orig_version=$(extract_version_from_url "$src_url" "$pkg_name" "$CONFIG_FILE")
        if [[ -n "$orig_version" ]]; then
            log_info "從 URL 提取版本號: $orig_version"
        else
            log_err "無法從 URL 提取版本號: $src_url"
            FAIL_COUNT=$((FAIL_COUNT + 1))
            RESULTS+=("$pkg_name: 失敗 (無法提取版本號)")
            return
        fi
    fi

    local project_dir
    project_dir=$(find_source_project_dir "$pkg_name" "$PACK_REPO_DIR") || {
        log_err "找不到項目目錄: $pkg_name (在 $PACK_REPO_DIR 下)"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        RESULTS+=("$pkg_name: 失敗 (找不到項目目錄)")
        return
    }
    log_ok "項目目錄: $project_dir"

    local missing_deps=false
    if ! command -v ll-builder &>/dev/null; then
        log_err "缺少 ll-builder 命令（source 類型依賴），請安裝 linyaps-builder"
        missing_deps=true
    fi
    if ! python3 -c "import ruamel.yaml" 2>/dev/null; then
        log_err "缺少 python3-ruamel.yaml（source 類型依賴）"
        missing_deps=true
    fi
    if ! python3 -c "import yaml" 2>/dev/null; then
        log_err "缺少 python3-yaml（source 類型依賴）"
        missing_deps=true
    fi
    if $missing_deps; then
        FAIL_COUNT=$((FAIL_COUNT + 1))
        RESULTS+=("$pkg_name: 失敗 (缺少依賴)")
        return
    fi

    local start_time
    start_time=$(date +%s)
    mkdir -p "$OUTPUT_DIR"
    local log_file="$OUTPUT_DIR/${pkg_name}.source.log"

    # Build/export 正文始终保留在独立 attempt 日志；stdout 只返回有界诊断。
    summarize_log() {
        local path="$1" limit="${2:-100}"
        [[ -f "$path" ]] || { echo "log_path=$path"; return; }
        echo "log_path=$path"
        tail -n "$limit" "$path" | sed 's/^/  /'
    }

    log_info "Step S-1: 驗證輸入 linglong.yaml..."
    if python3 "$SCRIPT_DIR/validate-linglong-yaml.py" "$project_dir/linglong.yaml" >> "$log_file" 2>&1; then
        log_ok "輸入驗證通過（無 sources 段）"
    else
        log_err "輸入驗證失敗: $project_dir/linglong.yaml"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        RESULTS+=("$pkg_name: 失敗 (linglong.yaml 格式錯誤)")
        tail -n 100 "$log_file" | sed 's/^/  /'
        return
    fi

    log_info "Step S-2: 下載源碼並分析..."
    local source_json
    source_json=$(bash "$SCRIPT_DIR/download-and-checksum.sh" "$src_url" "$kind" "$sname" "$commit" 2>"$log_file.download") || {
        log_err "源碼下載/分析失敗"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        RESULTS+=("$pkg_name: 失敗 (下載源碼失敗)")
        cat "$log_file.download" | sed 's/^/  /'
        return
    }

    local dl_kind dl_url dl_digest dl_name dl_commit
    dl_kind=$(echo "$source_json" | python3 -c "import json,sys; print(json.load(sys.stdin)['kind'])")
    dl_url=$(echo "$source_json" | python3 -c "import json,sys; print(json.load(sys.stdin)['url'])")
    dl_digest=$(echo "$source_json" | python3 -c "import json,sys; print(json.load(sys.stdin).get('digest',''))")
    dl_name=$(echo "$source_json" | python3 -c "import json,sys; print(json.load(sys.stdin).get('name',''))")
    dl_commit=$(echo "$source_json" | python3 -c "import json,sys; print(json.load(sys.stdin).get('commit',''))")
    log_ok "源碼分析完成: kind=$dl_kind, name=$dl_name"

    log_info "Step S-3: 更新 linglong.yaml..."
    local update_cmd="python3 \"$SCRIPT_DIR/update-linglong-yaml.py\" \
        --path=\"$project_dir\" \
        --version=\"$orig_version\" \
        --kind=\"$dl_kind\" \
        --url=\"$dl_url\" \
        --digest=\"$dl_digest\" \
        --name=\"$dl_name\""
    if [[ -n "$dl_commit" ]]; then
        update_cmd="$update_cmd --commit=\"$dl_commit\""
    fi
    if eval "$update_cmd" >> "$log_file" 2>&1; then
        log_ok "linglong.yaml 更新完成"
    else
        log_err "linglong.yaml 更新失敗"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        RESULTS+=("$pkg_name: 失敗 (YAML 更新失敗)")
        tail -n 100 "$log_file" | sed 's/^/  /'
        return
    fi

    log_info "Step S-4: 輸出驗證 linglong.yaml..."
    if python3 "$SCRIPT_DIR/validate-linglong-yaml.py" "$project_dir/linglong.yaml" --allow-sources >> "$log_file" 2>&1; then
        log_ok "輸出驗證通過（含 sources 段）"
    else
        log_err "輸出驗證失敗"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        RESULTS+=("$pkg_name: 失敗 (輸出 linglong.yaml 驗證失敗)")
        tail -n 100 "$log_file" | sed 's/^/  /'
        return
    fi

    local artifact_name
    if ! artifact_name=$(resolve_artifact_name "$project_dir/linglong.yaml" "$export_type"); then
        log_err "無法從 linglong.yaml 解析 package.id / version（構建階段失敗）"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        RESULTS+=("$pkg_name: 失敗（構建階段）")
        return
    fi
    log_info "期望導出產物: $artifact_name"

    local build_phase_ok=false
    local build_attempt=1
    local state_file="${TMPDIR:-/tmp}/ll-build-${pkg_name}.state"

    run_monitored_build() {
        local st="$1" lg="$2" to="$3" phase="$4" attempt="$5"; shift 5
        local blg="${lg}.${phase}.attempt-${attempt}.log"
        rm -f "$blg"
        (cd "$project_dir" && bash "$SCRIPT_DIR/monitor-build.sh" start "$st" --timeout "$to" --log "$blg" -- "$@" >/dev/null 2>&1)
        local rc
        if bash "$SCRIPT_DIR/monitor-build.sh" wait "$st" --timeout "$to"; then rc=0; else rc=$?; fi
        echo "phase=$phase attempt=$attempt exit_code=$rc log_path=$blg" >> "$lg"
        [[ "$rc" -eq 0 ]] || summarize_log "$blg" 100 >> "$lg"
        return "$rc"
    }

    while [[ $build_attempt -le $MAX_BUILD_ATTEMPTS ]]; do
        log_info "Step S-5: ll-builder build 開始（第 ${build_attempt}/${MAX_BUILD_ATTEMPTS} 次）..."
        if run_monitored_build "$state_file" "$log_file" "$BUILD_TIMEOUT_SEC" build "$build_attempt" ll-builder build --skip-output-check; then
            log_ok "ll-builder build 成功"
        else
            local build_exit=$?
            if [[ $build_exit -eq 124 ]]; then
                log_err "ll-builder build 超時（${BUILD_TIMEOUT_SEC}s）"
            else
                log_err "ll-builder build 失敗"
            fi
            tail -n 100 "$log_file" | sed 's/^/  /'
            if [[ $build_attempt -lt $MAX_BUILD_ATTEMPTS ]]; then
                log_warn "構建失敗，${RETRY_INTERVAL} 秒後重試..."
                sleep "$RETRY_INTERVAL"
                build_attempt=$((build_attempt + 1))
                continue
            fi
            build_attempt=$((build_attempt + 1))
            break
        fi

        local -a export_args=(ll-builder export)
        if [[ "$export_type" == "layer" ]]; then
            export_args=(ll-builder export --no-develop --layer -z zstd)
        fi
        if run_monitored_build "$state_file" "$log_file" "$BUILD_TIMEOUT_SEC" export "$build_attempt" "${export_args[@]}"; then
            log_ok "ll-builder export 成功"
            build_phase_ok=true
            break
        else
            local export_exit=$?
            if [[ $export_exit -eq 124 ]]; then
                log_err "ll-builder export 超時（${BUILD_TIMEOUT_SEC}s）"
            else
                log_err "ll-builder export 失敗"
            fi
            tail -n 100 "$log_file" | sed 's/^/  /'
            if [[ $build_attempt -lt $MAX_BUILD_ATTEMPTS ]]; then
                log_warn "導出失敗，${RETRY_INTERVAL} 秒後重試（從 build 開始）..."
                sleep "$RETRY_INTERVAL"
                build_attempt=$((build_attempt + 1))
                continue
            fi
            build_attempt=$((build_attempt + 1))
            break
        fi
    done

    if ! $build_phase_ok; then
        log_err "構建階段失敗，已重試 ${build_attempt} 次"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        RESULTS+=("$pkg_name: 失敗（構建階段）")
        tail -n 100 "$log_file" | sed 's/^/  /'
        local end_time
        end_time=$(date +%s)
        local elapsed=$((end_time - start_time))
        log_err "$pkg_name 打包失敗（耗時 ${elapsed}s）"
        return
    fi

    local artifact_file
    # Issue-60: 僅取 mtime 晚於本輪構建開始的精確命名產物，不回退其他格式或歷史遺留文件。
    artifact_file=$(find "$project_dir" -maxdepth 1 -type f -name "$artifact_name" -newermt "@$start_time" 2>/dev/null | head -1)
    if [[ -z "$artifact_file" ]]; then
        log_err "未找到本輪導出產物: $project_dir/$artifact_name（不回退其他格式或舊文件）"
        FAIL_COUNT=$((FAIL_COUNT + 1))
        RESULTS+=("$pkg_name: 失敗（缺少導出產物）")
        return
    fi
    mkdir -p "$OUTPUT_DIR"
    mv "$artifact_file" "$OUTPUT_DIR/"
    log_ok "產物移動到: $OUTPUT_DIR/$(basename "$artifact_file")"

    local end_time
    end_time=$(date +%s)
    local elapsed=$((end_time - start_time))
    log_ok "$pkg_name 打包成功 (耗時 ${elapsed}s)"

    # Fix-log comments require the immutable task issue context.
    local fix_log_path="${DATA_DIR}/${pkg_name}.fix-log.md"
    if [[ -f "$fix_log_path" ]]; then
        if [[ -z "${MULTICA_ISSUE_TASK_ID:-}" ]]; then
            log_err "blocked: issue_id_required; refusing unbound fix-log comment"
            FAIL_COUNT=$((FAIL_COUNT + 1)); RESULTS+=("$pkg_name: 阻塞 (缺少任务 issue ID)"); return
        fi
        log_info "檢測到修改日志，發布到 issue..."
        bash "$REPO_ROOT/skills/linyaps-multica-packer-dispatch/scripts/dispatch.sh" post_fix_log --pkgName="$pkg_name" --fix-log-path="$fix_log_path" ${DATA_DIR:+--data-dir="$DATA_DIR"} || {
            log_err "blocked: fix-log publication failed"
            FAIL_COUNT=$((FAIL_COUNT + 1)); RESULTS+=("$pkg_name: 阻塞 (修改日志未绑定发布)"); return
        }
    fi

    SUCCESS_COUNT=$((SUCCESS_COUNT + 1))
    RESULTS+=("$pkg_name: 成功 (${elapsed}s)")
}

log_info "共 $TASK_COUNT 個 source 打包任務"
echo ""

for ((i = 0; i < TASK_COUNT; i++)); do
    run_source_task "$i"
done

print_results_summary "$TASK_COUNT" "$SUCCESS_COUNT" "$FAIL_COUNT" "${RESULTS[@]}"
