# UTF-8 BOM for Windows PowerShell 5.1.
function Get-AgyDoctorCdpState {
    param([int]$Port, [switch]$TcpOnly)
    $tcp = [Net.Sockets.TcpClient]::new()
    try {
        if (-not $tcp.ConnectAsync('127.0.0.1', $Port).Wait(1000)) { return 'unreachable' }
    } catch {
        $cause = $_.Exception.GetBaseException()
        if ($cause -is [Net.Sockets.SocketException] -and $cause.SocketErrorCode -eq 'ConnectionRefused') {
            return 'free'
        }
        return 'unreachable'
    } finally { $tcp.Dispose() }
    if ($TcpOnly) { return 'occupied' }

    $handler = [System.Net.Http.HttpClientHandler]::new()
    $handler.UseProxy = $false
    $handler.AllowAutoRedirect = $false
    $handler.UseCookies = $false
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(1)
    $client.MaxResponseContentBufferSize = 65536
    try {
        $response = $client.GetStringAsync("http://127.0.0.1:$Port/json/version").GetAwaiter().GetResult()
        $data = $response | ConvertFrom-Json
        $ws = $null
        if ($data.'Protocol-Version' -is [string] -and $data.'Protocol-Version' -match '^\d+\.\d+$' -and
            [Uri]::TryCreate($data.webSocketDebuggerUrl, [UriKind]::Absolute, [ref]$ws) -and
            $ws.Scheme -eq 'ws' -and $ws.IsLoopback -and $ws.Port -eq $Port -and
            $ws.AbsolutePath.StartsWith('/devtools/browser/', [StringComparison]::Ordinal)) { return 'cdp' }
    } catch {
        # Endpoint payloads and errors may contain private data.
    } finally { $client.Dispose() }
    return 'occupied'
}

function Read-AgyDoctorJson {
    param([string]$Path)
    $raw = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    if (-not $raw.TrimStart().StartsWith('{')) { throw 'Expected a JSON object.' }
    return ($raw | ConvertFrom-Json)
}

function Test-AgyDoctorShortcutTarget {
    param([string]$Path)
    if (-not [IO.File]::Exists($Path)) { return $false }
    try {
        $shell = New-Object -ComObject WScript.Shell -ErrorAction Stop
        return [IO.File]::Exists($shell.CreateShortcut($Path).TargetPath)
    } catch { return $false }
}

function Get-AgyDoctorOverlayState {
    param([string]$Path, [string]$Base, [string]$Expected, [string]$Lang, [string]$Engine)
    $cached = [IO.File]::ReadAllText($Path, [Text.Encoding]::UTF8)
    if ($Lang -ne 'zh-CN') {
        if ($cached -ceq $Expected) { return '与本地词库和模板一致' }
        return ''
    }
    if (-not [IO.File]::Exists($Base) -and $cached -ceq $Expected) {
        return '内置覆盖层一致，缺少简体中文上游缓存'
    }
    $body = [IO.File]::ReadAllText($Base, [Text.Encoding]::UTF8)
    $baseHash = (Get-FileHash -Algorithm SHA256 -LiteralPath $Base).Hash.ToLowerInvariant().Substring(0, 16)
    $parts = $cached -csplit '\r?\n/\*__AGY_ZH_I18N_LAYER__\*/\r?\n', 2
    if ($parts.Count -ne 2 -or $parts[1] -cne $Expected) { return '' }
    $headerAndBody = $parts[0] -csplit '\r?\n', 2
    if ($headerAndBody.Count -ne 2) { return '' }
    $contentHash = Get-AgyOverlayTextHash $headerAndBody[1]
    $header = "// antigravity-zh-launcher overlay: $Engine; base_sha256=$baseHash; content_sha256=$contentHash"
    if ($headerAndBody[0] -ceq $header -and $body.Contains('__antigravityZhPatchInstalled') -and
        $headerAndBody[1].Contains('__antigravityZhPatchInstalled')) {
        return "与本地词库、模板及上游缓存一致（$Engine）"
    }
    return ''
}

function Invoke-AgyDoctor {
    param([string]$AssetRoot, [string]$Launcher, [string]$Lang, [string]$LogsDir, [string]$Engine, [int[]]$Ports)

    $profilePath = $env:USERPROFILE
    $profilePrefix = '^' + [regex]::Escape([string]$profilePath) + '(?=[\\/]|$)'
    function Format-DoctorPath([string]$Path, [switch]$ForCommand) {
        $inProfile = $profilePath -and $Path -match $profilePrefix
        if ($ForCommand) {
            if ($inProfile) {
                $relative = $Path.Substring($profilePath.Length).TrimStart([char[]]'\/').Replace("'", "''")
                return ('(Join-Path $env:USERPROFILE ' + "'$relative')")
            }
            return ("'" + $Path.Replace("'", "''") + "'")
        }
        if ($inProfile) { $Path = $Path -replace $profilePrefix, '%USERPROFILE%' }
        return ($Path -replace '[\x00-\x1f\x7f]', '?')
    }

    $suffix = if ($Lang -eq 'zh-CN') { 'zh' } else { $Lang.ToLowerInvariant() }
    $command = "& $(Format-DoctorPath $Launcher -ForCommand) --lang $Lang"
    $repo = 'https://raw.githubusercontent.com/guuguo/antigravity-zh-launcher/main'
    $install = "& ([scriptblock]::Create((irm $repo/install.ps1))) --lang $Lang"
    $localInstaller = Join-Path $AssetRoot 'install.ps1'
    if ([IO.File]::Exists($localInstaller)) { $install = "& $(Format-DoctorPath $localInstaller -ForCommand) --lang $Lang" }
    $download = "Start-Process 'https://antigravity.google/download'"
    $issues = [System.Collections.Generic.List[string]]::new()

    function Write-DoctorSection($Name, $Message, $Repair) {
        if ($Repair) {
            $issues.Add($Name)
            Write-Host "[异常] $Name — $Message"
            Write-Host "  建议执行  $Repair"
        } else { Write-Host "[正常] $Name — $Message" }
    }

    try {
        $arch = [Runtime.InteropServices.RuntimeInformation]::OSArchitecture
    } catch {
        $arch = if ($env:PROCESSOR_ARCHITEW6432) { $env:PROCESSOR_ARCHITEW6432 } else { $env:PROCESSOR_ARCHITECTURE }
        if ($arch -notin @('AMD64', 'ARM64', 'x86', 'ARM', 'IA64')) { $arch = 'unknown' }
    }
    $os = [Environment]::OSVersion.Platform
    Write-Host "=== Antigravity 自检（$Lang）==="
    Write-Host "[信息] 系统 — $os / $arch / PowerShell $($PSVersionTable.PSVersion.ToString())"

    $original = if ($env:AGY_ZH_DOCTOR_EXE) { $env:AGY_ZH_DOCTOR_EXE } else { Find-OriginalExe }
    $originalExists = $original -and [IO.File]::Exists($original)
    if (-not $originalExists) {
        Write-DoctorSection '原版客户端' '未找到 Antigravity.exe' $download
    } else {
        $version = [Diagnostics.FileVersionInfo]::GetVersionInfo($original).ProductVersion
        if ($version -notmatch '^\d+(\.\d+){1,3}$') {
            try {
                $package = Join-Path (Split-Path -Parent $original) 'resources/app/package.json'
                $version = (Read-AgyDoctorJson $package).version
            } catch { $version = '' }
        }
        $appPath = Format-DoctorPath $original
        if ($version -is [string] -and $version -match '^\d+(\.\d+){1,3}$') {
            Write-DoctorSection '原版客户端' "$appPath（版本 $version）"
        } else {
            Write-DoctorSection '原版客户端' "$appPath 的版本信息不完整" $download
        }
    }

    $expected = $null
    $iconName = $null
    try {
        $index = Read-AgyDoctorJson (Join-Path $AssetRoot 'locales/index.json')
        $localePath = Join-Path $AssetRoot "locales/$Lang.json"
        $localeText = [IO.File]::ReadAllText($localePath, [Text.Encoding]::UTF8)
        $locale = $localeText | ConvertFrom-Json
        $baseline = Read-AgyDoctorJson (Join-Path $AssetRoot 'locales/zh-CN.json')
        $template = [IO.File]::ReadAllText((Join-Path $AssetRoot 'lib/overlay.js'), [Text.Encoding]::UTF8)
        $languages = @('zh-CN', 'zh-TW', 'ja', 'ko', 'es', 'fr', 'de', 'ru', 'pt-BR')
        $keys = @($locale.phrases.PSObject.Properties.Name)
        $expectedKeys = @($baseline.phrases.PSObject.Properties.Name)
        $marker = '/*__AGY_LOCALE__*/'
        $name = $index.$Lang.appName
        if ((Compare-Object $languages @($index.PSObject.Properties.Name) -CaseSensitive) -or
            $locale -isnot [pscustomobject] -or $locale.code -cne $Lang -or
            @($locale.PSObject.Properties).Count -ne 3 -or
            $locale.phrases -isnot [pscustomobject] -or -not $keys.Count -or
            (Compare-Object $expectedKeys $keys -CaseSensitive) -or
            $locale.greetings -isnot [array] -or $locale.greetings.Count -ne 7 -or
            $name -isnot [string] -or $name -notmatch '^Antigravity [^/\\:\x00-\x1f\x7f]+$' -or
            ([regex]::Matches($template, [regex]::Escape($marker))).Count -ne 1 -or
            -not $template.Contains('__antigravityI18nInstalled')) { throw 'Invalid locale assets.' }
        foreach ($value in @($locale.phrases.PSObject.Properties.Value) + $locale.greetings) {
            if ($value -isnot [string] -or [string]::IsNullOrWhiteSpace($value)) { throw 'Invalid translation.' }
        }
        $expected = $template.Replace($marker, $localeText)
        $iconName = $name + '.lnk'
        Write-DoctorSection '本地词库' "$($keys.Count) 个词条，$($locale.greetings.Count) 个欢迎语模板"
    } catch {
        Write-DoctorSection '本地词库' '语言包、索引或覆盖层模板缺失或无效' $install
    }

    $dirs = if ($env:AGY_ZH_DOCTOR_SHORTCUT_DIR) { @($env:AGY_ZH_DOCTOR_SHORTCUT_DIR) } else {
        @([Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('Programs'))
    }
    $originalIcon = $null
    $wrapper = $null
    foreach ($dir in $dirs) {
        if (-not $dir) { continue }
        $candidate = Join-Path $dir 'Antigravity.lnk'
        if (Test-AgyDoctorShortcutTarget $candidate) { $originalIcon = $candidate }
        if ($iconName) {
            $candidate = Join-Path $dir $iconName
            if (Test-AgyDoctorShortcutTarget $candidate) { $wrapper = $candidate }
        }
    }
    if ($originalIcon) {
        $safeIcon = Format-DoctorPath $originalIcon
        Write-Host "[信息] 原版快捷方式 — $safeIcon"
    } else {
        Write-Host '[信息] 原版快捷方式 — 桌面和开始菜单未检出'
    }
    if ($iconName) {
        if ($wrapper) { Write-DoctorSection '独立语言图标' (Format-DoctorPath $wrapper) }
        else { Write-DoctorSection '独立语言图标' '未找到语言快捷方式' "$command shortcut" }
    } else {
        Write-Host '[信息] 独立语言图标 — 需要有效的语言索引'
    }

    $explicitPort = $env:AGY_ZH_DOCTOR_PORT
    $port = 0
    if ($explicitPort -and ($explicitPort -notmatch '^[0-9]{1,5}$' -or
            -not [int]::TryParse($explicitPort, [ref]$port) -or $port -lt 1 -or $port -gt 65535)) {
        Write-DoctorSection 'CDP' '诊断端口无效' ("Remove-Item Env:AGY_ZH_DOCTOR_PORT; $command --doctor")
    } else {
        $running = $false
        if (-not $explicitPort -and $originalExists -and $os -eq [PlatformID]::Win32NT) {
            $session = [Diagnostics.Process]::GetCurrentProcess().SessionId
            foreach ($process in @(Get-CimInstance Win32_Process -Filter "Name = 'Antigravity.exe'" -ErrorAction SilentlyContinue)) {
                if ($process.SessionId -ne $session -or $process.ExecutablePath -ne $original -or
                    $process.CommandLine -match '(?:^|\s)--type=') { continue }
                $running = $true
                if ($process.CommandLine -match '(?:^|\s)--remote-debugging-port[= ]([0-9]{1,5})(?=\s|$)' -and
                    [int]$Matches[1] -ge 1 -and [int]$Matches[1] -le 65535) { $port = [int]$Matches[1] }
                break
            }
        }
        if ($port -le 0) {
            $free = @($Ports | Where-Object { (Get-AgyDoctorCdpState $_ -TcpOnly) -eq 'free' })
            $counts = "$($free.Count)/$($Ports.Count)"
            $range = "$($Ports[0])-$($Ports[-1])"
            if ($free.Count -eq 0) {
                $inspect = "Get-NetTCPConnection -State Listen -LocalPort ($($Ports -join ',')) | Select-Object LocalAddress,LocalPort,OwningProcess"
                Write-DoctorSection 'CDP' "候选端口 $range 均不可用" $inspect
            } elseif ($running) {
                Write-DoctorSection 'CDP' "客户端以普通模式运行，候选端口 $counts 空闲，请先保存工作" "$command start"
            } else {
                Write-DoctorSection 'CDP' "客户端调试端点未启动，候选端口 $range 有 $counts 个空闲"
            }
        } else {
            $endpoint = "127.0.0.1:$port"
            $state = Get-AgyDoctorCdpState $port
            $inspect = "Get-NetTCPConnection -State Listen -LocalPort $port | Select-Object LocalAddress,LocalPort,OwningProcess"
            switch ($state) {
                'cdp' { Write-DoctorSection 'CDP' "$endpoint 可达" }
                'free' { Write-DoctorSection 'CDP' "$endpoint 无监听，客户端调试端点未就绪" "$command start" }
                'unreachable' { Write-DoctorSection 'CDP' "$endpoint 无法连接" $inspect }
                default { Write-DoctorSection 'CDP' "$endpoint 端口被占用，CDP 无响应或协议不符" $inspect }
            }
        }
    }

    if ($null -ne $expected) {
        $bin = Split-Path -Parent $Launcher
        $stem = if ($Lang -eq 'zh-CN') { 'hans' } else { $Lang }
        $state = ''
        try {
            $state = Get-AgyDoctorOverlayState (Join-Path $bin "antigravity-$stem-overlay.js") `
                (Join-Path $bin 'antigravity-hans-overlay.base.js') $expected $Lang $Engine
        } catch {}
        $rebuild = "$command build-overlay --force"
        if (-not $state) { Write-DoctorSection '覆盖缓存' '缺失、损坏或与本地词库及引擎版本不一致' $rebuild }
        elseif ($state.StartsWith('内置')) { Write-DoctorSection '覆盖缓存' $state $rebuild }
        else { Write-DoctorSection '覆盖缓存' $state }
    } else {
        Write-Host '[信息] 覆盖缓存 — 修复本地词库后可校验'
    }

    $pluginName = "antigravity-$suffix-prompt"
    $configDir = if ($env:GEMINI_CONFIG_DIR) { $env:GEMINI_CONFIG_DIR } else { Join-Path $env:USERPROFILE '.gemini/config' }
    $pluginDir = Join-Path $configDir "plugins/$pluginName"
    $manifest = $null
    try {
        $candidate = Read-AgyDoctorJson (Join-Path $pluginDir 'plugin.json')
        $rules = [IO.File]::ReadAllText((Join-Path $pluginDir 'rules/AGENTS.md'), [Text.Encoding]::UTF8)
        $logo = [IO.FileInfo]::new((Join-Path $pluginDir 'assets/logo.svg'))
        if ($candidate.name -ceq $pluginName -and $candidate.disabled -is [bool] -and
            -not [string]::IsNullOrWhiteSpace($rules) -and $logo.Exists -and $logo.Length -gt 0) {
            $manifest = $candidate
        }
    } catch {}
    if ($null -eq $manifest) {
        Write-DoctorSection '语言规则插件' "$pluginName 未安装或文件不完整" $install
    } else {
        try {
            $configFile = Join-Path $configDir 'config.json'
            $enabled = -not $manifest.disabled
            if ([IO.File]::Exists($configFile)) {
                $config = Read-AgyDoctorJson $configFile
                if ($null -ne $config.plugins -and $config.plugins -isnot [pscustomobject]) { throw 'Invalid plugin config.' }
                $entry = $config.plugins.$pluginName
                if ($null -ne $entry) {
                    if ($entry -isnot [pscustomobject]) { throw 'Invalid plugin entry.' }
                    if ($null -ne $entry.PSObject.Properties['enabled']) {
                        if ($entry.enabled -isnot [bool]) { throw 'Invalid plugin switch.' }
                        $enabled = $entry.enabled
                    }
                }
            }
            $state = if ($enabled) { '已安装且启用' } else { '已安装，当前关闭（默认状态）' }
            Write-DoctorSection '语言规则插件' "$pluginName $state"
        } catch {
            $edit = 'notepad.exe (Join-Path $(if ($env:GEMINI_CONFIG_DIR) { $env:GEMINI_CONFIG_DIR } else { Join-Path $env:USERPROFILE ".gemini/config" }) "config.json")'
            Write-DoctorSection '语言规则插件' "$pluginName 已安装，配置无效，请检查 JSON" $edit
        }
    }
    $log = Join-Path $LogsDir "agy-$suffix.log"
    $logState = if ([IO.File]::Exists($log)) { '已存在' } else { '启动后生成' }
    $log = Format-DoctorPath $log
    Write-Host "[信息] 日志 — $log（$logState）"
    Write-Host "=== 自检结束，$($issues.Count) 项需要处理 ==="
    return [int]($issues.Count -gt 0)
}
