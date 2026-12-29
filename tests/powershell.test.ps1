$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
foreach ($noBom in @('install.ps1','uninstall.ps1')) {
    $bytes = [IO.File]::ReadAllBytes((Join-Path $root $noBom))
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        throw "$noBom must not have a UTF-8 BOM"
    }
}
foreach ($file in @('install.ps1','uninstall.ps1','bin/agy-zh.ps1','lib/options.ps1','lib/locale.ps1','lib/zh-overlay.ps1','lib/doctor.ps1','lib/update.ps1','tests/update.test.ps1','tests/powershell.test.ps1')) {
    $tokens = $null; $errors = $null
    $null = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $root $file), [ref]$tokens, [ref]$errors)
    if ($errors.Count) { throw "$file : $($errors.Message -join '; ')" }
    $unsupported = @($tokens | Where-Object {
        $_.Kind.ToString() -in @('QuestionMark','QuestionQuestion','QuestionQuestionEquals','QuestionDot','QuestionLBracket','AndAnd','OrOr') -or
        ($_.Kind -eq 'Parameter' -and $_.Text -eq '-AsHashtable')
    })
    if ($unsupported.Count) { throw "$file uses syntax unavailable in PowerShell 5.1: $($unsupported.Text -join ', ')" }
    Write-Host "PASS syntax: $file"
}
$psLauncher = Get-Content -Raw -Encoding UTF8 (Join-Path $root 'bin/agy-zh.ps1')
if ($psLauncher -match 'return\s*,\s*\$pids') { throw 'Nested PID array regression in bin/agy-zh.ps1' }
if ($psLauncher -match '/IM\s+Antigravity\.exe') { throw 'Unscoped /IM taskkill regression in bin/agy-zh.ps1' }
if ($psLauncher -match 'wscript\.exe' -or $psLauncher -match '//B') { throw 'Legacy VBS/wscript shortcut regression in bin/agy-zh.ps1' }
if ($psLauncher -notmatch 'DnsSafeHost') { throw 'Missing IPv6 DnsSafeHost fix in bin/agy-zh.ps1' }
if ($psLauncher -notmatch 'CreateNoWindow') { throw 'Missing detached CreateNoWindow watcher launch in bin/agy-zh.ps1' }
if ($psLauncher -match '\.Split\(@\(') { throw 'PowerShell 5.1 String.Split(string[], StringSplitOptions) overload regression in bin/agy-zh.ps1' }
if ($psLauncher -match '&\s+\$drainState\b' -or $psLauncher -notmatch '\.\s+\$drainState\b') { throw 'Child-scope $drainState invocation regression in bin/agy-zh.ps1' }
if ($psLauncher -notmatch 'falling back to in-process watcher') { throw 'Missing in-process watcher fallback for policy-blocked child spawn in bin/agy-zh.ps1' }
if ($psLauncher -notmatch 'Start-AntigravityProcess') { throw 'Missing Start-AntigravityProcess redirection helper in bin/agy-zh.ps1' }
if ($psLauncher -notmatch 'Re-injected target after reload') { throw 'Missing same-URL reload re-injection logging in bin/agy-zh.ps1' }
if ($psLauncher -match '&\s+\$sweepTargets\b' -or $psLauncher -notmatch '\.\s+\$sweepTargets\b') { throw 'Child-scope $sweepTargets invocation regression in bin/agy-zh.ps1' }
if ($psLauncher.Contains('if ($injectedUrls.ContainsKey($tid) -and $injectedUrls[$tid] -eq $tUrl) { continue }')) {
    throw 'Stale same-URL sweep skip regression in bin/agy-zh.ps1'
}
if ($psLauncher -notmatch 'https://raw\.githubusercontent\.com/yuexps/Antigravity-Hans/main/resources/antigravity-hans-overlay\.js') {
    throw 'Missing updated resources/antigravity-hans-overlay.js URL in bin/agy-zh.ps1'
}
if ($psLauncher -match '/Antigravity-Hans/main/antigravity-hans-overlay\.js') {
    throw 'Stale root antigravity-hans-overlay.js URL remains in bin/agy-zh.ps1'
}
$localeLibText = Get-Content -Raw -Encoding UTF8 (Join-Path $root 'lib/locale.ps1')
if ($localeLibText -match '\?\.') { throw 'PS7 null-conditional regression in lib/locale.ps1' }
$zhOverlayLibText = Get-Content -Raw -Encoding UTF8 (Join-Path $root 'lib/zh-overlay.ps1')
if ($zhOverlayLibText -match '\$[A-Za-z0-9_:]+\?\.') { throw 'PS7 null-conditional regression in lib/zh-overlay.ps1' }
if ($zhOverlayLibText -notmatch 'user-message-actions') { throw 'Missing 2.43 user-message-actions anchor in lib/zh-overlay.ps1' }
. (Join-Path $root 'lib/options.ps1')
foreach ($lang in @('zh-CN','zh-TW','ja','ko','es','fr','de','ru','pt-BR')) {
    $result = Read-AgyOptions -Arguments @('--lang',$lang,'--dry-run') -Switches @('--dry-run')
    if ($result.Lang -cne $lang -or -not $result.dryrun) { throw "Argument parser failed: $lang" }
}
foreach ($bad in @(@('--lang'),@('--lang','en'),@('--unknown'))) {
    $failed = $false
    try { Read-AgyOptions -Arguments $bad | Out-Null } catch { $failed = $true }
    if (-not $failed) { throw "Invalid arguments accepted: $bad" }
}
if ((Read-AgyOptions -Arguments @()).Lang -cne 'zh-CN') { throw 'Default language changed' }
& {
    Set-StrictMode -Version 2.0
    if ((Read-AgyOptions -Arguments @('--doctor') -Runtime).Help -ne $false) { throw 'Doctor help must default to false' }
    if ((Read-AgyOptions -Arguments @('--doctor','--help') -Runtime).Help -ne $true) { throw 'Doctor help flag was ignored' }
}
Write-Host 'PASS language arguments, defaults, rejected invalid inputs'
$splitParts = @('PHASE|APP_LAUNCHED|58321' -split '\|', 2)
if ($splitParts.Count -ne 2 -or $splitParts[0] -ne 'PHASE' -or $splitParts[1] -ne 'APP_LAUNCHED|58321') {
    throw 'Launch state -split regression'
}
$dotCount = 0
$dotSb = { $dotCount++ }
. $dotSb
if ($dotCount -ne 1) { throw 'Dot-sourced state drain scope regression' }
# Build all nine overlays offline, including legacy Chinese anchor fallback.
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('agy-ps-test-' + [Guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory $tempRoot | Out-Null
    $AssetRoot = $root
    . (Join-Path $root 'lib/locale.ps1')
    . (Join-Path $root 'lib/zh-overlay.ps1')
    $BaseOverlayJs = Join-Path $tempRoot 'base.js'
    $OverlayVersion = 'agy-zh-v10'
    [IO.File]::WriteAllText($BaseOverlayJs, ('window.__antigravityZhPatchInstalled = true;' + (' ' * 1100)))
    foreach ($Lang in @('zh-CN','zh-TW','ja','ko','es','fr','de','ru','pt-BR')) {
        $OverlayJs = Join-Path $tempRoot ($Lang + '.js')
        Build-AgyOverlay
        & node --check $OverlayJs
        if ($LASTEXITCODE -ne 0) { throw "Invalid generated overlay: $Lang" }
        Write-Host "PASS PowerShell overlay build: $Lang"
    }
    $Lang = 'zh-CN'
    $BaseOverlayJs = Join-Path $tempRoot 'settings-base.js'
    $OverlayJs = Join-Path $tempRoot 'settings-zh-CN.js'
    $settingsBase = @'
window.__antigravityZhPatchInstalled = true;
window.__observedDocument = document;
(() => {
  const phrases = new Map([
    ["Upstream only", "preserved"],
  ]);
  window.testTranslate = value => phrases.get(value) || value;
})();
'@
    [IO.File]::WriteAllText($BaseOverlayJs, ($settingsBase + "`n//" + (' ' * 1100)))
    $settingsTest = @'
const fs = require('node:fs'), vm = require('node:vm'), assert = require('node:assert/strict');
const context = vm.createContext({window:{}, document:{}});
vm.runInContext(fs.readFileSync(process.argv[1], 'utf8'), context);
const phrases = JSON.parse(fs.readFileSync(process.argv[2], 'utf8')).phrases;
for (const key of ['Configure what the agent can do in local and remote conversations.',
  'This Computer', 'Remote', 'Turbo', 'Controls permissions for remote conversations.',
  'Advanced', 'Input Box', 'Send message', 'Choose which key sends a message in the chat composer.',
  'API Keys', 'Gemini API Key', 'Enter API key', 'Gemini Models',
  'Claude and GPT models', 'Weekly Limit Remaining', 'Five Hour Limit Remaining',
  'your Google AI Studio key', 'to use Gemini models at API pricing for chats on this computer.']) {
  assert.equal(context.window.testTranslate(key), phrases[key], key);
}
assert.equal(context.window.testTranslate('Upstream only'), 'preserved');
assert.equal(context.window.__antigravityI18nInstalled, undefined);
'@
    foreach ($iteration in 1..2) {
        Build-AgyOverlay
        & node -e $settingsTest $OverlayJs (Join-Path $root 'locales/zh-CN.json')
        if ($LASTEXITCODE -ne 0) { throw 'Settings additions lost on legacy-anchor fallback or cache reuse' }
    }
    Write-Host 'PASS PowerShell upstream settings additions, fallback and cache reuse'
    $BaseOverlayJs = Join-Path $tempRoot 'missing-base.js'
    $OverlayJs = Join-Path $tempRoot 'fallback-zh-CN.js'
    $OverlayUrl = 'http://127.0.0.1:1/missing-antigravity-hans-overlay.js'
    Build-AgyOverlay -Force $true
    if (-not (Test-Path $OverlayJs)) { throw 'Fallback zh-CN overlay was not created' }
    if (-not ([IO.File]::ReadAllText($OverlayJs, [Text.Encoding]::UTF8).Contains('__antigravityZhPatchInstalled'))) {
        throw 'Fallback zh-CN overlay missing patch marker'
    }
    & node --check $OverlayJs
    if ($LASTEXITCODE -ne 0) { throw 'Invalid fallback zh-CN overlay' }
    Write-Host 'PASS PowerShell zh-CN fallback when upstream download fails'
} finally { if (Test-Path $tempRoot) { Remove-Item -Recurse -Force $tempRoot } }
# Exercise real entry-point parsing without Windows COM or the Antigravity process.
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('agy-entry-test-' + [Guid]::NewGuid().ToString('N'))
$oldLocal = $env:LOCALAPPDATA; $oldProfile = $env:USERPROFILE; $oldSystemRoot = $env:SystemRoot; $oldConfig = $env:GEMINI_CONFIG_DIR
try {
    New-Item -ItemType Directory $tempRoot | Out-Null
    $env:LOCALAPPDATA = $tempRoot; $env:USERPROFILE = $tempRoot; $env:SystemRoot = $tempRoot; $env:GEMINI_CONFIG_DIR = Join-Path $tempRoot 'config'
    foreach ($lang in @('zh-CN','zh-TW','ja','ko','es','fr','de','ru','pt-BR')) {
        & (Join-Path $root 'install.ps1') --lang $lang --dry-run
        & (Join-Path $root 'uninstall.ps1') --lang $lang --dry-run
    }
    & (Join-Path $root 'bin/agy-zh.ps1') --help
    & (Join-Path $root 'bin/agy-zh.ps1') prompt on --lang ja
    & (Join-Path $root 'bin/agy-zh.ps1') --lang ko prompt on
    $data = Get-Content -Raw -Encoding UTF8 (Join-Path $env:GEMINI_CONFIG_DIR 'config.json') | ConvertFrom-Json
    if ($data.plugins.'antigravity-ja-prompt'.enabled -ne $false -or $data.plugins.'antigravity-ko-prompt'.enabled -ne $true) {
        throw 'Language prompt mutual exclusion failed'
    }
    Write-Host 'PASS nine-language installer/uninstaller dry-runs and runtime prompt selection'
} finally {
    $env:LOCALAPPDATA = $oldLocal; $env:USERPROFILE = $oldProfile; $env:SystemRoot = $oldSystemRoot; $env:GEMINI_CONFIG_DIR = $oldConfig
    if (Test-Path $tempRoot) { Remove-Item -Recurse -Force $tempRoot }
}

# Run the installed-layout doctor against a private loopback endpoint and temp files.
$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('agy-doctor-test-' + [Guid]::NewGuid().ToString('N'))
$envNames = @('USERPROFILE','AGY_ZH_DOCTOR_EXE','AGY_ZH_DOCTOR_SHORTCUT_DIR','AGY_ZH_DOCTOR_PORT','GEMINI_CONFIG_DIR',
              'GEMINI_API_KEY','GITHUB_TOKEN','HTTP_COOKIE','AGY_ZH_OVERLAY_URL')
$originalEnv = @{}
foreach ($name in $envNames) { $originalEnv[$name] = [Environment]::GetEnvironmentVariable($name) }
$listener = $null
$server = $null
try {
    $bin = Join-Path $tempRoot 'bin'
    $asset = Join-Path $bin 'agy-i18n'
    $shortcuts = Join-Path $tempRoot 'shortcuts'
    $client = Join-Path $tempRoot 'client'
    $configRoot = Join-Path $tempRoot 'config'
    $plugin = Join-Path $configRoot 'plugins/antigravity-zh-prompt'
    foreach ($dir in @($asset, $shortcuts, (Join-Path $client 'resources/app'), (Join-Path $plugin 'assets'))) {
        New-Item -ItemType Directory -Force $dir | Out-Null
    }
    Copy-Item (Join-Path $root 'lib') $asset -Recurse
    Copy-Item (Join-Path $root 'locales') $asset -Recurse
    $launcher = Join-Path $bin 'agy-zh.ps1'
    Copy-Item (Join-Path $root 'bin/agy-zh.ps1') $launcher
    $sourcePlugin = Join-Path $root 'plugins/antigravity-zh-prompt'
    Copy-Item (Join-Path $sourcePlugin 'plugin.json') $plugin
    Copy-Item (Join-Path $sourcePlugin 'rules') $plugin -Recurse
    Copy-Item (Join-Path $sourcePlugin 'assets/logo.svg') (Join-Path $plugin 'assets')
    $env:AGY_ZH_DOCTOR_EXE = Join-Path $client 'Antigravity.exe'
    $env:USERPROFILE = $tempRoot
    $env:AGY_ZH_DOCTOR_SHORTCUT_DIR = $shortcuts
    $env:GEMINI_CONFIG_DIR = $configRoot
    $secret = 'AGY_DOCTOR_PRIVATE_SENTINEL'
    $env:GEMINI_API_KEY = $secret; $env:GITHUB_TOKEN = $secret; $env:HTTP_COOKIE = $secret; $env:AGY_ZH_OVERLAY_URL = $secret
    $configFile = Join-Path $configRoot 'config.json'
    $config = '{"apiKey":"' + $secret + '","cookie":"' + $secret + '","plugins":{"antigravity-zh-prompt":{"enabled":true}}}'
    [IO.File]::WriteAllText($configFile, $config)
    [IO.File]::WriteAllText($env:AGY_ZH_DOCTOR_EXE, 'must never be executed')
    [IO.File]::WriteAllText((Join-Path $client 'resources/app/package.json'), '{"version":"2.36.0"}')
    $index = Get-Content -Raw -Encoding UTF8 (Join-Path $asset 'locales/index.json') | ConvertFrom-Json
    $icon = $index.'zh-CN'.appName + '.lnk'
    $wrapperPath = Join-Path $shortcuts $icon
    $wrapperTarget = Join-Path $client 'powershell.exe'
    [IO.File]::WriteAllText($wrapperTarget, 'must never be executed')
    $onWindows = [Environment]::OSVersion.Platform -eq [PlatformID]::Win32NT
    if ($onWindows) {
        $shell = New-Object -ComObject WScript.Shell
        $shortcut = $shell.CreateShortcut((Join-Path $shortcuts 'Antigravity.lnk'))
        $shortcut.TargetPath = $env:AGY_ZH_DOCTOR_EXE
        $shortcut.Save()
        $shortcut = $shell.CreateShortcut($wrapperPath)
        $shortcut.TargetPath = $wrapperTarget
        $shortcut.Save()
    } else {
        [IO.File]::WriteAllText($wrapperPath, 'invalid shortcut')
    }
    $base = Join-Path $bin 'antigravity-hans-overlay.base.js'
    [IO.File]::WriteAllText($base, ('window.__antigravityZhPatchInstalled = true;' + (' ' * 1100) + '// original'))
    & $launcher build-overlay
    if ($LASTEXITCODE -ne 0) { throw 'Doctor fixture overlay build failed.' }
    $overlay = Join-Path $bin 'antigravity-hans-overlay.js'
    $hash = (Get-FileHash $overlay).Hash

    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 0)
    $listener.Start()
    $port = $listener.LocalEndpoint.Port
    $env:AGY_ZH_DOCTOR_PORT = "$port"
    $server = [PowerShell]::Create()
    $null = $server.AddScript({
        param($listener, $port, $secret)
        # First connection checks TCP reachability, second carries the HTTP request.
        $listener.AcceptTcpClient().Dispose()
        $socket = $listener.AcceptTcpClient()
        try {
            $socket.ReceiveTimeout = 3000
            $stream = $socket.GetStream()
            $reader = [IO.StreamReader]::new($stream)
            while ($reader.ReadLine()) {}
            $payload = '{"Protocol-Version":"1.3","Browser":"' + $secret + '","webSocketDebuggerUrl":"ws://127.0.0.1:' + $port + '/devtools/browser/' + $secret + '"}'
            $response = "HTTP/1.1 200 OK`r`nContent-Length: $($payload.Length)`r`nConnection: close`r`n`r`n$payload"
            $bytes = [Text.Encoding]::ASCII.GetBytes($response)
            $stream.Write($bytes, 0, $bytes.Length)
        } finally { $socket.Dispose() }
    }).AddArgument($listener).AddArgument($port).AddArgument($secret)
    $work = $server.BeginInvoke()
    $healthy = (& $launcher --lang zh-CN --doctor *>&1 | Out-String)
    $status = $LASTEXITCODE
    $expectedStatus = if ($onWindows) { 0 } else { 1 }
    if ($status -ne $expectedStatus -or $healthy -notmatch '2\.36\.0' -or $healthy -notmatch '可达' -or
        $healthy -notmatch '上游缓存一致' -or $healthy -notmatch '已安装且启用' -or $healthy.Contains($secret) -or
        $healthy.Contains($tempRoot) -or $healthy -notmatch '%USERPROFILE%[\\/]client[\\/]Antigravity\.exe' -or
        $healthy -notmatch '%USERPROFILE%[\\/]logs[\\/]agy-zh\.log') {
        throw "Healthy doctor check failed ($status): $healthy"
    }
    if ($onWindows -and ($healthy -notmatch '\[正常\] 独立语言图标 — %USERPROFILE%' -or
        $healthy -notmatch '原版快捷方式 — %USERPROFILE%')) { throw 'Valid shortcut paths were not redacted.' }
    $null = $server.EndInvoke($work)
    $listener.Stop()
    if ((Get-FileHash $overlay).Hash -ne $hash -or [IO.File]::ReadAllText($configFile) -cne $config) {
        throw 'Doctor modified a cache or configuration file.'
    }

    [IO.File]::WriteAllText($overlay, [IO.File]::ReadAllText($overlay).Replace('// original', '// damaged'))
    Remove-Item $env:AGY_ZH_DOCTOR_EXE, $wrapperTarget, (Join-Path $plugin 'rules/AGENTS.md')
    $missing = (& $launcher --doctor *>&1 | Out-String)
    if ($LASTEXITCODE -ne 1 -or $missing -notmatch '未找到 Antigravity\.exe' -or $missing -notmatch '未找到语言快捷方式' -or
        $missing -notmatch '无监听' -or $missing -notmatch '文件不完整' -or $missing -notmatch 'build-overlay --force' -or
        $missing.Contains($secret) -or $missing.Contains($tempRoot) -or
        $missing -notmatch 'Join-Path \$env:USERPROFILE' -or (Test-Path (Join-Path $tempRoot 'logs'))) {
        throw "Missing doctor check failed: $missing"
    }
    [IO.File]::WriteAllText((Join-Path $asset 'locales/index.json'), $secret)
    $invalid = (& $launcher --doctor *>&1 | Out-String)
    if ($LASTEXITCODE -ne 1 -or $invalid -notmatch '语言包、索引或覆盖层模板缺失或无效' -or $invalid.Contains($secret)) {
        throw "Malformed locale diagnostic failed: $invalid"
    }
    Write-Host 'PASS PowerShell doctor healthy, missing, stale cache, and redacted output'
} finally {
    if ($listener) { $listener.Stop() }
    if ($server) { $server.Dispose() }
    foreach ($name in $envNames) { [Environment]::SetEnvironmentVariable($name, $originalEnv[$name]) }
    if (Test-Path $tempRoot) { Remove-Item -Recurse -Force $tempRoot }
}

& (Join-Path $PSScriptRoot 'update.test.ps1')
