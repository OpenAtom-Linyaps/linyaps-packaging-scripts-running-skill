#!/bin/bash
# linyaps-packaging-runner 共享庫
# 被 skills/*/scripts/run_tasks.sh source 引入
#
# 使用方式（在子 SKILL 的 run_tasks.sh 中）：
#   SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
#   REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
#   source "$REPO_ROOT/scripts/common.sh"

set -euo pipefail

REPO_ROOT="${REPO_ROOT:-}"

if [[ -z "$REPO_ROOT" ]]; then
    SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
    REPO_ROOT="$(cd "$SRC_DIR/.." && pwd)"
fi

ARCH_MAPPING_FILE="${REPO_ROOT}/skills/config/arch_mapping.json"

# 構建約束預設值（可由 @MAX_BUILD_ATTEMPTS@ / @BUILD_TIMEOUT_SEC@ 環境變數覆蓋）
: "${MAX_BUILD_ATTEMPTS:=2}"
: "${BUILD_TIMEOUT_SEC:=1800}"

# 構建工作鎖參數（可由環境變數覆蓋）
: "${BUILD_LOCK_TIMEOUT_SEC:=3600}"   # 獲取鎖的最大等待秒數
: "${BUILD_LOCK_RETRY_SEC:=10}"       # 獲取鎖的輪詢間隔秒數

RETRY_INTERVAL=10

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
NC='\033[0m'

log_info()  { echo -e "${CYAN}[INFO]${NC} $*" >&2; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*" >&2; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*" >&2; }
log_err()   { echo -e "${RED}[ERROR]${NC} $*" >&2; }

# build_lock_dir — 計算指定 pkgName 的工作鎖目錄
# 参数:
#   $1  pkg_name    — 包名
#   $2  locks_root  — 共享項目根目錄（pack_repo_dir）
# 輸出: 鎖目錄路徑（stdout）
build_lock_dir() {
    echo "${2}/.linyaps-locks/.linyaps-build-${1}.lock"
}

# acquire_build_lock — 按 pkgName 獲取構建工作鎖（原子 mkdir，互斥）
# 每個 pkgName 同時僅允許一個構建進程；鎖由調用方（LLM）在任務結束後顯式釋放。
# 进程崩潰残留的陳舊鎖，通過比對 owner 中 PID 是否存活（kill -0）自動回收（兜底）。
# 参数:
#   $1  pkg_name    — 包名
#   $2  locks_root  — 共享項目根目錄（pack_repo_dir）
# 返回值: 0=獲鎖成功；1=超時未獲鎖
acquire_build_lock() {
    local pkg="$1" locks_root="$2"
    local lock_dir
    lock_dir="$(build_lock_dir "$pkg" "$locks_root")"

    mkdir -p "${locks_root}/.linyaps-locks"

    local waited=0
    while ! mkdir "$lock_dir" 2>/dev/null; do
        local pid
        pid=$(awk '{print $1}' "$lock_dir/owner" 2>/dev/null)
        if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
            log_warn "回收陳舊鎖（PID $pid 已退出）: $lock_dir"
            rm -rf "$lock_dir"
            continue
        fi
        if [[ $waited -ge $BUILD_LOCK_TIMEOUT_SEC ]]; then
            log_err "獲取 pkgName($pkg) 構建鎖超時（${BUILD_LOCK_TIMEOUT_SEC}s）: $lock_dir"
            return 1
        fi
        sleep "$BUILD_LOCK_RETRY_SEC"
        waited=$((waited + BUILD_LOCK_RETRY_SEC))
    done

    echo "$$ $(date +%s)" > "$lock_dir/owner"
    log_ok "已獲取 pkgName($pkg) 構建鎖: $lock_dir"
    return 0
}

# release_build_lock — 釋放 pkgName 構建工作鎖
# 由調用方（LLM）在構建+導出完成/失敗後顯式調用。
# 参数:
#   $1  pkg_name    — 包名
#   $2  locks_root  — 共享項目根目錄（pack_repo_dir）
release_build_lock() {
    local pkg="$1" locks_root="$2"
    local lock_dir
    lock_dir="$(build_lock_dir "$pkg" "$locks_root")"
    if [[ -d "$lock_dir" ]]; then
        rm -rf "$lock_dir"
        log_ok "已釋放 pkgName($pkg) 構建鎖: $lock_dir"
    else
        log_warn "釋放構建鎖時目錄不存在（可能已被回收）: $lock_dir"
    fi
}

build_with_retry() {
    local description="$1"
    local max_attempts="$2"
    local timeout_sec="$3"
    shift 3

    local attempt=1
    while [[ $attempt -le $max_attempts ]]; do
        log_info "$description（第 ${attempt}/${max_attempts} 次）"
        if timeout "$timeout_sec" "$@"; then
            return 0
        else
            local exit_code=$?
            if [[ $exit_code -eq 124 ]]; then
                log_err "$description 超時（${timeout_sec}s）"
            else
                log_err "$description 失敗（exit code: $exit_code）"
            fi
            if [[ $attempt -lt $max_attempts ]]; then
                log_warn "${RETRY_INTERVAL} 秒後重試..."
                sleep "$RETRY_INTERVAL"
            fi
            attempt=$((attempt + 1))
        fi
    done
    return 1
}

check_python3() {
    if ! command -v python3 &>/dev/null; then
        log_err "需要 python3"
        exit 1
    fi
}

parse_json() {
    python3 -c "
import json, os, sys
with open(sys.argv[1]) as f:
    data = json.load(f)

g = data.get('global', {})
print('PACK_REPO_DIR=' + json.dumps(g.get('pack_repo_dir', '')))
print('PROJECTS_REPO=' + json.dumps(os.environ.get('LINYAPS_PROJECTS_GIT_REPO', '')))
print('OUTPUT_DIR=' + json.dumps(g.get('output_dir', './output')))
print('BUILD_TMP_DIR=' + json.dumps(g.get('build_tmp_dir', '')))
print('SRC_DIR=' + json.dumps(g.get('src_dir', './src')))
print('DATA_DIR=' + json.dumps(g.get('data_dir', '')))

tasks = data.get('tasks', [])
print('TASK_COUNT=' + str(len(tasks)))
for i, t in enumerate(tasks):
    print(f'TASK_{i}_PKGNAME=' + json.dumps(t.get('pkgName', '')))
    print(f'TASK_{i}_SRC_URL=' + json.dumps(t.get('src_url', '')))
    print(f'TASK_{i}_ARCH=' + json.dumps(t.get('arch', '')))
    print(f'TASK_{i}_ORIG_VERSION=' + json.dumps(t.get('orig_version', '')))
    print(f'TASK_{i}_TYPE=' + json.dumps(t.get('type', 'binary')))
    print(f'TASK_{i}_KIND=' + json.dumps(t.get('kind', '')))
    print(f'TASK_{i}_NAME=' + json.dumps(t.get('name', '')))
    print(f'TASK_{i}_COMMIT=' + json.dumps(t.get('commit', '')))
    print(f'TASK_{i}_EXPORT_TYPE=' + json.dumps(t.get('export_type', '')))
" "$1"
}

json_strip() {
    local val="$1"
    val="${val//\"/}"
    echo "$val"
}

init_directories() {
    mkdir -p "$SRC_DIR" "$OUTPUT_DIR"

    if [[ -n "$BUILD_TMP_DIR" ]]; then
        BUILD_TMP_DIR="$(cd "$BUILD_TMP_DIR" 2>/dev/null && pwd || mkdir -p "$BUILD_TMP_DIR" && cd "$BUILD_TMP_DIR" && pwd)"
        log_info "緩存目錄:   $BUILD_TMP_DIR"
    else
        BUILD_TMP_DIR="$(mktemp -d)"
        log_info "緩存目錄:   $BUILD_TMP_DIR (自動生成)"
    fi

    if [[ -n "$DATA_DIR" ]]; then
        DATA_DIR="$(cd "$DATA_DIR" 2>/dev/null && pwd || mkdir -p "$DATA_DIR" && cd "$DATA_DIR" && pwd)"
        log_info "數據目錄:   $DATA_DIR"
    fi
}

extract_version_from_url() {
    local url="$1"
    local pkg_name="$2"
    local config_file="${3:-${CONFIG_FILE:-}}"

    if [[ -z "$config_file" || ! -f "$config_file" ]]; then
        echo "$url" | grep -oP '\d+\.\d+\.\d+(?:\.\d+)?' | head -1
        return
    fi

    local regex
    regex=$(python3 -c "
import json, re, sys
with open(sys.argv[1]) as f:
    data = json.load(f)
for ex in data.get('version_extract_examples', []):
    pat = ex.get('url_pattern', '')
    if any(kw in pat.lower() for kw in sys.argv[2].lower().split('.')):
        print(ex.get('extract_regex', ''))
        break
" "$config_file" "$pkg_name" 2>/dev/null) || true

    if [[ -n "$regex" ]]; then
        local ver
        ver=$(echo "$url" | grep -oP "$regex" | head -1) || true
        if [[ -n "$ver" ]]; then
            echo "$ver"
            return
        fi
    fi

    echo "$url" | grep -oP '\d+\.\d+\.\d+(?:\.\d+)?' | head -1
}

validate_arch_match() {
    local src_url="$1"
    local declared_arch="$2"
    local mapping_file="${3:-$ARCH_MAPPING_FILE}"
    local pkg_name="$4"

    if [[ ! -f "$mapping_file" ]]; then
        log_warn "架構映射表不存在: $mapping_file，跳過驗證"
        return 0
    fi

    local result
    result=$(python3 -c "
import json, re, sys

url = sys.argv[1]
declared = sys.argv[2]
pkg = sys.argv[4]

with open(sys.argv[3]) as f:
    mapping = json.load(f)

token_map = mapping.get('token_map', {})
patterns = mapping.get('regex_patterns', [])

matched_arches = set()
unknown_tokens = []

url_lower = url.lower()
for token, linyaps_arch in token_map.items():
    if token in url_lower:
        if linyaps_arch is None:
            matched_arches.add('__UNSUPPORTED__')
            unknown_tokens.append(token)
        else:
            matched_arches.add(linyaps_arch)

for p in patterns:
    m = re.search(p['pattern'], url, re.IGNORECASE)
    if m:
        for g in m.groups():
            if g:
                g_lower = g.lower()
                for map_key in p['map_to']:
                    if map_key.lower() == g_lower:
                        matched_arches.add(p['map_to'][map_key])
                        break

if not matched_arches:
    print('STATUS=UNKNOWN')
    print('URL_ARCHES=')
elif '__UNSUPPORTED__' in matched_arches and all(a == '__UNSUPPORTED__' for a in matched_arches):
    print('STATUS=MISMATCH')
    print('URL_ARCHES=' + ','.join(sorted(unknown_tokens)))
else:
    matched_arches.discard('__UNSUPPORTED__')
    url_arches_str = ','.join(sorted(matched_arches))
    if declared in matched_arches:
        print('STATUS=MATCH')
        print('URL_ARCHES=' + url_arches_str)
    else:
        print('STATUS=MISMATCH')
        print('URL_ARCHES=' + url_arches_str)
" "$src_url" "$declared_arch" "$mapping_file" "$pkg_name" 2>/dev/null) || {
        log_warn "架構驗證執行失敗（python 錯誤），跳過驗證"
        return 0
    }

    eval "$result"

    case "$STATUS" in
        MATCH)
            log_ok "架構驗證通過: URL 含架構(${URL_ARCHES}) → 宣告 arch(${declared_arch}) ✓"
            return 0
            ;;
        MISMATCH)
            log_err "架構不匹配: URL 含架構(${URL_ARCHES})，但宣告 arch 為 ${declared_arch}"
            return 1
            ;;
        UNKNOWN)
            log_warn "架構無法自動識別，請 LLM 分析:"
            echo ""
            echo "  ╔══════════════════════════════════════════════╗"
            echo "  ║        LLM 架構分析請求                       ║"
            echo "  ╠══════════════════════════════════════════════╣"
            echo "  ║  包名:      ${pkg_name}"
            echo "  ║  src_url:   ${src_url}"
            echo "  ║  宣告 arch: ${declared_arch}"
            echo "  ║                                              ║"
            echo "  ║  請分析 src_url 中的架構特徵，與宣告 arch    ║"
            echo "  ║  是否匹配。若不匹配請修正 tasks[].arch。     ║"
            echo "  ╚══════════════════════════════════════════════╝"
            echo ""
            return 0
            ;;
    esac
}

download_source() {
    local url="$1"
    local dest_dir="$2"
    local pkg_name="$3"

    local filename
    filename=$(basename "$url")

    if [[ "$url" == *"/latest/"* ]]; then
        log_info "檢測到重定向 URL，嘗試解析實際下載地址..."
        local redirect_url
        redirect_url=$(curl -sIL "$url" 2>/dev/null | grep -i '^location:' | tail -1 | awk '{print $2}' | tr -d '\r')
        if [[ -n "$redirect_url" ]]; then
            url="$redirect_url"
            filename=$(basename "$url")
            log_info "實際下載地址: $url"
        fi
    fi

    local dest_path="$dest_dir/$filename"

    if [[ -f "$dest_path" ]]; then
        log_ok "資源已存在: $dest_path"
        echo "$dest_path"
        return
    fi

    log_info "下載: $url"
    if curl -L --progress-bar -o "$dest_path" "$url" >/dev/null; then
        log_ok "下載完成: $dest_path"
        echo "$dest_path"
    else
        log_err "下載失敗: $url"
        return 1
    fi
}

supports_build_tmp_dir() {
    local script_path="$1"
    grep -q 'build_tmp_dir' "$script_path" 2>/dev/null
}

# sync_projects_root — 安全同步 pack_repo_dir 打包脚本仓库（fetch + stash -u + rebase + stash pop）
# 参数:
#   $1  repo_url       — Git 仓库 URL（projects_repo）
#   $2  root           — 目标目录（pack_repo_dir）
# 返回:
#   0  成功
#   1  clone/rebase/stash 冲突或 LINYAPS_PROJECTS_GIT_REPO 未设置
sync_projects_root() {
    local repo_url="$1"
    local root="$2"

    if [[ -z "$repo_url" ]]; then
        log_err "LINYAPS_PROJECTS_GIT_REPO 未设置，无法同步项目仓库，阻断流程"
        return 1
    fi

    if [[ ! -e "$root/.git" ]]; then
        log_info "克隆打包脚本仓库: $repo_url"
        if ! git clone "$repo_url" "$root" 2>&1; then
            log_err "克隆失败: $repo_url"
            return 1
        fi
        return 0
    fi

    if ! git -C "$root" fetch origin 2>&1; then
        log_warn "git fetch 失败，保留现有快取继续"
        return 0
    fi

    local branch behind
    branch=$(git -C "$root" rev-parse --abbrev-ref HEAD)
    behind=$(git -C "$root" rev-list --count "HEAD..origin/$branch" 2>/dev/null || echo 0)
    if [[ "$behind" == "0" ]]; then
        log_ok "pack_repo_dir 已是最新"
        return 0
    fi

    log_info "本地落后上游 $behind 个提交，开始安全同步"

    if git -C "$root" stash push -u -m "linyaps-presync" >/dev/null 2>&1; then
        if ! git -C "$root" rebase --autostash "origin/$branch" 2>&1; then
            git -C "$root" rebase --abort >/dev/null 2>&1
            log_err "rebase 冲突，已中止，本地改动保留在 stash，阻断本次任务"
            return 1
        fi
        if ! git -C "$root" stash pop 2>&1; then
            log_err "stash 恢复冲突，本地改动保留在工作区，阻断本次任务"
            return 1
        fi
    else
        if ! git -C "$root" rebase --autostash "origin/$branch" 2>&1; then
            git -C "$root" rebase --abort >/dev/null 2>&1
            log_err "rebase 冲突，已中止，阻断本次任务"
            return 1
        fi
    fi
    return 0
}

find_project_dir() {
    local pkg_name="$1"
    local root="$2"

    local candidate="$root/CI_ll_${pkg_name}"
    if [[ -d "$candidate" && -f "$candidate/pak_linyaps.sh" ]]; then
        echo "$candidate"
        return
    fi

    candidate="$root/$pkg_name"
    if [[ -d "$candidate" && -f "$candidate/pak_linyaps.sh" ]]; then
        echo "$candidate"
        return
    fi

    local found
    found=$(
        find "$root" -maxdepth 2 -type d \( -name "CI_ll_${pkg_name}" -o -name "$pkg_name" \) 2>/dev/null | while read -r d; do
            local base="${d##*/}"
            [[ "$base" == "CI_ll_${pkg_name}" || "$base" == "$pkg_name" ]] || continue
            [[ -f "$d/pak_linyaps.sh" ]] && echo "$d"
        done
    )
    found=$(printf '%s\n' "$found" | sort -u | head -1)
    if [[ -n "$found" ]]; then
        echo "$found"
        return
    fi

    return 1
}

find_source_project_dir() {
    local pkg_name="$1"
    local root="$2"

    local candidate="$root/CI_ll_${pkg_name}"
    if [[ -d "$candidate" && -f "$candidate/linglong.yaml" ]]; then
        echo "$candidate"
        return
    fi

    candidate="$root/$pkg_name"
    if [[ -d "$candidate" && -f "$candidate/linglong.yaml" ]]; then
        echo "$candidate"
        return
    fi

    # Issue-60: 降级路径仅接受精确目录名 CI_ll_<pkg> 或 <pkg>，并须存在 linglong.yaml，
    # 排除子串模糊命中的历史/无关目录。
    local found
    found=$(
        find "$root" -maxdepth 2 -type d \( -name "CI_ll_${pkg_name}" -o -name "$pkg_name" \) 2>/dev/null | while read -r d; do
            local base="${d##*/}"
            [[ "$base" == "CI_ll_${pkg_name}" || "$base" == "$pkg_name" ]] || continue
            [[ -f "$d/linglong.yaml" ]] && echo "$d"
        done
    )
    found=$(printf '%s\n' "$found" | sort -u | head -1)
    if [[ -n "$found" ]]; then
        echo "$found"
        return
    fi

    return 1
}

print_results_summary() {
    local task_count="$1"
    local success_count="$2"
    local fail_count="$3"
    shift 3
    local -a results=("$@")

    echo ""
    log_info "=========================================="
    log_info "打包結果統計"
    log_info "=========================================="
    log_info "總計: $task_count | ${GREEN}成功: $success_count${NC} | ${RED}失敗: $fail_count${NC}"
    echo ""

    for r in "${results[@]}"; do
        if [[ "$r" == *": 成功"* ]]; then
            echo -e "  ${GREEN}✓${NC} $r"
        else
            echo -e "  ${RED}✗${NC} $r"
        fi
    done

    echo ""
    if [[ $fail_count -eq 0 ]]; then
        log_ok "所有任務打包成功！"
    else
        log_warn "$fail_count 個任務失敗，請檢查日誌"
    fi
}

# write_fix_log — 寫入修改日志到 data_dir
# 参数:
#   $1  pkg_name      — 包名
#   $2  data_dir      — 數據目錄
#   $3  orig_version  — 原始版本號
#   $4  fix_markdown  — LLM 輸出的修改日志 Markdown 內容
#   $5  build_elapsed — 構建耗時（秒）
# 輸出: fix log 文件路徑（stdout）
write_fix_log() {
    local pkg_name="$1"
    local data_dir="$2"
    local orig_version="$3"
    local fix_markdown="$4"
    local build_elapsed="$5"

    mkdir -p "$data_dir"
    local log_path="${data_dir}/${pkg_name}.fix-log.md"

    cat > "$log_path" << FIXLOG
### 🔧 修改日志: ${pkg_name}

**构建状态**: 成功 ✅
**构建耗时**: ${build_elapsed}s
**原始版本**: ${orig_version}

${fix_markdown}
FIXLOG

    echo "$log_path"
}
