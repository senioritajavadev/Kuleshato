# Метрика одной итерации: тесты, эталонный набор, нарушения стиля -> одна строка JSON в журнале.
#   .\metric.ps1 -Kind baseline                  — исходная точка
#   .\metric.ps1 -Kind candidate -Iteration 3    — замер правки агента
#   .\metric.ps1 -Kind candidate -Iteration 3 -Project ..\kuleshato-agent   — замер worktree агента
#   .\metric.ps1 -Journal D:\metrics\journal.jsonl
# Запускать из основной копии, а не из worktree агента: иначе агент мог бы подменить сам замер.
# Журнал по умолчанию: %USERPROFILE%\.kuleshato\metrics\<папка этого скрипта>\journal.jsonl — вне проекта,
# чтобы правки в рабочем дереве не могли изменить собственную оценку. Полные логи — в runs\<время>\ рядом.
# Скрипт ничего не решает: код выхода 0, если замер снят; принять или откатить — решает decide.ps1.
param(
    [ValidateSet('baseline', 'candidate')]
    [string]$Kind = 'candidate',
    [int]$Iteration = 0,
    [string]$Project = '',
    [string]$Journal = '',
    [switch]$Quiet
)
$ErrorActionPreference = 'Stop'
$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = $scriptRoot
if ($Project) { $root = (Resolve-Path $Project).Path }
$started = Get-Date

if (-not $Journal) {
    $Journal = Join-Path $env:USERPROFILE ('.kuleshato\metrics\' + (Split-Path -Leaf $scriptRoot) + '\journal.jsonl')
}
$Journal = [IO.Path]::GetFullPath($Journal)
$rootPrefix = [IO.Path]::GetFullPath($root).TrimEnd('\') + '\'
if ($Journal.StartsWith($rootPrefix, [StringComparison]::OrdinalIgnoreCase)) {
    throw "Журнал должен лежать вне проекта: $Journal"
}
$runDir = Join-Path (Split-Path -Parent $Journal) ('runs\' + $started.ToString('yyyyMMdd-HHmmss'))
New-Item -ItemType Directory -Force -Path $runDir | Out-Null

function Write-Step([string]$text) {
    if (-not $Quiet) { Write-Host $text }
}

# Отдельный процесс: в Windows PowerShell 5.1 перехват вывода превращает предупреждения JDK в stderr-ошибки.
function Invoke-Logged([string]$name, [string]$file, [string[]]$arguments) {
    $out = Join-Path $runDir "$name.out.log"
    $err = Join-Path $runDir "$name.err.log"
    $process = Start-Process -FilePath $file -ArgumentList $arguments -WorkingDirectory $root -NoNewWindow -Wait `
        -PassThru -RedirectStandardOutput $out -RedirectStandardError $err
    $text = (Get-Content -Raw -Encoding UTF8 $out) + "`n" + (Get-Content -Raw -Encoding UTF8 $err)
    return [pscustomobject]@{ Exit = $process.ExitCode; Text = $text }
}

function Invoke-Script([string]$name, [string]$script) {
    $shell = (Get-Process -Id $PID).Path
    return Invoke-Logged $name $shell @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', (Join-Path $root $script))
}

# Хуки и fsmonitor выключены: их мог подложить код агента в общую папку .git.
$noHooks = Join-Path ([IO.Path]::GetTempPath()) ('kuleshato-nohooks-' + [guid]::NewGuid())
function Invoke-Git([string[]]$arguments) {
    $result = & git -C $root -c "core.hooksPath=$noHooks" -c core.fsmonitor=false @arguments
    if ($LASTEXITCODE -ne 0) { throw "git $($arguments -join ' ') завершился с кодом $LASTEXITCODE" }
    return $result
}

# ---------------------------------------------------------------- Состояние рабочего дерева
Write-Step 'Состояние рабочего дерева...'
$commit = (Invoke-Git @('rev-parse', '--short', 'HEAD')) | Select-Object -First 1
$status = @(Invoke-Git @('status', '--porcelain'))
$changed = @($status | Where-Object { $_ } | ForEach-Object { $_.Substring(3).Trim('"') })
# Хэш дерева вместе с незакоммиченными правками; основной индекс не трогаем.
$tempIndex = Join-Path $runDir 'index'
$savedIndex = $env:GIT_INDEX_FILE
try {
    $env:GIT_INDEX_FILE = $tempIndex
    Invoke-Git @('read-tree', 'HEAD') | Out-Null
    Invoke-Git @('-c', 'core.safecrlf=false', 'add', '-A') | Out-Null
    $tree = (Invoke-Git @('write-tree')) | Select-Object -First 1
} finally {
    $env:GIT_INDEX_FILE = $savedIndex
    Remove-Item -Force -ErrorAction SilentlyContinue $tempIndex
}

# ---------------------------------------------------------------- Тесты
Write-Step 'Тесты (test.ps1)...'
$suiteSource = Get-Content -Raw -Encoding UTF8 (Join-Path $root 'src\test\java\kuleshato\TestSuite.java')
$testNames = @([regex]::Matches($suiteSource, '(?m)^\s*test\("((?:[^"\\]|\\.)*)"') | ForEach-Object { $_.Groups[1].Value })
$testRun = Invoke-Script 'tests' 'test.ps1'
$summary = [regex]::Match($testRun.Text, 'Passed (\d+) Java tests\.')
if ($summary.Success) {
    $testsPassed = [int]$summary.Groups[1].Value
} else {
    # Раннер останавливается на первой ошибке: считаем, сколько тестов успело отметиться.
    # Знак перед именем зависит от кодировки консоли (✓ или ?), поэтому сверяем по именам.
    $nameSet = New-Object 'System.Collections.Generic.HashSet[string]'
    $testNames | ForEach-Object { [void]$nameSet.Add($_) }
    $testsPassed = @($testRun.Text -split "`r?`n" | Where-Object { $_.Length -gt 2 -and $nameSet.Contains($_.Substring(2)) }).Count
}
$tests = [ordered]@{ passed = $testsPassed; total = $testNames.Count; exit = $testRun.Exit }

# ---------------------------------------------------------------- Эталонный набор
Write-Step 'Эталонный набор (benchmark.ps1)...'
$benchRun = Invoke-Script 'bench' 'benchmark.ps1'
$benchMetrics = [ordered]@{}
foreach ($match in [regex]::Matches($benchRun.Text, '(?m)^\s+(\w+)\s+([\d.]+)%\s+\((\d+)/(\d+)\)')) {
    $benchMetrics[$match.Groups[1].Value] = [math]::Round([double]::Parse($match.Groups[2].Value,
        [Globalization.CultureInfo]::InvariantCulture) / 100, 4)
}
$bench = [ordered]@{ thresholdsMet = ($benchRun.Exit -eq 0); exit = $benchRun.Exit; metrics = $benchMetrics }

# ---------------------------------------------------------------- Стиль
Write-Step 'Стиль (Checkstyle, Spotless)...'
$mvnw = Join-Path $root 'mvnw.cmd'
$style = $null
$styleError = $null
if (-not (Test-Path $mvnw)) {
    $styleError = 'mvnw.cmd не найден'
} else {
    $report = Join-Path $root 'target\checkstyle-result.xml'
    Remove-Item -Force -ErrorAction SilentlyContinue $report
    $checkstyleRun = Invoke-Logged 'checkstyle' $mvnw @('-q', 'checkstyle:check')
    # При ошибке разбора исходника Checkstyle падает и оставляет недописанный отчёт — его не читаем.
    if ($checkstyleRun.Exit -ne 0 -or -not (Test-Path $report)) {
        $styleError = "Checkstyle не выполнился (код $($checkstyleRun.Exit)), см. checkstyle.out.log"
    } else {
        Copy-Item $report (Join-Path $runDir 'checkstyle-result.xml')
        [xml]$xml = Get-Content -Raw -Encoding UTF8 $report
        $byRule = [ordered]@{}
        $byArea = [ordered]@{ main = 0; test = 0 }
        foreach ($file in $xml.SelectNodes('//file')) {
            $area = 'main'
            if ($file.GetAttribute('name') -match '[\\/]src[\\/]test[\\/]') { $area = 'test' }
            foreach ($violation in $file.SelectNodes('error')) {
                $rule = $violation.GetAttribute('source') -replace '^.*\.', '' -replace 'Check$', ''
                $byRule[$rule] = 1 + [int]$byRule[$rule]
                $byArea[$area]++
            }
        }
        $spotlessRun = Invoke-Logged 'spotless' $mvnw @('spotless:check')
        $spotlessFiles = $null
        if ($spotlessRun.Exit -eq 0) {
            $spotlessFiles = 0
        } elseif ($spotlessRun.Text -match 'format violations') {
            $spotlessFiles = @([regex]::Matches($spotlessRun.Text, '(?m)^\[ERROR\]\s{5}src[\\/]\S+\.java\s*$')).Count
        } else {
            $styleError = "Spotless не выполнился (код $($spotlessRun.Exit))"
        }
        $style = [ordered]@{
            checkstyle = $byArea.main + $byArea.test
            byArea = $byArea
            byRule = $byRule
            spotlessFiles = $spotlessFiles
        }
    }
}

# ---------------------------------------------------------------- Запись
$entry = [ordered]@{
    ts = $started.ToString('yyyy-MM-ddTHH:mm:sszzz')
    kind = $Kind
    iteration = $Iteration
    project = $root
    commit = $commit
    tree = $tree
    dirty = ($changed.Count -gt 0)
    changedFiles = $changed
    tests = $tests
    bench = $bench
    style = $style
    styleError = $styleError
    decision = $null
    durationSec = [int]((Get-Date) - $started).TotalSeconds
    logs = $runDir
}
$line = $entry | ConvertTo-Json -Compress -Depth 6
[IO.File]::AppendAllText($Journal, $line + "`n", (New-Object Text.UTF8Encoding $false))

if (-not $Quiet) {
    $styleText = 'не снят: ' + $styleError
    if ($style) { $styleText = "Checkstyle $($style.checkstyle) (main $($style.byArea.main), test $($style.byArea.test)), Spotless файлов: $($style.spotlessFiles)" }
    Write-Host ''
    Write-Host "Тесты:   $($tests.passed)/$($tests.total) (код $($tests.exit))"
    Write-Host "Эталон:  пороги выполнены: $($bench.thresholdsMet), метрик: $($benchMetrics.Count)"
    Write-Host "Стиль:   $styleText"
    Write-Host "Журнал:  $Journal"
}
exit 0
