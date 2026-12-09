#!/usr/bin/env python3
"""把 entry 侧的 UI 文件搬进 feature_ayakaleaf 的 _probe 目录做类型检查。

背景：US0 之前 entry 模块在这台机器上编不出来（native 预构建产物缺失，见
spec 记录），但 ArkTS 类型检查只在模块内做。于是把要检查的页面复制到
feature_ayakaleaf 里，只改 import 路径，其余逐字节不变，再用
`default@CompileArkTS` 真编一遍。US0 之后 entry 已可独立编译，本脚本
降级为备用诊断工具（五模块全量编译不适用时的快速单模块类型探针）。

用法：
    python scripts/probe-ui.py build     # 生成探针
    python scripts/probe-ui.py clean     # 删掉探针
"""
import os
import re
import shutil
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ENTRY = os.path.join(ROOT, 'entry', 'src', 'main', 'ets')
FEATURE = os.path.join(ROOT, 'feature_ayakaleaf')
FEATURE_ETS = os.path.join(FEATURE, 'src', 'main', 'ets')
PROBE = os.path.join(FEATURE_ETS, '_probe')

# 要检查的 UI 文件：pages 与 components 两处。
SOURCES = [
    'pages/ayakaleaf/AyakaleafServicePage.ets',
    'pages/ayakaleaf/AyakaleafGuidePage.ets',
    'pages/ayakaleaf/AyakaleafWorkbenchPage.ets',
    'pages/ayakaleaf/AyakaleafGatePage.ets',
    'pages/ayakaleaf/AyakaleafAccountPage.ets',
    'pages/ayakaleaf/AyakaleafBackupPage.ets',
    'pages/ayakaleaf/AyakaleafSettingsPage.ets',
    'pages/ayakaleaf/AyakaleafUpgradePage.ets',
    'components/AyakaleafWeb.ets',
]

EXPORT_RE = re.compile(
    r'^\s*export\s+(?:default\s+)?(?:abstract\s+)?'
    r'(?:class|interface|enum|const|let|function|type)\s+([A-Za-z_$][\w$]*)',
    re.M,
)
BARREL_RE = re.compile(r"import\s*\{([^}]*)\}\s*from\s*'feature_ayakaleaf'\s*;", re.S)
PARENT_RE = re.compile(r"from\s*'\.\./\.\./([\w./]+)'")
# pages/ 与 components/ 在 entry 里是平级目录，搬进 _probe 后同处一层。
SIBLING_RE = re.compile(r"from\s*'\.\./(?:components|pages/(?:ayakaleaf/)?)/([\w$]+)'")



def build_symbol_map():
    """扫出 feature_ayakaleaf 内部每个导出符号所在的文件（相对 feature_ets）。"""
    table = {}
    for base, dirs, files in os.walk(FEATURE_ETS):
        if os.path.basename(base) == '_probe':
            dirs[:] = []
            continue
        for name in files:
            if not name.endswith('.ets'):
                continue
            path = os.path.join(base, name)
            with open(path, 'r', encoding='utf-8') as fh:
                text = fh.read()
            rel = os.path.relpath(path, FEATURE_ETS)[:-4].replace(os.sep, '/')
            for sym in EXPORT_RE.findall(text):
                table.setdefault(sym, rel)
    return table


def rewrite(text, symbols, missing, probe_names):
    def barrel(match):
        names = [n.strip() for n in match.group(1).replace('\n', ' ').split(',') if n.strip()]
        by_module = {}
        for sym in names:
            module = symbols.get(sym)
            if module is None:
                missing.append(sym)
                continue
            by_module.setdefault(module, []).append(sym)
        lines = []
        for module in sorted(by_module):
            joined = ', '.join(sorted(by_module[module]))
            lines.append("import { %s } from '../%s';" % (joined, module))
        return '\n'.join(lines)

    text = BARREL_RE.sub(barrel, text)
    # pages/ 与 components/ 比 _probe/ 深一层，所以要少掉一个 ../
    text = PARENT_RE.sub(lambda m: "from '../%s'" % m.group(1), text)

    # 同批被搬进来的兄弟页面：../components/Foo → ./Foo（只对确实搬进来的文件生效）。
    def sibling(match):
        name = match.group(1)
        if name + '.ets' in probe_names:
            return "from './%s'" % name
        return match.group(0)

    text = SIBLING_RE.sub(sibling, text)
    return text


def build():
    symbols = build_symbol_map()
    if os.path.isdir(PROBE):
        shutil.rmtree(PROBE)
    os.makedirs(PROBE)
    missing = []
    probe_names = set()
    for rel in SOURCES:
        if os.path.isfile(os.path.join(ENTRY, rel)):
            probe_names.add(os.path.basename(rel))
    for rel in SOURCES:
        src = os.path.join(ENTRY, rel)
        if not os.path.isfile(src):
            print('  skip (不存在): %s' % rel)
            continue
        with open(src, 'r', encoding='utf-8') as fh:
            text = fh.read()
        text = rewrite(text, symbols, missing, probe_names)
        dst = os.path.join(PROBE, os.path.basename(rel))
        with open(dst, 'w', encoding='utf-8', newline='\n') as fh:
            fh.write(text)
        print('  probe: %s' % os.path.basename(rel))
    if missing:
        print('!! 以下符号在 feature_ayakaleaf 里找不到，barrel 改名了吗？')
        for sym in sorted(set(missing)):
            print('   - %s' % sym)
        return 1
    return 0


def clean():
    if os.path.isdir(PROBE):
        shutil.rmtree(PROBE)
        print('probe cleaned')
    else:
        print('probe 目录不存在')


if __name__ == '__main__':
    action = sys.argv[1] if len(sys.argv) > 1 else 'build'
    if action == 'build':
        sys.exit(build())
    elif action == 'clean':
        clean()
    else:
        print('用法: probe-ui.py [build|clean]')
        sys.exit(2)
