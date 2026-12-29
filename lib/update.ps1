# Installed launcher updates; Windows PowerShell 5.1 compatible.
function Invoke-AgyUpdate {
    param([string]$Root, [string]$Language, [switch]$Automatic)
    $stage = $null
    try {
        if (-not (Test-Path (Join-Path $Root 'installed') -PathType Container)) {
            if ($Automatic) { return $false }
            throw '请使用已安装的 agy-zh update；源码目录请使用 Git 更新'
        }
        if ($Automatic -and $env:AGY_ZH_AUTO_UPDATE -eq '0') { return $false }
        $stamp = Join-Path $Root '.update-check'
        if ($Automatic -and (Test-Path $stamp) -and (([DateTime]::UtcNow - (Get-Item -LiteralPath $stamp -Force).LastWriteTimeUtc).TotalSeconds -lt 86400)) {
            return $false
        }
        [IO.File]::WriteAllText($stamp, '')
        $base = if ($env:AGY_ZH_REPO_RAW) { $env:AGY_ZH_REPO_RAW.TrimEnd('/') } else { 'https://raw.githubusercontent.com/guuguo/antigravity-zh-launcher/main' }
        $proxy = ''
        $proxyConfig = Join-Path $Root 'config.json'
        if (Test-Path -LiteralPath $proxyConfig -PathType Leaf) {
            try {
                $proxyData = Get-Content -Raw -Encoding UTF8 -LiteralPath $proxyConfig | ConvertFrom-Json
                if ($null -ne $proxyData.proxy -and $proxyData.proxy -is [string]) { $proxy = $proxyData.proxy }
            } catch {}
        }
        $timeout = if ($Automatic) { 3 } else { 15 }
        $releaseRequest = @{ UseBasicParsing = $true; Uri = "$base/release.json"; TimeoutSec = $timeout }
        if ($proxy) { $releaseRequest['Proxy'] = $proxy }
        $releaseText = (Invoke-WebRequest @releaseRequest).Content
        $release = $releaseText | ConvertFrom-Json
        if ($release.version -notmatch '^\d+\.\d+\.\d+$') { throw '无效的发布版本号' }
        $localPath = Join-Path $Root 'release.json'
        $localVersion = if (Test-Path $localPath) { (Get-Content -Raw -Encoding UTF8 $localPath | ConvertFrom-Json).version } else { '0.0.0' }
        if ($localVersion -notmatch '^\d+\.\d+\.\d+$') { throw '无效的本地版本号' }
        if ([version]$release.version -le [version]$localVersion) {
            if (-not $Automatic) { Write-Host "[信息] 已是最新版本 $localVersion" }
            return $false
        }
        $index = Get-Content -Raw -Encoding UTF8 (Join-Path $Root 'locales/index.json') | ConvertFrom-Json
        $languages = @($index.PSObject.Properties.Name | Where-Object { Test-Path (Join-Path $Root "installed/$_") -PathType Leaf })
        if (-not $languages.Count) { $languages = @($Language) }
        $required = @('install.ps1', 'bin/agy-zh.ps1', 'lib/options.ps1', 'lib/update.ps1', 'lib/locale.ps1',
                      'lib/zh-overlay.ps1', 'lib/doctor.ps1', 'lib/overlay.js', 'locales/index.json')
        foreach ($code in $index.PSObject.Properties.Name) { $required += "locales/$code.json" }
        foreach ($code in $languages) {
            $plugin = $index.$code.pluginName
            $required += "plugins/$plugin/plugin.json", "plugins/$plugin/rules/AGENTS.md"
        }
        $required += 'plugins/antigravity-zh-prompt/assets/logo.svg'
        foreach ($name in $required) {
            if ($release.files.$name -notmatch '^[a-f0-9]{64}$') { throw "发布文件摘要缺失或无效：$name" }
        }
        Write-Host "[信息] 正在更新启动器和词库至 $($release.version)"
        $stage = Join-Path ([IO.Path]::GetTempPath()) ('agy-update-' + [Guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory $stage | Out-Null
        # Download and verify everything before running the existing installer.
        foreach ($name in $required) {
            $target = Join-Path $stage $name
            New-Item -ItemType Directory -Force (Split-Path -Parent $target) | Out-Null
            $downloadArgs = @{ UseBasicParsing = $true; Uri = "$base/$name"; OutFile = $target; TimeoutSec = 20 }
            if ($proxy) { $downloadArgs['Proxy'] = $proxy }
            Invoke-WebRequest @downloadArgs
            if ((Get-FileHash -Algorithm SHA256 $target).Hash.ToLowerInvariant() -cne $release.files.$name) {
                throw "发布文件校验失败：$name"
            }
        }
        [IO.File]::WriteAllText((Join-Path $stage 'release.json'), $releaseText, [Text.UTF8Encoding]::new($false))
        $oldSelfUpdate = $env:AGY_ZH_SELF_UPDATE
        try {
            $env:AGY_ZH_SELF_UPDATE = '1'
            foreach ($code in $languages) {
                & (Join-Path $stage 'install.ps1') --lang $code --no-shortcut | Out-Host
            }
        } finally { $env:AGY_ZH_SELF_UPDATE = $oldSelfUpdate }
        $pending = Join-Path $Root '.release.json.tmp'
        [IO.File]::WriteAllText($pending, $releaseText, [Text.UTF8Encoding]::new($false))
        Move-Item -Force $pending $localPath
        Write-Host "[成功] 已更新至 $($release.version)，下次启动使用新版"
        return $true
    } catch {
        if ($Automatic) {
            Write-Host "[提示] 自动更新暂不可用，继续使用本地版本：$($_.Exception.Message)"
            return $false
        }
        throw
    } finally {
        if ($stage -and (Test-Path $stage)) { Remove-Item -LiteralPath $stage -Recurse -Force }
    }
}
