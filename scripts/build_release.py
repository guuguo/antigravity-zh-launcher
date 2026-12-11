#!/usr/bin/env python3
"""Build/check the downloadable runtime manifest. Bump --version for each release."""
import argparse
from hashlib import sha256
import json
from pathlib import Path
import re

ROOT = Path(__file__).resolve().parents[1]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--version')
parser.add_argument('--check', action='store_true')
args = parser.parse_args()
manifest = ROOT / 'release.json'
previous = json.loads(manifest.read_text()) if manifest.exists() else {}
version = args.version or previous.get('version')
if not version or not re.fullmatch(r'\d+\.\d+\.\d+', version):
    parser.error('请指定 --version x.y.z')
files = [ROOT / name for name in ('install.sh', 'install.ps1', 'bin/agy-zh', 'bin/agy-zh.ps1')]
files += [p for folder in ('lib', 'locales', 'plugins') for p in (ROOT / folder).rglob('*')
          if p.is_file() and p.suffix in ('.py', '.ps1', '.js', '.json', '.md', '.svg')]
data = {'version': version, 'files': {p.relative_to(ROOT).as_posix(): sha256(p.read_bytes()).hexdigest()
                                     for p in sorted(files)}}
if args.check:
    if previous != data:
        raise SystemExit('发布清单与源文件不一致，请运行 python3 scripts/build_release.py --version <新版本>')
    print('发布清单校验通过：' + version)
else:
    manifest.write_text(json.dumps(data, ensure_ascii=False, indent=2) + '\n')
    print('已生成发布清单：' + version)
