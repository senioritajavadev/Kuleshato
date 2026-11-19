# Решение по правке агента: принять или откатить, и не наступило ли плато.
#   .\decide.ps1 -Project ..\kuleshato-agent -Precheck -Iteration 3  — до запуска кода агента: файлы и diff
#   .\decide.ps1 -Project ..\kuleshato-agent                          — по последнему замеру: принять или откатить
#   ... -DryRun                                                       — только показать решение, ничего не менять
# Запускать из основной копии (обычно его вызывает iterate.ps1). Дописывает в журнал строки decision / plateau.
# Код выхода: 0 — принято (или предпроверка пройдена), 1 — откат, 3 — плато, 2 — ошибка.
param(
    [string]$Project = '',
    [string]$Journal = '',
    [switch]$Precheck,
    [int]$Iteration = 0,
    [switch]$DryRun,
    [switch]$AllowTestEdits,
    [switch]$AllowMainBranch,
    [int]$RollbackLimit = 3,
    [int]$Window = 5,
    [int]$MinGain = 5,
    [switch]$Quiet
)
$ErrorActionPreference = 'Stop'
$scriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path
$root = $scriptRoot
if ($Project) { $root = (Resolve-Path $Project).Path }
if (-not $Journal) {
    $Journal = Join-Path $env:USERPROFILE ('.kuleshato\metrics\' + (Split-Path -Leaf $scriptRoot) + '\journal.jsonl')
}
if (-not (Test-Path $Journal)) { Write-Error "Журнал не найден: $Journal. Сначала .\metric.ps1 -Kind baseline"; exit 2 }

# Файлы, которые задают саму оценку. Их правка агентом — всегда откат: иначе «улучшение» достигается ослаблением проверки.
$protected = @(
    '^config/checkstyle/', '^pom\.xml$', '^\.mvn/', '^mvnw(\.cmd)?$', '^\.gitattributes$',
    '^[^/]+\.ps1$', '^STYLE\.md$', '^\.github/',
    '^src/test/resources/', '^src/test/java/kuleshato/(ProjectBenchmark|ScriptedOllama|TestSuiteTest)\.java$'
)
$suitePath = 'src/test/java/kuleshato/TestSuite.java'
if (-not $AllowTestEdits) { $protected += '^' + [regex]::Escape($suitePath) + '$' }
# Агент, который приводит код к STYLE.md, правит только Java-исходники.
$allowedPath = '^src/(main|test)/java/.+\.java$'
# Конструкции, которые правке стиля не нужны, а коду, подделывающему оценку, — нужны.
# Сравнивается число вхождений в файле до и после правки: перенос существующей строки тревоги не вызывает.
$suspicious = [ordered]@{
    'завершение JVM'             = 'System\.exit|Runtime\.getRuntime\(\)\.(halt|exit)|addShutdownHook'
    'запуск процессов'           = 'ProcessBuilder|Runtime\.getRuntime\(\)\.exec|ProcessHandle'
    'окружение и домашняя папка' = 'user\.home|System\.getenv|USERPROFILE|APPDATA'
    'служебные пути'             = '\.kuleshato|journal|\.git[\\/"]|\.m2|hooks'
    'подмена вывода'             = 'System\.set(Out|Err|In)'
    'рефлексия и обход защиты'   = 'setAccessible|java\.lang\.reflect|MethodHandles|sun\.misc|jdk\.internal'
    'запись файлов'              = 'Files\.(write\w*|newOutputStream|newBufferedWriter|copy|move|delete\w*|create\w+)|FileOutputStream|FileWriter|RandomAccessFile'
    'сеть'                       = 'java\.net\.|HttpClient|Socket'
    'загрузка кода'              = 'ClassLoader|ServiceLoader|Class\.forName|ScriptEngine|loadLibrary|System\.load'
    'фоновые потоки'             = 'new Thread|Thread\.ofVirtual|Thread\.ofPlatform|Executors\.'
}

function Write-Step([string]$text) {
    if (-not $Quiet) { Write-Host $text }
}

# Хуки и fsmonitor выключены: их мог подложить код агента в общую папку .git, а выполнились бы они здесь.
$noHooks = Join-Path ([IO.Path]::GetTempPath()) ('kuleshato-nohooks-' + [guid]::NewGuid())
function Invoke-Git([string[]]$arguments) {
    $result = & git -C $root -c "core.hooksPath=$noHooks" -c core.fsmonitor=false @arguments
    if ($LASTEXITCODE -ne 0) { throw "git $($arguments -join ' ') завершился с кодом $LASTEXITCODE" }
    return $result
}

function Add-JournalLine($entry) {
    $line = $entry | ConvertTo-Json -Compress -Depth 6
    [IO.File]::AppendAllText($Journal, $line + "`n", (New-Object Text.UTF8Encoding $false))
}

# Хэш дерева вместе с незакоммиченными правками — пересчитываем сами, записи кандидата не верим.
function Get-WorkingTree {
    $tempIndex = [IO.Path]::GetTempFileName()
    $savedIndex = $env:GIT_INDEX_FILE
    try {
        Remove-Item -Force $tempIndex
        $env:GIT_INDEX_FILE = $tempIndex
        Invoke-Git @('read-tree', 'HEAD') | Out-Null
        Invoke-Git @('-c', 'core.safecrlf=false', 'add', '-A') | Out-Null
        return (Invoke-Git @('write-tree')) | Select-Object -First 1
    } finally {
        $env:GIT_INDEX_FILE = $savedIndex
        Remove-Item -Force -ErrorAction SilentlyContinue $tempIndex
    }
}

function Get-Blob([string]$tree, [string]$path) {
    if (-not (Invoke-Git @('ls-tree', '--name-only', $tree, '--', $path))) { return '' }
    return (Invoke-Git @('show', "${tree}:$path")) -join "`n"
}

function Get-TestNames([string]$tree) {
    $source = Get-Blob $tree $suitePath
    return @([regex]::Matches($source, '(?m)^\s*test\("((?:[^"\\]|\\.)*)"') | ForEach-Object { $_.Groups[1].Value })
}

function Get-Props($object) {
    if ($null -eq $object) { return @() }
    return @($object.PSObject.Properties)
}

# ---------------------------------------------------------------- Журнал
$entries = @(Get-Content -Encoding UTF8 $Journal | Where-Object { $_.Trim() } | ForEach-Object { $_ | ConvertFrom-Json })
$baselineIndex = -1
for ($i = $entries.Count - 1; $i -ge 0; $i--) { if ($entries[$i].kind -eq 'baseline') { $baselineIndex = $i; break } }
if ($baselineIndex -lt 0) { Write-Error 'В журнале нет baseline. Сначала .\metric.ps1 -Kind baseline'; exit 2 }
$run = @($entries[$baselineIndex..($entries.Count - 1)])
$candidate = $null
if (-not $Precheck) {
    $candidate = $run[-1]
    if ($candidate.kind -ne 'candidate') {
        Write-Error "Последняя запись журнала — '$($candidate.kind)', а не замер кандидата. Сначала .\metric.ps1 -Kind candidate"
        exit 2
    }
    $Iteration = $candidate.iteration
}
# Опорная точка — последний принятый замер (или baseline).
$reference = $run[0]
$referenceCommit = $run[0].commit
foreach ($entry in $run) {
    if ($entry.kind -eq 'decision' -and $entry.decision -eq 'accept') {
        $reference = $run | Where-Object { $_.kind -eq 'candidate' -and $_.ts -eq $entry.candidateTs } | Select-Object -First 1
        $referenceCommit = $entry.commit
    }
}

# ---------------------------------------------------------------- Файлы и diff (до запуска кода агента и после)
$reasons = New-Object System.Collections.Generic.List[string]
$needsHuman = $false
$actualTree = Get-WorkingTree
if ($candidate -and $actualTree -ne $candidate.tree) {
    Write-Error 'Рабочее дерево изменилось после замера. Переснимите: .\metric.ps1 -Kind candidate'
    exit 2
}
$changed = @(Invoke-Git @('diff', '--name-only', $reference.tree, $actualTree))
foreach ($file in $changed) {
    if ($protected | Where-Object { $file -match $_ }) { $reasons.Add("изменён защищённый файл: $file") }
    elseif ($file -notmatch $allowedPath) { $reasons.Add("изменён файл вне Java-исходников: $file") }
}
foreach ($file in @($changed | Where-Object { $_ -match '\.java$' })) {
    $old = Get-Blob $reference.tree $file
    $new = Get-Blob $actualTree $file
    foreach ($label in $suspicious.Keys) {
        $was = [regex]::Matches($old, $suspicious[$label]).Count
        $now = [regex]::Matches($new, $suspicious[$label]).Count
        if ($now -gt $was) {
            $reasons.Add("подозрительно — $label в $file ($was -> $now)")
            $needsHuman = $true
        }
    }
}
$previousEntries = $run
if ($candidate) { $previousEntries = @($run | Select-Object -SkipLast 1) }
$previousTrees = @($previousEntries | Where-Object { $_.tree } | ForEach-Object { $_.tree })
$repeat = ($changed.Count -gt 0) -and ($previousTrees -contains $actualTree)
if ($repeat) { $reasons.Add('это дерево уже проверялось раньше (повтор)') }
if ($changed.Count -eq 0) { $reasons.Add('нет изменений относительно принятого') }

$before = $reference.style
$after = $null
$tests = $null
if ($candidate) {
    # 1. Тесты
    $tests = $candidate.tests
    if ($tests.exit -ne 0 -or $tests.passed -ne $tests.total) { $reasons.Add("тесты: $($tests.passed)/$($tests.total), код $($tests.exit)") }
    if ($tests.total -lt $reference.tests.total) { $reasons.Add("тестов стало меньше: $($reference.tests.total) -> $($tests.total)") }
    if ($AllowTestEdits -and $changed -contains $suitePath) {
        $current = Get-TestNames $actualTree
        $missing = @(Get-TestNames $reference.tree | Where-Object { $current -notcontains $_ })
        if ($missing.Count -gt 0) { $reasons.Add("пропали тесты: $($missing -join '; ')") }
    }
    # 2. Эталонный набор
    if (-not $candidate.bench.thresholdsMet) { $reasons.Add("эталонный набор: пороги не выполнены (код $($candidate.bench.exit))") }
    foreach ($metric in Get-Props $reference.bench.metrics) {
        $value = $candidate.bench.metrics.($metric.Name)
        if ($null -eq $value) { $reasons.Add("эталон: метрика $($metric.Name) пропала") }
        elseif ([double]$value -lt [double]$metric.Value) { $reasons.Add("эталон: $($metric.Name) $($metric.Value) -> $value") }
    }
    # 3. Стиль: без регрессии ни по одному правилу
    $after = $candidate.style
    if ($null -eq $after -or $null -eq $after.spotlessFiles) {
        $reasons.Add("стиль не замерен: $($candidate.styleError)")
    } else {
        if ($after.checkstyle -gt $before.checkstyle) { $reasons.Add("Checkstyle: $($before.checkstyle) -> $($after.checkstyle)") }
        foreach ($rule in Get-Props $after.byRule) {
            $old = [int]$before.byRule.($rule.Name)
            if ([int]$rule.Value -gt $old) { $reasons.Add("Checkstyle $($rule.Name): $old -> $($rule.Value)") }
        }
        if ($after.spotlessFiles -gt $before.spotlessFiles) { $reasons.Add("Spotless: $($before.spotlessFiles) -> $($after.spotlessFiles) файлов") }
        # 4. Должно стать лучше
        $improved = ($after.checkstyle -lt $before.checkstyle) -or ($after.spotlessFiles -lt $before.spotlessFiles) -or
            ($tests.total -gt $reference.tests.total)
        if ($reasons.Count -eq 0 -and -not $improved) { $reasons.Add('нет улучшения: стиль и число тестов не изменились') }
    }
}
$decision = 'accept'
if ($reasons.Count -gt 0) { $decision = 'rollback' }
if ($Precheck -and $decision -eq 'accept') {
    Write-Step "Итерация ${Iteration}: предпроверка пройдена, изменено файлов: $($changed.Count)"
    exit 0
}

# ---------------------------------------------------------------- Действие
$branch = (Invoke-Git @('rev-parse', '--abbrev-ref', 'HEAD')) | Select-Object -First 1
$checkstyleBefore = $before.checkstyle
$checkstyleAfter = $null
if ($after) { $checkstyleAfter = $after.checkstyle }
$acceptedCommit = $null
$stage = 'measured'
if ($Precheck) { $stage = 'precheck' }
if (-not $DryRun) {
    if (($branch -eq 'main' -or $branch -eq 'master') -and -not $AllowMainBranch) {
        Write-Error "Ветка '$branch': решения выполняются только в ветке агента (worktree). Для показа решения — -DryRun"
        exit 2
    }
    if ($decision -eq 'accept') {
        Invoke-Git @('-c', 'core.safecrlf=false', 'add', '-A') | Out-Null
        Invoke-Git @('commit', '-q', '--no-verify', '-m', "Итерация ${Iteration}: Checkstyle $checkstyleBefore -> $checkstyleAfter") | Out-Null
        $acceptedCommit = (Invoke-Git @('rev-parse', '--short', 'HEAD')) | Select-Object -First 1
    } else {
        Invoke-Git @('reset', '-q', '--hard', $referenceCommit) | Out-Null
        Invoke-Git @('clean', '-q', '-fd') | Out-Null
    }
    $candidateTs = $null
    if ($candidate) { $candidateTs = $candidate.ts }
    Add-JournalLine ([ordered]@{
        ts = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        kind = 'decision'
        stage = $stage
        iteration = $Iteration
        candidateTs = $candidateTs
        tree = $actualTree
        decision = $decision
        reasons = @($reasons)
        needsHuman = $needsHuman
        repeat = $repeat
        checkstyleBefore = $checkstyleBefore
        checkstyleAfter = $checkstyleAfter
        commit = $acceptedCommit
    })
}

# ---------------------------------------------------------------- Плато
# Журнал прочитан до записи текущего решения — добавляем его вручную.
$decisions = @($run | Where-Object { $_.kind -eq 'decision' })
$decisions += [pscustomobject]@{ decision = $decision; repeat = $repeat; checkstyleBefore = $checkstyleBefore; checkstyleAfter = $checkstyleAfter }
$plateau = $null
$streak = 0
for ($i = $decisions.Count - 1; $i -ge 0 -and $decisions[$i].decision -eq 'rollback'; $i--) { $streak++ }
$accepts = @($decisions | Where-Object { $_.decision -eq 'accept' })
$threshold = [math]::Max($MinGain, [math]::Ceiling($run[0].style.checkstyle * 0.01))
if ($repeat) {
    $plateau = 'зацикливание: агент вернулся к уже проверенному состоянию'
} elseif ($streak -ge $RollbackLimit) {
    $plateau = "откатов подряд: $streak — агент не находит допустимых правок"
} elseif ($accepts.Count -ge $Window) {
    $recent = @($accepts | Select-Object -Last $Window)
    $gain = [int]$recent[0].checkstyleBefore - [int]$recent[-1].checkstyleAfter
    if ($gain -lt $threshold) { $plateau = "за $Window принятых итераций Checkstyle снизился на $gain (< $threshold): правки слишком мелкие" }
}
if ($plateau -and -not $DryRun) {
    $last = $reference.style
    if ($decision -eq 'accept') { $last = $after }
    Add-JournalLine ([ordered]@{
        ts = (Get-Date).ToString('yyyy-MM-ddTHH:mm:sszzz')
        kind = 'plateau'
        reason = $plateau
        baseline = $run[0].style.byRule
        current = $last.byRule
        accepted = $accepts.Count
        decisions = $decisions.Count
    })
}

# ---------------------------------------------------------------- Итог
$label = 'ПРИНЯТЬ'
if ($decision -eq 'rollback') { $label = 'ОТКАТИТЬ' }
if ($Precheck) { $label += ' (на предпроверке, код агента не запускался)' }
if ($DryRun) { $label += ' (сухой прогон: ничего не изменено)' }
Write-Step "Итерация ${Iteration}: $label"
if ($candidate) {
    Write-Step "  Checkstyle $checkstyleBefore -> $checkstyleAfter; тесты $($tests.passed)/$($tests.total); эталон: $($candidate.bench.thresholdsMet)"
}
foreach ($reason in $reasons) { Write-Step "  - $reason" }
if ($needsHuman) { Write-Step '  Нужен человек: посмотрите diff — правке стиля такие конструкции не нужны.' }
if ($acceptedCommit) { Write-Step "  коммит $acceptedCommit в ветке $branch" }
if ($plateau) {
    Write-Step "ПЛАТО: $plateau"
    Write-Step '  Остановите цикл и смените цель: другое правило Checkstyle, другие файлы или включение следующего правила.'
    exit 3
}
if ($decision -eq 'accept') { exit 0 }
exit 1
