#!/usr/bin/env python3
"""Audit the repository's locale and prompt plugin contracts without dependencies."""

import argparse
from collections import Counter
import json
from pathlib import Path
import re
import unicodedata

ROOT = Path(__file__).resolve().parents[1]
LANGUAGES = ('zh-CN', 'zh-TW', 'ja', 'ko', 'es', 'fr', 'de', 'ru', 'pt-BR')
# The 2.36 compatibility update in 0d1419b introduced these UI anchors.
# Keep them independent of zh-CN so deleting an anchor in all locales still fails.
ANCHORS_236 = (
    'Turbo', 'This Computer', 'Scope', 'Orchestrator', 'Full access', 'Extra High',
    'Strict Mode', 'Hooks', 'Fork', 'Local', 'Cloud', 'Off', 'On', 'Always Proceed',
    'Agent Decides', 'Custom', 'Review Policy', 'Side Question', 'Subagents', 'Workflows',
    'Worktree', 'Remote', 'Browsing data', 'Overview', 'Inline Actions',
)
GREETING_SOURCES = (
    'Hi {name}, what can we get done today?',
    'Hey {name}, what should we build today?',
    'Hey there, what should we build today?',
    'Welcome back. Where should we pick up?',
    'Welcome back, {name}. Where should we pick up?',
    "Good to see you. What's next?",
    "Good to see you, {name}. What's next?",
)
# Same-spelling local words and established loanwords. Exceptions are per UI
# label and language so a newly untranslated entry cannot get a blanket pass.
UNCHANGED = {
    'de': 'Terminal|Explorer|Commit|Branch|Chat|Agent|OK|Plan|Browser|Feedback|Details|Name|Status|Version|Navigation|Global|System|Skills|Plugins|Marketplace|Business|Turbo|Orchestrator|Hooks|Fork|Cloud|Workflows|Remote',
    'es': 'Terminal|Chat|No|Plan|Error|General|Global|Error:|Turbo|Hooks|Local',
    'fr': 'Terminal|Extensions|Agent|Conversations|Conversation|OK|Plan|Image|Documentation|Notifications|Description|Version|Navigation|Application|Global|Microphone|Volume|Business|Science|Turbo|Hooks|Local|Cloud|Workflows',
    'ja': 'OK',
    'pt-BR': 'Terminal|Branch|Chat|OK|Feedback|Status|Global|Volume|Plugins|Marketplace|Turbo|Hooks|Local',
}
BRACE = re.compile(r'\{(?:\d+|[A-Za-z_][\w.]*)(?::[^{}]+)?\}')
PRINTF = re.compile(r'%%|%\([\w.]+\)[#0 +\-]*\d*(?:\.\d+)?[a-zA-Z]|%(?:(?:\d+)\$)?[#0 +\-]*\d*(?:\.\d+)?[diouxXeEfFgGcrsaSp]')
MARKUP = re.compile(
    r'</?[A-Za-z][\w:-]*(?:\s+[^<>]*?)?\s*/?>'
    r'|&(?:[A-Za-z][\w]+|#\d+|#x[\da-fA-F]+);'
    r'|\x60+|\*{2,3}|(?<!\w)_{2,3}|_{2,3}(?!\w)|~~|\[(?=[^\]\r\n]+\]\()|\]\([^\r\n)]*\)'
    r'|(?<!\w)\*(?=\S)|(?<=\S)\*(?!\w)'
    r'|(?<!\w)_(?=[^\s_])|(?<=[^\s_])_(?!\w)'
)
IDENTIFIER = re.compile(
    r'\x60+([^\x60\r\n]+)\x60+'
    r'|\bhttps?://[^\s<>\x60]+'
    r'|(?<![\w-])--[A-Za-z][\w-]*(?:=[\w./:\-]+)?'
    r'|\bagy-(?:zh(?:-tw)?|ja|ko|es|fr|de|ru|pt-br)\b'
    r'|(?<![\w/])(?:[A-Za-z]:\\|(?:[~.]?\.{0,1})?/)[\w.~-]+(?:[/\\][\w.~-]+)*'
    r'|(?<!\w)[\w.-]+\.(?:json|jsonc|md|js|ts|py|sh|ps1|exe|asar|app|yaml|yml|toml)\b'
    r'|\$[A-Za-z_][\w]*|\b[A-Z][A-Z0-9]*(?:_[A-Z0-9]+)+\b'
    r'|\b(?:CLI|API|JSON|MCP|IDE|CDP|SSH|WSL)\b'
)
INDEX_FIELDS = {'name', 'appName', 'command', 'pluginName', 'bundleId'}
PLUGIN_FIELDS = {'name', 'displayName', 'description', 'version', 'license', 'logo',
                 'author', 'homepage', 'repository', 'disabled'}


def normalized(text):
    return re.sub(r'[^\w]+', ' ', unicodedata.normalize('NFKC', text).casefold()).strip()


def placeholders(text):
    printf = PRINTF.findall(text)
    # Non-positional printf conversions consume arguments in order.
    return (Counter(BRACE.findall(text)),
            Counter(t for t in printf if '$' in t or t.startswith('%(')),
            tuple(t for t in printf if '$' not in t and not t.startswith('%(')))


def identifiers(text):
    return Counter(m.group(1) if m.group(1) is not None else m.group().rstrip('.,;:!?')
                   for m in IDENTIFIER.finditer(text))


def nonempty(value):
    return isinstance(value, str) and bool(value.strip())


def unique_object(pairs):
    obj = dict(pairs)
    if len(obj) != len(pairs):
        duplicate = next(name for name, count in Counter(k for k, _ in pairs).items() if count > 1)
        raise ValueError(f'duplicate JSON property {duplicate!r}')
    return obj


def audit(root=ROOT):
    issues = []
    stats = {}

    def issue(code, scope, kind, key, detail=''):
        issues.append(dict(language=code, scope=scope, kind=kind, key=key, detail=detail))

    def read_json(path, code, scope):
        try:
            data = json.loads(path.read_text(encoding='utf-8'), object_pairs_hook=unique_object)
            if not isinstance(data, dict):
                raise ValueError('expected a JSON object')
            return data
        except (OSError, ValueError) as exc:
            issue(code, scope, 'invalid_file', path.relative_to(root).as_posix(), str(exc))
            return {}

    def compare_keys(expected, actual, code, scope):
        for key in sorted(set(expected) - set(actual)):
            issue(code, scope, 'missing_key', key)
        for key in sorted(set(actual) - set(expected)):
            issue(code, scope, 'extra_key', key)

    def check_text(code, scope, key, value, reference='', source=''):
        if not nonempty(value):
            issue(code, scope, 'empty_or_invalid_translation', key)
            return
        # A source key can be an internal ID, while its reference carries the
        # runtime placeholder contract. Literal UI source is also checked.
        source_slots = placeholders(source)
        expected = source_slots if any(source_slots) else placeholders(reference)
        if placeholders(value) != expected:
            issue(code, scope, 'placeholder_mismatch', key)
        expected_markup = MARKUP.findall(source) or MARKUP.findall(reference)
        if MARKUP.findall(value) != expected_markup:
            issue(code, scope, 'markup_mismatch', key)
        expected_ids = identifiers(source)
        if not source or key.startswith('__'):
            expected_ids |= identifiers(reference)
        lost_ids = expected_ids - identifiers(value)
        for literal, usage in (('@', '@ to mention'), ('/', '/ for actions')):
            if usage in source and value.count(literal) != source.count(literal):
                lost_ids[literal] += 1
        if lost_ids:
            issue(code, scope, 'identifier_mismatch', key, ', '.join(sorted(lost_ids)))
        if source and normalized(value) == normalized(source) and normalized(source):
            unchanged = (key in {'Build with Google', 'Antigravity'} or
                         (code, key, value) in {('de', 'App version', 'App-Version'),
                                                ('de', 'Browser Subagent', 'Browser-Subagent')} or
                         key in UNCHANGED.get(code, '').split('|') or
                         (identifiers(source) and IDENTIFIER.fullmatch(source)))
            if not unchanged:
                issue(code, scope, 'untranslated_english', key)
        elif (code in {'zh-CN', 'zh-TW', 'ja', 'ko', 'ru'}
              and re.search(r'[A-Za-z]{2,}', IDENTIFIER.sub('', BRACE.sub('', value)))
              and not any(c.isalpha() and not c.isascii() for c in value)
              and key != 'Build with Google'):
            issue(code, scope, 'untranslated_english', key, '缺少目标语言文字')

    def read_locale(code):
        data = read_json(root / 'locales' / f'{code}.json', code, 'locale')
        compare_keys({'code', 'phrases', 'greetings'}, data, code, 'locale')
        if data.get('code') != code:
            issue(code, 'locale', 'wrong_language', 'code')
        phrases = data.get('phrases')
        greetings = data.get('greetings')
        if not isinstance(phrases, dict):
            issue(code, 'locale', 'invalid_structure', 'phrases')
            phrases = {}
        if not isinstance(greetings, list):
            issue(code, 'locale', 'invalid_structure', 'greetings')
            greetings = []
        seen = set()
        for key in phrases:
            if not key.strip() or key.lower() in seen:
                issue(code, 'phrases', 'invalid_or_duplicate_key', key)
            seen.add(key.lower())
        return phrases, greetings

    index = read_json(root / 'locales/index.json', None, 'index')
    compare_keys(LANGUAGES, index, None, 'index')
    compare_keys(LANGUAGES, (p.stem for p in (root / 'locales').glob('*.json') if p.stem != 'index'),
                 None, 'locale_files')
    baseline, greeting_baseline = read_locale('zh-CN')
    overlay_path = root / 'lib/overlay.js'
    try:
        overlay = overlay_path.read_text(encoding='utf-8')
    except (OSError, ValueError):
        issue(None, 'runtime', 'invalid_file', 'lib/overlay.js')
        overlay = ''
    dynamic_keys = set(re.findall(r"'(__pat_\w+|__conj_\w+)'", overlay))
    double_slot_keys = {'__pat_shortcut_k_x', '__pat_remove_shortcut_k_x', '__pat_cat_tokens'}

    plugin_names = set()
    for code in LANGUAGES:
        phrases, greetings = (baseline, greeting_baseline) if code == 'zh-CN' else read_locale(code)
        compare_keys(baseline, phrases, code, 'phrases')
        for key in sorted((set(ANCHORS_236) | dynamic_keys | {'Thought for', 'Worked for'}) - phrases.keys()):
            issue(code, 'runtime', 'missing_anchor', key)
        for key, value in phrases.items():
            reference = baseline.get(key)
            reference = reference if isinstance(reference, str) else ''
            if key in dynamic_keys and key.startswith('__pat_'):
                source = '{0} {1}' if key in double_slot_keys else '{0}'
            elif key in {'Thought for', 'Worked for'}:
                source = key + ' {n}'
            else:
                source = key if not key.startswith('__') else ''
            check_text(code, 'phrases', key, value, reference, source)
        if len(greetings) != len(GREETING_SOURCES):
            issue(code, 'locale', 'invalid_structure', 'greetings', f'应有 {len(GREETING_SOURCES)} 个模板')
        for i, (source, value) in enumerate(zip(GREETING_SOURCES, greetings)):
            check_text(code, 'greetings', str(i), value, source, source)

        suffix = {'zh-CN': 'zh'}.get(code, code.lower())
        plugin_name = f'antigravity-{suffix}-prompt'
        plugin_names.add(plugin_name)
        meta = index.get(code)
        if not isinstance(meta, dict):
            issue(code, 'index', 'invalid_structure', code)
            meta = {}
        compare_keys(INDEX_FIELDS, meta, code, 'index')
        for field in sorted(INDEX_FIELDS):
            if field in meta and not nonempty(meta[field]):
                issue(code, 'index', 'invalid_structure', field)
        if (meta.get('pluginName'), meta.get('command'), meta.get('bundleId')) != (
                plugin_name, f'agy-{suffix}', f'com.guuguo.antigravity.{suffix}.launcher'):
            issue(code, 'index', 'wrong_language', code, '插件、命令或 Bundle ID 与语言代码不匹配')

        plugin = root / 'plugins' / plugin_name
        manifest = read_json(plugin / 'plugin.json', code, 'plugin')
        compare_keys(PLUGIN_FIELDS, manifest, code, 'plugin')
        if manifest.get('name') != plugin_name:
            issue(code, 'plugin', 'wrong_language', 'name')
        if manifest.get('disabled') is not True:
            issue(code, 'plugin', 'invalid_structure', 'disabled', '插件须默认关闭')
        for field in sorted(PLUGIN_FIELDS - {'disabled', 'author', 'name'}):
            if not nonempty(manifest.get(field)):
                issue(code, 'plugin', 'invalid_structure', field)
        author = manifest.get('author')
        if not isinstance(author, dict) or set(author) != {'name', 'url'} or not all(map(nonempty, author.values())):
            issue(code, 'plugin', 'invalid_structure', 'author')
        if not re.fullmatch(r'\d+\.\d+\.\d+', str(manifest.get('version', ''))):
            issue(code, 'plugin', 'invalid_structure', 'version')
        if manifest.get('logo') != 'assets/logo.svg':
            issue(code, 'plugin', 'invalid_structure', 'logo')
        rules = plugin / 'rules'
        compare_keys({'AGENTS.md'}, (p.relative_to(rules).as_posix() for p in rules.rglob('*')),
                     code, 'rules')
        try:
            rule_text = (rules / 'AGENTS.md').read_text(encoding='utf-8')
            if not any(line.strip() and not line.lstrip().startswith('#') for line in rule_text.splitlines()):
                issue(code, 'rules', 'empty_rule', 'AGENTS.md')
        except (OSError, ValueError):
            issue(code, 'rules', 'invalid_file', 'AGENTS.md')
        stats[code] = dict(phrases=len(phrases), greetings=len(greetings), plugin=plugin_name)

    compare_keys(plugin_names, (p.name for p in (root / 'plugins').glob('antigravity-*-prompt')),
                 None, 'plugin_directories')
    # The installers copy this shared logo to each language plugin.
    logo = root / 'plugins/antigravity-zh-prompt/assets/logo.svg'
    if not logo.is_file() or not logo.stat().st_size:
        issue('zh-CN', 'plugin', 'invalid_file', 'assets/logo.svg')
    return dict(ok=not issues, baseline='zh-CN', upstream_anchors='2.36', languages=stats, issues=issues)


def main():
    parser = argparse.ArgumentParser(description='审计九种语言词库和 Prompt 插件')
    parser.add_argument('--json', action='store_true', help='输出结构化 JSON 报告')
    args = parser.parse_args()
    report = audit()
    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        for problem in report['issues']:
            label = problem['language'] or '仓库'
            print(f"[{label}/{problem['scope']}] {problem['kind']} {problem['key']} {problem['detail']}".rstrip())
        status = '通过' if report['ok'] else '失败'
        print(f"九语审计{status}，{len(report['languages'])} 种语言，"
              f"2.36 锚点 {len(ANCHORS_236)} 个，发现 {len(report['issues'])} 项问题。")
    return 0 if report['ok'] else 1


if __name__ == '__main__':
    raise SystemExit(main())
