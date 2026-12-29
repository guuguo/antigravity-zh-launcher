#!/usr/bin/env bash
set -euo pipefail
REPO_RAW_BASE="${AGY_ZH_REPO_RAW:-https://raw.githubusercontent.com/guuguo/antigravity-zh-launcher/main}"
LANG_CODE="zh-CN"
PROXY=""
UPDATE_ENGINE=false
CREATE_SHORTCUT=true
DRY_RUN=false
SELF_UPDATE="${AGY_ZH_SELF_UPDATE:-0}"
usage() {
  cat <<'EOF'
Antigravity 多语言独立启动器（默认：zh-CN / Antigravity 中文）
用法: bash install.sh [--lang <code>] [--proxy <url>] [--update-engine] [--no-shortcut] [--dry-run]
语言: zh-CN zh-TW ja ko es fr de ru pt-BR
--proxy <url>    设置启动代理（支持 http/https/socks5，如 http://127.0.0.1:7890）
--update-engine  刷新简体中文上游词库；其他语言随安装包更新
--no-shortcut    仅安装命令行与 Prompt 插件
--dry-run        显示安装计划，不写入用户目录或运行应用
EOF
}
while [[ $# -gt 0 ]]; do
  case "$1" in
    --lang) [[ $# -ge 2 ]] || { echo '[错误] --lang 缺少语言代码' >&2; exit 1; }; LANG_CODE="$2"; shift 2 ;;
    --lang=*) LANG_CODE="${1#*=}"; shift ;;
    --proxy) [[ $# -ge 2 && -n "$2" ]] || { echo '[错误] --proxy 缺少代理地址' >&2; exit 1; }; PROXY="$2"; shift 2 ;;
    --proxy=*) PROXY="${1#*=}"; shift ;;
    --update-engine) UPDATE_ENGINE=true; shift ;;
    --no-shortcut) CREATE_SHORTCUT=false; shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "[错误] 未知参数: $1" >&2; usage >&2; exit 1 ;;
  esac
done
case "$LANG_CODE" in zh-CN|zh-TW|ja|ko|es|fr|de|ru|pt-BR) ;; *) echo "[错误] 不支持的语言: $LANG_CODE" >&2; usage >&2; exit 1 ;; esac
if [[ -n "$PROXY" ]]; then
  if ! python3 - "$PROXY" <<'PY'
import sys
import urllib.parse
try:
    u = urllib.parse.urlparse(sys.argv[1])
except Exception:
    sys.exit(1)
if (u.scheme not in ('http', 'https', 'socks5') or not u.hostname or u.port is None
        or u.username is not None or u.password is not None
        or u.path not in ('', '/') or u.query or u.fragment):
    sys.exit(1)
PY
  then
    echo "[错误] 代理地址无效: $PROXY（示例: http://127.0.0.1:7890）" >&2
    exit 1
  fi
fi
for cmd in python3 curl; do
  command -v "$cmd" >/dev/null || { echo "[错误] 缺少工具: $cmd" >&2; exit 1; }
done
TMP_DIR=""
STAGE=""
CLI_STAGE=""
cleanup() {
  if [[ -n "$CLI_STAGE" ]]; then rm -f "$CLI_STAGE"; fi
  if [[ -n "$STAGE" ]]; then rm -rf "$STAGE"; fi
  if [[ -n "$TMP_DIR" ]]; then rm -rf "$TMP_DIR"; fi
}
trap cleanup EXIT
trap 'echo "[错误] 安装失败（行 $LINENO）。请检查上方错误后重试。" >&2' ERR
SCRIPT_DIR=""
if [[ -n "${BASH_SOURCE[0]:-}" && -f "${BASH_SOURCE[0]}" ]]; then
  SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi
if [[ -f "$SCRIPT_DIR/locales/index.json" ]]; then
  SOURCE_ROOT="$SCRIPT_DIR"
else
  TMP_DIR="$(mktemp -d)"
  SOURCE_ROOT="$TMP_DIR"
  fetch() {
    mkdir -p "$(dirname "$SOURCE_ROOT/$1")"
    curl -fsSL --retry 2 --connect-timeout 15 "$REPO_RAW_BASE/$1" -o "$SOURCE_ROOT/$1"
  }
  fetch locales/index.json
  for code in zh-CN zh-TW ja ko es fr de ru pt-BR; do fetch "locales/$code.json"; done
  for file in bin/agy-zh lib/locale.py lib/overlay.js lib/zh-overlay.py lib/doctor.py lib/update.py lib/linux_launcher.py release.json; do fetch "$file"; done
fi
META="$(python3 "$SOURCE_ROOT/lib/locale.py" metadata "$LANG_CODE")"
IFS=$'\t' read -r APP_NAME COMMAND_NAME PLUGIN_NAME BUNDLE_ID <<< "$META"
LOCAL_BIN="$HOME/.local/bin"
ASSETS="$LOCAL_BIN/agy-i18n"
CONFIG_DIR="${GEMINI_CONFIG_DIR:-$HOME/.gemini/config}"
PLUGIN_DEST="$CONFIG_DIR/plugins/$PLUGIN_NAME"
if [[ "$DRY_RUN" == true ]]; then
  echo "[dry-run] $LANG_CODE → $APP_NAME; CLI: $LOCAL_BIN/$COMMAND_NAME; plugin: $PLUGIN_DEST; shortcut: $CREATE_SHORTCUT; proxy: ${PROXY:-未配置}"
  exit 0
fi
case "$(uname -s)" in
  Darwin|Linux) ;;
  *) echo '[错误] 仅支持 macOS / Linux；Windows 请使用 install.ps1。' >&2; exit 1 ;;
esac
if [[ -n "$TMP_DIR" ]]; then
  fetch "plugins/$PLUGIN_NAME/plugin.json"
  fetch "plugins/$PLUGIN_NAME/rules/AGENTS.md"
  fetch plugins/antigravity-zh-prompt/assets/logo.svg
fi
# Build first in a temporary data directory, before replacing a working install.
STAGE="$(mktemp -d)"
# Keep the legacy cache and custom URL behavior for zh-CN.
DATA_DIR="${AGY_ZH_DATA_DIR:-$LOCAL_BIN}"
if [[ -f "$DATA_DIR/antigravity-hans-overlay.base.js" && "$UPDATE_ENGINE" == false ]]; then
  cp "$DATA_DIR/antigravity-hans-overlay.base.js" "$STAGE/antigravity-hans-overlay.base.js"
fi
BUILD_ARGS=(--lang "$LANG_CODE" build-overlay)
if [[ "$UPDATE_ENGINE" == true ]]; then BUILD_ARGS+=(--force); fi
if ! AGY_ZH_DATA_DIR="$STAGE" bash "$SOURCE_ROOT/bin/agy-zh" "${BUILD_ARGS[@]}"; then
  rm -rf "$STAGE"
  exit 1
fi
mkdir -p "$ASSETS/lib" "$ASSETS/locales" "$ASSETS/installed" "$DATA_DIR" "$PLUGIN_DEST/assets" "$PLUGIN_DEST/rules"
cp "$SOURCE_ROOT"/lib/{locale.py,overlay.js,zh-overlay.py,doctor.py,update.py} "$ASSETS/lib/"
# Existing v1.1.0 updaters do not download lib/linux_launcher.py before invoking the new install.sh.
if [[ -f "$SOURCE_ROOT/lib/linux_launcher.py" ]]; then
  cp "$SOURCE_ROOT/lib/linux_launcher.py" "$ASSETS/lib/"
elif [[ "$(uname -s)" == Linux ]]; then
  echo '[错误] 缺少 Linux 启动组件: lib/linux_launcher.py' >&2
  exit 1
fi
cp "$SOURCE_ROOT"/locales/*.json "$ASSETS/locales/"
# Replace the launcher inode so a running Bash update cannot read the new tail.
CLI_STAGE="$(mktemp "$LOCAL_BIN/.agy-zh.XXXXXX")"
cp "$SOURCE_ROOT/bin/agy-zh" "$CLI_STAGE"
chmod 755 "$CLI_STAGE"
mv -f "$CLI_STAGE" "$LOCAL_BIN/agy-zh"
CLI_STAGE=""
if [[ "$COMMAND_NAME" != agy-zh ]]; then
  cat > "$LOCAL_BIN/$COMMAND_NAME" <<EOF
#!/usr/bin/env bash
exec "\$(cd -P "\$(dirname "\${BASH_SOURCE[0]}")" && pwd)/agy-zh" --lang '$LANG_CODE' "\$@"
EOF
  chmod 755 "$LOCAL_BIN/$COMMAND_NAME"
fi
cp "$STAGE"/*.js "$DATA_DIR/"
rm -rf "$STAGE"
cp "$SOURCE_ROOT/plugins/$PLUGIN_NAME/plugin.json" "$PLUGIN_DEST/"
cp "$SOURCE_ROOT/plugins/$PLUGIN_NAME/rules/AGENTS.md" "$PLUGIN_DEST/rules/"
cp "$SOURCE_ROOT/plugins/antigravity-zh-prompt/assets/logo.svg" "$PLUGIN_DEST/assets/"
if [[ "$SELF_UPDATE" != 1 ]]; then
  "$LOCAL_BIN/agy-zh" --lang "$LANG_CODE" prompt off >/dev/null
  cp "$SOURCE_ROOT/release.json" "$ASSETS/release.json"
  if [[ -n "$PROXY" ]]; then
    "$LOCAL_BIN/agy-zh" --lang "$LANG_CODE" proxy "$PROXY" >/dev/null
  fi
fi
touch "$ASSETS/installed/$LANG_CODE"
if [[ "$LANG_CODE" == zh-CN ]]; then rm -f "$LOCAL_BIN/antigravity-hans"; fi
if [[ "$CREATE_SHORTCUT" == true && "$SELF_UPDATE" != 1 ]]; then "$LOCAL_BIN/agy-zh" --lang "$LANG_CODE" shortcut; fi
echo "[成功] $APP_NAME ($LANG_CODE) 已安装。启动: $COMMAND_NAME start；状态: $COMMAND_NAME status"
if [[ "$SELF_UPDATE" != 1 ]]; then echo '[信息] Prompt 插件默认关闭。原版 Antigravity 应用文件保持不变。'; fi
if [[ ":$PATH:" != *":$LOCAL_BIN:"* ]]; then echo "[提示] 请将 $LOCAL_BIN 加入 PATH，或使用命令的完整路径。"; fi
