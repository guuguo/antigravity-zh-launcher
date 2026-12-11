"""Read-only diagnostics for the macOS launcher (Python standard library)."""
from hashlib import sha256
from http.client import HTTPConnection, HTTPException
import json
import os
from pathlib import Path
import platform
import plistlib
import re
import shlex
import subprocess
from urllib.parse import urlsplit

LANGUAGES = ('zh-CN', 'zh-TW', 'ja', 'ko', 'es', 'fr', 'de', 'ru', 'pt-BR')
REPO_RAW = 'https://raw.githubusercontent.com/guuguo/antigravity-zh-launcher/main'
LAYER_MARKER = '/*__AGY_ZH_I18N_LAYER__*/'
LOCALE_MARKER = '/*__AGY_LOCALE__*/'


def unique_object(pairs):
    data = dict(pairs)
    if len(data) != len(pairs):
        raise ValueError('duplicate JSON key')
    return data


def read_json(path):
    data = json.loads(path.read_text(encoding='utf-8'), object_pairs_hook=unique_object)
    if not isinstance(data, dict):
        raise ValueError('expected an object')
    return data


def display_path(path, home, *, shell=False):
    path = Path(path)
    prefix = ''
    # The launcher resolves its own directory with cd -P, while HOME can be a symlink.
    for home_path in (home, Path(os.path.realpath(home))):
        if path == home_path:
            return '~'
        if home_path in path.parents:
            prefix, path = '~/', path.relative_to(home_path)
            break
    tail = shlex.quote(str(path)) if shell else re.sub(r'[\x00-\x1f\x7f]', '?', str(path))
    return prefix + tail


def cdp_probe(port, check_protocol=True):
    conn = HTTPConnection('127.0.0.1', port, timeout=1)
    try:
        try:
            conn.connect()
        except ConnectionRefusedError:
            return 'free'
        except OSError:
            return 'unreachable'
        if not check_protocol:
            return 'occupied'
        conn.request('GET', '/json/version')
        reply = conn.getresponse()
        if reply.status == 200:
            data = json.loads(reply.read(64 * 1024))
            ws = urlsplit(data.get('webSocketDebuggerUrl', ''))
            if (re.fullmatch(r'\d+\.\d+', data.get('Protocol-Version', ''))
                    and ws.scheme == 'ws' and ws.hostname in ('127.0.0.1', 'localhost')
                    and ws.port == port and ws.path.startswith('/devtools/browser/')):
                return 'cdp'
    except (OSError, HTTPException, ValueError, AttributeError, TypeError):
        pass
    finally:
        conn.close()
    return 'occupied'


def app_process(app):
    if app is None:
        return False, 0
    executable = str(app / 'Contents/MacOS/Antigravity')
    try:
        processes = subprocess.run(['/bin/ps', '-ax', '-o', 'args='], capture_output=True,
                                   encoding='utf-8', errors='replace', timeout=2, check=True).stdout
    except (OSError, subprocess.SubprocessError):
        return False, 0
    for args in processes.splitlines():
        if args == executable or args.startswith(executable + ' '):
            match = re.search(r'(?:^|\s)--remote-debugging-port[= ]([0-9]{1,5})(?=\s|$)', args)
            port = int(match[1]) if match else 0
            return True, port if 0 < port <= 65535 else 0
    return False, 0


def check_locale(root, lang, render_layer):
    index = read_json(root / 'locales/index.json')
    data = read_json(root / 'locales' / f'{lang}.json')
    baseline = read_json(root / 'locales/zh-CN.json')
    phrases = data.get('phrases')
    greetings = data.get('greetings')
    valid = (
        set(index) == set(LANGUAGES)
        and data.get('code') == lang and set(data) == {'code', 'phrases', 'greetings'}
        and isinstance(phrases, dict) and bool(phrases) and phrases.keys() == baseline['phrases'].keys()
        and len({key.lower() for key in phrases}) == len(phrases)
        and isinstance(greetings, list) and len(greetings) == 7
        and all(isinstance(v, str) and v.strip() for v in [*phrases.values(), *greetings])
    )
    template = (root / 'lib/overlay.js').read_text(encoding='utf-8')
    if not valid or template.count(LOCALE_MARKER) != 1 or '__antigravityI18nInstalled' not in template:
        raise ValueError('invalid local assets')
    return data, render_layer(template, data), index[lang]


def check_overlay(data_dir, lang, expected, engine):
    name = 'hans' if lang == 'zh-CN' else lang
    cached = (data_dir / f'antigravity-{name}-overlay.js').read_text(encoding='utf-8')
    if lang != 'zh-CN':
        return '与本地词库和模板一致' if cached == expected else ''
    base_path = data_dir / 'antigravity-hans-overlay.base.js'
    if not base_path.exists() and cached == expected:
        return '内置覆盖层一致，缺少简体中文上游缓存'
    base = base_path.read_text(encoding='utf-8')
    base_hash = sha256(base.encode()).hexdigest()[:16]
    prefix = f'// antigravity-zh-launcher overlay: {engine}; base_sha256={base_hash}'
    header, _, payload = cached.partition('\n')
    enhanced, marker, layer = payload.partition('\n' + LAYER_MARKER + '\n')
    content_hash = sha256(enhanced.encode()).hexdigest()
    if (marker and layer == expected and header == f'{prefix}; content_sha256={content_hash}'
            and '__antigravityZhPatchInstalled' in base
            and '__antigravityZhPatchInstalled' in enhanced):
        return f'与本地词库、模板及上游缓存一致（{engine}）'
    return ''


def run(root, launcher, lang, render_layer, engine, ports):
    if lang not in LANGUAGES:
        print('[异常] 不支持的语言代码。运行 agy-zh --help 查看可用语言。')
        return 1

    suffix = 'zh' if lang == 'zh-CN' else lang.lower()
    home = Path.home()
    command = f'bash {display_path(launcher, home, shell=True)} --lang {lang}'
    install = f'curl -fsSL {REPO_RAW}/install.sh | bash -s -- --lang {lang}'
    if (root / 'install.sh').is_file():
        install = f'bash {display_path(root / "install.sh", home, shell=True)} --lang {lang}'
    download = 'open https://antigravity.google/download'
    issues = 0

    def show(section, message, repair=None):
        nonlocal issues
        print(f"[{'异常' if repair else '正常'}] {section} — {message}")
        if repair:
            issues += 1
            print(f'  建议执行  {repair}')

    config_dir = Path(os.environ.get('GEMINI_CONFIG_DIR') or home / '.gemini/config')
    data_dir = Path(os.environ.get('AGY_ZH_DATA_DIR') or home / '.local/bin')
    app_override = os.environ.get('AGY_ZH_APPS_DIR')
    app_dirs = (Path(app_override),) if app_override else (Path('/Applications'), home / 'Applications')
    apps = (directory / 'Antigravity.app' for directory in app_dirs)
    app = next((p for p in apps if p.is_dir()), None)

    print(f'=== Antigravity 自检（{lang}）===')
    print(f'[信息] 系统 — macOS / {platform.machine()}')
    if app is None:
        show('原版客户端', '未找到 Antigravity.app', download)
    else:
        version = ''
        try:
            plist = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
            for field in ('CFBundleShortVersionString', 'CFBundleVersion'):
                candidate = plist.get(field)
                if isinstance(candidate, str) and re.fullmatch(r'\d+(?:\.\d+){1,3}', candidate):
                    version = candidate
                    break
        except (OSError, ValueError, AttributeError, TypeError, OverflowError, plistlib.InvalidFileException):
            pass
        executable = app / 'Contents/MacOS/Antigravity'
        if version and executable.is_file() and os.access(executable, os.X_OK):
            show('原版客户端', f'{display_path(app, home)}（版本 {version}）')
        else:
            show('原版客户端', f'{display_path(app, home)} 的主程序或版本信息不完整', download)

    try:
        locale, expected, meta = check_locale(root, lang, render_layer)
        app_name = meta['appName']
        if not isinstance(app_name, str) or not re.fullmatch(r'Antigravity [^/\\:\x00-\x1f\x7f]+', app_name):
            raise ValueError('invalid app name')
        show('本地词库', f"{len(locale['phrases'])} 个词条，{len(locale['greetings'])} 个欢迎语模板")
    except (OSError, ValueError, KeyError, AttributeError, TypeError):
        expected = app_name = None
        show('本地词库', '语言包、索引或覆盖层模板缺失或无效', install)

    if app_name:
        wrappers = (directory / f'{app_name}.app/Contents/MacOS/launcher' for directory in app_dirs)
        entry = next((p for p in wrappers if p.is_file() and os.access(p, os.X_OK)), None)
        if entry:
            show('独立语言图标', display_path(entry.parents[2], home))
        else:
            show('独立语言图标', '未找到可执行的语言启动器', f'{command} shortcut')
    else:
        print('[信息] 独立语言图标 — 需要有效的语言索引')

    explicit_port = os.environ.get('AGY_ZH_DOCTOR_PORT', '')
    if explicit_port and (not re.fullmatch(r'[0-9]{1,5}', explicit_port) or not 0 < int(explicit_port) <= 65535):
        show('CDP', '诊断端口无效', f'unset AGY_ZH_DOCTOR_PORT; {command} --doctor')
    else:
        running, detected = (False, 0) if explicit_port else app_process(app)
        port = int(explicit_port) if explicit_port else detected
        start = f'{command} start'
        if not port:
            free = [p for p in ports if cdp_probe(p, check_protocol=False) == 'free']
            port_range = f'{ports[0]}-{ports[-1]}'
            if not free:
                show('CDP', f'候选端口 {port_range} 均不可用',
                     f'lsof -nP -iTCP:{port_range} -sTCP:LISTEN')
            elif running:
                show('CDP', f'客户端以普通模式运行，候选端口 {len(free)}/{len(ports)} 空闲，请先保存工作', start)
            else:
                show('CDP', f'客户端调试端点未启动，候选端口 {port_range} 有 {len(free)}/{len(ports)} 个空闲')
        else:
            state = cdp_probe(port)
            endpoint = f'127.0.0.1:{port}'
            inspect = f'lsof -nP -iTCP:{port} -sTCP:LISTEN'
            if state == 'cdp':
                show('CDP', f'{endpoint} 可达')
            elif state == 'free':
                show('CDP', f'{endpoint} 无监听，客户端调试端点未就绪', start)
            elif state == 'unreachable':
                show('CDP', f'{endpoint} 无法连接', inspect)
            else:
                show('CDP', f'{endpoint} 端口被占用，CDP 无响应或协议不符', inspect)

    if expected is not None:
        try:
            status = check_overlay(data_dir, lang, expected, engine)
        except (OSError, ValueError):
            status = ''
        repair = f'{command} build-overlay --force'
        if not status:
            show('覆盖缓存', '缺失、损坏或与本地词库及引擎版本不一致', repair)
        elif status.startswith('内置'):
            show('覆盖缓存', status, repair)
        else:
            show('覆盖缓存', status)
    else:
        print('[信息] 覆盖缓存 — 修复本地词库后可校验')

    plugin_name = f'antigravity-{suffix}-prompt'
    plugin = config_dir / 'plugins' / plugin_name
    try:
        manifest = read_json(plugin / 'plugin.json')
        if (manifest.get('name') != plugin_name or not isinstance(manifest.get('disabled'), bool)
                or not (plugin / 'rules/AGENTS.md').read_text(encoding='utf-8').strip()
                or not (plugin / 'assets/logo.svg').stat().st_size):
            raise ValueError('invalid plugin')
    except (OSError, ValueError):
        show('语言规则插件', f'{plugin_name} 未安装或文件不完整', install)
    else:
        try:
            config_file = config_dir / 'config.json'
            config = read_json(config_file) if config_file.exists() else {}
            override = config.get('plugins', {}).get(plugin_name, {}).get('enabled', not manifest['disabled'])
            if not isinstance(override, bool):
                raise ValueError('invalid plugin switch')
            state = '已安装且启用' if override else '已安装，当前关闭（默认状态）'
            show('语言规则插件', f'{plugin_name} {state}')
        except (OSError, ValueError, AttributeError):
            show('语言规则插件', f'{plugin_name} 已安装，配置无效，请检查 JSON',
                 'open -e "${GEMINI_CONFIG_DIR:-$HOME/.gemini/config}/config.json"')

    log = home / 'Library/Logs' / f'agy-{suffix}.log'
    print(f'[信息] 日志 — {display_path(log, home)}（{"已存在" if log.is_file() else "启动后生成"}）')
    print(f'=== 自检结束，{issues} 项需要处理 ===')
    return int(issues > 0)
