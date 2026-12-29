"""Offline end-to-end updater tests, using a private HOME and file:// releases."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


def next_patch_version():
    major, minor, patch = map(int, json.loads((ROOT / 'release.json').read_text())['version'].split('.'))
    return f'{major}.{minor}.{patch + 1}'


NEXT_VERSION = next_patch_version()


class UpdateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="agy update ' space ")
        self.addCleanup(self.tmp.cleanup)
        self.home = Path(self.tmp.name)
        self.remote = self.home / 'remote'
        self.remote.mkdir()
        for directory in ('bin', 'lib', 'locales', 'plugins', 'scripts'):
            shutil.copytree(ROOT / directory, self.remote / directory)
        for name in ('install.sh', 'install.ps1', 'release.json'):
            shutil.copyfile(ROOT / name, self.remote / name)
        self.base = self.home / 'base.js'
        self.base.write_text('window.__antigravityZhPatchInstalled = true;\n')
        self.env = dict(os.environ, HOME=str(self.home), GEMINI_CONFIG_DIR=str(self.home / 'config'),
                        AGY_ZH_DATA_DIR=str(self.home / '.local/bin'), AGY_ZH_APPS_DIR=str(self.home / 'apps'),
                        AGY_ZH_OVERLAY_URL=self.base.as_uri(), AGY_ZH_REPO_RAW=self.remote.as_uri())
        self.assets = self.home / '.local/bin/agy-i18n'
        self.cli = self.home / '.local/bin/agy-zh'
        self.config = self.home / 'config/config.json'

    def run_command(self, *args, code=0, env=None):
        result = subprocess.run(args, cwd=ROOT, env=env or self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        return result

    def install(self, *languages):
        for language in languages:
            self.run_command('bash', str(ROOT / 'install.sh'), '--lang', language, '--no-shortcut')

    def publish(self, version=NEXT_VERSION):
        self.run_command('python3', str(self.remote / 'scripts/build_release.py'), '--version', version)

    def auto(self, code=0, env=None):
        return self.run_command('python3', str(self.assets / 'lib/update.py'), str(self.assets), 'ja', '--auto', code=code, env=env)

    def test_release_manifest(self):
        self.run_command('python3', str(ROOT / 'scripts/build_release.py'), '--check')

    def test_manual_update_preserves_languages_configuration_and_shortcuts(self):
        self.install('zh-CN', 'ja')
        self.run_command(str(self.cli), '--lang', 'ja', 'prompt', 'on')
        config_before = self.config.read_bytes()
        shortcut = self.home / 'apps/Antigravity 日本語.app/Contents/MacOS/launcher'
        shortcut.parent.mkdir(parents=True)
        shortcut.write_text('existing shortcut sentinel')
        phrases = self.remote / 'locales/ja.json'
        locale = json.loads(phrases.read_text())
        locale['phrases']['API Keys'] = '更新された API キー'
        phrases.write_text(json.dumps(locale, ensure_ascii=False))
        rule = self.remote / 'plugins/antigravity-ja-prompt/rules/AGENTS.md'
        rule.write_text(rule.read_text() + '\nupdated rule sentinel\n')
        launcher = self.remote / 'bin/agy-zh'
        launcher.write_text(launcher.read_text() + ('\n# appended release notes' * 4096) + \
                            '\nif [[ "${AGY_ZH_SELF_UPDATE:-0}" != 1 ]]; then echo SELF_REPLACEMENT_TRAILER_MUST_NOT_RUN; fi\n')
        self.publish()
        result = self.run_command(str(self.home / '.local/bin/agy-ja'), 'update')
        self.assertNotIn('SELF_REPLACEMENT_TRAILER_MUST_NOT_RUN', result.stdout)
        self.assertIn(f'已更新至 {NEXT_VERSION}', result.stdout)
        self.assertEqual(json.loads((self.assets / 'release.json').read_text())['version'], NEXT_VERSION)
        self.assertEqual(self.config.read_bytes(), config_before)
        self.assertEqual(shortcut.read_text(), 'existing shortcut sentinel')
        self.assertEqual({p.name for p in (self.assets / 'installed').iterdir()}, {'zh-CN', 'ja'})
        self.assertEqual(json.loads((self.assets / 'locales/ja.json').read_text())['phrases']['API Keys'], '更新された API キー')
        self.assertIn('updated rule sentinel', (self.home / 'config/plugins/antigravity-ja-prompt/rules/AGENTS.md').read_text())
        overlay = self.home / '.local/bin/antigravity-ja-overlay.js'
        self.assertIn('更新された API キー'.encode('unicode_escape').decode(), overlay.read_text())
        self.run_command('node', '--check', str(overlay))
        self.assertIn(f'已是最新版本 {NEXT_VERSION}', self.run_command(str(self.cli), 'update').stdout)
        # Older remote versions must never downgrade a working install.
        self.publish('1.0.0')
        self.assertIn(f'已是最新版本 {NEXT_VERSION}', self.run_command(str(self.cli), 'update').stdout)

    def test_auto_resumes_new_launcher_with_original_language_and_arguments(self):
        self.install('ja')
        (self.home / 'apps/Antigravity.app').mkdir(parents=True)
        script = self.remote / 'bin/agy-zh'
        script.write_text(script.read_text().replace('SELF_DIR="', '''if [[ "${ARGS[0]:-start}" == start || "${ARGS[0]:-}" == --nogui ]]; then
  echo "NEW_LAUNCHER:$LANG_CODE:${ARGS[*]}"
  exit 0
fi
SELF_DIR="''', 1))
        self.publish()
        result = self.run_command(str(self.cli), '--lang', 'ja', 'start', '--nogui')
        self.assertIn('NEW_LAUNCHER:ja:start --nogui', result.stdout)
        self.assertTrue((self.assets / '.update-check').is_file())
        self.assertEqual(json.loads((self.assets / 'release.json').read_text())['version'], NEXT_VERSION)
        # The second daily launch doesn't touch the unavailable update source.
        (self.remote / 'release.json').unlink()
        self.assertEqual(self.auto().stdout, '')
        self.run_command(str(self.cli), 'update', code=1)  # manual bypasses daily throttle

    def test_v110_updater_upgrades_cleanly_to_linux_enabled_release(self):
        self.install('zh-CN')
        updater = self.assets / 'lib/update.py'
        old_updater = updater.read_text()
        self.assertIn("'lib/linux_launcher.py', ", old_updater)
        updater.write_text(old_updater.replace("'lib/linux_launcher.py', ", ''))
        (self.assets / 'lib/linux_launcher.py').unlink(missing_ok=True)
        local_manifest = self.assets / 'release.json'
        data = json.loads(local_manifest.read_text())
        data['version'] = '1.1.0'
        local_manifest.write_text(json.dumps(data))
        self.publish()
        result = self.run_command(str(self.cli), 'update')
        self.assertIn(f'已更新至 {NEXT_VERSION}', result.stdout)
        self.assertEqual(json.loads(local_manifest.read_text())['version'], NEXT_VERSION)
        self.assertIn("'lib/linux_launcher.py'", updater.read_text())

    def test_proxy_config_is_used_for_updates(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location('agy_update_proxy', ROOT / 'lib/update.py')
        update_mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(update_mod)
        with tempfile.TemporaryDirectory(prefix='agy update proxy ') as tmp:
            root = Path(tmp)
            (root / 'config.json').write_text('{"proxy": "http://127.0.0.1:7890"}', encoding='utf-8')
            self.assertEqual(update_mod.proxy_url(root), 'http://127.0.0.1:7890')
            (root / 'config.json').write_text('{}', encoding='utf-8')
            self.assertEqual(update_mod.proxy_url(root), '')
            (root / 'config.json').write_text('not json', encoding='utf-8')
            self.assertEqual(update_mod.proxy_url(root), '')

    def test_download_failure_and_hash_mismatch_keep_working_runtime(self):
        self.install('ja')
        config_before, cli_before = self.config.read_bytes(), self.cli.read_bytes()
        assets_before = {str(p.relative_to(self.assets)): p.read_bytes() for p in self.assets.rglob('*') if p.is_file()}
        self.publish()
        (self.remote / 'lib/overlay.js').write_text('corrupted release')
        failed = self.run_command(str(self.cli), 'update', code=1)
        self.assertIn('校验失败', failed.stderr)
        for name, body in assets_before.items():
            self.assertEqual((self.assets / name).read_bytes(), body, name)
        self.assertEqual(self.cli.read_bytes(), cli_before)
        self.assertEqual(self.config.read_bytes(), config_before)
        (self.assets / '.update-check').unlink()
        (self.remote / 'release.json').unlink()
        self.assertIn('继续使用本地版本', self.auto().stderr)
        self.assertEqual(self.auto().stderr, '')  # failed checks also throttle for a day
        (self.assets / '.update-check').unlink()
        disabled = dict(self.env, AGY_ZH_AUTO_UPDATE='0')
        self.assertEqual(self.auto(env=disabled).stderr, '')
        self.assertFalse((self.assets / '.update-check').exists())
        self.run_command(str(self.cli), '--lang', 'ja', 'status')


if __name__ == '__main__':
    unittest.main()
