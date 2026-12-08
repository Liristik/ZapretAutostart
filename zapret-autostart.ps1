<#
.SYNOPSIS
    Автопоиск zapret, проверка и автоподбор рабочей стратегии.

.DESCRIPTION
    Сам находит папку zapret (Desktop, Downloads, Documents, диски, папка рядом с exe),
    проверяет реальную связь с YouTube и Discord, при необходимости поднимает winws.
    Если текущая стратегия не пробивает YouTube — перебирает остальные и запоминает
    рабочую в конфиг рядом с exe. Умеет работать сторожем и ставиться в автозагрузку.

.PARAMETER ZapretPath
    Папка zapret. Если не указана — ищется автоматически.

.PARAMETER Strategy
    Конкретный .bat. Если не указан — берётся из конфига или подбирается.

.PARAMETER Rescan
    Забыть сохранённую стратегию и подобрать заново.

.PARAMETER CheckOnly
    Только проверить, ничего не запускать и не менять.

.PARAMETER Watch
    Работать постоянно: проверять каждые IntervalSeconds секунд.

.PARAMETER IntervalSeconds
    Интервал проверки в режиме -Watch. По умолчанию 300.

.PARAMETER InstallTask
    Зарегистрировать задачу в Планировщике (запуск при входе, права администратора).

.PARAMETER RemoveTask
    Удалить задачу из Планировщика.

.PARAMETER MaxProbes
    Сколько хостов проверять. По умолчанию 6.

.PARAMETER TimeoutSec
    Таймаут одной проверки в секундах. По умолчанию 6.

.PARAMETER Quiet
    Без вывода в консоль, только в лог.

.EXAMPLE
    .\zapret-autostart.ps1

.EXAMPLE
    .\zapret-autostart.ps1 -CheckOnly

.EXAMPLE
    .\zapret-autostart.ps1 -Rescan

.EXAMPLE
    .\zapret-autostart.ps1 -Watch -IntervalSeconds 300
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$ZapretPath = '',
    [string]$Strategy = '',
    [switch]$Rescan,
    [switch]$CheckOnly,
    [switch]$Watch,
    [int]$IntervalSeconds = 300,
    [switch]$InstallTask,
    [switch]$RemoveTask,
    [int]$MaxProbes = 6,
    [int]$TimeoutSec = 8,
    [switch]$Quiet,
    [string]$LogPath = '',
    [string]$ConfigPath = '',
    [string]$BaseDir = ''
)

$ErrorActionPreference = 'Stop'
$TaskName = 'ZapretAutostart'

# при запуске из exe папка скрипта — временная, поэтому база передаётся явно
if ([string]::IsNullOrWhiteSpace($BaseDir)) { $script:BaseDir = Split-Path -Parent $PSCommandPath }
else                                          { $script:BaseDir = $BaseDir }
if ([string]::IsNullOrWhiteSpace($LogPath))    { $script:LogFile    = Join-Path $script:BaseDir 'zapret-autostart.log' }
else                                           { $script:LogFile    = $LogPath }
if ([string]::IsNullOrWhiteSpace($ConfigPath)) { $script:ConfigFile = Join-Path $script:BaseDir 'zapret-autostart.cfg' }
else                                           { $script:ConfigFile = $ConfigPath }

$script:SweepCooldown = [datetime]::MinValue
$script:KnownGood = @()
$CriticalHosts = @('https://www.youtube.com', 'https://discord.com')

# любая непойманная ошибка должна попасть в лог, а не убить exe молча
trap {
    Write-Log ('Критическая ошибка: ' + $_.Exception.Message) 'Red'
    if (-not $Quiet) { Read-Host 'Enter для выхода' }
    exit 1
}

# ------------------------------------------------------------------ утилиты

function Write-Log {
    param([string]$Message, [string]$Color = 'Gray')
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
    if (-not $Quiet) {
        try { Write-Host $line -ForegroundColor $Color } catch { }
    }
    try { Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 } catch { }
}

function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal($id)).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
}

# ------------------------------------------------------------------ конфиг

function Read-Config {
    $cfg = @{ ZapretPath = ''; Strategy = ''; Known = @() }
    if (-not (Test-Path -LiteralPath $script:ConfigFile)) { return $cfg }
    foreach ($line in (Get-Content -LiteralPath $script:ConfigFile -ErrorAction SilentlyContinue)) {
        if ($line -match '^\s*ZapretPath\s*=\s*(.+?)\s*$') { $cfg.ZapretPath = $Matches[1] }
        elseif ($line -match '^\s*Strategy\s*=\s*(.+?)\s*$') { $cfg.Strategy = $Matches[1] }
        elseif ($line -match '^\s*Known\s*=\s*(.+?)\s*$') {
            $cfg.Known = @($Matches[1] -split '\s*;\s*' | Where-Object { $_ })
        }
    }
    return $cfg
}

function Save-Config {
    param([string]$Path2, [string]$Strategy2, [string[]]$Known2 = @())
    $lines = @(
        '# zapret-autostart: папка zapret, рабочая стратегия и те, что уже работали',
        ('ZapretPath=' + $Path2),
        ('Strategy=' + $Strategy2)
    )
    if ($Known2 -and $Known2.Count -gt 0) { $lines += ('Known=' + ($Known2 -join ';')) }
    try { Set-Content -LiteralPath $script:ConfigFile -Value $lines -Encoding UTF8 } catch { }
}

# стратегии, которые уже работали на этом ПК: их проверяем первыми
function Add-KnownStrategy {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return }
    $list = @($Name)
    foreach ($n in @($script:KnownGood)) {
        if ($n -ne $Name -and $list.Count -lt 5) { $list += $n }
    }
    $script:KnownGood = $list
}

function Save-State {
    param([string]$Strategy2)
    if ($Strategy2) { Add-KnownStrategy $Strategy2 }
    Save-Config -Path2 $ZapretPath -Strategy2 $Strategy2 -Known2 $script:KnownGood
}

# ------------------------------------------------------------------ поиск zapret

function Test-ZapretDir {
    param([string]$Dir)
    if ([string]::IsNullOrWhiteSpace($Dir)) { return $false }
    if (-not (Test-Path -LiteralPath $Dir)) { return $false }

    # признак zapret — winws.exe/winws2.exe, а не название папки
    foreach ($name in @('bin\winws2.exe', 'bin\winws.exe', 'winws2.exe', 'winws.exe')) {
        if (Test-Path -LiteralPath (Join-Path $Dir $name)) { return $true }
    }

    # другие сборки: любой winws*.exe в bin
    $bin = Join-Path $Dir 'bin'
    if (Test-Path -LiteralPath $bin) {
        $exe = Get-ChildItem -LiteralPath $bin -Filter 'winws*.exe' -File -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($exe) { return $true }
    }
    return $false
}

$script:SkipDirs = @('Windows', '$Recycle.Bin', 'System Volume Information', 'WinSxS',
    'node_modules', '.git', 'Temp', 'Installer', 'DriverStore', 'assembly')

function Find-ZapretHits {
    param([string]$Base, [int]$Depth = 2)

    $hits = New-Object System.Collections.Generic.List[string]
    if (-not (Test-Path -LiteralPath $Base)) { return $hits }
    if (Test-ZapretDir $Base) { $hits.Add((Resolve-Path -LiteralPath $Base).Path); return $hits }

    $queue = New-Object System.Collections.Generic.Queue[object]
    $queue.Enqueue(@($Base, 0))

    while ($queue.Count -gt 0) {
        if ((Get-Date) -gt $script:ScanDeadline) { break }

        $item = $queue.Dequeue()
        $dir = $item[0]
        $level = $item[1]

        foreach ($child in (Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue)) {
            if ($script:SkipDirs -contains $child.Name) { continue }

            # папка bin/lists/utils — часть zapret, а не сама сборка
            $isPart = ($child.Name -eq 'bin' -or $child.Name -eq 'lists' -or $child.Name -eq 'utils')

            if (-not $isPart -and (Test-ZapretDir $child.FullName)) {
                $hits.Add($child.FullName)
            }
            elseif ($level + 1 -lt $Depth) {
                $queue.Enqueue(@($child.FullName, $level + 1))
            }
        }
    }
    return $hits
}

function Get-ZapretScore {
    param([string]$Dir)
    $name = (Split-Path -Leaf $Dir).ToLower()
    $score = 0

    # главное — рабочая структура, а не название
    if (Test-Path -LiteralPath (Join-Path $Dir 'bin\winws2.exe')) { $score += 20 }
    elseif (Test-Path -LiteralPath (Join-Path $Dir 'bin\winws.exe')) { $score += 15 }
    elseif (Test-Path -LiteralPath (Join-Path $Dir 'winws2.exe')) { $score += 12 }
    elseif (Test-Path -LiteralPath (Join-Path $Dir 'winws.exe')) { $score += 10 }
    if (Test-Path -LiteralPath (Join-Path $Dir 'lists')) { $score += 6 }
    if (Test-Path -LiteralPath (Join-Path $Dir 'utils\targets.txt')) { $score += 5 }

    $bats = @(Get-ChildItem -LiteralPath $Dir -Filter '*.bat' -File -ErrorAction SilentlyContinue)
    if ($bats.Count -gt 0) { $score += 5 }
    if (Test-Path -LiteralPath (Join-Path $Dir 'general.bat')) { $score += 8 }

    # название — только как бонус
    if ($name -like 'zapret*') { $score += 8 }
    if ($name -like '*discord*') { $score += 4 }
    if ($name -like '*youtube*') { $score += 2 }

    try {
        $days = ((Get-Date) - (Get-Item -LiteralPath $Dir).LastWriteTime).TotalDays
        $score += [math]::Max(0, 5 - [int]($days / 30))
    } catch { }

    return $score
}

function Select-BestZapretDir {
    param([System.Collections.Generic.List[string]]$Hits)
    if (-not $Hits -or $Hits.Count -eq 0) { return $null }
    $best = $null
    $bestScore = -1
    foreach ($h in $Hits) {
        $s = Get-ZapretScore $h
        if ($s -gt $bestScore) { $bestScore = $s; $best = $h }
    }
    return $best
}

function Resolve-ZapretPath {
    param([string]$Hint)

    $cfg = Read-Config
    $script:ScanDeadline = (Get-Date).AddSeconds(60)

    # 1. явно указанный путь
    if (Test-ZapretDir $Hint) { return (Resolve-Path -LiteralPath $Hint).Path }
    # 2. сохранённый в конфиге
    if (Test-ZapretDir $cfg.ZapretPath) { return (Resolve-Path -LiteralPath $cfg.ZapretPath).Path }
    # 3. переменная окружения
    if (Test-ZapretDir $env:ZAPRET_PATH) { return (Resolve-Path -LiteralPath $env:ZAPRET_PATH).Path }

    $hits = New-Object System.Collections.Generic.List[string]

    # 4. рядом со скриптом / exe
    foreach ($h in (Find-ZapretHits -Base $script:BaseDir -Depth 3)) {
        if (-not $hits.Contains($h)) { $hits.Add($h) }
    }

    # 5. стандартные пользовательские папки
    $folders = New-Object System.Collections.Generic.List[string]
    foreach ($name in @('Desktop', 'MyDocuments', 'UserProfile')) {
        try { $f = [Environment]::GetFolderPath($name); if ($f) { $folders.Add($f) } } catch { }
    }
    foreach ($p in @((Join-Path $env:USERPROFILE 'Downloads'), $env:OneDrive,
                     (Join-Path $env:USERPROFILE 'OneDrive'), $env:LOCALAPPDATA, $env:APPDATA)) {
        if ($p -and $folders -notcontains $p) { $folders.Add($p) }
    }
    foreach ($f in $folders) {
        foreach ($h in (Find-ZapretHits -Base $f -Depth 2)) {
            if (-not $hits.Contains($h)) { $hits.Add($h) }
        }
    }

    if ($hits.Count -gt 0) {
        $best = Select-BestZapretDir -Hits $hits
        # нашли полноценную сборку (bin + lists + батники) — дальше не сканируем
        if ($best -and (Get-ZapretScore $best) -ge 40) { return $best }
    }

    # 6. корни дисков и частые каталоги
    foreach ($d in (Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue)) {
        if (-not $d.Root -or -not (Test-Path $d.Root)) { continue }
        foreach ($sub in @('', 'Downloads', 'Desktop', 'Games', 'Program Files', 'Program Files (x86)',
                           'ProgramData', 'Tools', 'Soft', 'Distr', 'Install', 'Загрузки')) {
            $base = if ($sub) { Join-Path $d.Root $sub } else { $d.Root }
            if (-not (Test-Path -LiteralPath $base)) { continue }
            foreach ($h in (Find-ZapretHits -Base $base -Depth 2)) {
                if (-not $hits.Contains($h)) { $hits.Add($h) }
            }
        }
    }

    return (Select-BestZapretDir -Hits $hits)
}

# ------------------------------------------------------------------ стратегии

function Get-StrategyCandidates {
    if (-not $ZapretPath) { return @() }

    $all = @(Get-ChildItem -LiteralPath $ZapretPath -Filter '*.bat' -File -ErrorAction SilentlyContinue)
    $usable = New-Object System.Collections.Generic.List[string]

    # стратегия — это .bat, который запускает winws/winws2 с --dpi-desync (1.10.x)
    # или --lua-desync (2.x). Так отсекаются меню вроде service.bat.
    foreach ($b in $all) {
        $txt = ''
        try { $txt = Get-Content -LiteralPath $b.FullName -Raw -Encoding Default -ErrorAction SilentlyContinue } catch { }
        if ($txt -and $txt -match '(?i)winws' -and
            ($txt -match '(?i)--dpi-desync' -or $txt -match '(?i)--lua-desync')) {
            $usable.Add($b.Name)
        }
    }

    if ($usable.Count -eq 0) {
        foreach ($b in $all) {
            if ($b.Name -notmatch '(?i)service|menu|install|uninstall|check') { $usable.Add($b.Name) }
        }
    }

    $names = @($usable)
    $ordered = New-Object System.Collections.Generic.List[string]
    $add = {
        param($n)
        if ($n -and ($names -contains $n) -and (-not $ordered.Contains($n))) { $ordered.Add($n) }
    }

    & $add 'general.bat'
    & $add 'general (ALT).bat'
    1..20 | ForEach-Object { & $add ("general (ALT{0}).bat" -f $_) }
    $names | Where-Object { $_ -like '*FAKE*' } | Sort-Object | ForEach-Object { & $add $_ }
    $names | Sort-Object | ForEach-Object { & $add $_ }

    return $ordered
}

# ------------------------------------------------------------------ проверки

function Get-WinwsProcess {
    $names = @('winws', 'winws2')
    foreach ($n in $names) {
        Get-Process -Name $n -ErrorAction SilentlyContinue | Where-Object {
            # без прав администратора Path у чужого процесса может не читаться
            if (-not $_.Path) { return $true }
            $_.Path.ToLower().StartsWith($ZapretPath.ToLower())
        }
    }
}

function Get-Probes {
    param([int]$Limit = 6)

    $list = New-Object System.Collections.Generic.List[string]
    foreach ($u in $CriticalHosts) { $list.Add($u) }

    $targetsFile = Join-Path $ZapretPath 'utils\targets.txt'
    if (Test-Path -LiteralPath $targetsFile) {
        foreach ($line in (Get-Content -LiteralPath $targetsFile -ErrorAction SilentlyContinue)) {
            if ($line -match '^\s*[\w]+\s*=\s*"(https://[^"]+)"') {
                $u = $Matches[1]
                if (-not $list.Contains($u)) { $list.Add($u) }
            }
        }
    }

    foreach ($u in @('https://youtu.be', 'https://i.ytimg.com', 'https://www.google.com', 'https://www.gstatic.com')) {
        if (-not $list.Contains($u)) { $list.Add($u) }
    }

    while ($list.Count -gt $Limit) { $list.RemoveAt($list.Count - 1) }
    return $list
}

function Test-OneUrl {
    param([string]$Url, [int]$Timeout = 6)

    Add-Type -AssemblyName System.Net.Http -ErrorAction SilentlyContinue
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

    $handler = New-Object System.Net.Http.HttpClientHandler
    $handler.AllowAutoRedirect = $false
    $handler.UseProxy = $false

    $client = New-Object System.Net.Http.HttpClient($handler)
    $client.Timeout = [System.Threading.Timeout]::InfiniteTimeSpan

    $sw = [Diagnostics.Stopwatch]::StartNew()
    $result = $null

    try {
        $task = $client.GetAsync($Url)

        if (-not $task.Wait($Timeout * 1000)) {
            $client.CancelPendingRequests()
            $result = [pscustomobject]@{ Url = $Url; Ok = $false; Detail = 'таймаут'; Ms = $sw.ElapsedMilliseconds }
        }
        elseif ($task.IsFaulted) {
            $ex = $task.Exception.GetBaseException()
            $result = [pscustomobject]@{ Url = $Url; Ok = $false; Detail = $ex.Message; Ms = $sw.ElapsedMilliseconds }
        }
        elseif ($task.IsCanceled) {
            $result = [pscustomobject]@{ Url = $Url; Ok = $false; Detail = 'отменено'; Ms = $sw.ElapsedMilliseconds }
        }
        else {
            $resp = $task.Result
            if ($null -eq $resp) {
                $result = [pscustomobject]@{ Url = $Url; Ok = $false; Detail = 'пустой ответ'; Ms = $sw.ElapsedMilliseconds }
            }
            else {
                $code = [int]$resp.StatusCode
                $ok = ($code -gt 0)   # любой реальный ответ = соединение прошло
                $result = [pscustomobject]@{ Url = $Url; Ok = $ok; Detail = ('HTTP ' + $code); Ms = $sw.ElapsedMilliseconds }
                $resp.Dispose()
            }
        }
    }
    catch {
        $msg = $_.Exception.Message
        if ($_.Exception.InnerException) { $msg = $_.Exception.InnerException.Message }
        $result = [pscustomobject]@{ Url = $Url; Ok = $false; Detail = $msg; Ms = $sw.ElapsedMilliseconds }
    }
    finally {
        $client.Dispose()
        $handler.Dispose()
    }

    return $result
}

function Test-Connectivity {
    $probes = Get-Probes -Limit $MaxProbes
    $results = @()

    foreach ($u in $probes) {
        $r = Test-OneUrl -Url $u -Timeout $TimeoutSec

        # критичные хосты перепроверяем один раз: одиночный таймаут — ещё не приговор
        if (-not $r.Ok -and ($CriticalHosts -contains $u)) {
            Start-Sleep -Milliseconds 800
            $retry = Test-OneUrl -Url $u -Timeout $TimeoutSec
            if ($retry.Ok) {
                $r = $retry
                Write-Log ('    повтор ' + ($u -replace '^https://', '') + ' прошёл')
            }
            else { $r = $retry }
        }

        $results += $r

        $mark = 'FAIL'
        $color = 'Red'
        if ($r.Ok) { $mark = 'OK  '; $color = 'Green' }
        $short = $u -replace '^https://', ''

        if (-not $Quiet) {
            Write-Host ('  {0} {1,-34} {2} ({3} ms)' -f $mark, $short, $r.Detail, $r.Ms) -ForegroundColor $color
        }
        else {
            $line = '    {0} {1} {2} ({3} ms)' -f $mark, $short, $r.Detail, $r.Ms
            Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -ErrorAction SilentlyContinue
        }
    }

    $total = $results.Count
    $ok = ($results | Where-Object { $_.Ok }).Count
    $yt = [bool]($results | Where-Object { $_.Url -like '*youtube.com*' -and $_.Ok })
    $dc = [bool]($results | Where-Object { $_.Url -like '*discord.com*' -and $_.Ok })
    $need = [math]::Ceiling($total * 0.5)
    if ($need -lt 1) { $need = 1 }

    [pscustomobject]@{
        Total     = $total
        Ok        = $ok
        Need      = $need
        YouTubeOk = $yt
        DiscordOk = $dc
        # главный критерий: живы и YouTube, и Discord
        Works     = ($yt -and $dc -and $ok -ge $need)
    }
}

# ------------------------------------------------------------------ действия

function Hide-WinwsWindow {
    try {
        Add-Type -Namespace Native -Name Win -MemberDefinition @'
[DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
'@ -ErrorAction SilentlyContinue
        foreach ($p in (@(Get-Process -Name 'winws' -ErrorAction SilentlyContinue) + @(Get-Process -Name 'winws2' -ErrorAction SilentlyContinue))) {
            if ($p.MainWindowHandle -ne 0) { [Native.Win]::ShowWindow($p.MainWindowHandle, 0) | Out-Null }
        }
    } catch { }
}

function Start-ZapretFile {
    param([string]$Name)

    $bat = Join-Path $ZapretPath $Name
    if (-not (Test-Path -LiteralPath $bat)) {
        throw ('Не найден файл стратегии: ' + $bat)
    }

    Write-Log ('Запускаю стратегию: ' + $Name) 'Yellow'
    $windowStyle = 'Minimized'
    if ($Quiet -or $Watch) { $windowStyle = 'Hidden' }
    Start-Process -FilePath 'cmd.exe' `
        -ArgumentList '/c', ('"' + $bat + '"') `
        -WorkingDirectory $ZapretPath `
        -WindowStyle $windowStyle | Out-Null
}

function Start-Zapret {
    $service = Get-Service -Name 'zapret' -ErrorAction SilentlyContinue
    if ($service) {
        Write-Log 'Найдена служба zapret — запускаю её.' 'Yellow'
        Start-Service -Name 'zapret'
        return
    }
    $name = $Strategy
    if (-not $name) {
        $cands = Get-StrategyCandidates
        if ($cands.Count -gt 0) { $name = $cands[0] } else { throw 'В папке zapret нет подходящих .bat' }
    }
    $script:Strategy = $name
    Start-ZapretFile -Name $name
}

function Stop-Zapret {
    $service = Get-Service -Name 'zapret' -ErrorAction SilentlyContinue
    if ($service) {
        Write-Log 'Останавливаю службу zapret.' 'Yellow'
        Stop-Service -Name 'zapret' -Force -ErrorAction SilentlyContinue
    }
    # Гасим все winws/winws2, а не только из текущей папки: иначе рядом
    # остаётся процесс из старой сборки и они мешают друг другу.
    $procs = @(Get-Process -Name 'winws', 'winws2' -ErrorAction SilentlyContinue)
    if ($procs) {
        $procs | Stop-Process -Force -ErrorAction SilentlyContinue
        Start-Sleep -Milliseconds 700
    }
}

function Wait-Winws {
    param([int]$Seconds = 12)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.Elapsed.TotalSeconds -lt $Seconds) {
        if (Get-WinwsProcess) { return $true }
        Start-Sleep -Milliseconds 400
    }
    return $false
}

function Invoke-StrategySweep {
    param([string]$SkipName = '')

    Write-Log 'Подбираю стратегию перебором...' 'Yellow'
    $all = @(Get-StrategyCandidates)
    if ($all.Count -eq 0) {
        Write-Log 'В папке zapret не найдено .bat со стратегиями.' 'Red'
        return $null
    }

    # порядок: сначала те, что уже работали на этом ПК, потом остальные
    $ordered = New-Object System.Collections.Generic.List[string]
    foreach ($n in @($script:KnownGood)) {
        if ($all -contains $n -and $n -ne $SkipName -and -not $ordered.Contains($n)) { $ordered.Add($n) }
    }
    foreach ($n in $all) {
        if ($n -ne $SkipName -and -not $ordered.Contains($n)) { $ordered.Add($n) }
    }
    $candidates = $ordered
    if ($SkipName) { Write-Log ('  стратегию "{0}" пропускаю: только что не сработала' -f $SkipName) 'Gray' }

    $best = $null
    $i = 0
    foreach ($name in $candidates) {
        $i++
        Write-Log ('[{0}/{1}] {2}' -f $i, $candidates.Count, $name) 'Yellow'
        Stop-Zapret
        try {
            Start-ZapretFile -Name $name
        }
        catch {
            Write-Log ('  не удалось запустить: ' + $_.Exception.Message) 'Red'
            continue
        }
        if (-not (Wait-Winws -Seconds 12)) {
            Write-Log '  winws не появился, пропускаю' 'Red'
            continue
        }
        Start-Sleep -Seconds 2
        Hide-WinwsWindow
        $r = Test-Connectivity
        $yt = if ($r.YouTubeOk) { 'да' } else { 'нет' }
        $dc = if ($r.DiscordOk) { 'да' } else { 'нет' }
        Write-Log ('  {0}/{1}, youtube={2}, discord={3}' -f $r.Ok, $r.Total, $yt, $dc) $(if ($r.Works) { 'Green' } else { 'Gray' })

        if ($r.Works) {
            $script:Strategy = $name
            Save-State -Strategy2 $name
            Write-Log ('Рабочая стратегия найдена и сохранена: ' + $name) 'Green'
            return $r
        }

        if (-not $best -or $r.Ok -gt $best.Ok) {
            $best = [pscustomobject]@{ Name = $name; Ok = $r.Ok; Total = $r.Total }
        }
    }

    if ($best) {
        Write-Log ('Ни одна стратегия не дала ютуб+дискорд. Лучшая: {0} ({1}/{2})' -f $best.Name, $best.Ok, $best.Total) 'Red'
        $script:Strategy = $best.Name
        Save-State -Strategy2 $best.Name
    }
    else {
        Write-Log 'Подобрать стратегию не удалось.' 'Red'
    }
    return $null
}

function Invoke-Cycle {
    Write-Log '--- проверка ---'

    if (-not (Test-ZapretDir $ZapretPath)) {
        $found = Resolve-ZapretPath -Hint $ZapretPath
        if (-not $found) {
            Write-Log 'Папка zapret не найдена. Положи её рядом с exe или на рабочий стол.' 'Red'
            return [pscustomobject]@{ Total = 0; Ok = 0; Need = 1; YouTubeOk = $false; DiscordOk = $false; Works = $false; NoZapret = $true }
        }
        $script:ZapretPath = $found
    }

    $proc = Get-WinwsProcess
    $running = [bool]$proc
    $anyWinws = [bool](@(Get-Process -Name 'winws' -ErrorAction SilentlyContinue) + @(Get-Process -Name 'winws2' -ErrorAction SilentlyContinue))
    if ($running) { Write-Log ('winws запущен (PID {0}). Проверяю связь...' -f $proc[0].Id) }
    elseif ($anyWinws) { Write-Log 'winws/winws2 запущен из другой папки. Проверяю связь...' 'Yellow' }
    else          { Write-Log 'winws/winws2 не запущен. Проверяю связь как есть...' 'Yellow' }

    $check = Test-Connectivity
    $stateText = 'не работает'
    if ($check.Works) { $stateText = 'работает' }
    Write-Log ('Связь: {0} из {1}, youtube={2}, discord={3} -> {4}' -f
        $check.Ok, $check.Total,
        $(if ($check.YouTubeOk) { 'да' } else { 'нет' }),
        $(if ($check.DiscordOk) { 'да' } else { 'нет' }),
        $stateText) $(if ($check.Works) { 'Green' } else { 'Red' })

    if ($CheckOnly) { return $check }

    if ($running -and $check.Works) {
        Write-Log 'Всё в порядке, ничего не делаю.' 'Green'
        return $check
    }

    # работает процесс из другой папки (старая сборка) — заменяем своим
    if ($anyWinws -and -not $running) {
        Write-Log 'winws/winws2 запущен из другой папки — останавливаю и запускаю из текущей.' 'Yellow'
        Stop-Zapret
        Start-Sleep -Seconds 1
    }

    if ($running -and -not $check.Works) {
        # Одиночный таймаут одного хоста не повод перезапускать zapret:
        # сначала перепроверяем, иначе получаем лишние рестарты ночью.
        Write-Log 'Проверка не прошла — перепроверяю перед перезапуском...' 'Gray'
        Start-Sleep -Seconds 4
        $retry = Test-Connectivity
        if ($retry.Works) {
            Write-Log ('Повторная проверка прошла ({0} из {1}), перезапуск не нужен.' -f
                $retry.Ok, $retry.Total) 'Green'
            Save-State -Strategy2 $Strategy
            return $retry
        }
        Write-Log 'Процесс zapret работает, но YouTube/Discord не открываются. Перезапускаю.' 'Yellow'
        Stop-Zapret
        Start-Sleep -Seconds 1
    }

    try {
        Start-Zapret
    }
    catch {
        Write-Log ('Ошибка запуска: ' + $_.Exception.Message) 'Red'
        return $check
    }

    if (-not (Wait-Winws -Seconds 12)) {
        Write-Log 'winws не появился за 12 секунд. Проверь права администратора.' 'Red'
        return $check
    }
    Start-Sleep -Seconds 2
    Hide-WinwsWindow

    $after = Test-Connectivity
    if ($after.Works) {
        Save-State -Strategy2 $Strategy
        Write-Log ('Готово: youtube и discord работают ({0} из {1} хостов).' -f $after.Ok, $after.Total) 'Green'
        return $after
    }

    Write-Log ('Стратегия "{0}" не пробивает всё: {1} из {2}.' -f $Strategy, $after.Ok, $after.Total) 'Yellow'

    # второй шанс: один сбой YouTube не повод перебирать все стратегии заново
    Write-Log '  перепроверяю через 4 секунды...' 'Gray'
    Start-Sleep -Seconds 4
    $again = Test-Connectivity
    if ($again.Works) {
        Write-Log ('Повторная проверка прошла: "{0}" работает, перебор не нужен.' -f $Strategy) 'Green'
        Save-State -Strategy2 $Strategy
        return $again
    }

    # перебор не чаще одного раза в 30 минут
    if ((Get-Date) -lt $script:SweepCooldown) {
        Write-Log 'Перебор стратегий недавно уже был, жду.' 'Yellow'
        return $after
    }
    $script:SweepCooldown = (Get-Date).AddMinutes(30)

    $swept = Invoke-StrategySweep -SkipName $Strategy
    if ($swept -and $swept.Works) {
        Write-Log ('Готово: youtube и discord работают ({0} из {1} хостов).' -f $swept.Ok, $swept.Total) 'Green'
        return $swept
    }
    return $after
}

# ------------------------------------------------------------------ задача

function Install-StartupTask {
    if (-not (Test-Admin)) {
        Write-Log 'Для установки задачи нужны права администратора.' 'Red'
        return
    }

    # ps2exe-обёртка запускает скрипт дочерним процессом и теряет ключи,
    # поэтому задачу ставим на сам .ps1, а exe оставляем для ручного запуска.
    $ps1 = Join-Path $script:BaseDir 'zapret-autostart.ps1'
    $exe = Join-Path $script:BaseDir 'ZapretAutostart.exe'
    if (Test-Path -LiteralPath $ps1) {
        $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
            -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "' + $ps1 + '" -Watch -Quiet -IntervalSeconds ' + $IntervalSeconds) `
            -WorkingDirectory $script:BaseDir
    }
    else {
        $action = New-ScheduledTaskAction -Execute $exe `
            -Argument ('-Watch -Quiet -IntervalSeconds ' + $IntervalSeconds) `
            -WorkingDirectory $script:BaseDir
    }

    $trigger = New-ScheduledTaskTrigger -AtLogOn
    try { $trigger.Delay = 'PT30S' } catch { }

    $principal = New-ScheduledTaskPrincipal -UserId ('{0}\{1}' -f $env:USERDOMAIN, $env:USERNAME) `
        -LogonType Interactive -RunLevel Highest

    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries -StartWhenAvailable `
        -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -MultipleInstances IgnoreNew `
        -RestartCount 3 -RestartInterval (New-TimeSpan -Minutes 5)

    Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
        -Principal $principal -Settings $settings -Force | Out-Null

    Write-Log ('Задача "' + $TaskName + '" зарегистрирована: запуск при входе, права администратора.') 'Green'
}

function Remove-StartupTask {
    if (-not (Test-Admin)) {
        Write-Log 'Для удаления задачи нужны права администратора.' 'Red'
        return
    }
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
    Write-Log ('Задача "' + $TaskName + '" удалена.') 'Green'
}

function Invoke-Elevated {
    $parts = @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', ('"' + $PSCommandPath + '"'),
        '-MaxProbes', $MaxProbes,
        '-TimeoutSec', $TimeoutSec
    )
    if ($ZapretPath)  { $parts += @('-ZapretPath', ('"' + $ZapretPath + '"')) }
    if ($Strategy)    { $parts += @('-Strategy', ('"' + $Strategy + '"')) }
    if ($Rescan)      { $parts += '-Rescan' }
    if ($CheckOnly)   { $parts += '-CheckOnly' }
    if ($Watch)       { $parts += @('-Watch', '-IntervalSeconds', $IntervalSeconds) }
    if ($InstallTask) { $parts += '-InstallTask' }
    if ($RemoveTask)  { $parts += '-RemoveTask' }
    if ($Quiet)       { $parts += '-Quiet' }
    if ($LogPath)     { $parts += @('-LogPath', ('"' + $LogPath + '"')) }
    if ($ConfigPath)  { $parts += @('-ConfigPath', ('"' + $ConfigPath + '"')) }
    if ($BaseDir)     { $parts += @('-BaseDir', ('"' + $BaseDir + '"')) }

    Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $parts | Out-Null
}

# ------------------------------------------------------------------ main

Write-Log '==================== zapret-autostart ===================='

# --- один сторож на ПК -------------------------------------------------
# Прошлые версии оставляли висящие экземпляры скрипта: они работали по
# старому конфигу и поднимали второй winws. Закрываем их, оставляя только себя.
try {
    $me = $PID
    $stale = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
        Where-Object {
            $_.ProcessId -ne $me -and $_.CommandLine -and
            $_.CommandLine -match 'zapret-autostart\.ps1'
        })
    if ($stale.Count -gt 0) {
        Write-Log ('Закрываю старые экземпляры сторожа: ' + (($stale | ForEach-Object { $_.ProcessId }) -join ', ')) 'Yellow'
        foreach ($s in $stale) { Stop-Process -Id $s.ProcessId -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Seconds 1
    }
}
catch { }

# Остались процессы от старой сборки или второй экземпляр — гасим все,
# дальше цикл поднимет нужный. Иначе winws и winws2 одновременно ломают друг друга.
$allZapret = @(Get-Process -Name 'winws', 'winws2' -ErrorAction SilentlyContinue)
if ($allZapret.Count -gt 1) {
    Write-Log ('Найдено несколько процессов zapret ({0}) — останавливаю все и запускаю заново.' -f $allZapret.Count) 'Yellow'
    Stop-Zapret
    Start-Sleep -Seconds 2
}

# 1. папка zapret
$cfg = Read-Config
$script:KnownGood = @($cfg.Known)
if (-not $Rescan) {
    if (-not (Test-ZapretDir $ZapretPath) -and (Test-ZapretDir $cfg.ZapretPath)) { $ZapretPath = $cfg.ZapretPath }
}
if (-not (Test-ZapretDir $ZapretPath)) {
    $found = Resolve-ZapretPath -Hint $ZapretPath
    if ($found) {
        $ZapretPath = $found
        Write-Log ('Найдена папка zapret: ' + $ZapretPath) 'Green'
    }
    else {
        Write-Log 'Папка zapret не найдена автоматически.' 'Red'
        if (-not $Quiet) {
            Write-Host ''
            Write-Host 'Автопоиск не нашёл zapret.' -ForegroundColor Yellow
            Write-Host 'Укажи папку, где лежат general.bat и bin\winws.exe/winws2.exe.' -ForegroundColor Yellow
            Write-Host 'Можно перетащить папку в это окно и нажать Enter.' -ForegroundColor Yellow
            while ($true) {
                $line = Read-Host 'Путь к папке zapret (пусто — выход)'
                if ([string]::IsNullOrWhiteSpace($line)) { break }
                $line = $line.Trim().Trim('"').Trim("'").Trim()
                if (Test-ZapretDir $line) {
                    $ZapretPath = (Resolve-Path -LiteralPath $line).Path
                    Write-Log ('Указана папка: ' + $ZapretPath) 'Green'
                    break
                }
                Write-Host 'В этой папке нет bin\winws.exe/winws2.exe. Ещё раз.' -ForegroundColor Red
            }
        }
        if (-not (Test-ZapretDir $ZapretPath)) {
            Write-Log 'Папка zapret не найдена. Положи её рядом с exe или запусти exe с путём к папке.' 'Red'
            if (-not $Quiet) { Read-Host 'Enter для выхода' }
            exit 2
        }
    }
}
$ZapretPath = (Resolve-Path -LiteralPath $ZapretPath).Path
$script:ZapretPath = $ZapretPath
Write-Log ('Папка zapret: ' + $ZapretPath)

# запоминаем путь, чтобы при следующем запуске не искать заново
if ($cfg.ZapretPath -ne $ZapretPath) {
    Save-Config -Path2 $ZapretPath -Strategy2 $cfg.Strategy -Known2 $cfg.Known
}

# 2. стратегия
if ($Rescan) { $Strategy = '' }
if (-not $Strategy -and -not $Rescan -and $cfg.Strategy) { $Strategy = $cfg.Strategy }
if ($Strategy -and -not (Test-Path -LiteralPath (Join-Path $ZapretPath $Strategy))) {
    Write-Log ('Стратегия "' + $Strategy + '" не найдена в папке, буду подбирать.') 'Yellow'
    $Strategy = ''
}
if ($Strategy) {
    Write-Log ('Помню прошлую стратегию: ' + $Strategy + ' — проверяю её первой.') 'Green'
}
if ($script:KnownGood.Count -gt 0) {
    Write-Log ('Уже работали: ' + ($script:KnownGood -join ', '))
}

if ($RemoveTask) {
    if (-not (Test-Admin)) { Invoke-Elevated; exit }
    Remove-StartupTask
    if (-not $Quiet) { Read-Host 'Enter для выхода' }
    exit 0
}

if ($InstallTask) {
    if (-not (Test-Admin)) { Invoke-Elevated; exit }
    Install-StartupTask
    if (-not $Quiet) { Read-Host 'Enter для выхода' }
    exit 0
}

# ниже нужны права администратора (WinDivert), но -CheckOnly работает и без них
if (-not $CheckOnly -and -not (Test-Admin)) {
    Write-Log 'Нужны права администратора (WinDivert). Запрашиваю UAC...' 'Yellow'
    Invoke-Elevated
    exit
}

# стартовая стратегия: сначала та, что работала в прошлый раз, потом уже первая из списка
if (-not $Strategy) {
    $cands = @(Get-StrategyCandidates)
    $pick = $null
    foreach ($n in @($script:KnownGood)) { if ($cands -contains $n) { $pick = $n; break } }
    if (-not $pick -and $cands.Count -gt 0) { $pick = $cands[0] }
    if ($pick) {
        $Strategy = $pick
        Write-Log ('Стартовая стратегия: ' + $pick)
    }
}

try {
    if ($Watch) {
        Write-Log ('Режим наблюдения, интервал ' + $IntervalSeconds + ' с.')
        while ($true) {
            Invoke-Cycle | Out-Null
            Start-Sleep -Seconds $IntervalSeconds
        }
    }
    else {
        Invoke-Cycle | Out-Null
    }
}
catch {
    Write-Log ('Ошибка: ' + $_.Exception.Message) 'Red'
}
finally {
    if (-not $Quiet -and -not $Watch) { Read-Host 'Enter для выхода' }
}


