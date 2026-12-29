"""Installed launcher updates, using the existing installer (stdlib only)."""
from hashlib import sha256
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time
import urllib.request

REPO_RAW = 'https://raw.githubusercontent.com/guuguo/antigravity-zh-launcher/main'


def proxy_url(root):
    try:
        config = json.loads((root / 'config.json').read_text(encoding='utf-8'))
    except (OSError, ValueError):
        return ''
    value = config.get('proxy') if isinstance(config, dict) else None
    return value if isinstance(value, str) else ''


def version(value):
    if not isinstance(value, str) or not re.fullmatch(r'\d+\.\d+\.\d+', value):
        raise ValueError('无效的发布版本号')
    return tuple(map(int, value.split('.')))


def update(root, language, automatic=False):
    root = Path(root)
    if not (root / 'installed').is_dir():
        if automatic:
            return False
        raise ValueError('请使用已安装的 agy-zh update；源码目录请使用 Git 更新')
    if automatic and os.environ.get('AGY_ZH_AUTO_UPDATE') == '0':
        return False
    stamp = root / '.update-check'
    if automatic and stamp.exists() and time.time() - stamp.stat().st_mtime < 86400:
        return False
    stamp.touch()
    base = os.environ.get('AGY_ZH_REPO_RAW', REPO_RAW).rstrip('/')
    proxy = proxy_url(root)
    if proxy:
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({'http': proxy, 'https': proxy}))
    else:
        opener = urllib.request.build_opener()
    with opener.open(base + '/release.json', timeout=3 if automatic else 15) as response:
        release_bytes = response.read()
    release = json.loads(release_bytes)
    latest = version(release['version'])
    local = json.loads((root / 'release.json').read_text()) if (root / 'release.json').is_file() else {'version': '0.0.0'}
    if latest <= version(local['version']):
        if not automatic:
            print('[信息] 已是最新版本 ' + local['version'])
        return False
    index = json.loads((root / 'locales/index.json').read_text())
    languages = [code for code in index if (root / 'installed' / code).is_file()] or [language]
    files = release['files']
    required = {'install.sh', 'bin/agy-zh', 'lib/update.py', 'lib/locale.py', 'lib/overlay.js',
                'lib/zh-overlay.py', 'lib/doctor.py', 'lib/linux_launcher.py', 'locales/index.json'}
    required.update('locales/' + code + '.json' for code in index)
    for code in languages:
        required.update('plugins/' + index[code]['pluginName'] + '/' + name
                        for name in ('plugin.json', 'rules/AGENTS.md'))
    required.add('plugins/antigravity-zh-prompt/assets/logo.svg')
    if not required.issubset(files):
        raise ValueError('发布清单缺少必要文件')
    print('[信息] 正在更新启动器和词库至 ' + release['version'], flush=True)
    with tempfile.TemporaryDirectory(prefix='agy-update-') as tmp:
        stage = Path(tmp)
        # Finish and verify the download before invoking any installer.
        for name in sorted(required):
            expected = files[name]
            if not isinstance(expected, str) or not re.fullmatch('[a-f0-9]{64}', expected):
                raise ValueError('发布文件摘要无效：' + name)
            with opener.open(base + '/' + name, timeout=20) as response:
                body = response.read()
            if sha256(body).hexdigest() != expected:
                raise ValueError('发布文件校验失败：' + name)
            target = stage / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(body)
        (stage / 'release.json').write_bytes(release_bytes)
        env = dict(os.environ, AGY_ZH_SELF_UPDATE='1')
        for code in languages:
            subprocess.run(['bash', str(stage / 'install.sh'), '--lang', code, '--no-shortcut'],
                           env=env, check=True)
        # Mark the version only after every installed language has been updated.
        pending = root / '.release.json.tmp'
        pending.write_bytes(release_bytes)
        pending.replace(root / 'release.json')
    print('[成功] 已更新至 ' + release['version'] + '，下次启动使用新版')
    return True


if __name__ == '__main__':
    automatic = '--auto' in sys.argv[3:]
    try:
        changed = update(sys.argv[1], sys.argv[2], automatic)
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as exc:
        print(('[提示] 自动更新暂不可用，继续使用本地版本：' if automatic else '[错误] 更新失败：') + str(exc), file=sys.stderr)
        sys.exit(0 if automatic else 1)
    sys.exit(10 if changed else 0)
