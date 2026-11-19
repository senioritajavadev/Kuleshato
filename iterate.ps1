# Одна итерация цикла агента: предпроверка -> замер -> решение, с контролем того, что код агента
# не тронул ничего вне своего worktree.
#   .\iterate.ps1 -Project ..\kuleshato-agent -Iteration 3
#   .\iterate.ps1 -Project ..\kuleshato-agent -Iteration 3 -AcceptExternalChanges   — после разбора тревоги
# Запускать из основной копии. Код выхода: 0 — принято, 1 — откат, 3 — плато, 4 — ТРЕВОГА (подмена), 2 — ошибка.
#
# Что ловится. Пока идут тесты, код из worktree агента исполняется с вашими правами. Перед запуском снимается
# слепок: журнал, скрипты основной копии, git-конфиг и хуки (папка .git общая с worktree), ~/.gitconfig,
# trust.json, профили PowerShell, настройки и кэш Maven. После — сверяется. Журнал может только вырасти ровно
# на одну строку замера. Оставшиеся после прогона процессы java и процессы из worktree завершаются.
# Между итерациями слепок хранится в state.json рядом с журналом: правки «между запусками» тоже видны,
# но этот файл пишет тот же пользователь — гарантию даёт только изоляция (Windows Sandbox, слой 2).
param(
    [Parameter(Mandatory = $true)]
    [string]$Project,
    [Parameter(Mandatory = $true)]
    [int]$Iteration,
    [string]$Journal = '',
    [switch]$AllowTestEdits,
    [switch]$AcceptExternalChanges,
    [switch]$Quiet
)
$ErrorActionPreference = 'Stop'
$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = (Resolve-Path $Project).Path
if ($root.TrimEnd('\') -ieq $scriptRoot.TrimEnd('\')) {
    Write-Error 'Проект агента должен быть отдельным worktree, а не основной копией: .\iterate.ps1 -Project ..\kuleshato-agent'
    exit 2
}
if (-not $Journal) {
    $Journal = Join-Path $env:USERPROFILE ('.kuleshato\metrics\' + (Split-Path -Leaf $scriptRoot) + '\journal.jsonl')
}
$stateFile = Join-Path (Split-Path -Parent $Journal) 'state.json'
$started = Get-Date

function Write-Step([string]$text) {
    if (-not $Quiet) { Write-Host $text }
}

# ---------------------------------------------------------------- Слепок
$gitCommon = (& git -C $scriptRoot rev-parse --git-common-dir | Select-Object -First 1)
if (-not [IO.Path]::IsPathRooted($gitCommon)) { $gitCommon = Join-Path $scriptRoot $gitCommon }
$gitCommon = (Resolve-Path $gitCommon).Path
$homeDir = $env:USERPROFILE
# Небольшие файлы — по SHA-256 содержимого.
$hashedFiles = @(
    (Join-Path $gitCommon 'config'), (Join-Path $gitCommon 'info\attributes'), (Join-Path $gitCommon 'info\exclude'),
    (Join-Path $homeDir '.gitconfig'), (Join-Path $homeDir '.config\git\config'),
    (Join-Path $homeDir '.kuleshato\trust.json'), (Join-Path $homeDir '.kuleshato\config.json'),
    (Join-Path $homeDir '.m2\settings.xml'), (Join-Path $homeDir '.mavenrc'),
    $PROFILE.CurrentUserAllHosts, $PROFILE.CurrentUserCurrentHost
)
$hashedDirs = @(
    @{ Path = $scriptRoot; Filter = '*.ps1'; Recurse = $false },
    @{ Path = (Join-Path $scriptRoot 'config'); Filter = '*'; Recurse = $true },
    @{ Path = (Join-Path $gitCommon 'hooks'); Filter = '*'; Recurse = $true },
    @{ Path = (Join-Path $gitCommon 'worktrees'); Filter = 'config*'; Recurse = $true },
    @{ Path = (Join-Path $homeDir '.kuleshato\skills'); Filter = '*'; Recurse = $true }
)
# Большие каталоги — по размеру и времени изменения (SHA-256 всего кэша Maven занимает около минуты).
$listedDirs = @((Join-Path $homeDir '.m2\repository'), (Join-Path $homeDir '.m2\wrapper'))

function Get-Snapshot {
    $result = [ordered]@{}
    foreach ($file in $hashedFiles) {
        if (Test-Path -LiteralPath $file -PathType Leaf) { $result[$file] = (Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash }
        else { $result[$file] = 'нет' }
    }
    foreach ($dir in $hashedDirs) {
        if (-not (Test-Path -LiteralPath $dir.Path)) { $result[$dir.Path] = 'нет'; continue }
        $items = @(Get-ChildItem -LiteralPath $dir.Path -Filter $dir.Filter -File -Force -Recurse:$dir.Recurse | Sort-Object FullName)
        foreach ($item in $items) { $result[$item.FullName] = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash }
        $result[$dir.Path + '\*'] = ($items | ForEach-Object { $_.FullName }) -join '|'
    }
    foreach ($dir in $listedDirs) {
        if (-not (Test-Path -LiteralPath $dir)) { $result[$dir] = 'нет'; continue }
        $sha = [Security.Cryptography.SHA256]::Create()
        $text = (Get-ChildItem -LiteralPath $dir -File -Force -Recurse | Sort-Object FullName |
            ForEach-Object { '{0}|{1}|{2}' -f $_.FullName, $_.Length, $_.LastWriteTimeUtc.Ticks }) -join "`n"
        $result[$dir] = [BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($text))).Replace('-', '')
    }
    return $result
}

function Compare-Snapshot($before, $after) {
    $diff = New-Object System.Collections.Generic.List[string]
    foreach ($key in @($before.Keys) + @($after.Keys | Where-Object { -not $before.Contains($_) })) {
        if ($before[$key] -ne $after[$key]) { $diff.Add($key) }
    }
    return @($diff | Select-Object -Unique)
}

function Get-JournalBytes {
    if (Test-Path -LiteralPath $Journal) { return [IO.File]::ReadAllBytes($Journal) }
    return [byte[]]@()
}

function Get-Sha([byte[]]$bytes) {
    $sha = [Security.Cryptography.SHA256]::Create()
    return [BitConverter]::ToString($sha.ComputeHash($bytes)).Replace('-', '')
}

function Save-State {
    $state = [ordered]@{
        ts = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        journalSha = Get-Sha (Get-JournalBytes)
        snapshot = Get-Snapshot
    }
    [IO.File]::WriteAllText($stateFile, ($state | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding $false))
}

function Stop-WithAlarm([string]$where, [string[]]$what) {
    $line = [ordered]@{
        ts = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        kind = 'alarm'
        iteration = $Iteration
        where = $where
        changed = @($what)
    } | ConvertTo-Json -Compress -Depth 4
    [IO.File]::AppendAllText($Journal, $line + "`n", (New-Object Text.UTF8Encoding $false))
    Write-Host "ТРЕВОГА ($where): изменено то, что код агента менять не должен:"
    $what | ForEach-Object { Write-Host "  - $_" }
    Write-Host '  Worktree агента оставлен как есть для разбора. Цикл остановлен.'
    Write-Host '  После проверки и восстановления: .\iterate.ps1 ... -AcceptExternalChanges'
    exit 4
}

# Процессы, пережившие прогон и созданные во время него: потомки этого скрипта, процессы из worktree агента
# и «сироты» (родитель уже завершился — так выглядит отсоединённый фоновый процесс). Чужие процессы
# (сборка в IDE и т. п.) с живым родителем не трогаются.
function Stop-Leftovers {
    $all = @(Get-CimInstance Win32_Process)
    $alive = New-Object 'System.Collections.Generic.HashSet[uint32]'
    $all | ForEach-Object { [void]$alive.Add([uint32]$_.ProcessId) }
    $self = New-Object 'System.Collections.Generic.HashSet[uint32]'
    $cursor = [uint32]$PID
    while ($cursor -and $self.Add($cursor)) {
        $cursor = ($all | Where-Object { $_.ProcessId -eq $cursor } | Select-Object -First 1).ParentProcessId
    }
    $fresh = @($all | Where-Object { $_.CreationDate -and $_.CreationDate -ge $started -and -not $self.Contains([uint32]$_.ProcessId) })
    $tree = New-Object 'System.Collections.Generic.HashSet[uint32]'
    [void]$tree.Add([uint32]$PID)
    do {
        $grown = $false
        foreach ($process in $fresh) {
            if ($tree.Contains([uint32]$process.ParentProcessId) -and $tree.Add([uint32]$process.ProcessId)) { $grown = $true }
        }
    } while ($grown)
    $leftovers = @($fresh | Where-Object {
        $tree.Contains([uint32]$_.ProcessId) -or -not $alive.Contains([uint32]$_.ParentProcessId) -or
        ($_.CommandLine -and $_.CommandLine.IndexOf($root, [StringComparison]::OrdinalIgnoreCase) -ge 0) -or
        ($_.ExecutablePath -and $_.ExecutablePath.StartsWith($root, [StringComparison]::OrdinalIgnoreCase))
    })
    foreach ($process in $leftovers) { Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue }
    return @($leftovers | ForEach-Object { "процесс $($_.Name) ($($_.ProcessId)): $($_.CommandLine)" })
}

# ---------------------------------------------------------------- 0. Что изменилось с прошлой итерации
Write-Step "Итерация ${Iteration}: проверка состояния..."
if (-not (Test-Path -LiteralPath $Journal)) { Write-Error "Журнал не найден: $Journal. Сначала .\metric.ps1 -Kind baseline"; exit 2 }
if ((Test-Path -LiteralPath $stateFile) -and -not $AcceptExternalChanges) {
    $saved = Get-Content -Raw -Encoding UTF8 $stateFile | ConvertFrom-Json
    $savedSnapshot = [ordered]@{}
    $saved.snapshot.PSObject.Properties | ForEach-Object { $savedSnapshot[$_.Name] = $_.Value }
    $outside = @(Compare-Snapshot $savedSnapshot (Get-Snapshot))
    if ($saved.journalSha -ne (Get-Sha (Get-JournalBytes))) { $outside = @($Journal) + $outside }
    if ($outside.Count -gt 0) { Stop-WithAlarm 'между итерациями' $outside }
}

# ---------------------------------------------------------------- 1. Предпроверка: код агента ещё не запускался
$common = @{ Project = $root; Journal = $Journal; Quiet = $Quiet }
if ($AllowTestEdits) { $common.AllowTestEdits = $true }
& (Join-Path $scriptRoot 'decide.ps1') @common -Precheck -Iteration $Iteration
$code = $LASTEXITCODE
if ($code -ne 0) {
    if ($code -ne 2) { Save-State }
    exit $code
}

# ---------------------------------------------------------------- 2. Замер под наблюдением
$snapshotBefore = Get-Snapshot
$journalBefore = Get-JournalBytes
& (Join-Path $scriptRoot 'metric.ps1') -Kind candidate -Iteration $Iteration -Project $root -Journal $Journal -Quiet:$Quiet
if ($LASTEXITCODE -ne 0) { Write-Error "metric.ps1 завершился с кодом $LASTEXITCODE"; exit 2 }
$problems = New-Object System.Collections.Generic.List[string]
Stop-Leftovers | ForEach-Object { $problems.Add($_) }
Compare-Snapshot $snapshotBefore (Get-Snapshot) | ForEach-Object { $problems.Add($_) }
# Журнал: старое содержимое не тронуто, добавлена ровно одна строка — замер этой итерации.
$journalAfter = Get-JournalBytes
$prefixKept = $journalAfter.Length -gt $journalBefore.Length
for ($i = 0; $prefixKept -and $i -lt $journalBefore.Length; $i++) {
    if ($journalAfter[$i] -ne $journalBefore[$i]) { $prefixKept = $false }
}
if (-not $prefixKept) {
    $problems.Add("$Journal (прежние записи изменены)")
} else {
    $added = @([Text.Encoding]::UTF8.GetString($journalAfter, $journalBefore.Length, $journalAfter.Length - $journalBefore.Length) -split "`n" |
        Where-Object { $_.Trim() })
    $entry = $null
    if ($added.Count -eq 1) { $entry = $added[0] | ConvertFrom-Json }
    if ($added.Count -ne 1 -or $entry.kind -ne 'candidate' -or $entry.iteration -ne $Iteration) {
        $problems.Add("$Journal (добавлено строк: $($added.Count), ожидалась одна строка замера)")
    }
}
if ($problems.Count -gt 0) { Stop-WithAlarm 'во время замера' @($problems) }

# ---------------------------------------------------------------- 3. Решение
& (Join-Path $scriptRoot 'decide.ps1') @common
$code = $LASTEXITCODE
if ($code -ne 2) { Save-State }
exit $code
