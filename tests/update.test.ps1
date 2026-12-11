$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent $PSScriptRoot
. (Join-Path $repo 'lib/update.ps1')
$temp = Join-Path ([IO.Path]::GetTempPath()) ('agy-update-test-' + [Guid]::NewGuid().ToString('N'))
$oldRaw = $env:AGY_ZH_REPO_RAW
$oldAuto = $env:AGY_ZH_AUTO_UPDATE
$oldSelf = $env:AGY_ZH_SELF_UPDATE
$oldTestRoot = $env:AGY_TEST_UPDATE_ROOT
$oldFail = $env:AGY_TEST_INSTALL_FAIL
try {
    $remote = Join-Path $temp 'remote'
    $root = Join-Path $temp 'installed'
    New-Item -ItemType Directory -Force $remote, (Join-Path $root 'installed'), (Join-Path $root 'locales') | Out-Null
    foreach ($name in @('bin', 'lib', 'locales', 'plugins')) { Copy-Item -Recurse (Join-Path $repo $name) (Join-Path $remote $name) }
    Copy-Item (Join-Path $repo 'locales/index.json') (Join-Path $root 'locales/index.json')
    foreach ($code in @('ja', 'ko')) { [IO.File]::WriteAllText((Join-Path $root "installed/$code"), '') }
    [IO.File]::WriteAllText((Join-Path $root 'release.json'), '{"version":"1.0.0"}')
    [IO.File]::WriteAllText((Join-Path $root 'config.json'), '{"sentinel":42,"enabled":true}')
    # Test the update download/orchestration without invoking Windows COM or processes.
    $installer = @'
if ($env:AGY_ZH_SELF_UPDATE -ne '1' -or $args[2] -ne '--no-shortcut') { throw 'Update must preserve user configuration and shortcuts' }
if ($args[0] -ne '--lang') { throw 'Missing language argument' }
if ($env:AGY_TEST_INSTALL_FAIL -eq $args[1]) { throw 'simulated installer failure' }
[IO.File]::AppendAllText((Join-Path $env:AGY_TEST_UPDATE_ROOT 'installed-calls'), ($args[1] + "`n"))
'@
    [IO.File]::WriteAllText((Join-Path $remote 'install.ps1'), $installer)
    $release = Get-Content -Raw -Encoding UTF8 (Join-Path $repo 'release.json') | ConvertFrom-Json
    $release.version = '2.0.0'
    $release.files.'install.ps1' = (Get-FileHash -Algorithm SHA256 (Join-Path $remote 'install.ps1')).Hash.ToLowerInvariant()
    function Write-TestRelease {
        [IO.File]::WriteAllText((Join-Path $remote 'release.json'), ($release | ConvertTo-Json -Depth 5), [Text.UTF8Encoding]::new($false))
    }
    Write-TestRelease
    $env:AGY_ZH_REPO_RAW = 'https://update.test'
    $env:AGY_ZH_AUTO_UPDATE = ''
    $env:AGY_ZH_SELF_UPDATE = 'previous'
    $env:AGY_TEST_UPDATE_ROOT = $root
    $env:AGY_TEST_INSTALL_FAIL = ''
    $script:requests = [Collections.Generic.List[string]]::new()
    $script:offline = $false
    function Invoke-WebRequest {
        param([switch]$UseBasicParsing, [string]$Uri, [string]$OutFile, [int]$TimeoutSec)
        $script:requests.Add($Uri)
        if ($script:offline) { throw 'offline sentinel' }
        $source = Join-Path $remote $Uri.Substring('https://update.test/'.Length)
        if ($OutFile) { Copy-Item $source $OutFile } else {
            return [pscustomobject]@{ Content = [IO.File]::ReadAllText($source) }
        }
    }
    $changed = Invoke-AgyUpdate -Root $root -Language 'zh-CN'
    if ($changed -ne $true) { throw 'Update was not applied' }
    if ((Get-Content -Raw (Join-Path $root 'installed-calls')) -cne "ja`nko`n") { throw 'Must update only installed languages' }
    if ((Get-Content -Raw (Join-Path $root 'config.json')) -cne '{"sentinel":42,"enabled":true}') { throw 'User configuration changed' }
    if ($env:AGY_ZH_SELF_UPDATE -cne 'previous') { throw 'Internal environment was not restored' }
    if ((Get-Content -Raw (Join-Path $root 'release.json') | ConvertFrom-Json).version -ne '2.0.0') { throw 'Release version not committed' }
    $script:requests.Clear()
    if (Invoke-AgyUpdate -Root $root -Language 'ja' -Automatic) { throw 'Daily check repeated' }
    if ($script:requests.Count) { throw 'Daily throttle made a network request' }
    if (Invoke-AgyUpdate -Root $root -Language 'ja') { throw 'Current release reinstalled' }
    if ($script:requests.Count -ne 1) { throw 'Current version downloaded update files' }
    $release.version = '0.9.0'
    Write-TestRelease
    if (Invoke-AgyUpdate -Root $root -Language 'ja') { throw 'Downgrade was accepted' }
    $release.version = '3.0.0'
    Write-TestRelease
    $overlay = Join-Path $remote 'lib/overlay.js'
    $overlayBytes = [IO.File]::ReadAllBytes($overlay)
    [IO.File]::WriteAllText($overlay, 'corrupt release')
    $failed = $false
    try { Invoke-AgyUpdate -Root $root -Language 'ja' | Out-Null } catch { $failed = $true }
    if (-not $failed) { throw 'Corrupt release accepted' }
    if ((Get-Content -Raw (Join-Path $root 'release.json') | ConvertFrom-Json).version -ne '2.0.0') { throw 'Failed release committed' }
    if ((Get-Content -Raw (Join-Path $root 'installed-calls')) -cne "ja`nko`n") { throw 'Installer ran before download verification completed' }
    [IO.File]::WriteAllBytes($overlay, $overlayBytes)
    $env:AGY_TEST_INSTALL_FAIL = 'ko'
    $failed = $false
    try { Invoke-AgyUpdate -Root $root -Language 'ja' | Out-Null } catch { $failed = $true }
    if (-not $failed -or $env:AGY_ZH_SELF_UPDATE -cne 'previous') { throw 'Installer failure must propagate and restore environment' }
    if ((Get-Content -Raw (Join-Path $root 'release.json') | ConvertFrom-Json).version -ne '2.0.0') { throw 'Partial language update committed' }
    $script:offline = $true
    $script:requests.Clear()
    [IO.File]::SetLastWriteTimeUtc((Join-Path $root '.update-check'), [DateTime]::UtcNow.AddDays(-2))
    if (Invoke-AgyUpdate -Root $root -Language 'ja' -Automatic) { throw 'Offline update should keep local runtime' }
    if ($script:requests.Count -ne 1) { throw 'Offline check did not attempt the update manifest' }
    $script:requests.Clear()
    Invoke-AgyUpdate -Root $root -Language 'ja' -Automatic | Out-Null
    if ($script:requests.Count) { throw 'Failed checks did not throttle' }
    $env:AGY_ZH_AUTO_UPDATE = '0'
    [IO.File]::SetLastWriteTimeUtc((Join-Path $root '.update-check'), [DateTime]::UtcNow.AddDays(-2))
    Invoke-AgyUpdate -Root $root -Language 'ja' -Automatic | Out-Null
    if ($script:requests.Count) { throw 'Disabled auto-update made a request' }
    # Exercise the real launcher's update dispatch and resume without launching a desktop app.
    $launchBin = Join-Path $temp 'launch/bin'
    $launchAssets = Join-Path $launchBin 'agy-i18n'
    New-Item -ItemType Directory -Force $launchAssets | Out-Null
    foreach ($name in @('lib', 'locales')) { Copy-Item -Recurse (Join-Path $repo $name) (Join-Path $launchAssets $name) }
    $launchScript = Join-Path $launchBin 'agy-zh.ps1'
    Copy-Item (Join-Path $repo 'bin/agy-zh.ps1') $launchScript
    $fakeUpdater = @'
function Invoke-AgyUpdate {
    param([string]$Root, [string]$Language, [switch]$Automatic)
    if (-not $Automatic) { throw 'Expected automatic update' }
    $launcher = Join-Path (Split-Path -Parent $Root) 'agy-zh.ps1'
    [IO.File]::WriteAllText($launcher, 'Write-Output ("NEW_LAUNCHER:" + ($args -join "|"))')
    return $true
}
'@
    [IO.File]::WriteAllText((Join-Path $launchAssets 'lib/update.ps1'), $fakeUpdater)
    $oldProfile = $env:USERPROFILE; $oldConfig = $env:GEMINI_CONFIG_DIR
    try {
        $env:USERPROFILE = $temp; $env:GEMINI_CONFIG_DIR = Join-Path $temp 'config'
        $engine = (Get-Process -Id $PID).Path
        $launchOutput = & $engine -NoLogo -NoProfile -File $launchScript --lang ja start --gui
        if ($LASTEXITCODE -ne 0 -or $launchOutput -notcontains 'NEW_LAUNCHER:--lang|ja|start|--gui') {
            throw "New launcher did not resume original language and arguments: $launchOutput"
        }
    } finally { $env:USERPROFILE = $oldProfile; $env:GEMINI_CONFIG_DIR = $oldConfig }
    Write-Host 'PASS PowerShell updater: verified downloads, installed languages, version checks, daily throttle, offline, failure and environment restoration'
} finally {
    $env:AGY_ZH_REPO_RAW = $oldRaw; $env:AGY_ZH_AUTO_UPDATE = $oldAuto; $env:AGY_ZH_SELF_UPDATE = $oldSelf
    $env:AGY_TEST_UPDATE_ROOT = $oldTestRoot; $env:AGY_TEST_INSTALL_FAIL = $oldFail
    if (Test-Path $temp) { Remove-Item -LiteralPath $temp -Recurse -Force }
}
