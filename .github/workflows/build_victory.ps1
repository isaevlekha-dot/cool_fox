#requires -Version 5.1
[CmdletBinding()]
param(
    [string]$WorkDir = (Join-Path $env:USERPROFILE 'src\victory-cmp40hx'),
    [string]$RepoUrl = 'https://github.com/codec-d/cool_fox.git',
    [string]$Revision = 'f4b48ad766ddbec1a1867022cd42f7645b0dd55e',
    [string]$GameDir = $env:VICTORY_GAME_DIR,
    [switch]$Run,
    [switch]$SkipUpstreamMemoryPR,
    [switch]$BuildWithoutHardCaps
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Write-Step([string]$Message) {
    Write-Host "`n==> $Message" -ForegroundColor Cyan
}

function Invoke-Native {
    param(
        [Parameter(Mandatory)][string]$File,
        [Parameter(Mandatory)][string[]]$Arguments,
        [string]$WorkingDirectory = (Get-Location).Path
    )
    Push-Location $WorkingDirectory
    try {
        $output = & $File @Arguments 2>&1
        $code = $LASTEXITCODE
        if ($output) { $output | ForEach-Object { Write-Host $_ } }
        if ($code -ne 0) {
            throw "Команда завершилась с кодом ${code}: $File $($Arguments -join ' ')"
        }
        return $output
    }
    finally {
        Pop-Location
    }
}

function Invoke-Git {
    param([Parameter(Mandatory)][string[]]$Arguments)
    Invoke-Native -File 'git' -Arguments $Arguments -WorkingDirectory $script:RepoDir | Out-Null
}

function Test-GitCommit([string]$Commit) {
    & git -C $script:RepoDir cat-file -e "$Commit^{commit}" 2>$null
    return ($LASTEXITCODE -eq 0)
}

function Invoke-PRCherryPick {
    param(
        [Parameter(Mandatory)][string]$Owner,
        [Parameter(Mandatory)][string]$Repository,
        [Parameter(Mandatory)][int]$Number,
        [Parameter(Mandatory)][string]$RemoteName
    )

    $api = "https://api.github.com/repos/$Owner/$Repository/pulls/$Number"
    Write-Step "Получение метаданных PR #$Number ($Owner/$Repository)"
    $pr = Invoke-RestMethod -Uri $api -Headers @{
        'User-Agent' = 'VIctory-CMP40HX-build-script'
        'Accept' = 'application/vnd.github+json'
    }
    $base = [string]$pr.base.sha
    $head = [string]$pr.head.sha
    if ([string]::IsNullOrWhiteSpace($base) -or [string]::IsNullOrWhiteSpace($head)) {
        throw "GitHub API не вернул base/head SHA для PR #$Number."
    }

    # Fetch the PR ref explicitly so the head is available even when it lives in a contributor fork.
    $prRef = "refs/remotes/$RemoteName/pr-$Number"
    Invoke-Git @('fetch', $RemoteName, "refs/pull/$Number/head:$prRef")
    $head = [string](& git -C $script:RepoDir rev-parse $prRef)
    if ($LASTEXITCODE -ne 0) { throw "Не удалось разрешить PR ref $prRef" }
    if (-not (Test-GitCommit $base)) {
        Invoke-Git @('fetch', $RemoteName, 'main')
    }
    if (-not (Test-GitCommit $base)) { throw "Base commit $base PR #$Number недоступен в истории upstream." }

    # Cherry-pick only commits belonging to this PR, not unrelated changes from its base branch.
    $alreadyMerged = $false
    & git -C $script:RepoDir merge-base --is-ancestor $head HEAD 2>$null
    if ($LASTEXITCODE -eq 0) { $alreadyMerged = $true }
    if ($alreadyMerged) {
        Write-Host "PR #$Number уже содержится в текущей истории; пропуск."
        return
    }

    $commits = @(& git -C $script:RepoDir rev-list --reverse "$base..$head")
    if ($LASTEXITCODE -ne 0) { throw "Не удалось получить список коммитов PR #$Number." }
    if ($commits.Count -eq 0) {
        Write-Host "PR #$Number не содержит отдельных коммитов относительно base."
        return
    }

    foreach ($commit in $commits) {
        Write-Host "Cherry-pick PR #$Number commit $commit"
        try {
            Invoke-Git @('cherry-pick', '--no-edit', $commit)
        }
        catch {
            & git -C $script:RepoDir cherry-pick --abort 2>$null | Out-Null
            throw "PR #$Number не применился к $Revision без конфликтов. Рабочая ветка сохранена; автоматическое разрешение конфликтов отключено. Подробности: $($_.Exception.Message)"
        }
    }
}

function Invoke-CommitCherryPick {
    param(
        [Parameter(Mandatory)][string]$RemoteUrl,
        [Parameter(Mandatory)][string]$FetchRef,
        [Parameter(Mandatory)][string]$ExpectedCommit,
        [Parameter(Mandatory)][string]$Description
    )
    Write-Step $Description
    Invoke-Git @('fetch', $RemoteUrl, $FetchRef)
    $Commit = [string](& git -C $script:RepoDir rev-parse FETCH_HEAD)
    if ($LASTEXITCODE -ne 0) { throw "Не удалось разрешить $FetchRef" }
    if ($ExpectedCommit -and -not $Commit.StartsWith($ExpectedCommit, [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "Ожидался commit $ExpectedCommit, получен $Commit из $FetchRef. Ветка изменилась; остановка."
    }
    & git -C $script:RepoDir merge-base --is-ancestor $Commit HEAD 2>$null
    if ($LASTEXITCODE -eq 0) {
        Write-Host "$Commit уже присутствует; пропуск."
        return
    }
    try {
        Invoke-Git @('cherry-pick', '--no-edit', $Commit)
    }
    catch {
        & git -C $script:RepoDir cherry-pick --abort 2>$null | Out-Null
        throw "$Description не применился чисто. Скрипт остановлен, чтобы не портить исходники. $($_.Exception.Message)"
    }
}

function Set-TextFile([string]$Path, [string]$Text) {
    $encoding = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Text, $encoding)
}

function Apply-MakeWorkerPatch {
    $path = Join-Path $script:RepoDir 'crates\victory-gpu\src\pipeline\make.rs'
    if (-not (Test-Path $path)) { throw "Не найден файл $path" }
    $src = [System.IO.File]::ReadAllText($path)
    $original = $src

    # 64 MiB stack: this is the one-line upstream fix validated for NVIDIA compiler stack overflow.
    if ($src -notmatch '\.stack_size\(64\s*<<\s*20\)') {
        $namePattern = '(?m)(?<indent>^[ \t]*)\.name\(format!\("victory-pipelines-\{i\}"\)\)[ \t]*\r?\n'
        $matches = [regex]::Matches($src, $namePattern)
        if ($matches.Count -ne 1) {
            throw "Не удалось однозначно найти Builder для victory-pipelines-{i} в make.rs (найдено: $($matches.Count))."
        }
        $src = [regex]::Replace($src, $namePattern, {
            param($m)
            $m.Value + $m.Groups['indent'].Value + '.stack_size(64 << 20)' + "`r`n"
        }, 1)
    }

    # Clamp the loop nearest to the victory-pipelines worker Builder.
    if ($src -notmatch '(?s)let\s+(workers|worker_count|worker_threads|thread_count)\s*=\s*\w+\.clamp\(1,\s*2\);') {
        $builderAt = $src.IndexOf('.name(format!("victory-pipelines-{i}"))', [System.StringComparison]::Ordinal)
        if ($builderAt -lt 0) { throw 'Worker Builder исчез из make.rs; невозможно ограничить parallelism.' }
        $windowStart = [Math]::Max(0, $builderAt - 5000)
        $window = $src.Substring($windowStart, $builderAt - $windowStart)
        $loopPattern = '(?m)^(?<indent>[ \t]*)for\s+(?<index>[A-Za-z_]\w*)\s+in\s+0\.\.\s*(?<count>workers|worker_count|worker_threads|thread_count)\s*\{'
        $loops = [regex]::Matches($window, $loopPattern)
        if ($loops.Count -lt 1) {
            throw 'В make.rs не найден цикл создания pipeline workers с распознаваемым счётчиком; отказ от патча по догадке.'
        }
        $m = $loops[$loops.Count - 1]
        $count = $m.Groups['count'].Value
        $absoluteIndex = $windowStart + $m.Index
        $indent = $m.Groups['indent'].Value
        $insert = $indent + "let $count = $count.clamp(1, 2);" + "`r`n"
        $src = $src.Insert($absoluteIndex, $insert)
    }

    if ($src -ne $original) {
        Set-TextFile -Path $path -Text $src
        Write-Host 'make.rs: добавлен stack_size(64 << 20), worker loop ограничен 1–2 потоками.' -ForegroundColor Green
    }
    else {
        Write-Host 'make.rs: настройки стека и числа workers уже присутствуют.'
    }
}

function Get-RustModuleInsertionIndex([string]$Text) {
    $prefix = [regex]::Match($Text, '\A(?:(?:[ \t]*//!.*|[ \t]*#!\[[^\r\n]*\]|[ \t]*)\r?\n)*')
    return $prefix.Length
}

function Apply-ResidencyCaps {
    # This patch is deliberately fail-closed: do not add decorative constants that are never used.
    $gpuSrc = Join-Path $script:RepoDir 'crates\victory-gpu\src'
    $budgetPath = Join-Path $gpuSrc 'budget.rs'
    $residencyPath = Join-Path $gpuSrc 'residency.rs'
    if (-not (Test-Path $residencyPath)) { throw "Не найден $residencyPath — структура residency отличается от ожидаемой." }
    if (-not (Test-Path $budgetPath)) {
        throw 'Не найден crates/victory-gpu/src/budget.rs. Нельзя безопасно внедрить cap 6.5 GiB через неподтверждённый API residency.'
    }

    $src = [System.IO.File]::ReadAllText($budgetPath)
    if ($src -match 'MAX_LOCAL_VRAM_BUDGET_BYTES' -and $src -match 'MAX_UPLOAD_POOL_BUDGET_BYTES') {
        Write-Host 'Лимиты residency уже присутствуют.'
        return
    }

    $limitSignature = '(?:pub\s+)?fn\s+limit\s*\([^)]*\)\s*->\s*u64\s*\{'
    $limitMatch = [regex]::Match($src, $limitSignature)
    if (-not $limitMatch.Success) {
        throw 'В budget.rs не найдена ожидаемая Budget::limit(...)->u64; отказ от частичного/неиспользуемого memory patch.'
    }

    # Search only inside a bounded window after Budget::limit; do not use a naive regex for Rust braces.
    $functionWindowLength = [Math]::Min(6000, $src.Length - $limitMatch.Index)
    $functionWindow = $src.Substring($limitMatch.Index, $functionWindowLength)
    $ceilingPattern = '(?m)(?<indent>^[ \t]*)let\s+ceiling\s*=\s*(?<expr>[^;]+);'
    $ceilingMatch = [regex]::Match($functionWindow, $ceilingPattern)
    if (-not $ceilingMatch.Success) {
        throw 'Budget::limit найден, но форма вычисления ceiling отличается; требуется адаптация к конкретной версии residency.'
    }

    # The global local-memory ceiling is applied to the budget ceiling, preserving lower dynamic DXGI budgets.
    $newExpr = '(' + $ceilingMatch.Groups['expr'].Value.Trim() + ').min(MAX_LOCAL_VRAM_BUDGET_BYTES)'
    $absoluteCeilingIndex = $limitMatch.Index + $ceilingMatch.Index
    $oldCeiling = $ceilingMatch.Value
    $newCeiling = $ceilingMatch.Groups['indent'].Value + 'let ceiling = ' + $newExpr + ';'
    $src = $src.Remove($absoluteCeilingIndex, $oldCeiling.Length).Insert($absoluteCeilingIndex, $newCeiling)

    # Require a separately identifiable upload pool ceiling. Otherwise we cannot honestly claim a 4 GiB upload-pool cap.
    $allRust = Get-ChildItem -Path $gpuSrc -Recurse -Filter '*.rs' | ForEach-Object { [System.IO.File]::ReadAllText($_.FullName) }
    $allText = $allRust -join "`n"
    $uploadPattern = '(?s)(UPLOAD_POOL.{0,1200}?ceiling\s*:\s*)([^,\r\n}]+)'
    $uploadMatch = [regex]::Match($allText, $uploadPattern)
    if (-not $uploadMatch.Success) {
        throw 'Не найден отдельный UPLOAD_POOL.ceiling. Лимит хост/staging памяти 4 GiB не был бы гарантирован, поэтому сборка остановлена.'
    }

    if ($src -notmatch 'const\s+MAX_LOCAL_VRAM_BUDGET_BYTES') {
        $constant = 'const MAX_LOCAL_VRAM_BUDGET_BYTES: u64 = 6_500 * 1024 * 1024;' + "`r`n"
        $insertAt = Get-RustModuleInsertionIndex $src
        $src = $src.Insert($insertAt, $constant)
    }
    Set-TextFile -Path $budgetPath -Text $src

    # Cap the identified upload-pool field in its owning Rust file without changing other pools.
    $uploadFile = $null
    foreach ($file in (Get-ChildItem -Path $gpuSrc -Recurse -Filter '*.rs')) {
        $text = [System.IO.File]::ReadAllText($file.FullName)
        if ([regex]::IsMatch($text, $uploadPattern)) { $uploadFile = $file.FullName; break }
    }
    if (-not $uploadFile) { throw 'Потерян файл с UPLOAD_POOL после поиска; изменения откатывайте через git.' }
    $uText = [System.IO.File]::ReadAllText($uploadFile)
    if ($uText -notmatch 'MAX_UPLOAD_POOL_BUDGET_BYTES') {
        $uploadDecl = [regex]::Match($uText, '(?m)^.*\bUPLOAD_POOL\b')
        if (-not $uploadDecl.Success) { throw 'Не удалось найти объявление UPLOAD_POOL для безопасного размещения константы.' }
        $constant = 'const MAX_UPLOAD_POOL_BUDGET_BYTES: u64 = 4 * 1024 * 1024 * 1024;' + "`r`n"
        $uText = $uText.Insert($uploadDecl.Index, $constant)
        $uText = [regex]::Replace($uText, $uploadPattern, {
            param($m)
            $m.Groups[1].Value + '(' + $m.Groups[2].Value.Trim() + ').min(MAX_UPLOAD_POOL_BUDGET_BYTES)'
        }, 1)
        Set-TextFile -Path $uploadFile -Text $uText
    }

    Write-Host 'Применены ceilings: local VRAM <= 6.5 GiB; UPLOAD_POOL <= 4 GiB. Это не глобальный лимит всей private RAM процесса.' -ForegroundColor Green
}

function Write-RunHelper {
    param([string]$RepositoryPath, [string]$TitleDirectory)
    $helper = Join-Path $RepositoryPath 'run_victory.ps1'
    $cache = Join-Path $env:LOCALAPPDATA 'VIctory\cache-cmp40hx'
    $data = Join-Path $env:LOCALAPPDATA 'VIctory\data-cmp40hx'
    $gameLiteral = $TitleDirectory.Replace("'", "''")
    $cacheLiteral = $cache.Replace("'", "''")
    $dataLiteral = $data.Replace("'", "''")

    $body = @"
`$ErrorActionPreference = 'Stop'
`$env:VICTORY_GAME_DIR = '$gameLiteral'
`$env:VICTORY_CACHE_DIR = '$cacheLiteral'
`$env:VICTORY_DATA_DIR = '$dataLiteral'
# Turing/8 GB A-B settings: no-wait and card steps disabled to reduce upload churn.
`$env:VICTORY_TEXTURE_NO_WAIT = '0'
`$env:VICTORY_CARD_STEPS = '0'
`$env:VICTORY_WIDE_BACK = '0'
`$env:VICTORY_MAP_THREADS = '1'
# Remaining pareto-residency defaults copied from the supplied Play-VIctory.cmd.
`$env:VICTORY_AMBIENT_AIR = '1.5'
`$env:VICTORY_RELAY = '2'
`$env:VICTORY_CARD_REHASH_RUNS = '1'
`$env:VICTORY_JOIN_COPIES = '1'
`$env:VICTORY_INDIRECT_WINDOW = '1'
`$env:VICTORY_RELAY_COPY = '1'
`$env:VICTORY_INDIRECT_BATCH = '2'
`$env:VICTORY_CARD_AWAKE = '1'
`$env:VICTORY_SHOW_AFTER = '1'
`$env:VICTORY_AMBIENT = '0.8'
`$env:VICTORY_THIN = '1'
`$env:VICTORY_JOIN_PARTS = '8'
`$env:VICTORY_UPLOAD_AHEAD = '1'
`$env:VICTORY_LEVELS_ON_DEMAND = '1'
`$env:VICTORY_CARD_BUFFERS_MIN_KB = '64'
`$env:VICTORY_LOG = 'warn'

`$exe = Join-Path `$PSScriptRoot 'target\release\victory.exe'
`$titleExe = Join-Path `$env:VICTORY_GAME_DIR 'game_scarlett_master.exe'
if (-not (Test-Path `$titleExe)) { throw "Не найден `$titleExe. Укажите правильный VICTORY_GAME_DIR." }
if (-not (Test-Path `$exe)) { throw "Не найден `$exe. Сначала запустите build_victory.ps1." }
New-Item -ItemType Directory -Force -Path `$env:VICTORY_CACHE_DIR, `$env:VICTORY_DATA_DIR | Out-Null
& `$exe run `$titleExe --console series-s --execute
exit `$LASTEXITCODE
"@
    Set-TextFile -Path $helper -Text $body
    Write-Host "Создан launcher: $helper"
}

# --- Preflight ---
Write-Step 'Проверка Windows / Git / Rust / MSVC'
if ($env:OS -ne 'Windows_NT') { throw 'Скрипт предназначен для Windows x64.' }
if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw 'Не найден Git for Windows. Установите Git и перезапустите PowerShell.' }
if (-not (Get-Command rustup -ErrorAction SilentlyContinue) -or -not (Get-Command cargo -ErrorAction SilentlyContinue)) {
    throw 'Не найден Rustup/Cargo. Установите rustup (https://rustup.rs), затем откройте новое окно PowerShell.'
}

$vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
if (-not (Test-Path $vswhere)) {
    throw 'Не найден Visual Studio Installer/vswhere.exe. Нужны Visual Studio Build Tools с workload Desktop development with C++ и Windows SDK.'
}
$vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
if (-not $vs) { throw 'MSVC C++ Build Tools x64/x86 не обнаружены (Desktop development with C++).' }

# Import MSVC environment for this process when launched from a plain PowerShell window.
$kitsInclude = Join-Path ${env:ProgramFiles(x86)} 'Windows Kits\10\Include'
if (-not (Test-Path $kitsInclude)) { throw 'Не найден Windows 10/11 SDK (Windows Kits\10\Include).' }
$hasSdk = Get-ChildItem -Path $kitsInclude -Directory -ErrorAction SilentlyContinue | Where-Object { Test-Path (Join-Path $_.FullName 'um\x64\windows.h') } | Select-Object -First 1
if (-not $hasSdk) { throw 'Windows SDK x64 headers не обнаружены. Установите Windows 10/11 SDK через Visual Studio Installer.' }

$vcvars = Join-Path $vs 'VC\Auxiliary\Build\vcvars64.bat'
if (-not (Test-Path $vcvars)) { throw "Не найден $vcvars" }
$cmdLine = 'call "' + $vcvars + '" >nul && set'
$envDump = & cmd.exe /d /c $cmdLine
foreach ($line in $envDump) {
    if ($line -match '^([^=]+)=(.*)$') { [Environment]::SetEnvironmentVariable($matches[1], $matches[2], 'Process') }
}
if (-not (Get-Command cl.exe -ErrorAction SilentlyContinue)) { throw 'MSVC cl.exe не попал в PATH после vcvars64.bat.' }

Write-Host 'Git, Rustup/Cargo и MSVC найдены.' -ForegroundColor Green

# --- Clone and pin source ---
$script:RepoDir = Join-Path $WorkDir 'cool_fox'
New-Item -ItemType Directory -Force -Path $WorkDir | Out-Null
if (-not (Test-Path (Join-Path $script:RepoDir '.git'))) {
    if (Test-Path $script:RepoDir) {
        $existing = Get-ChildItem -Force $script:RepoDir | Select-Object -First 1
        if ($existing) { throw "$script:RepoDir существует и не является Git checkout. Выберите другой WorkDir." }
    }
    Write-Step "Клонирование $RepoUrl"
    Invoke-Native -File 'git' -Arguments @('clone', $RepoUrl, $script:RepoDir) -WorkingDirectory $WorkDir | Out-Null
}

Write-Step "Checkout pinned revision $Revision"
Invoke-Git @('fetch', 'origin', $Revision)
Invoke-Git @('checkout', '--detach', $Revision)
$branch = 'cmp40hx-turing-patches'
$worktreeState = @(& git -C $script:RepoDir status --porcelain)
if ($worktreeState.Count -gt 0) {
    throw 'Рабочее дерево не чистое. Сохраните изменения отдельно; скрипт не будет перезаписывать локальную работу.'
}
& git -C $script:RepoDir show-ref --verify --quiet "refs/heads/$branch"
if ($LASTEXITCODE -eq 0) { Invoke-Git @('branch', '-D', $branch) }
Invoke-Git @('switch', '-c', $branch)
$script:PatchBaseCommit = [string](& git -C $script:RepoDir rev-parse HEAD)

$required = @(
    'Cargo.toml',
    'crates/victory-gpu/src/pipeline/make.rs',
    'crates/victory-gpu/src/pipeline/host.rs',
    'crates/victory-gpu/src/pipeline/library.rs',
    'crates/victory-gpu/src/residency.rs',
    'crates/victory-shader/src/emit/lower.rs'
)
foreach ($relative in $required) {
    if (-not (Test-Path (Join-Path $script:RepoDir $relative))) {
        throw "В этой ревизии нет ожидаемого файла: $relative. Не продолжаю с неподходящей структурой дерева."
    }
}

# --- Upstream patches ---
Write-Step 'Подключение upstream и перенос Wave64 PR #189'
$remote = 'victory-upstream'
$remoteExists = @(& git -C $script:RepoDir remote) -contains $remote
if (-not $remoteExists) { Invoke-Git @('remote', 'add', $remote, 'https://github.com/Marvisak/VIctory.git') }
Invoke-PRCherryPick -Owner 'Marvisak' -Repository 'VIctory' -Number 189 -RemoteName $remote

# NVIDIA's stack-overflow fix (64 MiB per pipeline worker).
Invoke-CommitCherryPick -RemoteUrl 'https://github.com/Peppacodes/VIctory.git' -FetchRef 'refs/heads/fix/pipeline-worker-stack' -ExpectedCommit 'd09c31b' -Description 'Перенос NVIDIA pipeline-worker 64 MiB stack fix'

# The triangle topology subobject is required for mesh pipeline library entries to reload.
Invoke-CommitCherryPick -RemoteUrl 'https://github.com/Kegwed/VIctory.git' -FetchRef 'refs/heads/gpu/mesh-pipeline-topology' -ExpectedCommit '38ea605' -Description 'Перенос mesh PSO PRIMITIVE_TOPOLOGY_TYPE_TRIANGLE fix'

# PR #2132 (issue #2130 is not a pull request) carries the mapped host-pipelines.bin implementation.
Invoke-PRCherryPick -Owner 'Marvisak' -Repository 'VIctory' -Number 2132 -RemoteName $remote

# #2220 is an issue, not a pull request; do not attempt to fetch it as a PR.
if (-not $SkipUpstreamMemoryPR) {
    Write-Warning 'Upstream #2220 is an issue, not a PR; dynamic-budget groundwork is not cherry-picked.'
}

# Inline Rust transformations, guarded by exact structural matches.
Write-Step 'Применение inline patch к make.rs (2 workers, stack 64 MiB)'
Apply-MakeWorkerPatch

if (-not $BuildWithoutHardCaps) {
    Write-Step 'Применение жёстких лимитов residency (6.5 GiB local / 4 GiB upload pool)'
    Apply-ResidencyCaps
}
else {
    Write-Warning 'BuildWithoutHardCaps задан: custom 6.5/4 GiB Rust caps пропущены. Env-переменные сами по себе не доказывают, что код их читает.'
}

# Ensure this is a Cargo workspace with the expected binary package.
Write-Step 'Проверка Cargo metadata'
$metadata = & cargo metadata --format-version 1 --no-deps --manifest-path (Join-Path $script:RepoDir 'Cargo.toml') | ConvertFrom-Json
if ($LASTEXITCODE -ne 0) { throw 'cargo metadata завершился с ошибкой.' }
$victoryPackage = $metadata.packages | Where-Object { $_.name -eq 'victory' } | Select-Object -First 1
if (-not $victoryPackage) { throw 'В Cargo workspace не найден package "victory".' }

# Keep the patch bundle reproducible: save the complete local diff next to the checkout.
$patchDir = Join-Path $script:RepoDir 'patches\generated'
New-Item -ItemType Directory -Force -Path $patchDir | Out-Null
$diff = & git -C $script:RepoDir diff --binary --full-index $script:PatchBaseCommit --
if ($LASTEXITCODE -ne 0) { throw 'Не удалось сформировать git diff.' }
Set-TextFile -Path (Join-Path $patchDir 'cmp40hx-local.patch') -Text ($diff -join "`n")
$manifest = @{
    source_repo = $RepoUrl
    source_revision = $Revision
    wave64_pr = 'Marvisak/VIctory#189'
    stack_fix = 'Peppacodes/VIctory@d09c31b'
    mesh_topology_fix = 'Kegwed/VIctory@38ea605'
    mapped_pipeline_library = 'Marvisak/VIctory#2132 (closed as duplicate of #2129)'
    dynamic_memory_budget = 'not applied: #2220 is an issue, not a pull request'
    generated_at = (Get-Date).ToString('o')
}
$manifest | ConvertTo-Json -Depth 4 | Set-Content -Encoding UTF8 (Join-Path $patchDir 'manifest.json')

# Rust toolchain is pinned in the checkout; rustup will install it on the first build.
Write-Step 'Проверка toolchain и сборка Release'
Invoke-Native -File 'rustup' -Arguments @('show') -WorkingDirectory $script:RepoDir | Out-Null
Invoke-Native -File 'cargo' -Arguments @('build', '--release', '--locked', '-p', 'victory') -WorkingDirectory $script:RepoDir | Out-Null

$exe = Join-Path $script:RepoDir 'target\release\victory.exe'
if (-not (Test-Path $exe)) { throw "Cargo завершился без ожидаемого бинарника $exe" }

if (-not $GameDir) { $GameDir = Read-Host 'Укажите путь к папке собственного dump, где лежит game_scarlett_master.exe' }
if (-not (Test-Path (Join-Path $GameDir 'game_scarlett_master.exe'))) {
    Write-Warning 'Путь к game_scarlett_master.exe пока не задан/неверен. Бинарник собран, но run_victory.ps1 не сможет запуститься, пока не задан VICTORY_GAME_DIR.'
}
else {
    Write-RunHelper -RepositoryPath $script:RepoDir -TitleDirectory $GameDir
}

Write-Host "`nСборка завершена: $exe" -ForegroundColor Green
Write-Host "Patch bundle: $patchDir"
Write-Host 'Запуск: .\run_victory.ps1 (из каталога checkout).'

if ($Run) {
    if (-not (Test-Path (Join-Path $script:RepoDir 'run_victory.ps1'))) {
        throw 'Не создан run_victory.ps1: сначала задайте корректный -GameDir.'
    }
    & (Join-Path $script:RepoDir 'run_victory.ps1')
}
