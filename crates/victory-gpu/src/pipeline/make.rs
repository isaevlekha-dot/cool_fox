name: Build VIctory CMP40HX (Windows x64)

on:
  workflow_dispatch:

permissions:
  contents: read

jobs:
  build-windows-x64:
    name: Build patched victory.exe
    runs-on: windows-latest
    timeout-minutes: 180
    env:
      CARGO_TERM_COLOR: always
      CARGO_INCREMENTAL: '0'
      CARGO_TARGET_DIR: 'C:\vt'
      RUST_BACKTRACE: '1'

    steps:
      - name: Checkout repository
        uses: actions/checkout@v6
        with:
          fetch-depth: 0

      - name: Install Rust toolchain
        uses: actions-rust-lang/setup-rust-toolchain@v2
        with:
          components: rustfmt
          cache-all-crates: true

      - name: Patch make.rs and build Release
        shell: pwsh
        run: |
          $ErrorActionPreference = 'Stop'
          Set-Location $env:GITHUB_WORKSPACE

          $makeFile = Join-Path $env:GITHUB_WORKSPACE 'crates\victory-gpu\src\pipeline\make.rs'
          $code = [System.IO.File]::ReadAllText($makeFile)
          $target = '.name(format!("victory-pipelines-{i}"))'
          if (-not $code.Contains($target)) {
            throw 'Target line not found in make.rs'
          }
          $code = $code.Replace($target, '.name(format!("victory-pipelines-{i}")).stack_size(64 << 20)')
          $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
          [System.IO.File]::WriteAllText($makeFile, $code, $utf8NoBom)
          Write-Host 'Patched make.rs with 64 MiB stack_size.' -ForegroundColor Green

          cargo build --release --locked -p victory
          if ($LASTEXITCODE -ne 0) { throw "cargo build failed with code $LASTEXITCODE" }

      - name: Package drop-in archive
        shell: pwsh
        run: |
          $ErrorActionPreference = 'Stop'
          $exe = 'C:\vt\release\victory.exe'
          if (-not (Test-Path $exe)) { throw "Missing built executable: $exe" }

          $dist = Join-Path $env:GITHUB_WORKSPACE 'dist'
          New-Item -ItemType Directory -Force -Path $dist | Out-Null
          Copy-Item -LiteralPath $exe -Destination (Join-Path $dist 'victory.exe') -Force

          $license = Join-Path $env:GITHUB_WORKSPACE 'LICENSE'
          if (Test-Path $license) { Copy-Item -LiteralPath $license -Destination (Join-Path $dist 'LICENSE') -Force }

          $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
          $vs = & $vswhere -latest -products '*' -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath
          $redistRoot = Join-Path $vs 'VC\Redist\MSVC'
          $runtime = $null
          if (Test-Path $redistRoot) {
            $runtime = Get-ChildItem -Path $redistRoot -Filter 'vcruntime140.dll' -File -Recurse -ErrorAction SilentlyContinue |
              Where-Object { $_.FullName -match '\\x64\\Microsoft\.VC[0-9]+\.CRT\\vcruntime140\.dll$' } |
              Sort-Object LastWriteTime -Descending |
              Select-Object -First 1
          }
          if ($runtime) {
            Get-ChildItem -Path $runtime.DirectoryName -Filter '*.dll' -File |
              ForEach-Object { Copy-Item -LiteralPath $_.FullName -Destination $dist -Force }
          }
          elseif (Test-Path (Join-Path $env:WINDIR 'System32\vcruntime140.dll')) {
            Copy-Item (Join-Path $env:WINDIR 'System32\vcruntime140.dll') -Destination $dist -Force
            $runtime1401 = Join-Path $env:WINDIR 'System32\vcruntime140_1.dll'
            if (Test-Path $runtime1401) { Copy-Item $runtime1401 -Destination $dist -Force }
          }

          $bat = @'
          @echo off
          setlocal EnableExtensions
          for %%I in ("%~dp0.") do set "VICTORY_GAME_DIR=%%~fI"
          if not exist "%VICTORY_GAME_DIR%\game_scarlett_master.exe" (
            echo ERROR: game_scarlett_master.exe was not found in "%VICTORY_GAME_DIR%".
            pause
            exit /b 2
          )
          if not defined LOCALAPPDATA set "LOCALAPPDATA=%USERPROFILE%\AppData\Local"
          set "VICTORY_CACHE_DIR=%LOCALAPPDATA%\VIctory\cache-cmp40hx"
          set "VICTORY_DATA_DIR=%LOCALAPPDATA%\VIctory\data-cmp40hx"
          if not exist "%VICTORY_CACHE_DIR%" mkdir "%VICTORY_CACHE_DIR%"
          if not exist "%VICTORY_DATA_DIR%" mkdir "%VICTORY_DATA_DIR%"
          set "VICTORY_PIPELINE_WORKERS=2"
          set "VICTORY_TEXTURE_NO_WAIT=0"
          set "VICTORY_CARD_STEPS=0"
          set "VICTORY_WIDE_BACK=0"
          set "VICTORY_MAP_THREADS=1"
          set "VICTORY_AMBIENT_AIR=1.5"
          set "VICTORY_RELAY=2"
          set "VICTORY_CARD_REHASH_RUNS=1"
          set "VICTORY_JOIN_COPIES=1"
          set "VICTORY_INDIRECT_WINDOW=1"
          set "VICTORY_RELAY_COPY=1"
          set "VICTORY_INDIRECT_BATCH=2"
          set "VICTORY_CARD_AWAKE=1"
          set "VICTORY_SHOW_AFTER=1"
          set "VICTORY_AMBIENT=0.8"
          set "VICTORY_THIN=1"
          set "VICTORY_JOIN_PARTS=8"
          set "VICTORY_UPLOAD_AHEAD=1"
          set "VICTORY_LEVELS_ON_DEMAND=1"
          set "VICTORY_CARD_BUFFERS_MIN_KB=64"
          set "VICTORY_LOG=warn"
          "%~dp0victory.exe" run "%VICTORY_GAME_DIR%\game_scarlett_master.exe" --console series-s --execute
          set "RC=%ERRORLEVEL%"
          echo.
          echo VIctory exited with code %RC%.
          pause
          exit /b %RC%
          '@
          Set-Content -LiteralPath (Join-Path $dist 'Start-VIctory.bat') -Value $bat -Encoding Ascii

      - name: Upload built package artifact
        uses: actions/upload-artifact@v4
        with:
          name: victory-cmp40hx-windows-x64
          path: dist
          if-no-files-found: error
