"""dispatch-uuid-fix 回归测试 — 指派/评论以精确 UUID 管理 issue 与 agent。

修复前 `dispatch.sh` 用 `grep -oP 'issue-\\d+'` 提取 issue ID，但 multica
仅返回 UUID，正则永不命中导致 comment/assign 被跳过；agent 指派用 `--to` 模糊
匹配、comment 用纯 `@name`，与 `mention://agent/<uuid>` 机制不对齐。

修复目标（见 examples/dispatch-uuid-fix-plan.md）：
1. issue / agent / workspace 一律以 multica `--output json` 的 `id`(UUID) 管理；
2. agent 指派用 `--to-id <agent-uuid>`；@mention 用 `[@name](mention://agent/<uuid>)`；
3. 脚本端候选池选择为默认路径：按 `agent.type == $TYPE` 精确过滤 + idle 优先 +
   负载感知决胜；`--agent-name` 为可选覆盖；候选 uuid 全部无效时走 id_fallback 紧急降级；
4. 无 issue / CLI 异常 / name 未匹配 / 无候选时跳过并输出判别原因。

依赖: pytest。通过 PATH 前置 mock 的 multica 实现，不访问真实平台。
"""

import json
import os
import subprocess
import tempfile

import pytest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SCRIPT_DIR = os.path.join(REPO, 'for-multica', 'skills', 'linyaps-multica-packer-dispatch', 'scripts')
DISPATCH = os.path.join(SCRIPT_DIR, 'dispatch.sh')
CHECK_STATUS = os.path.join(SCRIPT_DIR, 'check-agent-status.sh')
ROOT_CHECK_STATUS = os.path.join(REPO, 'scripts', 'check-agent-status.sh')

ISSUE_UUID = 'd3eab8d0-6295-4ee8-916a-1822b4e57aa3'
COMMENT_UUID = '025ee379-4e8d-469b-ab60-71003b25dd6d'
WS_UUID = 'b7e6651e-8aaf-4cdc-a2d9-708b8f8fedab'

# 占位 agent UUID（符合 UUID_RE 格式，部署后须回填真实值）
INIT_TRACKER_UUID = '353646a1-0adb-4e5f-be22-1de300ef4104'
SRC_INIT_1_UUID = '447778b2-1be0-4f60-cf33-2ef411f05215'
SRC_INIT_2_UUID = '558889c3-2cf1-4061-d044-3fa522f06326'
PACKER_UUID = '9c34a3e8-8052-4b74-a095-54db6414a311'

# 候选池：binary 1 个 init-tracker，source 2 个 src-init（含热备）
DEFAULT_CONFIG_AGENTS = [
    {'id': 'upstream-tracker', 'name': '上游版本追蹤智能體',
     'uuid': '00000000-0000-4000-8000-000000000000',
     'capabilities': ['upstream_tracking']},
    {'id': 'init-tracker', 'name': '二進制打包初始化適配智能體',
     'uuid': INIT_TRACKER_UUID, 'type': 'binary',
     'capabilities': ['project_init']},
    {'id': 'linyaps-src-init-1', 'name': '源码構建初始化智能體',
     'uuid': SRC_INIT_1_UUID, 'type': 'source',
     'capabilities': ['src_project_init']},
    {'id': 'linyaps-src-init-2', 'name': '源码構建初始化智能體',
     'uuid': SRC_INIT_2_UUID, 'type': 'source',
     'capabilities': ['src_project_init']},
    {'id': 'linyaps-packer-1', 'name': 'linyaps-packer-1',
     'uuid': PACKER_UUID, 'capabilities': ['linyaps_packaging']},
    {'id': 'linyaps-packer-2', 'name': 'linyaps-packer-2',
     'uuid': '00000000-0000-4000-8000-000000000005',
     'capabilities': ['linyaps_packaging']},
]


def _write_config(tmp_path, agents=None):
    cfg = os.path.join(tmp_path, 'agent-config.json')
    payload = {'assignment': {'agents': agents if agents is not None else DEFAULT_CONFIG_AGENTS}}
    with open(cfg, 'w') as f:
        json.dump(payload, f)
    return cfg


def _write_multica(tmp_path, logpath, agents, issue_id):
    """Build mock `multica` CLI on PATH.

    `agents` dict: name -> {'uuid': str, 'status': 'idle'|'busy'|..., 'tasks': [task, ...]}
    or name -> uuid (legacy shorthand → idle, no tasks).
    """
    bib = os.path.join(tmp_path, 'bin')
    os.makedirs(bib, exist_ok=True)
    norm = {}
    for k, v in (agents or {}).items():
        if isinstance(v, dict):
            norm[k] = {'uuid': v.get('uuid', ''), 'status': v.get('status', 'idle'),
                       'tasks': v.get('tasks', [])}
        else:
            norm[k] = {'uuid': v, 'status': 'idle', 'tasks': []}
    entries = [json.dumps({'name': k, 'id': d['uuid'], 'status': d['status'],
                           'updated_at': '2026-10-19T00:00:00Z'})
               for k, d in norm.items()]
    agent_json = '[' + ', '.join(entries) + ']'
    # Build per-agent tasks map (uuid -> tasks) written to a JSON file to avoid
    # quoting hazards when embedding JSON inside a bash double-quoted `python3 -c`.
    tasks_map = {d['uuid']: d['tasks'] for d in norm.values()}
    tasks_file = os.path.join(tmp_path, 'tasks.json')
    with open(tasks_file, 'w') as f:
        json.dump(tasks_map, f)
    issue_json = json.dumps({'issues': [{'id': issue_id}]} if issue_id else {'issues': []})
    ws_json = json.dumps([{'id': WS_UUID, 'name': 'linyaps', 'slug': 'linyaps'}])
    lines = [
        '#!/bin/bash',
        'if [ -n "$MOCKLOG" ]; then echo "$*" >> "$MOCKLOG"; fi',
        'case "$1" in',
        '  workspace)',
        '    if [ "$2" = "list" ]; then',
        f"      echo '{ws_json}'",
        '    fi',
        '    ;;',
        '  agent)',
        '    if [ "$2" = "list" ]; then',
        f"      echo '{agent_json}'",
        '    fi',
        '    if [ "$2" = "tasks" ]; then',
        f'      python3 -c "import json,sys; print(json.dumps(json.load(open(sys.argv[1])).get(sys.argv[2], [])))" "{tasks_file}" "$3" 2>/dev/null || echo "[]"',
        '    fi',
        '    ;;',
        '  issue)',
        '    if [ "$2" = "list" ]; then',
        f"      echo '{issue_json}'",
        '    fi',
        '    if [ "$2" = "assign" ]; then',
        '      if [ -n "$MOCK_ASSIGN_RUN_OUTCOME" ]; then',
        '        echo "$MOCK_ASSIGN_RUN_OUTCOME"',
        '      else',
        '        echo \'{"run_outcome":{"status":"queued","reason_code":"queued"}}\'',
        '      fi',
        '      exit 0',
        '    fi',
        '    if [ "$2" = "runs" ] && [ "$4" = "--active" ]; then',
        '      if [ -n "$MOCK_ACTIVE_RUNS" ]; then',
        '        echo "$MOCK_ACTIVE_RUNS"',
        '      else',
        '        echo "[]"',
        '      fi',
        '    fi',
        '    if [ "$2" = "comment" ] && [ "$3" = "add" ]; then',
        '      if [ -n "$MOCK_COMMENT_TRIGGER" ]; then',
        '        echo "$MOCK_COMMENT_TRIGGER"',
        '      else',
        f'        echo \'{{"id":"{COMMENT_UUID}","trigger_outcomes":[{{"status":"queued","reason_code":"queued"}}]}}\'',
        '      fi',
        '    fi',
        '    ;;',
        'esac',
    ]
    path = os.path.join(bib, 'multica')
    with open(path, 'w') as f:
        f.write('\n'.join(lines) + '\n')
    os.chmod(path, 0o755)


def run_dispatch(tmp_path, extra_args, agents=None, issue_id=ISSUE_UUID,
                 with_multica=True, config_agents=None,
                 mock_assign_run_outcome=None, mock_active_runs=None,
                 mock_comment_trigger=None):
    cfg = _write_config(tmp_path, agents=config_agents)
    logpath = os.path.join(tmp_path, 'calls.log')
    if os.path.exists(logpath):
        os.remove(logpath)
    open(logpath, 'w').close()
    env = dict(os.environ)
    if issue_id is not None:
        env['MULTICA_ISSUE_TASK_ID'] = issue_id
    if mock_assign_run_outcome is not None:
        env['MOCK_ASSIGN_RUN_OUTCOME'] = mock_assign_run_outcome
    if mock_active_runs is not None:
        env['MOCK_ACTIVE_RUNS'] = mock_active_runs
    if mock_comment_trigger is not None:
        env['MOCK_COMMENT_TRIGGER'] = mock_comment_trigger
    if with_multica:
        # Default agent list: init-tracker idle (covers binary script-side selection)
        default_agents = {'init-tracker': {'uuid': INIT_TRACKER_UUID, 'status': 'idle', 'tasks': []}}
        _write_multica(tmp_path, logpath, agents or default_agents, issue_id)
        env['PATH'] = os.path.join(tmp_path, 'bin') + os.pathsep + env.get('PATH', '')
        env['MOCKLOG'] = logpath
    else:
        bib = os.path.join(tmp_path, 'bin')
        os.makedirs(bib, exist_ok=True)
        env['PATH'] = bib + os.pathsep + '/usr/bin:/bin'
    base = [
        'bash', DISPATCH, 'dispatch_project_not_found',
        '--pkgName=kate', '--src_url=https://example.com/kate.deb',
        '--arch=amd64', '--type=binary', '--config=' + cfg,
    ]
    p = subprocess.run(base + extra_args, capture_output=True, text=True, env=env)
    calls = ''
    if with_multica:
        calls = open(logpath).read()
    return p, calls


# ---------- 0. 源码不得残留旧正则 ----------

def test_no_legacy_string_regex_in_scripts():
    for path in (DISPATCH, CHECK_STATUS, ROOT_CHECK_STATUS):
        code = open(path).read()
        assert "issue-\\d+" not in code, f'{path} 不应残留 issue-\\d+ 正则'
        assert "comment-\\d+" not in code, f'{path} 不应残留 comment-\\d+ 正则'


# ---------- 1. issue / agent 精确 UUID（--agent-name 覆盖路径） ----------

def test_dispatch_assign_uses_to_id():
    with tempfile.TemporaryDirectory() as td:
        p, calls = run_dispatch(td, ['--agent-name=init-tracker'],
                                agents={'init-tracker': {'uuid': INIT_TRACKER_UUID,
                                                          'status': 'idle', 'tasks': []}})
        assert p.returncode == 0, p.stderr
        assert f'assign {ISSUE_UUID} --to-id {INIT_TRACKER_UUID}' in calls
        # assign 主触发成功（run_outcome.status=queued）→ 不触发 mention fallback
        assert 'comment add' not in calls


def test_dispatch_comment_mention_fallback_on_agent_name_override():
    """agent-name 覆盖路径：assign 未触发 run + 无活跃 run → mention fallback。"""
    with tempfile.TemporaryDirectory() as td:
        p, calls = run_dispatch(td, ['--agent-name=init-tracker'],
                                agents={'init-tracker': {'uuid': INIT_TRACKER_UUID,
                                                          'status': 'idle', 'tasks': []}},
                                mock_assign_run_outcome='{"run_outcome":null}',
                                mock_active_runs='[]')
        assert p.returncode == 0, p.stderr
        assert f'mention://agent/{INIT_TRACKER_UUID}' in calls


def test_no_issue_skips_assign():
    with tempfile.TemporaryDirectory() as td:
        p, calls = run_dispatch(td, ['--agent-name=init-tracker'], issue_id=None,
                                agents={'init-tracker': {'uuid': INIT_TRACKER_UUID,
                                                          'status': 'idle', 'tasks': []}})
        assert p.returncode != 0
        assert 'issue_id_required' in p.stdout
        assert 'issue assign' not in calls


def test_agent_name_not_found_skips():
    with tempfile.TemporaryDirectory() as td:
        p, calls = run_dispatch(td, ['--agent-name=no-such-agent'],
                                agents={'init-tracker': {'uuid': INIT_TRACKER_UUID,
                                                          'status': 'idle', 'tasks': []}})
        # name 未匹配 → 不触发裸用法，只应输出告警 & assigned=false
        assert p.returncode == 0, p.stderr
        assert 'assign' not in calls
        assert 'agent_uuid_missing' in p.stdout


def test_cli_unavailable_reports():
    with tempfile.TemporaryDirectory() as td:
        p, _ = run_dispatch(td, ['--agent-name=init-tracker'], with_multica=False)
        assert p.returncode == 0, p.stderr
        assert '"assigned":false' in p.stdout
        assert 'assign' not in p.stderr or 'CLI 不可用' in p.stderr
        assert ('agent_uuid_missing' in p.stdout or 'CLI 不可用' in p.stderr)


def test_workspace_uuid_and_agent_uuid_in_status():
    with tempfile.TemporaryDirectory() as td:
        bib = os.path.join(td, 'bin')
        os.makedirs(bib, exist_ok=True)
        _write_multica(td, os.path.join(td, 'x.log'),
                       {'linyaps-packer-1': {'uuid': PACKER_UUID,
                                             'status': 'idle', 'tasks': []}}, ISSUE_UUID)
        env = dict(os.environ)
        env['PATH'] = bib + os.pathsep + env.get('PATH', '')
        env['MOCKLOG'] = os.path.join(td, 'x.log')
        for script in (CHECK_STATUS, ROOT_CHECK_STATUS):
            p = subprocess.run(
                ['bash', script, '-w', 'linyaps', '-n', 'linyaps-packer-1', '-o', 'json'],
                capture_output=True, text=True, env=env,
            )
            assert p.returncode == 0, p.stderr
            out = json.loads(p.stdout)
            assert out['workspace']['id'] == WS_UUID
            assert out['agent']['id'] == PACKER_UUID
            assert out['agent']['name'] == 'linyaps-packer-1'


# ---------- 2. 脚本端候选池选择（默认路径） ----------

def test_script_selection_idle_first():
    """无 --agent-name → 脚本端选择；候选 idle → reason=idle_first + assign 用 uuid。"""
    with tempfile.TemporaryDirectory() as td:
        p, calls = run_dispatch(td, [],
                                agents={'init-tracker': {'uuid': INIT_TRACKER_UUID,
                                                          'status': 'idle', 'tasks': []}})
        assert p.returncode == 0, p.stderr
        out = json.loads(p.stdout)
        assert out['assigned'] is True
        assert out['reason'] == 'idle_first'
        assert out['id_fallback'] is False
        assert out['target_agent_uuid'] == INIT_TRACKER_UUID
        assert f'assign {ISSUE_UUID} --to-id {INIT_TRACKER_UUID}' in calls
        assert f'mention://agent/{INIT_TRACKER_UUID}' not in calls
        assert out['dispatch_method'] == 'assign'


def test_script_selection_load_aware():
    """候选皆 busy → reason=load_aware，选 running_count 最小者。"""
    with tempfile.TemporaryDirectory() as td:
        # binary 类型只有 init-tracker；改造 config 给两个 binary 候选以测负载决胜
        cfg_agents = [
            {'id': 'init-a', 'name': 'init-a', 'uuid': INIT_TRACKER_UUID,
             'type': 'binary', 'capabilities': ['project_init']},
            {'id': 'init-b', 'name': 'init-b', 'uuid': SRC_INIT_1_UUID,
             'type': 'binary', 'capabilities': ['project_init']},
        ]
        agents = {
            'init-a': {'uuid': INIT_TRACKER_UUID, 'status': 'busy',
                       'tasks': [{'id': 't1', 'status': 'running'}]},
            'init-b': {'uuid': SRC_INIT_1_UUID, 'status': 'busy', 'tasks': []},
        }
        p, calls = run_dispatch(td, [], agents=agents, config_agents=cfg_agents)
        assert p.returncode == 0, p.stderr
        out = json.loads(p.stdout)
        assert out['reason'] == 'load_aware'
        assert out['id_fallback'] is False
        # init-b 负载更轻（running_count=0），应被选中
        assert out['target_agent_uuid'] == SRC_INIT_1_UUID
        assert f'assign {ISSUE_UUID} --to-id {SRC_INIT_1_UUID}' in calls
        assert out['dispatch_method'] == 'assign'


def test_no_candidate_reports():
    """type 过滤后无候选 → reason=no_candidate，跳过指派。"""
    with tempfile.TemporaryDirectory() as td:
        # config 只有 source 候选，但 type=binary
        cfg_agents = [
            {'id': 'linyaps-src-init-1', 'name': 'src', 'uuid': SRC_INIT_1_UUID,
             'type': 'source', 'capabilities': ['src_project_init']},
        ]
        p, calls = run_dispatch(td, [], agents={'linyaps-src-init-1': {
            'uuid': SRC_INIT_1_UUID, 'status': 'idle', 'tasks': []}},
                                config_agents=cfg_agents)
        assert p.returncode == 0, p.stderr
        out = json.loads(p.stdout)
        assert out['reason'] == 'no_candidate'
        assert out['assigned'] is False
        assert 'assign' not in calls


def test_type_filter_excludes_wrong_type():
    """source 候选不应被 binary 任务选中（type 精确过滤）。"""
    with tempfile.TemporaryDirectory() as td:
        p, calls = run_dispatch(td, [],
                                agents={
                                    'init-tracker': {'uuid': INIT_TRACKER_UUID,
                                                     'status': 'idle', 'tasks': []},
                                    'linyaps-src-init-1': {'uuid': SRC_INIT_1_UUID,
                                                           'status': 'idle', 'tasks': []},
                                })
        assert p.returncode == 0, p.stderr
        out = json.loads(p.stdout)
        # binary 任务必须命中 init-tracker，绝不命中 src-init
        assert out['target_agent_uuid'] == INIT_TRACKER_UUID
        assert SRC_INIT_1_UUID not in calls.split('--to-id ')[-1] if '--to-id' in calls else True


def test_id_fallback_when_uuid_invalid():
    """候选 uuid 全部无效 → id_fallback 紧急降级，--to-id 用 cfg_id，跳过 mention。"""
    with tempfile.TemporaryDirectory() as td:
        # config 中 init-tracker 的 uuid 为空串（无效）
        cfg_agents = [
            {'id': 'init-tracker', 'name': '二進制打包初始化適配智能體',
             'uuid': '', 'type': 'binary', 'capabilities': ['project_init']},
        ]
        p, calls = run_dispatch(td, [], agents={'init-tracker': {
            'uuid': INIT_TRACKER_UUID, 'status': 'idle', 'tasks': []}},
                                config_agents=cfg_agents)
        assert p.returncode == 0, p.stderr
        out = json.loads(p.stdout)
        assert out['reason'] == 'id_fallback'
        assert out['id_fallback'] is True
        assert out['target_agent_uuid'] == ''
        # --to-id 用 cfg_id（init-tracker），不用 uuid
        assert f'assign {ISSUE_UUID} --to-id init-tracker' in calls
        # id_fallback 路径跳过 mention（uuid 无效无法构造 URI）
        assert 'mention://agent/' not in calls
        assert out['dispatch_method'] == 'assign'


def test_check_agent_status_uuid_mode():
    """check-agent-status.sh -u <uuid> 单 agent 模式按 uuid 匹配。"""
    with tempfile.TemporaryDirectory() as td:
        bib = os.path.join(td, 'bin')
        os.makedirs(bib, exist_ok=True)
        _write_multica(td, os.path.join(td, 'x.log'),
                       {'init-tracker': {'uuid': INIT_TRACKER_UUID,
                                         'status': 'idle', 'tasks': []}}, ISSUE_UUID)
        env = dict(os.environ)
        env['PATH'] = bib + os.pathsep + env.get('PATH', '')
        env['MOCKLOG'] = os.path.join(td, 'x.log')
        for script in (CHECK_STATUS, ROOT_CHECK_STATUS):
            p = subprocess.run(
                ['bash', script, '-w', 'linyaps', '-u', INIT_TRACKER_UUID, '-o', 'json'],
                capture_output=True, text=True, env=env,
            )
            assert p.returncode == 0, p.stderr
            out = json.loads(p.stdout)
            assert out['agent']['id'] == INIT_TRACKER_UUID
            assert out['agent']['name'] == 'init-tracker'
            assert out['agent']['status'] == 'idle'
            assert out['running_tasks'] == []


# ---------- 3. assign 优先 / mention fallback（assign-first dispatch） ----------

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
