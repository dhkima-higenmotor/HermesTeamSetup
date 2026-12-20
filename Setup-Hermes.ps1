#Requires -Version 5.1
<#
.SYNOPSIS
    Hermes Agent + Hermes Desktop 팀 배포용 설치/점검/갱신 스크립트 (Windows 10/11)
.DESCRIPTION
    1) Scoop 설치/확인  2) 버킷·aria2 구성  3) 프로파일별 도구 설치
    4) Hermes Agent 공식 설치 스크립트로 설치  5) 팀 표준 LLM 프로바이더/모델 자동 구성
    6) 팀 표준 이미지 생성/편집(qwen-local) 구성 + 플러그인/스킬 번들 배포 + 반복 루프 가드
    7) Desktop 빌드/바로가기  8) 선택: Portal 로그인, Gateway 상주 서비스, 백업, SolidWorks 감지

    ※ Hermes Agent는 Scoop 버킷에 존재하지 않으며 공식 지원 경로가 아닙니다(실측 확인).
      따라서 Scoop은 도구체인, Hermes는 공식 install.ps1 로 설치합니다.
    ※ 재실행 가능한 멱등(Idempotent) 설계입니다. 이미 설치된 항목은 SKIP 됩니다.
.EXAMPLE
    powershell -NoProfile -ExecutionPolicy Bypass -File .\Setup-Hermes.ps1
.EXAMPLE
    .\Setup-Hermes.ps1 -SetupProfile cad -Desktop source -Portal -Gateway
.EXAMPLE
    .\Setup-Hermes.ps1 -Mode provider      # 프로바이더/모델 구성만 (재)적용
.EXAMPLE
    .\Setup-Hermes.ps1 -Mode check        # 변경 없이 상태만 점검 (읽기 전용)
.EXAMPLE
    .\Setup-Hermes.ps1 -Mode update       # 전체 시스템 업데이트 (winget + scoop + hermes + desktop + 재실행)
.EXAMPLE
    .\Setup-Hermes.ps1 -Mode systemupdate # -Mode update 와 동일한 루틴 (명시 별칭)
.EXAMPLE
    .\Setup-Hermes.ps1 -Mode imagegen     # 이미지 생성/편집 모델 구성만 (재)적용
.EXAMPLE
    .\Setup-Hermes.ps1 -Mode guards       # 반복 루프 가드(degeneracy-guard) 구성만 (재)적용
    .\Setup-Hermes.ps1 -Mode sync          # 기 설치 PC에 팀 표준 설정만 재적용(프로바이더/이미지/스킬/가드)
.EXAMPLE
    .\Setup-Hermes.ps1 -DryRun            # 무엇을 실행할지 계획만 출력 (변경 없음)
#>
[CmdletBinding()]
param(
    [ValidateSet('install', 'update', 'systemupdate', 'check', 'provider', 'imagegen', 'guards', 'plugins', 'sync')]
    [string]$Mode = 'install',

    [ValidateSet('minimal', 'standard', 'cad')]
    [string]$SetupProfile = 'standard',

    [ValidateSet('source', 'msix', 'none')]
    [string]$Desktop = 'source',

    [ValidateSet('stable', 'main')]
    [string]$Channel = 'stable',

    [string]$ConfigFile = '',

    [string[]]$ExtraApps = @(),

    # SolidWorks MCP 저장소 URL(선택). 지정 시 clone + uv sync 까지 수행.
    [string]$SwMcpRepo = '',

    [switch]$SkipScoop,
    [switch]$SkipApps,
    [switch]$SkipHermes,
    [switch]$Portal,        # 설치 후 'hermes setup --portal' 실행(대화형)
    [switch]$Gateway,       # 'hermes gateway install' 상주 서비스 등록
    [switch]$Backup,        # 설치 후 'hermes backup'
    [switch]$Tweak,         # LongPaths/개발자모드 설정(관리자 필요 시 승격 안내)
    # Hermes 프로필 격리 실행(모든 hermes 호출에 -p 적용). 팀 표준 구성 테스트/다중 프로파일용.
    [string]$HermesProfile = '',
    [switch]$SkipProviderCheck,   # 게이트웨이 실추론 검증 생략
    [switch]$NonInteractive,
    [switch]$DryRun
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ---------------------------------------------------------------- 경로/로그
$script:StartedAt = Get-Date
$script:LogDir    = Join-Path $env:LOCALAPPDATA 'HermesTeamSetup\logs'
if (-not (Test-Path $script:LogDir)) { New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null }
$script:LogFile   = Join-Path $script:LogDir ("setup-{0}-{1}.log" -f $Mode, ($script:StartedAt.ToString('yyyyMMdd-HHmmss')))
$script:Results   = New-Object System.Collections.Generic.List[object]
$script:HandledApps = @()
$script:StepNo    = 0

function Write-Log {
    param([string]$Message, [string]$Color = 'Gray')
    $line = "[{0}] {1}" -f (Get-Date -Format 'HH:mm:ss'), $Message
    Write-Host $line -ForegroundColor $Color
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8
}
function Write-Hdr { param([string]$Text) Write-Log '' ; Write-Log ('=' * 68) 'Cyan'; Write-Log $Text 'Cyan'; Write-Log ('=' * 68) 'Cyan' }

function Add-Result {
    param([string]$Step, [string]$Status, [string]$Detail = '')
    $d = ($Detail -replace '[\r\n\t]+', ' ').Trim()
    if ([string]::IsNullOrWhiteSpace($d)) { $d = $(if ($Status -eq 'OK') { '정상' } else { '' }) }
    if ($d.Length -gt 180) { $d = $d.Substring(0, 177) + '...' }
    $script:Results.Add([pscustomobject]@{ Step = $Step; Status = $Status; Detail = $d })
    $c = 'Gray'
    switch ($Status) { 'OK' { $c = 'Green' } 'SKIP' { $c = 'DarkGray' } 'WARN' { $c = 'Yellow' } 'FAIL' { $c = 'Red' } }
    Write-Log ("  -> {0,-4} {1} :: {2}" -f $Status, $Step, $d) $c
}

function Get-BashPath {
    <# Hermes 의 terminal 도구가 쓰는 셸 = Git Bash. WSL 스텁(system32\bash.exe)이 PATH 를 선점할 수 있어
       scoop/고정 경로를 우선 탐색한다. #>
    $cands = @(
        (Join-Path $env:USERPROFILE 'scoop\apps\git\current\bin\bash.exe'),
        'C:\Program Files\Git\bin\bash.exe',
        'C:\Program Files (x86)\Git\bin\bash.exe'
    )
    foreach ($c in $cands) { if (Test-Path $c) { return [pscustomobject]@{ Path = $c; Kind = 'Git Bash' } } }
    $g = Get-Command bash -ErrorAction SilentlyContinue
    if ($g) {
        if ($g.Source -like '*\system32\bash.exe') { return [pscustomobject]@{ Path = $g.Source; Kind = 'WSL stub' } }
        return [pscustomobject]@{ Path = $g.Source; Kind = 'PATH bash' }
    }
    return $null
}

# ---------------------------------------------------------------- 외부 명령 실행기
function Invoke-Native {
    <# 캡처 실행(기본) + 타임아웃. -ReadOnly 가 아니면 -DryRun 일 때 실행하지 않음. #>
    param(
        [Parameter(Mandatory = $true)][string]$Exe,
        [string[]]$Arguments = @(),
        [int]$TimeoutSec = 300,
        [switch]$ReadOnly
    )
    if ($DryRun -and -not $ReadOnly) {
        Write-Log ("[DRY] {0} {1}" -f $Exe, ($Arguments -join ' ')) 'DarkCyan'
        return [pscustomobject]@{ Code = 0; Out = @('[dry-run]'); Err = @(); TimedOut = $false }
    }
    if (-not (Test-Path -LiteralPath $Exe -PathType Leaf) -and -not (Get-Command $Exe -ErrorAction SilentlyContinue)) {
        return [pscustomobject]@{ Code = 9009; Out = @(); Err = @("실행 파일을 찾을 수 없음: $Exe"); TimedOut = $false }
    }
    $tag    = [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $outF   = Join-Path $env:TEMP "hts-$tag.out"
    $errF   = Join-Path $env:TEMP "hts-$tag.err"
    # Start-Process 는 배열을 인용 없이 공백으로 이어붙인다 -> 공백 포함 인수를 직접 인용한다.
    $argStr = (@($Arguments | ForEach-Object {
                # 공백뿐 아니라 따옴표/JSON 문자까지 포함하면 인용한다 (JSON -Compress 는 공백이 없음)
                if ([string]$_ -match '[\s"{}\[\]\,;|&<>]') { '"' + ([string]$_).Replace('"', '\"') + '"' } else { [string]$_ }
            }) -join ' ')
    try {
        $p = Start-Process -FilePath $Exe -ArgumentList $argStr -NoNewWindow -PassThru `
                           -RedirectStandardOutput $outF -RedirectStandardError $errF
        if (-not $p.WaitForExit($TimeoutSec * 1000)) {
            & "$env:SystemRoot\System32\taskkill.exe" /T /F /PID $p.Id 2>&1 | Out-Null
            $code = 124; $timedOut = $true
        }
        else {
            $p.WaitForExit() | Out-Null        # -PassThru 객체의 ExitCode 채움
            $code = $p.ExitCode
            if ($null -eq $code) { $code = 0 }
            $timedOut = $false
        }
        $o = @(); $e = @()
        if (Test-Path $outF) { $o = @(Get-Content -LiteralPath $outF -Encoding UTF8 -ErrorAction SilentlyContinue) }
        if (Test-Path $errF) { $e = @(Get-Content -LiteralPath $errF  -Encoding UTF8 -ErrorAction SilentlyContinue) }
        return [pscustomobject]@{ Code = $code; Out = $o; Err = $e; TimedOut = $timedOut }
    }
    catch {
        return [pscustomobject]@{ Code = 9010; Out = @(); Err = @($_.Exception.Message); TimedOut = $false }
    }
    finally {
        Remove-Item $outF, $errF -Force -ErrorAction SilentlyContinue
    }
}

function Invoke-Interactive {
    <# 현재 콘솔에서 대실행(사용자 프롬프트/진행 상황 노출) #>
    param([Parameter(Mandatory = $true)][string]$Exe, [string[]]$Arguments = @())
    if ($DryRun) { Write-Log ("[DRY] {0} {1}" -f $Exe, ($Arguments -join ' ')) 'DarkCyan'; return 0 }
    Write-Log ("[실행] {0} {1}" -f $Exe, ($Arguments -join ' ')) 'DarkGray'
    & $Exe @Arguments
    return $LASTEXITCODE
}

function Refresh-Path {
    $m = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    $u = [Environment]::GetEnvironmentVariable('Path', 'User')
    $env:Path = (@($m, $u) | Where-Object { $_ }) -join ';'
    $shim = Join-Path $env:USERPROFILE 'scoop\shims'
    if ((Test-Path $shim) -and ($env:Path -notlike "*$shim*")) { $env:Path = "$env:Path;$shim" }
    $hbin = Join-Path $env:LOCALAPPDATA 'hermes\bin'
    if ((Test-Path $hbin) -and ($env:Path -notlike "*$hbin*")) { $env:Path = "$env:Path;$hbin" }
}

function Get-HermesArgs {
    <# -HermesProfile 지정 시 모든 hermes 호출 앞에 -p <profile> 를 붙인다. #>
    param([string[]]$Arguments = @())
    if ($HermesProfile) { return (@('-p', $HermesProfile) + @($Arguments)) }
    return $Arguments
}

function Get-HermesExe {
    if ($script:HermesExe) { return $script:HermesExe }
    $hx = Join-Path $env:LOCALAPPDATA 'hermes\bin\hermes.exe'
    if (Test-Path $hx) { $script:HermesExe = $hx; return $hx }
    $g = Get-Command hermes -ErrorAction SilentlyContinue
    if ($g) { $script:HermesExe = $g.Source; return $g.Source }
    return $null
}

function Get-SessionContext {
    <# 이 스크립트의 조상 PID 집합 + 'Hermes 세션 내부에서 실행 중인지'를 한 번에 판정한다.
       조상 체이는 업데이트 종료 대상에서 절대 제외된다(자가 종료 방지). #>
    $pids = @{}
    $inside = $false
    try {
        $cur = Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction Stop
        $guard = 0
        while ($cur -and $guard -lt 40) {
            $guard++
            $pids[[int]$cur.ProcessId] = $true
            $nm = [string]$cur.Name
            $cm = [string]$cur.CommandLine
            if ($nm -match '^(Hermes|hermes)\.exe$' -or $cm -match 'hermes_cli\.main') { $inside = $true }
            $ppid = [int]$cur.ParentProcessId
            if (-not $ppid) { break }
            $cur = Get-CimInstance Win32_Process -Filter "ProcessId=$ppid" -ErrorAction SilentlyContinue
        }
    }
    catch { $pids[$PID] = $true }
    return [pscustomobject]@{ ExcludePids = $pids; InsideHermes = $inside }
}

function Get-UpdateTargets {
    <# 업데이트 관련 실행 중 프로세스 스냅샷(조상 체이는 제외).
       Kind: desktop(Hermes.exe) / gateway(hermes_cli.main gateway) / hermes(기타 세션) / scoop(scoop\apps 경로) #>
    param([hashtable]$ExcludePids = @{})
    $desktopRoot = (Join-Path $env:LOCALAPPDATA 'hermes\hermes-agent\apps\desktop').ToLower()
    $hermesRoot  = (Join-Path $env:LOCALAPPDATA 'hermes').ToLower()
    $scoopRoot   = (Join-Path $env:USERPROFILE 'scoop\apps').ToLower()
    $out = New-Object System.Collections.ArrayList
    foreach ($p in (Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) {
        $procId = [int]$p.ProcessId
        if ($ExcludePids.ContainsKey($procId)) { continue }
        $name = [string]$p.Name
        $exe  = [string]$p.ExecutablePath
        $cmd  = [string]$p.CommandLine
        $exel = $exe.ToLower()
        $kind = $null
        if ($name -eq 'Hermes.exe' -and $exel.StartsWith($desktopRoot)) { $kind = 'desktop' }
        # 게이트웨이: 'hermes_cli.main ... gateway ...' (--profile 이름이 사이에 껴도 매칭된다)
        # 실측 게이트웨이 명령행: python -m hermes_cli.main --profile default gateway run --quiet
        elseif ($cmd -match 'hermes_cli\.main' -and $cmd -match '\bgateway\b') { $kind = 'gateway' }
        elseif ($exel.StartsWith($hermesRoot) -and $name -match '^hermes' -and $cmd -match '\bgateway\b') { $kind = 'gateway' }  # 런처형 게이트웨이(hermes.exe gateway ...)
        elseif ($cmd -match 'hermes_cli\.main' -or ($exel.StartsWith($hermesRoot) -and $name -match '^hermes')) { $kind = 'hermes' }
        elseif ($exel.StartsWith($scoopRoot)) { $kind = 'scoop' }
        if ($kind) {
            [void]$out.Add([pscustomobject]@{ Pid = $procId; ProcName = $name; ExePath = $exe; Kind = $kind; CommandLine = $cmd; Stopped = $false })
        }
    }
    return @($out)
}

function Stop-UpdateTargets {
    <# 우아 종료(CloseMainWindow, 4초 대기) 후 강제 종료(2초 대기), 잔존 프로세스 이름 배열을 반환한다.
       DryRun 에서는 실제 종료하지 않고 계획만 보고한다. #>
    param([object[]]$Targets)
    $alive = @()
    if (-not $Targets -or @($Targets).Count -eq 0) { return $alive }
    if ($DryRun) {
        $names = ((@($Targets) | ForEach-Object { $_.ProcName }) | Select-Object -Unique) -join ', '
        Add-Result '프로세스 종료' 'OK' ('dry-run: ' + @($Targets).Count + ' 개 종료 예정 (' + $names + ')')
        return $alive
    }
    foreach ($t in $Targets) {
        try { $p = Get-Process -Id $t.Pid -ErrorAction Stop; [void]$p.CloseMainWindow() } catch {}
    }
    Start-Sleep -Seconds 4
    foreach ($t in $Targets) {
        try { if (Get-Process -Id $t.Pid -ErrorAction Stop) { Stop-Process -Id $t.Pid -Force -ErrorAction Stop } } catch {}
    }
    Start-Sleep -Seconds 2
    foreach ($t in $Targets) { if (Get-Process -Id $t.Pid -ErrorAction SilentlyContinue) { $alive += $t.ProcName } }
    return $alive
}

function Restart-UpdateTargets {
    <# 업데이트 전 실행 중이었고 이번 실행에서 종료한 대상만 재실행한다.
       desktop/scoop: 실행 파일 경로로 Start-Process(경로당 1회, Electron 다중 프로세스 중복 방지) /
       gateway: 게이트웨이 복구(스케줄 작업이면 hermes gateway start, 아니면 백그라운드 run) /
       hermes(인터랙티브 세션): 재실행하지 않음. #>
    param([object[]]$Targets, [string]$HermesExe)
    $stopped = @($Targets | Where-Object { $_.Stopped })
    if ($stopped.Count -eq 0) { Add-Result '재실행' 'SKIP' '업데이트 중 종료한 프로세스 없음'; return }
    if ($DryRun) {
        $names = (($stopped | ForEach-Object { $_.ProcName }) | Select-Object -Unique) -join ', '
        Add-Result '재실행' 'OK' ('dry-run: ' + $stopped.Count + ' 개 재실행 예정 (' + $names + ')')
        return
    }
    $seenExe = @{}
    $gwRestarted = $false
    foreach ($t in $stopped) {
        if ($t.Kind -eq 'hermes') { continue }   # 인터랙티브 세션은 재실행하지 않음
        if ($t.Kind -eq 'gateway') {
            if ($gwRestarted) { continue }
            $gwRestarted = $true
            if (-not $HermesExe) { Add-Result '게이트웨이 재시작' 'WARN' 'hermes 실행 파일 없음'; continue }
            $task = Get-ScheduledTask -TaskName 'Hermes_Gateway' -ErrorAction SilentlyContinue
            if ($task) {
                Invoke-Native -Exe $HermesExe -Arguments (Get-HermesArgs @('gateway', 'start')) -TimeoutSec 120 | Out-Null
            }
            else {
                try { Start-Process -FilePath $HermesExe -ArgumentList @('gateway', 'run') -WindowStyle Hidden -ErrorAction Stop } catch {}
            }
            $up = $false
            foreach ($i in 1..8) {
                Start-Sleep -Seconds 2
                $up = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
                        Where-Object { $c = [string]$_.CommandLine; $c -match 'hermes_cli\.main' -and $c -match '\bgateway\b' }).Count -gt 0
                if ($up) { break }
            }
            Add-Result '게이트웨이 재시작' $(if ($up) { 'OK' } else { 'WARN' }) $(if ($task) { 'hermes gateway start (스케줄 작업)' } else { '백그라운드 hermes gateway run' })
            continue
        }
        if (-not $t.ExePath -or -not (Test-Path -LiteralPath $t.ExePath)) {
            Add-Result ('재실행 ' + $t.ProcName) 'WARN' '실행 파일 경로 소실'
            continue
        }
        $k = $t.ExePath.ToLower()
        if ($seenExe.ContainsKey($k)) { continue }
        $seenExe[$k] = $true
        try {
            Start-Process -FilePath $t.ExePath -ErrorAction Stop | Out-Null
            Add-Result ('재실행 ' + $t.ProcName) 'OK' $t.ExePath
        }
        catch { Add-Result ('재실행 ' + $t.ProcName) 'WARN' $_.Exception.Message }
    }
}

function Get-ProviderConfig {
    <# 팀 표준 LLM 게이트웨이. 값은 hermes-setup.json 의 provider 섹션이 유일한 출처다. #>
    $pv = $script:Cfg.provider
    if (-not $pv) { return $null }
    if (-not $pv.PSObject.Properties['enabled']) { return $null }
    if (-not $pv.enabled) { return $null }
    if (-not $pv.PSObject.Properties['apiMode']) { $pv | Add-Member -NotePropertyName apiMode -NotePropertyValue 'chat_completions' }
    return $pv
}

function Get-ProviderModelsUrl {
    param($Pv)
    $u = [string]$Pv.baseUrl
    while ($u.EndsWith('/')) { $u = $u.Substring(0, $u.Length - 1) }
    return $u + '/models'
}

function Test-ProviderGateway {
    param($Pv)
    $url = Get-ProviderModelsUrl -Pv $Pv
    try {
        $resp = Invoke-WebRequest -UseBasicParsing -Uri $url -TimeoutSec 10 -ErrorAction Stop
        $found = ([string]$resp.Content).Contains([string]$Pv.model)
        return [pscustomobject]@{ Ok = $true; Url = $url; HasModel = $found; Detail = 'HTTP ' + $resp.StatusCode }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Url = $url; HasModel = $false; Detail = $_.Exception.Message }
    }
}

function Step-Provider {
    Write-Hdr 'STEP 8b. LLM 프로바이더/모델 자동 구성 (hermes-setup.json > provider)'
    $pv = Get-ProviderConfig
    if (-not $pv) { Add-Result '프로바이더 구성' 'SKIP' 'provider.enabled = false 또는 섹션 없음'; return }
    if (-not (Get-HermesExe)) { Add-Result '프로바이더 구성' 'FAIL' 'hermes 실행 파일 없음'; return }

    # (1) 도달성 확인 - 실패해도 구성은 쓴다(오프라인/VPN 에서 재실행하면 반영됨)
    if (-not $DryRun) {
        $net = Test-ProviderGateway -Pv $pv
        if (-not $net.Ok) { Add-Result '게이트웨이 도달성' 'WARN' ($net.Url + ' -> ' + $net.Detail) }
        elseif ($net.HasModel) { Add-Result '게이트웨이 도달성' 'OK' ($net.Url + ' -> ' + $net.Detail + ' / 모델 확인') }
        else { Add-Result '게이트웨이 도달성' 'WARN' ($net.Url + ' -> 응답 목록에 모델 ' + $pv.model + ' 없음') }
    }

    # (2) model.* 반영
    $sets = @(
        @('model.base_url', $pv.baseUrl),
        @('model.default', $pv.model),
        @('model.provider', ('custom:' + $pv.name)),
        @('model.api_mode', $pv.apiMode)
    )
    foreach ($s in $sets) {
        $r = Invoke-Native -Exe $script:HermesExe -Arguments (Get-HermesArgs @('config', 'set', $s[0], [string]$s[1])) -TimeoutSec 120
        Add-Result ('config set ' + $s[0]) $(if ($r.Code -eq 0) { 'OK' } else { 'FAIL' }) ([string]$s[1])
    }

    # (3) custom_providers 등록 - 기존 목록을 절대 덮어쓰지 않는다
    if ($pv.registerCustomProvider) {
        if ($DryRun) { Add-Result 'custom_providers' 'OK' ('dry-run: ' + $pv.name + ' 등록 예정'); return }
        $cur = Invoke-Native -Exe $script:HermesExe -Arguments (Get-HermesArgs @('config', 'get', 'custom_providers')) -TimeoutSec 120 -ReadOnly
        $txt = (@($cur.Out) -join ' ')
        if ($txt -match ('- name: \S*' + [regex]::Escape([string]$pv.name))) {
            Add-Result 'custom_providers' 'SKIP' ($pv.name + ' 이미 등록됨')
        }
        elseif ($txt -notmatch '- name:') {
            $models = @{}
            $models[[string]$pv.model] = @{}
            $entry = [ordered]@{ name = $pv.name; base_url = $pv.baseUrl; models_discovered = $true; models = $models }
            if ($pv.apiKey) { $entry['api_key'] = $pv.apiKey }
            $json = (ConvertTo-Json @($entry) -Compress -Depth 8)
            $r = Invoke-Native -Exe $script:HermesExe -Arguments (Get-HermesArgs @('config', 'set', 'custom_providers', $json)) -TimeoutSec 120
            $back = Invoke-Native -Exe $script:HermesExe -Arguments (Get-HermesArgs @('config', 'get', 'custom_providers')) -TimeoutSec 120 -ReadOnly
            $chkTxt = (@($back.Out) -join ' ')
            if ($chkTxt -match ('- name: \S*' + [regex]::Escape([string]$pv.name))) {
                Add-Result 'custom_providers' 'OK' ('신규 등록 확인: ' + $pv.name)
            }
            else {
                Add-Result 'custom_providers' 'FAIL' ('쓰기 미확인(exit=' + $r.Code + ') - 수동: hermes config set custom_providers "' + $json + '"')
            }
        }
        else {
            Add-Result 'custom_providers' 'WARN' '기존 목록 있음(덮어쓰지 않음) - 수동 병합: hermes config get custom_providers'
        }
    }

    # (4) 반영 확인
    $g = Invoke-Native -Exe $script:HermesExe -Arguments (Get-HermesArgs @('config', 'get', 'model.provider')) -TimeoutSec 120 -ReadOnly
    $got = ''
    if (@($g.Out).Count -gt 0) { $got = [string](@($g.Out)[0]) }
    $got = $got.Trim()
    Add-Result 'model.provider 반영' $(if ($got -eq ('custom:' + $pv.name)) { 'OK' } else { 'FAIL' }) $(if ($got) { $got } else { '값 없음' })

    # (5) 실추론 검증 (게이트웨이 경유 왕복 1회)
    if ($SkipProviderCheck) { Add-Result '실추론 검증' 'SKIP' '-SkipProviderCheck'; return }
    if ($DryRun) { Add-Result '실추론 검증' 'OK' 'dry-run: 생략'; return }
    $t = Invoke-Native -Exe $script:HermesExe -Arguments (Get-HermesArgs @('chat', '-q', '한 단어로만 답해: OK')) -TimeoutSec 240 -ReadOnly
    Add-Result '실추론 검증' $(if ($t.Code -eq 0) { 'OK' } else { 'WARN' }) ('exit=' + $t.Code)
}

function Step-ImageGen {
    <# 팀 표준 이미지 생성/편집 모델(qwen-local) 구성.
       (1) 프로젝트 번들 플러그인을 %LOCALAPPDATA%\hermes\plugins\ 에 배포
       (2) hermes plugins enable 로 활성화 (멱등)
       (3) 서비스 도달성 확인  (4) config 기록  (5) 반영 확인 #>
    Write-Hdr 'STEP 8c. 이미지 생성/편집 모델 구성 (hermes-setup.json > imageGen)'
    $ig = $null
    if ($script:Cfg.PSObject.Properties['imageGen']) { $ig = $script:Cfg.imageGen }
    if (-not $ig -or -not $ig.enabled) { Add-Result '이미지 구성' 'SKIP' 'imageGen.enabled = false 또는 섹션 없음'; return }
    $hexe = Get-HermesExe
    if (-not $hexe) { Add-Result '이미지 구성' 'FAIL' 'hermes 실행 파일 없음'; return }
    $provider = [string]$ig.provider; if (-not $provider) { $provider = 'qwen-local' }
    $model    = [string]$ig.model
    $baseUrl  = [string]$ig.baseUrl

    # (1) 번들 플러그인 배포: 프로젝트 plugins\image_gen\<provider> -> %LOCALAPPDATA%\hermes\plugins\image_gen\<provider>
    $src = Join-Path $PSScriptRoot ('plugins\image_gen\' + $provider)
    if (Test-Path -LiteralPath $src) {
        $dst = Join-Path $env:LOCALAPPDATA ('hermes\plugins\image_gen\' + $provider)
        $new = 0; $same = 0
        foreach ($f in (Get-ChildItem -LiteralPath $src -Recurse -File | Where-Object { $_.FullName -notmatch '__pycache__' })) {
            $rel    = $f.FullName.Substring($src.Length).TrimStart('\')
            $target = Join-Path $dst $rel
            $h1 = (Get-FileHash -LiteralPath $f.FullName -Algorithm MD5).Hash
            $h2 = $null
            if (Test-Path -LiteralPath $target) { $h2 = (Get-FileHash -LiteralPath $target -Algorithm MD5).Hash }
            if ($h1 -eq $h2) { $same++; continue }
            if ($DryRun) { Add-Result ('플러그인 파일 ' + $rel) 'OK' 'dry-run: 복사 예정'; $new++; continue }
            $tDir = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $tDir)) { New-Item -ItemType Directory -Force -Path $tDir | Out-Null }
            Copy-Item -LiteralPath $f.FullName -Destination $target -Force
            $new++
        }
        Add-Result ('플러그인 배포 ' + $provider) 'OK' ('신규/변경 ' + $new + ' 개, 동일 ' + $same + ' 개')
        # (2) 활성화 (멱등: 이미 활성화면 exit 0, 선언적 capability 가 없어 신규 PC에서도 비대화면)
        if (-not $DryRun) {
            $e = Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('plugins', 'enable', ('image_gen/' + $provider))) -TimeoutSec 180
            $eTxt = (((@($e.Out) + @($e.Err)) -join ' ') -replace '\s+', ' ').Trim()
            Add-Result ('플러그인 활성화 ' + $provider) $(if ($e.Code -eq 0) { 'OK' } else { 'WARN' }) $(if ($eTxt) { $eTxt } else { "exit=$($e.Code)" })
        }
    }
    else {
        Add-Result '플러그인 번들' 'WARN' ('번들 디렉토리 없음: ' + $src)
    }

    # (3) 서비스 도달성 확인 (실패해도 구성은 쓴다 - 오프라인/타망에서 재실행하면 반영됨)
    if (-not $DryRun -and $baseUrl) {
        $murl = $baseUrl.TrimEnd('/') + '/models'
        try {
            $resp = Invoke-WebRequest -UseBasicParsing -Uri $murl -TimeoutSec 10 -ErrorAction Stop
            $found = ([string]$resp.Content).Contains($model)
            Add-Result '이미지 서비스 도달성' $(if ($found) { 'OK' } else { 'WARN' }) ($murl + ' / 모델 ' + $(if ($found) { '확인' } else { '목록에 없음' }))
        }
        catch { Add-Result '이미지 서비스 도달성' 'WARN' ($murl + ' -> ' + $_.Exception.Message) }
    }

    # (4) config 반영
    $sets = @(
        @('image_gen.provider', $provider),
        @('image_gen.model', $model),
        @('image_gen.' + $provider + '.base_url', $baseUrl),
        @('image_gen.' + $provider + '.model', $model)
    )
    foreach ($s in $sets) {
        $r = Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('config', 'set', $s[0], [string]$s[1])) -TimeoutSec 120
        Add-Result ('config set ' + $s[0]) $(if ($r.Code -eq 0) { 'OK' } else { 'FAIL' }) ([string]$s[1])
    }

    # (5) 반영 확인 (읽기 백)
    $g = Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('config', 'get', 'image_gen.provider')) -TimeoutSec 120 -ReadOnly
    $got = ([string](@($g.Out) | Select-Object -First 1)).Trim()
    Add-Result 'image_gen.provider 반영' $(if ($got -eq $provider) { 'OK' } else { 'FAIL' }) $(if ($got) { $got } else { '값 없음' })
}

function Step-Skills {
    <# 팀 표준 스킬 번들 배포: 프로젝트 skills\ 이하를 %LOCALAPPDATA%\hermes\skills\ 에
       내용 해시 비교로 멱등 복사한다. #>
    Write-Hdr 'STEP 8d. 팀 표준 스킬 배포 (프로젝트 skills\ -> %LOCALAPPDATA%\hermes\skills\)'
    $src = Join-Path $PSScriptRoot 'skills'
    $dst = Join-Path $env:LOCALAPPDATA 'hermes\skills'
    if (-not (Test-Path -LiteralPath $src)) { Add-Result '스킬 배포' 'SKIP' '번들 스킬 없음'; return }
    $names = @()
    $new = 0; $same = 0
    foreach ($sdir in (Get-ChildItem -LiteralPath $src -Directory)) {
        $names += $sdir.Name
        foreach ($f in (Get-ChildItem -LiteralPath $sdir.FullName -Recurse -File)) {
            $rel    = $f.FullName.Substring($sdir.FullName.Length).TrimStart('\')
            $target = Join-Path $dst ($sdir.Name + '\' + $rel)
            $h1 = (Get-FileHash -LiteralPath $f.FullName -Algorithm MD5).Hash
            $h2 = $null
            if (Test-Path -LiteralPath $target) { $h2 = (Get-FileHash -LiteralPath $target -Algorithm MD5).Hash }
            if ($h1 -eq $h2) { $same++; continue }
            if ($DryRun) { Add-Result ('스킬 파일 ' + $sdir.Name + '/' + $rel) 'OK' 'dry-run: 복사 예정'; $new++; continue }
            $tDir = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $tDir)) { New-Item -ItemType Directory -Force -Path $tDir | Out-Null }
            Copy-Item -LiteralPath $f.FullName -Destination $target -Force
            $new++
        }
    }
    if ($names.Count -eq 0) { Add-Result '스킬 배포' 'SKIP' '번들 스킬 없음'; return }
    Add-Result '스킬 배포' 'OK' ([string]$names.Count + ' 개 스킬 (' + ($names -join ', ') + ') - 신규/변경 ' + $new + ', 동일 ' + $same)
}

function Step-DegeneracyGuard {
    <# 팀 표준 반복 루프 가드(degeneracy-guard) 구성.
       카탈로그 플러그인 설치 -> 활성화 -> 상태 검증(doctor + plugins.enabled) -> (선택) allowTools.
       네트워크 실패는 WARN: 설치 플로우를 막지 않고 재실행 시 수렴한다. #>
    Write-Hdr 'STEP 8e. 반복 루프 가드 구성 (hermes-setup.json > degeneracyGuard)'
    $dg = $null
    if ($script:Cfg.PSObject.Properties['degeneracyGuard']) { $dg = $script:Cfg.degeneracyGuard }
    if (-not $dg -or -not $dg.enabled) { Add-Result '가드 구성' 'SKIP' 'degeneracyGuard.enabled = false 또는 섹션 없음'; return }
    $hexe = Get-HermesExe
    if (-not $hexe) { Add-Result '가드 구성' 'FAIL' 'hermes 실행 파일 없음'; return }
    $name = [string]$dg.plugin
    if (-not $name) { $name = 'degeneracy-guard' }
    $manifest = Join-Path $env:LOCALAPPDATA ('hermes\plugins\' + $name + '\plugin.yaml')

    # (1) 설치 상태 (디렉토리 상태로 판정)
    if (Test-Path -LiteralPath $manifest) {
        Add-Result ('플러그인 설치 ' + $name) 'SKIP' '이미 설치됨'
    }
    elseif ($DryRun) {
        Add-Result ('플러그인 설치 ' + $name) 'OK' ('dry-run: hermes plugins install ' + $name + ' 예정')
    }
    else {
        $r = Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('plugins', 'install', $name)) -TimeoutSec 600
        $txt = (((@($r.Out) + @($r.Err)) -join ' ') -replace '\s+', ' ').Trim()
        if ($txt.Length -gt 300) { $txt = $txt.Substring(0, 300) }
        Add-Result ('플러그인 설치 ' + $name) $(if (Test-Path -LiteralPath $manifest) { 'OK' } else { 'WARN' }) $(if ($txt) { $txt } else { "exit=$($r.Code)" })
    }

    # (2) 활성화 상태 (config get plugins.enabled 읽기 백)
    $g = Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('config', 'get', 'plugins.enabled')) -ReadOnly -TimeoutSec 120
    $enabled = ((@($g.Out) -join "`n") -match ('(?m)^\s*-\s*' + [regex]::Escape($name) + '\s*$'))
    if ($enabled) {
        Add-Result ('플러그인 활성화 ' + $name) 'SKIP' 'plugins.enabled 에 이미 등록됨'
    }
    elseif ($DryRun) {
        Add-Result ('플러그인 활성화 ' + $name) 'OK' ('dry-run: hermes plugins enable ' + $name + ' 예정')
    }
    else {
        $e = Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('plugins', 'enable', $name)) -TimeoutSec 180
        $eTxt = (((@($e.Out) + @($e.Err)) -join ' ') -replace '\s+', ' ').Trim()
        if ($eTxt.Length -gt 300) { $eTxt = $eTxt.Substring(0, 300) }
        Add-Result ('플러그인 활성화 ' + $name) $(if ($e.Code -eq 0) { 'OK' } else { 'WARN' }) $(if ($eTxt) { $eTxt } else { "exit=$($e.Code)" })
    }

    # (3) 상태 검증: doctor(로드 계약) + plugins.enabled 반영 (DryRun 제외)
    if (-not $DryRun) {
        $d = Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('plugins', 'doctor', $name)) -ReadOnly -TimeoutSec 300
        $dTxt = (((@($d.Out) + @($d.Err)) -join ' ') -replace '\s+', ' ').Trim()
        if ($dTxt.Length -gt 300) { $dTxt = $dTxt.Substring(0, 300) }
        Add-Result '가드 플러그인 doctor' $(if ($dTxt -match 'OK') { 'OK' } else { 'WARN' }) $(if ($dTxt) { $dTxt } else { "exit=$($d.Code)" })
        $g2 = Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('config', 'get', 'plugins.enabled')) -ReadOnly -TimeoutSec 120
        $reflected = ((@($g2.Out) -join "`n") -match ('(?m)^\s*-\s*' + [regex]::Escape($name) + '\s*$'))
        Add-Result 'plugins.enabled 반영' $(if ($reflected) { 'OK' } else { 'WARN' }) $name
    }

    # (4) 선택: 예외 도구 허용 목록 (사용자 환경변수, 게이트웨이 재시작 후 적용)
    $allow = [string]$dg.allowTools
    if ($allow) {
        if ($DryRun) {
            Add-Result 'DEGENERACY_GUARD_ALLOW_TOOLS' 'OK' ('dry-run: 사용자 환경변수 설정 예정 -> ' + $allow)
        }
        else {
            [Environment]::SetEnvironmentVariable('DEGENERACY_GUARD_ALLOW_TOOLS', $allow, 'User')
            $got = [string][Environment]::GetEnvironmentVariable('DEGENERACY_GUARD_ALLOW_TOOLS', 'User')
            Add-Result 'DEGENERACY_GUARD_ALLOW_TOOLS' $(if ($got -eq $allow) { 'OK' } else { 'FAIL' }) ($got + ' (게이트웨이 재시작 후 적용)')
        }
    }
}

function Step-Plugins {
    <# 팀 표준 플러그인 수렴(레퍼런스 PC 기준): 카탈로그 플러그인 설치 + 로컬 번들 배포 + 활성화.
       상태 게이트: 디렉토리+매니페스트(plugin.yaml/plugin.json) 존재 -> 설치 SKIP,
       config get plugins.enabled 등록 -> 활성화 SKIP. 네트워크 실패는 WARN만 (재실행 시 수렴).
       degeneracy-guard 는 Step-DegeneracyGuard 가, image_gen/qwen-local 은 Step-ImageGen 이
       담당하므로 이 섹션 목록에 포함하지 않는다. #>
    Write-Hdr 'STEP 8f. 팀 표준 플러그인 구성 (hermes-setup.json > plugins)'
    $pl = $null
    if ($script:Cfg.PSObject.Properties['plugins']) { $pl = $script:Cfg.plugins }
    if (-not $pl -or -not $pl.enabled) { Add-Result '플러그인 구성' 'SKIP' 'plugins.enabled = false 또는 섹션 없음'; return }
    $hexe = Get-HermesExe
    if (-not $hexe) { Add-Result '플러그인 구성' 'FAIL' 'hermes 실행 파일 없음'; return }
    $catalog = @(); if ($pl.PSObject.Properties['catalog']) { $catalog = @($pl.catalog | ForEach-Object { [string]$_ } | Where-Object { $_ }) }
    $bundles = @(); if ($pl.PSObject.Properties['bundles']) { $bundles = @($pl.bundles | ForEach-Object { [string]$_ } | Where-Object { $_ }) }
    if ($catalog.Count -eq 0 -and $bundles.Count -eq 0) { Add-Result '플러그인 구성' 'SKIP' 'catalog/bundles 목록 없음'; return }

    # (1) 카탈로그 플러그인 설치 (상태 게이트: 디렉토리+매니페스트 존재 시 SKIP; hwpx-plugin 은 plugin.json)
    foreach ($name in $catalog) {
        $pdir = Join-Path $env:LOCALAPPDATA ('hermes\plugins\' + $name)
        $manifest = @(Join-Path $pdir 'plugin.yaml'), (Join-Path $pdir 'plugin.json') |
                    Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
        if ($manifest) {
            Add-Result ('플러그인 설치 ' + $name) 'SKIP' '이미 설치됨'
        }
        elseif ($DryRun) {
            Add-Result ('플러그인 설치 ' + $name) 'OK' ('dry-run: hermes plugins install ' + $name + ' 예정')
        }
        else {
            $r = Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('plugins', 'install', $name)) -TimeoutSec 600
            $txt = (((@($r.Out) + @($r.Err)) -join ' ') -replace '\s+', ' ').Trim()
            if ($txt.Length -gt 300) { $txt = $txt.Substring(0, 300) }
            $ok = Test-Path -LiteralPath $pdir
            Add-Result ('플러그인 설치 ' + $name) $(if ($ok) { 'OK' } else { 'WARN' }) $(if ($txt) { $txt } else { "exit=$($r.Code)" })
        }
    }

    # (2) 로컬 번들 배포: 프로젝트 plugins\<rel> -> %LOCALAPPDATA%\hermes\plugins\<rel> (내용 해시 비교 멱등)
    foreach ($rel in $bundles) {
        $relWin = $rel -replace '/', '\'
        $src = Join-Path $PSScriptRoot ('plugins\' + $relWin)
        if (-not (Test-Path -LiteralPath $src)) { Add-Result ('플러그인 번들 ' + $rel) 'WARN' ('번들 디렉토리 없음: ' + $src); continue }
        $dst = Join-Path $env:LOCALAPPDATA ('hermes\plugins\' + $relWin)
        $new = 0; $same = 0
        foreach ($f in (Get-ChildItem -LiteralPath $src -Recurse -File |
                     Where-Object { $_.FullName -notmatch '__pycache__' -and $_.Name -notmatch '\.bak' })) {
            $relF   = $f.FullName.Substring($src.Length).TrimStart('\')
            $target = Join-Path $dst $relF
            $h1 = (Get-FileHash -LiteralPath $f.FullName -Algorithm MD5).Hash
            $h2 = $null
            if (Test-Path -LiteralPath $target) { $h2 = (Get-FileHash -LiteralPath $target -Algorithm MD5).Hash }
            if ($h1 -eq $h2) { $same++; continue }
            if ($DryRun) { Add-Result ('플러그인 파일 ' + $rel + '/' + $relF) 'OK' 'dry-run: 복사 예정'; $new++; continue }
            $tDir = Split-Path -Parent $target
            if (-not (Test-Path -LiteralPath $tDir)) { New-Item -ItemType Directory -Force -Path $tDir | Out-Null }
            Copy-Item -LiteralPath $f.FullName -Destination $target -Force
            $new++
        }
        Add-Result ('플러그인 번들 ' + $rel) 'OK' ('신규/변경 ' + $new + ', 동일 ' + $same)
    }

    # (3) 활성화 (상태 게이트: plugins.enabled 1회 읽기 백. 카탈로그=이름, 번들=경로 형식)
    $all = @($catalog) + @($bundles)
    $g = Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('config', 'get', 'plugins.enabled')) -ReadOnly -TimeoutSec 120
    $enTxt = (@($g.Out) -join "`n")
    foreach ($name in $all) {
        if ($enTxt -match ('(?m)^\s*-\s*' + [regex]::Escape($name) + '\s*$')) {
            Add-Result ('플러그인 활성화 ' + $name) 'SKIP' 'plugins.enabled 에 이미 등록됨'
        }
        elseif ($DryRun) {
            Add-Result ('플러그인 활성화 ' + $name) 'OK' ('dry-run: hermes plugins enable ' + $name + ' 예정')
        }
        else {
            $e = Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('plugins', 'enable', $name)) -TimeoutSec 180
            $eTxt = (((@($e.Out) + @($e.Err)) -join ' ') -replace '\s+', ' ').Trim()
            if ($eTxt.Length -gt 300) { $eTxt = $eTxt.Substring(0, 300) }
            Add-Result ('플러그인 활성화 ' + $name) $(if ($e.Code -eq 0) { 'OK' } else { 'WARN' }) $(if ($eTxt) { $eTxt } else { "exit=$($e.Code)" })
        }
    }

    # (4) 반영 검증 (활성화 후 읽기 백; DryRun 제외)
    if (-not $DryRun) {
        $g2 = Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('config', 'get', 'plugins.enabled')) -ReadOnly -TimeoutSec 120
        $en2 = (@($g2.Out) -join "`n")
        $miss = @($all | Where-Object { $en2 -notmatch ('(?m)^\s*-\s*' + [regex]::Escape($_) + '\s*$') })
        Add-Result '플러그인 활성화 반영' $(if ($miss.Count -eq 0) { 'OK' } else { 'WARN' }) $(if ($miss.Count -eq 0) { ($all -join ', ') + ' 전체 등록됨' } else { '미등록: ' + ($miss -join ', ') })
    }
}

function Get-ScoopCmd {
    $shim = Join-Path $env:USERPROFILE 'scoop\shims\scoop.cmd'
    if (Test-Path $shim) { return $shim }
    $g = Get-Command scoop -ErrorAction SilentlyContinue
    if ($g) { return $g.Source }
    return $null
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ---------------------------------------------------------------- Scoop 헬퍼
function Test-ScoopAppInstalled {
    param([string]$Name)
    $leaf = $Name.Split('/')[-1]
    $cur  = Join-Path $env:USERPROFILE ("scoop\apps\{0}\current" -f $leaf)
    Test-Path $cur
}

function Install-ScoopApp {
    param([string]$Name, [int]$TimeoutSec = 900)
    if ($script:HandledApps -notcontains $Name) { $script:HandledApps += $Name }
    else { return }                      # 이미 이번 실행에서 처리/보고함
    if (Test-ScoopAppInstalled $Name) {
        Add-Result "scoop install $Name" 'SKIP' '이미 설치됨'
        return
    }
    $r = Invoke-Native -Exe $script:Scoop -Arguments @('install', $Name) -TimeoutSec $TimeoutSec
    if ($DryRun) { Add-Result "scoop install $Name" 'OK' 'dry-run: 설치 예정'; return }
    if ($r.TimedOut) { Add-Result "scoop install $Name" 'FAIL' "타임아웃 ${TimeoutSec}s (aria2 정지 의심)"; return }
    if (-not (Test-ScoopAppInstalled $Name)) {
        $tail = (@($r.Out) + @($r.Err) | Select-Object -Last 3) -join ' | '
        Add-Result "scoop install $Name" 'FAIL' "exit=$($r.Code) $tail"; return
    }
    if ($r.Code -ne 0) { Add-Result "scoop install $Name" 'WARN' "설치됨 (단 exit=$($r.Code))"; return }
    Add-Result "scoop install $Name" 'OK' '설치 확인됨'
}

# ================================================================ 스텝 정의
function Step-Preflight {
    Write-Hdr 'STEP 1. 사전 점검'
    $os   = [Environment]::OSVersion.Version
    $bld  = $os.Build
    Write-Log ("Windows build {0}.{1}.{2} / PowerShell {3} / 64bit={4}" -f $os.Major, $os.Minor, $bld, $PSVersionTable.PSVersion, [Environment]::Is64BitOperatingSystem)
    if ($bld -lt 22621) { Add-Result 'OS 빌드' 'WARN' "22621 미만 - Desktop MSIX 경로 사용 불가(install.ps1/소스 빌드는 정상)" }
    else { Add-Result 'OS 빌드' 'OK' "$bld (MSIX 경로 사용 가능)" }

    if (-not [Environment]::Is64BitOperatingSystem) { Add-Result '아키텍처' 'FAIL' '64비트 Windows 필요'; return }
    else { Add-Result '아키텍처' 'OK' 'x64/ARM64' }

    if (Test-Admin) { Add-Result '권한' 'WARN' '관리자 셸 - Scoop은 -RunAsAdmin 으로 설치됩니다' }
    else { Add-Result '권한' 'OK' '일반 사용자(권장)' }

    $sys = Get-PSDrive -Name ($env:SystemDrive.TrimEnd(':')) -ErrorAction SilentlyContinue
    if ($sys -and $sys.Free -lt 15GB) { Add-Result '디스크 여유' 'WARN' ("{0:N1} GB - 부족할 수 있음" -f ($sys.Free / 1GB)) }
    elseif ($sys) { Add-Result '디스크 여유' 'OK' ("{0:N0} GB" -f ($sys.Free / 1GB)) }

    $dev = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock' -ErrorAction SilentlyContinue).AllowDevelopmentWithoutDevLicense
    if ($dev -eq 1) { Add-Result '개발자 모드' 'OK' 'ON' } else { Add-Result '개발자 모드' 'WARN' 'OFF - Scoop junction 실패 예방을 켜는 것을 권장' }
    $lp = (Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -ErrorAction SilentlyContinue).LongPathsEnabled
    if ($lp -eq 1) { Add-Result 'LongPaths' 'OK' '1' } else { Add-Result 'LongPaths' 'WARN' 'OFF - -Tweak 로 활성화 가능' }
}

function Step-ExecPolicy {
    Write-Hdr 'STEP 2. 스크립트 실행 정책'
    try {
        Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser -Force -ErrorAction Stop
        Add-Result 'ExecutionPolicy' 'OK' 'CurrentUser = RemoteSigned'
    }
    catch {
        Add-Result 'ExecutionPolicy' 'WARN' '변경 불가(GPO/보안 정책) - .bat 런처는 -ExecutionPolicy Bypass 로 동작하므로 설치 자체는 계속됩니다'
        Write-Log '  수동 실행 시: powershell -NoProfile -ExecutionPolicy Bypass -File .\Setup-Hermes.ps1' 'DarkGray'
    }
}

function Step-Scoop {
    Write-Hdr 'STEP 3. Scoop 설치'
    $script:Scoop = Get-ScoopCmd
    if ($script:Scoop) {
        $v = Invoke-Native -Exe $script:Scoop -Arguments @('--version') -ReadOnly
        $m = @($v.Out) | Select-String -Pattern 'v\d+\.\d+(\.\d*)*' | Select-Object -First 1
        Add-Result 'Scoop' 'SKIP' $(if ($m) { $m.ToString().Trim() } else { '설치됨(버전 미확인)' })
        return
    }
    $url  = $script:Cfg.scoopInstaller
    $tmp  = Join-Path $env:TEMP 'scoop-install.ps1'
    $dl   = Invoke-Native -Exe 'powershell.exe' -Arguments @('-NoProfile', '-Command', "`$ProgressPreference='SilentlyContinue'; Invoke-WebRequest -UseBasicParsing -Uri '$url' -OutFile '$tmp'") -TimeoutSec 180
    if ($dl.Code -ne 0) { Add-Result 'Scoop 설치자 다운로드' 'FAIL' ($dl.Err -join ' '); $script:Scoop = $null; return }
    $psArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tmp)
    if (Test-Admin) { $psArgs += '-RunAsAdmin' }
    $r = Invoke-Native -Exe 'powershell.exe' -Arguments $psArgs -TimeoutSec 900
    Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    Refresh-Path
    $script:Scoop = Get-ScoopCmd
    if (-not $script:Scoop) { Add-Result 'Scoop 설치' 'FAIL' ( (@($r.Out) + @($r.Err)) -join ' | ' ); return }
    Add-Result 'Scoop 설치' 'OK' $script:Scoop
}

function Step-ScoopConfig {
    Write-Hdr 'STEP 4. Scoop 구성 (aria2 / 버킷)'
    if (-not $script:Scoop) { Add-Result 'Scoop 구성' 'SKIP' 'Scoop 없음'; return }

    Install-ScoopApp 'git'   -TimeoutSec $script:Cfg.timeouts.scoopAppSeconds
    Install-ScoopApp 'aria2' -TimeoutSec $script:Cfg.timeouts.scoopAppSeconds

    $a = $script:Cfg.aria2
    $pairs = @(
        @('aria2-retry-wait', $a.retryWait),
        @('aria2-max-connection-per-server', $a.maxConnectionPerServer),
        @('aria2-split', $a.split),
        @('aria2-options', $a.options)
    )
    foreach ($kv in $pairs) {
        Invoke-Native -Exe $script:Scoop -Arguments @('config', $kv[0], "$($kv[1])") -TimeoutSec 60 | Out-Null
    }
    Add-Result 'aria2 타임아웃 구성' 'OK' $a.options

    foreach ($b in $script:Cfg.buckets) {
        $p = Join-Path $env:USERPROFILE "scoop\buckets\$b\bucket"
        if (Test-Path $p) { Add-Result "bucket $b" 'SKIP' '이미 추가됨'; continue }
        $r = Invoke-Native -Exe $script:Scoop -Arguments @('bucket', 'add', $b) -TimeoutSec 300
        if ($r.Code -eq 0) { Add-Result "bucket $b" 'OK' '' }
        else { Add-Result "bucket $b" 'WARN' '추가 실패 - 해당 버킷 앱은 건너뜁니다' }
    }
}

function Step-ScoopApps {
    Write-Hdr "STEP 5. Scoop 도구 설치 (프로파일: $SetupProfile)"
    if (-not $script:Scoop) { Add-Result 'Scoop 도구' 'SKIP' 'Scoop 없음'; return }

    $list = New-Object System.Collections.Generic.List[string]
    foreach ($n in $script:Cfg.profiles.core) { $list.Add($n) }
    foreach ($n in $script:Cfg.profiles.minimal) { $list.Add($n) }
    if ($SetupProfile -in @('standard', 'cad')) { foreach ($n in $script:Cfg.profiles.standard) { $list.Add($n) } }
    if ($SetupProfile -eq 'cad') { foreach ($n in $script:Cfg.profiles.cad) { $list.Add($n) } }
    foreach ($n in $ExtraApps) { $list.Add($n) }

    $to = $script:Cfg.timeouts.scoopAppSeconds
    foreach ($app in ($list | Select-Object -Unique)) { Install-ScoopApp $app -TimeoutSec $to }

    # 코드 인텔리전스용 codegraph 는 버킷이 아니라 main 고정(있을 때만)
    Refresh-Path
}

function Step-ScoopVerify {
    Write-Hdr 'STEP 6. Scoop/셸 검증'
    if (-not $script:Scoop) { Add-Result 'Scoop 검증' 'SKIP' ''; return }
    $bash = Get-BashPath
    if ($bash -and $bash.Kind -eq 'Git Bash') { Add-Result 'bash (Hermes 터미널 엔진)' 'OK' $bash.Path }
    elseif ($bash) { Add-Result 'bash (Hermes 터미널 엔진)' 'WARN' ("{0} = {1} - Git Bash 가 PATH 앞에서 우선되게 하세요" -f $bash.Kind, $bash.Path) }
    else { Add-Result 'bash (Hermes 터미널 엔진)' 'FAIL' 'bash 미발견 - scoop install git 필요' }

    $chk = Invoke-Native -Exe $script:Scoop -Arguments @('checkup') -TimeoutSec 180 -ReadOnly
    $warn = @($chk.Out) | Where-Object { $_ -match 'warn|missing|removed' } | Select-Object -First 4
    if ($warn.Count -gt 0) { Add-Result 'scoop checkup' 'WARN' (($warn -join ' / ') -replace '\s+', ' ') }
    else { Add-Result 'scoop checkup' 'OK' '이상 없음' }
}

function Step-Tweaks {
    if (-not $Tweak) { return }
    Write-Hdr 'STEP 6b. 시스템 설정 (-Tweak)'
    if (-not (Test-Admin)) {
        Add-Result 'LongPaths/개발자모드' 'WARN' '관리자 권한 필요 - 아래 명령을 관리자 PowerShell 에서 실행하세요'
        Write-Log '  New-ItemProperty -Path "HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem" -Name LongPathsEnabled -Value 1 -PropertyType DWord -Force' 'Gray'
        Write-Log '  설정 > 시스템 > 개발자 설정 > 개발자 모드 켜기' 'Gray'
        return
    }
    New-ItemProperty -Path 'HKLM:\SYSTEM\CurrentControlSet\Control\FileSystem' -Name LongPathsEnabled -Value 1 -PropertyType DWord -Force | Out-Null
    Add-Result 'LongPathsEnabled' 'OK' '1'
}

function Step-Hermes {
    Write-Hdr 'STEP 7. Hermes Agent 설치/갱신'
    Refresh-Path
    $hexe = Join-Path $env:LOCALAPPDATA 'hermes\bin\hermes.exe'
    $script:HermesExe = $null
    if (Test-Path $hexe) { $script:HermesExe = $hexe }
    else {
        $g = Get-Command hermes -ErrorAction SilentlyContinue
        if ($g) { $script:HermesExe = $g.Source }
    }

    if (-not $script:HermesExe) {
        $url = $script:Cfg.hermesInstaller
        $tmp = Join-Path $env:TEMP 'hermes-install.ps1'
        $dl  = Invoke-Native -Exe 'powershell.exe' -Arguments @('-NoProfile', '-Command', "`$ProgressPreference='SilentlyContinue'; Invoke-WebRequest -UseBasicParsing -Uri '$url' -OutFile '$tmp'") -TimeoutSec 300
        if ($dl.Code -ne 0) { Add-Result 'Hermes 설치자 다운로드' 'FAIL' ($dl.Err -join ' '); return }
        $ia = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $tmp, '-NonInteractive', '-Channel', $Channel)
        $r  = Invoke-Native -Exe 'powershell.exe' -Arguments $ia -TimeoutSec $script:Cfg.timeouts.hermesInstallerSeconds
        if ($r.TimedOut) { Add-Result 'Hermes 설치' 'FAIL' "타임아웃 - 로그 확인: $script:LogFile"; return }
        if ($r.Code -ne 0) {
            Add-Result 'Hermes 설치' 'FAIL' ("exit={0} {1}" -f $r.Code, ((@($r.Out) + @($r.Err)) -join ' | '))
            Write-Log '  참고: 설치 로그 = %LOCALAPPDATA%\hermes\logs\install.log' 'Yellow'
            return
        }
        Add-Result 'Hermes 설치' 'OK' "채널 $Channel"
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
    }
    else {
        Add-Result 'Hermes 설치' 'SKIP' '이미 설치됨 -> 갱신 단계에서 처리'
    }

    Refresh-Path
    if (-not $script:HermesExe) {
        $hexe2 = Join-Path $env:LOCALAPPDATA 'hermes\bin\hermes.exe'
        if (Test-Path $hexe2) { $script:HermesExe = $hexe2 }
    }
    if (-not $script:HermesExe) { Add-Result 'hermes 실행 파일' 'FAIL' '%LOCALAPPDATA%\hermes\bin\hermes.exe 미발견'; return }

    $v = Invoke-Native -Exe $script:HermesExe -Arguments (Get-HermesArgs @('--version') -TimeoutSec 120 -ReadOnly)
    $ver = (@($v.Out) | Select-Object -First 1)
    Add-Result 'hermes --version' $(if ($v.Code -eq 0) { 'OK' } else { 'FAIL' }) $ver
    $script:HermesVersion = (@($v.Out) -join ' ') -replace '\s+', ' '
}

function Step-HermesDoctor {
    Write-Hdr 'STEP 8. Hermes 진단'
    if (-not $script:HermesExe) { Add-Result 'Hermes 진단' 'SKIP' 'Hermes 없음'; return }
    $d = Invoke-Native -Exe $script:HermesExe -Arguments (Get-HermesArgs @('doctor') -TimeoutSec $script:Cfg.timeouts.doctorSeconds -ReadOnly)
    $bad = @($d.Out) + @($d.Err) | Where-Object { $_ -match 'FAIL|ERROR|알 수 없는|unknown toolset' } | Select-Object -First 5
    if ($bad.Count -gt 0) { Add-Result 'hermes doctor' 'WARN' (($bad -join ' / ') -replace '\s+', ' ') }
    else { Add-Result 'hermes doctor' 'OK' "exit=$($d.Code)" }

    foreach ($k in $script:Cfg.hermesConfigSet.PSObject.Properties.Name) {
        Invoke-Native -Exe $script:HermesExe -Arguments (Get-HermesArgs @('config', 'set', $k, "$($script:Cfg.hermesConfigSet.$k)") -TimeoutSec 120 | Out-Null)
        Add-Result "config set $k" 'OK' "$($script:Cfg.hermesConfigSet.$k)"
    }
}

function Step-Desktop {
    Write-Hdr "STEP 9. Hermes Desktop ($Desktop)"
    if (-not $script:HermesExe) { Add-Result 'Desktop' 'SKIP' 'Hermes 없음'; return }
    switch ($Desktop) {
        'none' { Add-Result 'Desktop' 'SKIP' '-Desktop none'; return }
        'msix' {
            Add-Result 'Desktop MSIX' 'WARN' "설치 페이지를 엽니다(로그인/동의 필요): $($script:Cfg.desktopMsixPage)"
            if (-not $DryRun) { Start-Process $script:Cfg.desktopMsixPage }
            Write-Log '  Win11 22H2+ 필요. 설치 후 앱 내 Update 로 갱신(hermes update 와 별개).' 'Gray'
            return
        }
    }
    if ($DryRun) { Add-Result 'Desktop 빌드' 'OK' 'dry-run: hermes desktop --build-only 실행 예정'; return }
    $r = Invoke-Native -Exe $script:HermesExe -Arguments (Get-HermesArgs @('desktop', '--build-only') -TimeoutSec $script:Cfg.timeouts.desktopBuildSeconds)
    if ($r.TimedOut) { Add-Result 'Desktop 빌드' 'FAIL' '타임아웃'; return }
    if ($r.Code -ne 0) { Add-Result 'Desktop 빌드' 'FAIL' ("exit={0} {1}" -f $r.Code, ((@($r.Out) + @($r.Err)) -join ' | ')); return }
    Add-Result 'Desktop 빌드' 'OK' 'hermes desktop --build-only'

    $exe = Join-Path $env:LOCALAPPDATA 'hermes\hermes-agent\apps\desktop\release\win-unpacked\Hermes.exe'
    if (-not (Test-Path $exe)) { Add-Result 'Desktop 실행 파일' 'WARN' "미발견: $exe"; return }
    Add-Result 'Desktop 실행 파일' 'OK' $exe

    if ($DryRun) { Add-Result '바로가기 생성' 'SKIP' 'dry-run'; return }
    try {
        $sh = New-Object -ComObject WScript.Shell
        $startDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs'
        foreach ($dst in @($startDir, ([Environment]::GetFolderPath('Desktop')))) {
            $lnk = $sh.CreateShortcut((Join-Path $dst 'Hermes Desktop.lnk'))
            $lnk.TargetPath = $exe
            $lnk.WorkingDirectory = Split-Path $exe
            $lnk.IconLocation = "$exe,0"
            $lnk.Save()
        }
        Add-Result '바로가기 생성' 'OK' '시작 메뉴 + 바탕화면'
    }
    catch { Add-Result '바로가기 생성' 'WARN' $_.Exception.Message }
}

function Step-Gateway {
    if (-not $Gateway) { return }
    Write-Hdr 'STEP 10. Gateway 상주 서비스'
    if (-not $script:HermesExe) { Add-Result 'Gateway' 'SKIP' ''; return }
    if ($DryRun) { Add-Result 'hermes gateway install' 'OK' 'dry-run: 등록 예정'; return }
    $r = Invoke-Native -Exe $script:HermesExe -Arguments (Get-HermesArgs @('gateway', 'install') -TimeoutSec 300)
    Add-Result 'hermes gateway install' $(if ($r.Code -eq 0) { 'OK' } else { 'WARN' }) "exit=$($r.Code)"
    $s = Invoke-Native -Exe $script:HermesExe -Arguments (Get-HermesArgs @('gateway', 'status') -TimeoutSec 120 -ReadOnly)
    Add-Result 'hermes gateway status' 'OK' ((@($s.Out) | Select-Object -First 2) -join ' / ')
}

function Step-Portal {
    if (-not $Portal) { return }
    Write-Hdr 'STEP 11. Nous Portal 로그인 (대화형)'
    if (-not $script:HermesExe) { Add-Result 'Portal' 'SKIP' ''; return }
    if ($NonInteractive) { Add-Result 'Portal' 'SKIP' '-NonInteractive'; return }
    if ($DryRun) { Add-Result 'hermes setup --portal' 'OK' 'dry-run: 설치 후 실행 예정'; return }
    Write-Log '  브라우저 OAuth 가 열립니다. 모델 + Tool Gateway 4종이 한 번에 등록됩니다.' 'Gray'
    $code = Invoke-Interactive -Exe $script:HermesExe -Arguments (Get-HermesArgs @('setup', '--portal'))
    Add-Result 'hermes setup --portal' $(if ($code -eq 0) { 'OK' } else { 'WARN' }) "exit=$code"
}

function Step-Backup {
    if (-not $Backup) { return }
    Write-Hdr 'STEP 12. 설정 백업'
    if (-not $script:HermesExe) { Add-Result '백업' 'SKIP' ''; return }
    if ($DryRun) { Add-Result 'hermes backup' 'OK' 'dry-run: 실행 예정'; return }
    $r = Invoke-Native -Exe $script:HermesExe -Arguments (Get-HermesArgs @('backup') -TimeoutSec 600)
    Add-Result 'hermes backup' $(if ($r.Code -eq 0) { 'OK' } else { 'WARN' }) ((@($r.Out) | Select-Object -Last 1))
}

function Step-IeumOffice {
    <# IeumOffice 자동 설치(GitHub 직접 다운로드) + AI 설정 수렴 (hermes-setup.json > ieumoffice).
       - 설치: 버전 게이트 - 현재 latest 를 조회해 setup exe 다운로드, NSIS /S 조용한 설치
         (per-machine; 관리자 권한 없으면 per-user 기본값) 후 레지스트리 재확인.
         네트워크 실패는 WARN(재실행 시 수렴). 설치본이 실행 중이면 종료 후 재설치(설정 보존됨).
       - AI 설정: %APPDATA%\IeumOffice\ai-settings.json 에 LLM(provider=custom + 커스텀 엔드포인트)
         과 이미지(imageProvider=custom) 섹션을 팀 표준(provider/imageGen 섹션)으로 병합한다.
         키가 sealed 로 박혀 있는 기존 파일은 그대로 보존 - 없는 파일에만 신규 작성해 덮어쓰지 않음
         (앱이 실행 중이면 설정을 닫힐 때 다시 씀). #>
    Write-Hdr 'STEP 8g. IeumOffice 설치 + AI 설정 (hermes-setup.json > ieumoffice)'
    $io = $null
    if ($script:Cfg.PSObject.Properties['ieumoffice']) { $io = $script:Cfg.ieumoffice }
    if (-not $io -or -not $io.enabled) { Add-Result 'IeumOffice 구성' 'SKIP' 'ieumoffice.enabled = false 또는 섹션 없음'; return }
    $exePath = $null
    foreach ($cand in @('C:\Program Files\IeumOffice\IeumOffice.exe', (Join-Path $env:LOCALAPPDATA 'Programs\IeumOffice\IeumOffice.exe'))) {
        if (Test-Path -LiteralPath $cand) { $exePath = $cand; break }
    }
    $wantVer = ''
    if ($io.PSObject.Properties['version']) { $wantVer = [string]$io.version.TrimStart('v') }

    # (1) 릴리스 조회 + 버전 게이트 (설치본 존재 & 버전 동일 -> SKIP)
    $rel = $null
    $uri = ([string]$io.repo).TrimEnd('/') + '/releases/latest'
    if ($DryRun) {
        Add-Result 'IeumOffice 릴리스' 'OK' ('dry-run: ' + $uri + ' 조회 예정')
    }
    else {
        try {
            $rel = Invoke-RestMethod -UseBasicParsing -Uri $uri -Headers @{ 'User-Agent' = 'HermesTeamSetup' } -TimeoutSec 60
        }
        catch { $rel = $null }
    }
    $latestVer = ''
    $asset = $null
    if (-not $DryRun) {
        if (-not $rel) {
            $hasLocal = [bool]$exePath
            Add-Result 'IeumOffice 릴리스' $(if ($hasLocal) { 'WARN' } else { 'FAIL' }) 'GitHub 조회 실패 (네트워크) - 재실행 시 수렴'
            if (-not $hasLocal) { return }
        }
        else {
            $latestVer = ([string]$rel.tag_name).TrimStart('v')
            $asset = @($rel.assets | Where-Object { $_.name -match '^IeumOffice-Setup-.*\.exe$' }) | Select-Object -First 1
            if (-not $asset) { Add-Result 'IeumOffice 릴리스' 'FAIL' 'Setup exe 자산 없음'; return }
        }
    }
    $targetVer = $(if ($wantVer) { $wantVer } else { $latestVer })
    $installedVer = ''
    if ($exePath) { $installedVer = (Get-Item -LiteralPath $exePath).VersionInfo.ProductVersion }

    # (2) 설치 (미설치 또는 버전 상이 시 GitHub 직접 다운로드 + NSIS /S)
    if ($exePath -and $installedVer -and $targetVer -and ($installedVer -eq $targetVer)) {
        Add-Result 'IeumOffice 설치' 'SKIP' ('이미 설치됨 (v' + $installedVer + ')')
    }
    elseif ($DryRun) {
        Add-Result 'IeumOffice 설치' 'OK' ('dry-run: GitHub ' + $uri + ' 최신 버전 조회 + Setup exe (/ver=' + $targetVer + ') 조용한 설치 예정')
    }
    elseif (-not $asset) {
        Add-Result 'IeumOffice 설치' 'WARN' 'GitHub 릴리스 미확인 - 재실행 시 수렴'
    }
    else {
        $tmp = Join-Path $env:TEMP ('ieumoffice-setup-' + $latestVer + '.exe')
        $dl = Invoke-Native -Exe 'powershell.exe' -Arguments @('-NoProfile', '-Command', "`$ProgressPreference='SilentlyContinue'; Invoke-WebRequest -UseBasicParsing -Uri '$($asset.browser_download_url)' -OutFile '$tmp'") -TimeoutSec 900
        if ($dl.Code -ne 0) { Add-Result 'IeumOffice 다운로드' 'FAIL' (($dl.Err -join ' ') -replace '\s+', ' '); return }
        Add-Result 'IeumOffice 다운로드' 'OK' $asset.browser_download_url
        # 실행 중이면 종료 (설정 파일은 보존됨) - 프로세스명은 IeumOffice.exe 한정
        $procs = @(Get-Process | Where-Object { $_.ProcessName -eq 'IeumOffice' })
        foreach ($p0 in $procs) { try { $p0.CloseMainWindow() | Out-Null } catch {} }
        if ($procs.Count -gt 0) {
            Start-Sleep -Seconds 3
            foreach ($p0 in $procs) { if (-not $p0.HasExited) { try { Stop-Process -Id $p0.Id -Force -ErrorAction Stop } catch {} } }
        }
        $r = Invoke-Native -Exe $tmp -Arguments @('/S') -TimeoutSec 900
        if ($r.Code -ne 0) {
            Add-Result 'IeumOffice 설치 실행' 'FAIL' ("exit={0} {1}" -f $r.Code, ((@($r.Out) + @($r.Err)) -join ' | '))
            return
        }
        Remove-Item $tmp -Force -ErrorAction SilentlyContinue
        foreach ($cand in @('C:\Program Files\IeumOffice\IeumOffice.exe', (Join-Path $env:LOCALAPPDATA 'Programs\IeumOffice\IeumOffice.exe'))) {
            if (Test-Path -LiteralPath $cand) { $exePath = $cand; break }
        }
        $installedVer = ''
        if ($exePath) { $installedVer = (Get-Item -LiteralPath $exePath).VersionInfo.ProductVersion }
        Add-Result 'IeumOffice 설치 실행' $(if ($exePath) { 'OK' } else { 'WARN' }) ('설치본 ' + $(if ($installedVer) { 'v' + $installedVer } else { '미확인' }) + ' (/S 조용한 설치)')
    }

    if (-not $exePath) {
        Write-Log '  IeumOffice 실행 파일을 찾지 못함(AI 설정 수렴에 필요한 경로 아님 - 설정 파일은 %APPDATA% 기준).' 'Yellow'
    }

    # (3) AI 설정 병합: %APPDATA%\IeumOffice\ai-settings.json (provider/imageGen 섹션과 동일 소스)
    $aiPath = Join-Path $env:APPDATA 'IeumOffice\ai-settings.json'
    $fresh = $false
    # 앱 실행 중이면 GUI가 종료 시 메모리 값으로 덮어쓸 수 있어 병합을 건너뜀 (install/sync는 다음 재실행에서 수렴)
    $ioRunning = [bool](Get-Process -Name 'IeumOffice' -ErrorAction SilentlyContinue)
    if (Test-Path -LiteralPath $aiPath) {
        try { $ai = Get-Content -LiteralPath $aiPath -Raw -Encoding UTF8 | ConvertFrom-Json }
        catch { $ai = [pscustomobject]@{} }
    }
    else {
        $ai = [pscustomobject]@{}
        $fresh = $true
    }
    $pv = $script:Cfg.provider
    $ig = $script:Cfg.imageGen
    $epId = 'ep-hermesteam'
    if ($pv -and $pv.baseUrl) {
        $ai | Add-Member -NotePropertyName provider -NotePropertyValue 'custom' -Force
        $eps = @()
        if ($ai.PSObject.Properties['customEndpoints']) { $eps = @($ai.customEndpoints) }
        $mine = $eps | Where-Object { $_.id -eq $epId } | Select-Object -First 1
        if (-not $mine) {
            $mine = [pscustomobject]@{ id = $epId; name = 'hermesteam'; baseUrl = [string]$pv.baseUrl; model = [string]$pv.model; kind = 'local' }
            $eps = @($eps) + @($mine)
        }
        $mine.baseUrl = [string]$pv.baseUrl
        $mine.model = [string]$pv.model
        $ai | Add-Member -NotePropertyName customEndpoints -NotePropertyValue @($eps) -Force
        $ai | Add-Member -NotePropertyName customEndpoint -NotePropertyValue $epId -Force
        if (-not $ai.PSObject.Properties['providers']) {
            $ai | Add-Member -NotePropertyName providers -NotePropertyValue ([pscustomobject]@{}) -Force
        }
        $pc = $ai.providers.custom
        if (-not $pc) { $pc = [pscustomobject]@{ apiKey = ''; model = ''; baseUrl = '' }; $ai.providers | Add-Member -NotePropertyName custom -NotePropertyValue $pc -Force }
        $pc.model = [string]$pv.model
        $pc.baseUrl = [string]$pv.baseUrl
        if ($pc.PSObject.Properties['apiKey']) { $pc.apiKey = [string]$pv.apiKey } else { $pc | Add-Member -NotePropertyName apiKey -NotePropertyValue ([string]$pv.apiKey) -Force }
    }
    if ($ig -and $ig.enabled -ne $false -and $ig.baseUrl -and $ig.provider) {
        $prov = [string]$ig.provider
        if (-not $ai.PSObject.Properties['media']) {
            $ai | Add-Member -NotePropertyName media -NotePropertyValue ([pscustomobject]@{}) -Force
        }
        $ai.media | Add-Member -NotePropertyName imageProvider -NotePropertyValue 'custom' -Force
        if (-not $ai.media.PSObject.Properties['providers']) {
            $ai.media | Add-Member -NotePropertyName providers -NotePropertyValue ([pscustomobject]@{}) -Force
        }
        $mc = $ai.media.providers.custom
        if (-not $mc) { $mc = [pscustomobject]@{}; $ai.media.providers | Add-Member -NotePropertyName custom -NotePropertyValue $mc -Force }
        $mc | Add-Member -NotePropertyName imageModel -NotePropertyValue ([string]$ig.model) -Force
        $mc | Add-Member -NotePropertyName baseUrl -NotePropertyValue ([string]$ig.baseUrl) -Force
        if ($mc.PSObject.Properties['apiKey']) { $mc.apiKey = '' } else { $mc | Add-Member -NotePropertyName apiKey -NotePropertyValue '' -Force }
    }
    $dir = Split-Path -Parent $aiPath
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
    if ($DryRun) {
        Add-Result 'IeumOffice AI 설정' 'OK' ('dry-run: ' + $aiPath + ' (신규=' + $fresh + ') 병합 예정 - 최상위 provider/custom + media.custom')
    }
    elseif ($ioRunning) {
        Add-Result 'IeumOffice AI 설정' 'SKIP' 'IeumOffice 실행 중 - 종료 시 GUI가 메모리 값으로 덮어씀(다음 재실행에서 수렴)'
    }
    else {
        $json = $ai | ConvertTo-Json -Depth 12
        [System.IO.File]::WriteAllText($aiPath, $json, (New-Object System.Text.UTF8Encoding $false))
        Add-Result 'IeumOffice AI 설정' 'OK' ($aiPath + ' 병합 저장 (신규=' + $fresh + '; sealed 키 보존)')
    }
}

function Step-SolidWorks {
    Write-Hdr 'STEP 13. SolidWorks 연동 점검'
    $sw = Get-ChildItem 'C:\Program Files\SOLIDWORKS Corp' -Directory -ErrorAction SilentlyContinue
    if (-not $sw) { $sw = Get-ChildItem 'C:\Program Files\SOLIDWORKS' -Directory -ErrorAction SilentlyContinue }
    if ($sw) {
        Add-Result 'SolidWorks 감지' 'OK' (($sw | Select-Object -First 4 -ExpandProperty Name) -join ', ')
        Write-Log '  Hermes 연동: ① COM(pywin32) 직접 제어  ② SolidWorks MCP 서버  ③ 매크로(.bas) 생성/실행' 'Gray'
        Write-Log '  참고: SolidWorks 는 Scoop 배포 없음(공식 설치 관리자/3DEXPERIENCE 사용).' 'Gray'
    }
    else {
        Add-Result 'SolidWorks 감지' 'WARN' '미설치 - CAD 프로파일 앱만 설치됨'
    }

    if ($SwMcpRepo) {
        $dir = Join-Path $env:USERPROFILE 'solidworks-mcp'
        if (-not (Test-Path $dir)) {
            $g = Invoke-Native -Exe 'git.exe' -Arguments @('clone', $SwMcpRepo, $dir) -TimeoutSec 600
            Add-Result 'SolidWorks MCP clone' $(if ($g.Code -eq 0) { 'OK' } else { 'FAIL' }) "exit=$($g.Code)"
        } else { Add-Result 'SolidWorks MCP clone' 'SKIP' $dir }
        $uv = Join-Path $env:USERPROFILE 'scoop\shims\uv.exe'
        if (-not (Test-Path $uv)) { $uv = 'uv' }
        $s = Invoke-Native -Exe $uv -Arguments @('sync', '--directory', $dir) -TimeoutSec 900
        Add-Result 'uv sync' $(if ($s.Code -eq 0) { 'OK' } else { 'WARN' }) "exit=$($s.Code)"
        Write-Log '  MCP 등록(도구 이름은 저장소에 따라 다름 - 대화형 확인 후 등록):' 'Gray'
        Write-Log "  hermes mcp add solidworks --command `"$dir\.venv\Scripts\python.exe`" --args -m <엔트리포인트>" 'Gray'
        Write-Log '  ※ 커뮤니티 MCP 서버는 공식 미지원이며 SolidWorks COM API 래퍼입니다. 등록 전 hermes mcp test 로 검증하세요.' 'Yellow'
    }
}

# ================================================================ 모드 구현
function Run-Install {
    Step-Preflight
    if (-not $SkipScoop) { Step-ExecPolicy; Step-Scoop; Step-ScoopConfig }
    if (-not $SkipApps -and -not $SkipScoop) { Step-ScoopApps; Step-ScoopVerify }
    Step-Tweaks
    if (-not $SkipHermes) { Step-Hermes; Step-HermesDoctor; Step-Provider; Step-ImageGen; Step-Skills; Step-DegeneracyGuard; Step-Plugins; Step-Desktop; Step-IeumOffice }
    Step-Gateway
    Step-Portal
    Step-Backup
    Step-SolidWorks
}

function Step-WingetUpdate {
    <# winget 패키지 전체 업그레이드. 업그레이드 목록과 이름이 일치하는 실행 중 프로세스를
       먼저 종료한다(휴리스틱: 앱 설치 루트 내 executable 이름 단어 경계 매칭, 3자 이상). #>
    param([System.Collections.ArrayList]$Targets, [hashtable]$ExcludePids)
    Write-Hdr 'UPDATE-1. winget 패키지 갱신'
    $wgExe = $null
    $g = Get-Command winget -ErrorAction SilentlyContinue
    if ($g) { $wgExe = $g.Source }
    else {
        $cand = Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\winget.exe'
        if (Test-Path -LiteralPath $cand) { $wgExe = $cand }
    }
    if (-not $wgExe) { Add-Result 'winget 갱신' 'SKIP' 'winget 미설치 (Microsoft.DesktopAppInstaller)'; return }

    # (1) 업그레이드 가능 목록 + 이름 매칭 실행 중 프로세스 종료
    $list = Invoke-Native -Exe $wgExe -Arguments @('upgrade', '--accept-source-agreements') -TimeoutSec 300 -ReadOnly
    $lowTxt = (((@($list.Out) + @($list.Err)) -join "`n")).ToLower()
    $roots = @(
        (Join-Path $env:LOCALAPPDATA 'Programs').ToLower(),
        "$env:ProgramFiles\".ToLower(),
        "${env:ProgramFiles(x86)}\".ToLower()
    )
    $scoopLow  = (Join-Path $env:USERPROFILE 'scoop\apps').ToLower()
    $hermesLow = (Join-Path $env:LOCALAPPDATA 'hermes').ToLower()
    $matched = New-Object System.Collections.ArrayList
    foreach ($p in (Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)) {
        $procId = [int]$p.ProcessId
        if ($ExcludePids.ContainsKey($procId)) { continue }
        $exe = [string]$p.ExecutablePath
        if (-not $exe) { continue }
        $exel = $exe.ToLower()
        $inRoot = $false
        foreach ($r in $roots) { if ($exel.StartsWith($r)) { $inRoot = $true; break } }
        if (-not $inRoot) { continue }
        if ($exel.StartsWith($scoopLow) -or $exel.StartsWith($hermesLow)) { continue }  # 다른 스텝이 처리
        $name = [IO.Path]::GetFileNameWithoutExtension($exe).ToLower()
        if ($name.Length -lt 3) { continue }
        if ($lowTxt -match ('(?<![a-z0-9])' + [regex]::Escape($name) + '(?![a-z0-9])')) {
            [void]$matched.Add([pscustomobject]@{ Pid = $procId; ProcName = $p.Name; ExePath = $exe; Kind = 'winget'; CommandLine = [string]$p.CommandLine; Stopped = $false })
        }
    }
    if ($matched.Count -gt 0) {
        $names = (($matched | ForEach-Object { $_.ProcName }) | Select-Object -Unique) -join ', '
        Write-Log ('  업그레이드 목록과 이름이 일치하는 실행 중 프로세스 종료: ' + $names) 'Yellow'
        $alive = Stop-UpdateTargets -Targets @($matched)
        foreach ($t in $matched) { $t.Stopped = $true; [void]$Targets.Add($t) }
        Add-Result 'winget 대상 프로세스 종료' $(if (@($alive).Count -eq 0) { 'OK' } else { 'WARN' }) $(if (@($alive).Count -eq 0) { $names } else { '잔존: ' + (($alive | Select-Object -Unique) -join ', ') })
    }
    else {
        Add-Result 'winget 대상 프로세스' 'OK' '일치하는 실행 중 프로세스 없음'
    }

    # (2) 업그레이드 실행
    $to = 3600
    if ($script:Cfg.PSObject.Properties['systemUpdate'] -and $script:Cfg.systemUpdate.PSObject.Properties['wingetTimeoutSeconds']) {
        $to = [int]$script:Cfg.systemUpdate.wingetTimeoutSeconds
    }
    $r = Invoke-Native -Exe $wgExe -Arguments @('upgrade', '--all', '--silent', '--accept-package-agreements', '--accept-source-agreements') -TimeoutSec $to
    if ($r.TimedOut) { Add-Result 'winget upgrade --all' 'FAIL' "타임아웃 ${to}s"; return }
    $tail = (((@($r.Out) + @($r.Err)) | Where-Object { $_ } | Select-Object -Last 4) -join ' | ')
    Add-Result 'winget upgrade --all' $(if ($r.Code -eq 0) { 'OK' } else { 'WARN' }) ("exit=$($r.Code) " + $tail)
}

function Step-ScoopSystemUpdate {
    <# Scoop 본체/버킷/앱 갱신. 실행 중 Scoop 앱(scoop\apps 경로)을 먼저 종료한다. #>
    param([System.Collections.ArrayList]$Targets, [hashtable]$ExcludePids)
    Write-Hdr 'UPDATE-2. Scoop 본체/버킷/앱 갱신'
    $script:Scoop = Get-ScoopCmd
    if (-not $script:Scoop) { Add-Result 'Scoop 갱신' 'SKIP' 'Scoop 없음'; return }

    # (1) 실행 중 Scoop 앱 종료 후 갱신 ("still running" 오류 사전 방지)
    $run = @(Get-UpdateTargets -ExcludePids $ExcludePids | Where-Object { $_.Kind -eq 'scoop' })
    if ($run.Count -gt 0) {
        $names = (($run | ForEach-Object { $_.ProcName }) | Select-Object -Unique) -join ', '
        Write-Log ('  실행 중 Scoop 앱 종료 후 갱신: ' + $names) 'Yellow'
        $alive = Stop-UpdateTargets -Targets $run
        foreach ($t in $run) { $t.Stopped = $true; [void]$Targets.Add($t) }
        Add-Result 'scoop 대상 프로세스 종료' $(if (@($alive).Count -eq 0) { 'OK' } else { 'WARN' }) $(if (@($alive).Count -eq 0) { $names } else { '잔존: ' + (($alive | Select-Object -Unique) -join ', ') })
    }

    # (2) 본체 + 버킷 (scoop update 인자 없음 = Sync-Scoop + Sync-Bucket), 이후 앱 전체
    $a = Invoke-Native -Exe $script:Scoop -Arguments @('update') -TimeoutSec 900
    Add-Result 'scoop update (본체/버킷)' $(if ($a.Code -eq 0) { 'OK' } else { 'WARN' }) ("exit=$($a.Code)")
    $b = Invoke-Native -Exe $script:Scoop -Arguments @('update', '--all') -TimeoutSec 2400
    if ($b.Code -eq 0) { Add-Result 'scoop update --all (앱)' 'OK' 'exit=0' }
    else {
        $tail = (((@($b.Out) + @($b.Err)) | Where-Object { $_ } | Select-Object -Last 4) -join ' | ')
        Add-Result 'scoop update --all (앱)' 'WARN' ("exit=$($b.Code) $tail")
    }
    $st = Invoke-Native -Exe $script:Scoop -Arguments @('status') -TimeoutSec 180 -ReadOnly
    Write-Log ((@($st.Out) | Select-Object -Last 12) -join "`n") 'DarkGray'
}

function Step-HermesSystemUpdate {
    <# Hermes 갱신 + Desktop 재빌드. Desktop/게이트웨이/기타 세션을 먼저 종료하고,
       Hermes 세션 내부 실행이면 게이트웨이는 건드리지 않는다(자가 종료 가드). #>
    param([System.Collections.ArrayList]$Targets, [hashtable]$ExcludePids, [bool]$InsideHermes)
    Write-Hdr 'UPDATE-3. Hermes Agent 갱신 + Desktop 재빌드'
    Refresh-Path
    $hexe = Get-HermesExe
    if (-not $hexe) { Add-Result 'Hermes 갱신' 'SKIP' 'Hermes 미설치'; return }

    $cands = @(Get-UpdateTargets -ExcludePids $ExcludePids)
    $desk  = @($cands | Where-Object { $_.Kind -eq 'desktop' })
    $gw    = @($cands | Where-Object { $_.Kind -eq 'gateway' })
    $ses   = @($cands | Where-Object { $_.Kind -eq 'hermes' })

    # 게이트웨이: 외부 실행이고 프로세스가 실제로 있을 때만 정지
    if ($gw.Count -gt 0 -and -not $InsideHermes) {
        if ($DryRun) {
            Add-Result '게이트웨이 정지' 'OK' ('dry-run: 게이트웨이 정지 예정 (' + $gw.Count + ' 프로세스)')
        }
        else {
            Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('gateway', 'stop')) -TimeoutSec 120 | Out-Null
            $gone = $false; $aliveGw = @()
            foreach ($i in 1..6) {
                Start-Sleep -Seconds 2
                $aliveGw = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
                             Where-Object { $c = [string]$_.CommandLine; $c -match 'hermes_cli\.main' -and $c -match '\bgateway\b' -and -not $ExcludePids.ContainsKey([int]$_.ProcessId) })
                if ($aliveGw.Count -eq 0) { $gone = $true; break }
            }
            if (-not $gone) {
                foreach ($a in $aliveGw) { & "$env:SystemRoot\System32\taskkill.exe" /T /F /PID $a.ProcessId 2>&1 | Out-Null }
                Start-Sleep -Seconds 2
            }
            Add-Result '게이트웨이 정지' $(if ($gone) { 'OK' } else { 'WARN' }) $(if ($gone) { '갱신 후 재시작됨' } else { 'force-kill 시도됨 - 수동 확인' })
        }
        foreach ($t in $gw) { $t.Stopped = $true; [void]$Targets.Add($t) }
    }
    elseif ($gw.Count -gt 0) {
        Add-Result '게이트웨이 정지' 'SKIP' 'Hermes 세션 내부 실행 - 게이트웨이 유지 (자가 종료 가드). 갱신 후 외부 셸에서 "hermes gateway restart" 실행 필요'
    }

    # Hermes Desktop 종료 (재빌드 전 파일 잠금 해제)
    if ($desk.Count -gt 0) {
        $dnames = (($desk | ForEach-Object { $_.ProcName }) | Select-Object -Unique) -join ', '
        Write-Log ('  Hermes Desktop 종료 (' + $desk.Count + ' 프로세스): ' + $dnames) 'Yellow'
        $alive = Stop-UpdateTargets -Targets $desk
        foreach ($t in $desk) { $t.Stopped = $true; [void]$Targets.Add($t) }
        Add-Result 'Desktop 종료' $(if (@($alive).Count -eq 0) { 'OK' } else { 'WARN' }) $(if (@($alive).Count -eq 0) { '재빌드 후 재실행됨' } else { '잔존: ' + (($alive | Select-Object -Unique) -join ', ') })
    }
    # 기타 Hermes 인터랙티브 세션 (종료만, 재실행 안 함)
    if ($ses.Count -gt 0) {
        Write-Log ('  기타 Hermes 세션 ' + $ses.Count + ' 프로세스 종료 (재실행 대상 아님)') 'Yellow'
        [void](Stop-UpdateTargets -Targets $ses)
        foreach ($t in $ses) { $t.Stopped = $true; [void]$Targets.Add($t) }
        Add-Result '기타 Hermes 세션 종료' 'WARN' ([string]$ses.Count + ' 개 종료 - 인터랙티브 세션은 자동 재실행하지 않음')
    }

    # Hermes 갱신 (진행 상황은 콘솔에 노출)
    # 주의: hermes update 는 갱신 전 게이트웨이를 자체 정지한다("Stopping Windows gateway process(es)").
    # Hermes 세션 내부(조상 체인)에서 실행하면 그 정지 캐스케이드가 이 스크립트 트리까지 종료시킨다
    # (실측: 세션 내부 백그라운드 실행 exit -15, "previous update ... interrupted (last stage: snapshot)").
    # 따라서 내부 실행에서는 건너뛰고, 외부 터미널에서 Update-Hermes.bat 로 완전 갱신을 수행한다.
    if ($InsideHermes) {
        Add-Result 'hermes update' 'SKIP' 'Hermes 세션 내부 - hermes update 의 게이트웨이 정지 캐스케이드가 스크립트 트리를 종료시킬 수 있음. 외부 터미널에서 Update-Hermes.bat 실행 필요'
    }
    else {
        $code = Invoke-Interactive -Exe $hexe -Arguments (Get-HermesArgs @('update', '--yes'))
        Add-Result 'hermes update' $(if ($code -eq 0) { 'OK' } else { 'WARN' }) ("exit=$code")
    }

    # Desktop 셸 재빌드 (hermes update 는 Desktop 을 재빌드하지 않는다 - 필수)
    if ($Desktop -ne 'none') {
        $d = Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('desktop', '--build-only')) -TimeoutSec $script:Cfg.timeouts.desktopBuildSeconds
        if ($d.TimedOut) { Add-Result 'hermes desktop --build-only' 'FAIL' '타임아웃' }
        elseif ($d.Code -ne 0) {
            $tail = (((@($d.Out) + @($d.Err)) | Where-Object { $_ } | Select-Object -Last 3) -join ' | ')
            Add-Result 'hermes desktop --build-only' 'WARN' ("exit=$($d.Code) $tail")
        }
        else { Add-Result 'hermes desktop --build-only' 'OK' '재빌드 완료' }
    }
}

function Run-SystemUpdate {
    <# 전체 시스템 업데이트: winget -> scoop(본체/버킷/앱) -> hermes(+Desktop 재빌드) ->
       팀 구성 재적용(프로바이더/이미지/스킬/가드/플러그인/IeumOffice) -> 업데이트 전 실행 중이던 프로그램 재실행.
       'update' 모드와 동일한 루틴('systemupdate' 는 명시 별칭). #>
    Write-Hdr '전체 시스템 업데이트 (winget -> scoop -> Hermes -> 팀 구성 재적용 -> 재실행)'
    $wingetOn = $true; $scoopOn = $true; $hermesOn = $true; $restartOn = $true
    if ($script:Cfg.PSObject.Properties['systemUpdate']) {
        $su = $script:Cfg.systemUpdate
        if ($su.PSObject.Properties['winget']) { $wingetOn = [bool]$su.winget }
        if ($su.PSObject.Properties['scoop']) { $scoopOn = [bool]$su.scoop }
        if ($su.PSObject.Properties['hermes']) { $hermesOn = [bool]$su.hermes }
        if ($su.PSObject.Properties['restartRunning']) { $restartOn = [bool]$su.restartRunning }
    }
    $ctx = Get-SessionContext
    if ($ctx.InsideHermes) {
        Add-Result '자가 종료 가드' 'WARN' 'Hermes 세션 내부에서 실행 중 - 게이트웨이/조상 프로세스는 종료하지 않고 hermes update 단계는 건너뛴다(게이트웨이 정지 캐스케이드 방지). 완전한 갱신은 외부 터미널에서 Update-Hermes.bat 실행 필요'
    }
    $targets = New-Object System.Collections.ArrayList
    if ($wingetOn) { Step-WingetUpdate -Targets $targets -ExcludePids $ctx.ExcludePids }
    if ($scoopOn) { Step-ScoopSystemUpdate -Targets $targets -ExcludePids $ctx.ExcludePids }
    if ($hermesOn) { Step-HermesSystemUpdate -Targets $targets -ExcludePids $ctx.ExcludePids -InsideHermes $ctx.InsideHermes }
    # 팀 구성 수렴 (프로바이더 + 이미지 생성/편집 + 스킬 + 반복 루프 가드 + 팀 플러그인 + IeumOffice)
    Step-Provider
    Step-ImageGen
    Step-Skills
    Step-DegeneracyGuard
    Step-Plugins
    Step-IeumOffice
    if ($restartOn) { Restart-UpdateTargets -Targets $targets -HermesExe (Get-HermesExe) }
}

function Run-Check {
    Write-Hdr '점검 모드 (읽기 전용)'
    Step-Preflight
    $script:Scoop = Get-ScoopCmd
    if ($script:Scoop) {
        $v = Invoke-Native -Exe $script:Scoop -Arguments @('--version') -ReadOnly
        $m = @($v.Out) | Select-String -Pattern 'v\d+\.\d+(\.\d*)*' | Select-Object -First 1
        Add-Result 'Scoop' 'OK' $(if ($m) { $m.ToString().Trim() } else { '버전 미확인' })
        $bdirs = @(Get-ChildItem (Join-Path $env:USERPROFILE 'scoop\buckets') -Directory -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
        Add-Result '버킷' $(if ($bdirs.Count -gt 0) { 'OK' } else { 'WARN' }) ($bdirs -join ', ')
        $list = New-Object System.Collections.Generic.List[string]
        foreach ($n in $script:Cfg.profiles.core + $script:Cfg.profiles.minimal) { $list.Add($n) }
        if ($SetupProfile -in @('standard', 'cad')) { foreach ($n in $script:Cfg.profiles.standard) { $list.Add($n) } }
        if ($SetupProfile -eq 'cad') { foreach ($n in $script:Cfg.profiles.cad) { $list.Add($n) } }
        $miss = @($list | Where-Object { -not (Test-ScoopAppInstalled $_) })
        if ($miss.Count -gt 0) { Add-Result '미설치 Scoop 앱' 'WARN' ($miss -join ', ') }
        else { Add-Result 'Scoop 앱' 'OK' '프로파일 전체 설치됨' }
    }
    else { Add-Result 'Scoop' 'FAIL' '미설치' }

    Refresh-Path
    $bash = Get-BashPath
    Add-Result 'bash' $(if ($bash -and $bash.Kind -eq 'Git Bash') { 'OK' } elseif ($bash) { 'WARN' } else { 'FAIL' }) $(if ($bash) { "$($bash.Kind): $($bash.Path)" } else { '없음' })

    $hexe = Join-Path $env:LOCALAPPDATA 'hermes\bin\hermes.exe'
    if (Test-Path $hexe) {
        $v = Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('--version') -ReadOnly)
        Add-Result 'Hermes' 'OK' (((@($v.Out)) -join ' ') -replace '\s+', ' ')
        $st = Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('status') -ReadOnly -TimeoutSec 120)
        Add-Result 'hermes status' 'OK' ((@($st.Out) | Select-Object -First 3) -join ' / ')
        $mcp = Invoke-Native -Exe $hexe -Arguments (Get-HermesArgs @('mcp', 'list') -ReadOnly -TimeoutSec 120)
        Add-Result 'hermes mcp list' 'OK' ((@($mcp.Out) | Select-Object -Skip 1 -First 4) -join ' | ')
        $dsk = Join-Path $env:LOCALAPPDATA 'hermes\hermes-agent\apps\desktop\release\win-unpacked\Hermes.exe'
        Add-Result 'Desktop 아티팩트' $(if (Test-Path $dsk) { 'OK' } else { 'WARN' }) $dsk
        $gw = Get-ScheduledTask -TaskName 'Hermes_Gateway' -ErrorAction SilentlyContinue
        Add-Result 'Gateway 작업' $(if ($gw) { 'OK' } else { 'WARN' }) $(if ($gw) { $gw.State } else { 'Hermes_Gateway 미등록' })
    }
    else { Add-Result 'Hermes' 'FAIL' '미설치' }

    $pv = Get-ProviderConfig
    $hchk = Get-HermesExe
    if ($pv -and $hchk) {
        $g = Invoke-Native -Exe $hchk -Arguments (Get-HermesArgs @('config', 'get', 'model')) -ReadOnly -TimeoutSec 120
        Add-Result 'model 구성' 'OK' ((@($g.Out) | ForEach-Object { $_.Trim() }) -join ' ')
        $net = Test-ProviderGateway -Pv $pv
        Add-Result '게이트웨이' $(if ($net.Ok -and $net.HasModel) { 'OK' } elseif ($net.Ok) { 'WARN' } else { 'FAIL' }) ($net.Url + ' -> ' + $net.Detail)

        # 이미지 생성/편집 구성 점검 (읽기 전용)
        $ig = $null
        if ($script:Cfg.PSObject.Properties['imageGen']) { $ig = $script:Cfg.imageGen }
        if ($ig -and $ig.enabled) {
            $g2 = Invoke-Native -Exe $hchk -Arguments (Get-HermesArgs @('config', 'get', 'image_gen.provider')) -ReadOnly -TimeoutSec 120
            $got2 = ([string](@($g2.Out) | Select-Object -First 1)).Trim()
            Add-Result 'image_gen 구성' $(if ($got2 -eq [string]$ig.provider) { 'OK' } else { 'WARN' }) $(if ($got2) { $got2 } else { '미설정' })
        }
        $pdir = Join-Path $env:LOCALAPPDATA 'hermes\plugins\image_gen'
        Add-Result '이미지 플러그인' $(if (Test-Path -LiteralPath $pdir) { 'OK' } else { 'WARN' }) $pdir
        # 반복 루프 가드 구성 점검 (읽기 전용)
        $dg = $null
        if ($script:Cfg.PSObject.Properties['degeneracyGuard']) { $dg = $script:Cfg.degeneracyGuard }
        if ($dg -and $dg.enabled) {
            $gn = [string]$dg.plugin
            if (-not $gn) { $gn = 'degeneracy-guard' }
            $gm = Join-Path $env:LOCALAPPDATA ('hermes\plugins\' + $gn + '\plugin.yaml')
            Add-Result '가드 플러그인' $(if (Test-Path -LiteralPath $gm) { 'OK' } else { 'WARN' }) $(Join-Path $env:LOCALAPPDATA ('hermes\plugins\' + $gn))
            $ge = Invoke-Native -Exe $hchk -Arguments (Get-HermesArgs @('config', 'get', 'plugins.enabled')) -ReadOnly -TimeoutSec 120
            $geOn = ((@($ge.Out) -join "`n") -match ('(?m)^\s*-\s*' + [regex]::Escape($gn) + '\s*$'))
            Add-Result '가드 활성화' $(if ($geOn) { 'OK' } else { 'WARN' }) $(if ($geOn) { $gn + ' in plugins.enabled' } else { 'plugins.enabled 미등록' })
        }
        # 팀 표준 플러그인 구성 점검 (읽기 전용)
        $pl = $null
        if ($script:Cfg.PSObject.Properties['plugins']) { $pl = $script:Cfg.plugins }
        if ($pl -and $pl.enabled) {
            $pnames = @()
            if ($pl.PSObject.Properties['catalog']) { $pnames += @($pl.catalog | ForEach-Object { [string]$_ }) }
            if ($pl.PSObject.Properties['bundles']) { $pnames += @($pl.bundles | ForEach-Object { [string]$_ }) }
            $ge = Invoke-Native -Exe $hchk -Arguments (Get-HermesArgs @('config', 'get', 'plugins.enabled')) -ReadOnly -TimeoutSec 120
            $geTxt = (@($ge.Out) -join "`n")
            $missIns = @(); $missEn = @()
            foreach ($n in $pnames) {
                $np = Join-Path $env:LOCALAPPDATA ('hermes\plugins\' + ($n -replace '/', '\'))
                $hasMan = ((Test-Path -LiteralPath (Join-Path $np 'plugin.yaml')) -or (Test-Path -LiteralPath (Join-Path $np 'plugin.json')))
                if (-not $hasMan) { $missIns += $n; continue }
                if ($geTxt -notmatch ('(?m)^\s*-\s*' + [regex]::Escape($n) + '\s*$')) { $missEn += $n }
            }
            Add-Result '팀 플러그인 설치' $(if ($missIns.Count -eq 0) { 'OK' } else { 'WARN' }) $(if ($missIns.Count -eq 0) { [string]$pnames.Count + '개 설치됨' } else { '미설치: ' + ($missIns -join ', ') })
            Add-Result '팀 플러그인 활성화' $(if ($missEn.Count -eq 0) { 'OK' } else { 'WARN' }) $(if ($missEn.Count -eq 0) { 'plugins.enabled 전체 등록됨' } else { '미등록: ' + ($missEn -join ', ') })
        }
        # IeumOffice 점검 (읽기 전용)
        $iop = $null
        if ($script:Cfg.PSObject.Properties['ieumoffice']) { $iop = $script:Cfg.ieumoffice }
        if ($iop -and $iop.enabled) {
            $ioExe = $null
            foreach ($cand in @('C:\Program Files\IeumOffice\IeumOffice.exe', (Join-Path $env:LOCALAPPDATA 'Programs\IeumOffice\IeumOffice.exe'))) {
                if (Test-Path -LiteralPath $cand) { $ioExe = $cand; break }
            }
            if ($ioExe) {
                Add-Result 'IeumOffice 설치' 'OK' ((((Get-Item -LiteralPath $ioExe).VersionInfo.ProductVersion) -replace '^', 'v'))
            }
            else {
                Add-Result 'IeumOffice 설치' 'WARN' '실행 파일 미발견 (설치 미완료)'
            }
            $aiPath = Join-Path $env:APPDATA 'IeumOffice\ai-settings.json'
            if (Test-Path -LiteralPath $aiPath) {
                $okAi = $false; $aiDet = ''
                try {
                    $ai = Get-Content -LiteralPath $aiPath -Raw -Encoding UTF8 | ConvertFrom-Json
                    $okAi = ($ai.provider -eq 'custom') -and ($ai.media.imageProvider -eq 'custom') -and ($ai.media.providers.custom.baseUrl -eq [string]$script:Cfg.imageGen.baseUrl)
                    $aiDet = 'provider=' + $ai.provider + ', imageProvider=' + $ai.media.imageProvider
                }
                catch { $aiDet = '파싱 실패' }
                Add-Result 'IeumOffice AI 설정' $(if ($okAi) { 'OK' } else { 'WARN' }) ($aiPath + ' (' + $aiDet + ')')
            }
            else {
                Add-Result 'IeumOffice AI 설정' 'WARN' ($aiPath + ' 없음')
            }
        }
    }

    $sw = Get-ChildItem 'C:\Program Files\SOLIDWORKS Corp' -Directory -ErrorAction SilentlyContinue
    Add-Result 'SolidWorks' $(if ($sw) { 'OK' } else { 'WARN' }) $(if ($sw) { ($sw | Select-Object -First 3 -ExpandProperty Name) -join ', ' } else { '미설치' })
}

function Run-SyncConfig {
    <# 기 설치 PC용: 팀 표준 구성만 수렴한다(전체 업데이트 아님).
       순서 = 전체 업데이트의 '팀 구성 수렴' 블록과 동일: 프로바이더 -> 이미지 생성 -> 스킬 번들 -> 반복 루프 가드 -> 팀 플러그인 -> IeumOffice.
       winget/scoop/hermes 업데이트나 Desktop 재빌드는 수행하지 않는다. 멱등: 이미 반영된 항목은 SKIP.
       DryRun 은 Invoke-Native 의 전역 게이트([DRY] 계획 출력)로 보호된다. #>
    Write-Hdr '팀 표준 설정 재적용 (프로바이더/이미지/스킬/가드/플러그인/IeumOffice)'
    if (-not (Get-HermesExe)) { Add-Result '팀 구성' 'FAIL' 'hermes 실행 파일 없음 - Install-Hermes.bat(전체 설치)를 먼저 실행'; return }
    Step-Provider
    Step-ImageGen
    Step-Skills
    Step-DegeneracyGuard
    Step-Plugins
    Step-IeumOffice
}

function Show-Summary {
    Write-Hdr '결과 요약'
    $tbl = ($script:Results | Format-Table -AutoSize | Out-String -Width 200)
    Write-Host $tbl
    Add-Content -LiteralPath $script:LogFile -Value $tbl -Encoding UTF8
    $fail = @($script:Results | Where-Object { $_.Status -eq 'FAIL' }).Count
    $warn = @($script:Results | Where-Object { $_.Status -eq 'WARN' }).Count
    $dur  = (Get-Date) - $script:StartedAt
    Write-Log ("완료: FAIL {0} / WARN {1} / 소요 {2:N0}초" -f $fail, $warn, $dur.TotalSeconds) $(if ($fail -gt 0) { 'Red' } else { 'Green' })
    Write-Log "로그: $script:LogFile" 'Gray'
    if ($Mode -eq 'install' -and $fail -eq 0) {
        Write-Log ''
        Write-Log '다음 단계 (필수):' 'Cyan'
        Write-Log '  1) 새 터미널 열기 -> hermes --version' 'Gray'
        if (-not $Portal) { Write-Log '  2) hermes setup --portal     (모델 + Tool Gateway 로그인)' 'Gray' }
        else { Write-Log '  2) hermes chat -q "안녕"     (실전 연결 확인)' 'Gray' }
        Write-Log '  3) hermes doctor               (경고 0건 확인)' 'Gray'
        Write-Log '  4) Desktop 바로가기 실행 -> 사이드바에 CLI 세션/푸터 모델 확인' 'Gray'
    }
    if ($fail -gt 0) { exit 1 } else { exit 0 }
}

# ================================================================ 진입점
try {
    if ([string]::IsNullOrWhiteSpace($ConfigFile)) { $ConfigFile = Join-Path $PSScriptRoot 'hermes-setup.json' }
    if (-not (Test-Path $ConfigFile)) {
        Write-Log "설정 파일 없음: $ConfigFile  (동일 폴더에 hermes-setup.json 필요)" 'Red'
        exit 2
    }
    $script:Cfg = Get-Content -LiteralPath $ConfigFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $title = "Hermes Team Setup v1.4 | 모드=$Mode | 프로파일=$SetupProfile | Desktop=$Desktop | 채널=$Channel"
    if ($DryRun) { $title += ' | DRY-RUN(변경 없음)' }
    Write-Hdr $title
    Write-Log "설정: $ConfigFile" 'Gray'
    Write-Log "로그: $script:LogFile" 'Gray'

    switch ($Mode) {
        'install'      { Run-Install }
        'update'       { Run-SystemUpdate }
        'systemupdate' { Run-SystemUpdate }
        'provider'     { Step-Provider }
        'imagegen'     { Step-ImageGen; Step-Skills }
        'guards'       { Step-DegeneracyGuard }
        'plugins'      { Step-Plugins }
        'sync'         { Run-SyncConfig }
        'check'        { Run-Check }
    }
    Show-Summary
}
catch {
    Write-Log "치명적 오류: $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace 'DarkGray'
    exit 3
}
