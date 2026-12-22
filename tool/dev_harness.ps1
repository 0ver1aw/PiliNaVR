<#
.SYNOPSIS
  PiliNaVR local dev & debug harness (Flutter Hot Reload + VM Service + Patch Queue helpers).

.EXAMPLE
  .\tool\dev_harness.ps1 doctor
  .\tool\dev_harness.ps1 run -Target windows
  .\tool\dev_harness.ps1 run -Target emu
  .\tool\dev_harness.ps1 run -Target pico
  .\tool\dev_harness.ps1 reload
  .\tool\dev_harness.ps1 logs -Lines 100
  .\tool\dev_harness.ps1 stop
  .\tool\dev_harness.ps1 patch-check
  .\tool\dev_harness.ps1 patch-apply
  .\tool\dev_harness.ps1 patch-export
#>

[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('doctor', 'run', 'reload', 'reassemble', 'status', 'tree', 'logs', 'stop', 'test', 'patch-check', 'patch-apply', 'patch-export')]
    [string]$Action = 'doctor',

    [ValidateSet('windows', 'emu', 'pico')]
    [string]$Target = 'windows',

    [int]$Port = 8181,
    [int]$Lines = 80,
    [string]$Grep = '',
    [string]$PicoSerial = '192.168.31.86:5555',
    [string]$TestPath = 'test',
    [switch]$WritePatch
)

$ErrorActionPreference = 'Stop'
$RepoRoot = Split-Path -Parent $PSScriptRoot
$DevDir = Join-Path $RepoRoot '.dev'
$VmServiceFile = Join-Path $DevDir 'vmservice.json'
$LogFile = Join-Path $DevDir 'flutter.log'
$ErrFile = Join-Path $DevDir 'flutter.err.log'
$PidFile = Join-Path $DevDir 'flutter.pid'
$LauncherPidFile = Join-Path $DevDir 'launcher.pid'
$PatchFile = Join-Path $RepoRoot 'vr\patches\0001-pilinavr-vr-all.patch'
$PatchPathspec = @('lib', 'android', 'assets', 'pubspec.yaml')

function Get-Setting([string]$Name) {
    $v = [Environment]::GetEnvironmentVariable($Name, 'Process')
    if (-not $v) { $v = [Environment]::GetEnvironmentVariable($Name, 'User') }
    return $v
}

function Get-FlutterRoot {
    $root = Get-Setting 'FLUTTER_ROOT'
    if ($root -and (Test-Path (Join-Path $root 'bin\flutter.bat'))) { return $root }
    $fallback = Join-Path $env:USERPROFILE 'flutter'
    if (Test-Path (Join-Path $fallback 'bin\flutter.bat')) { return $fallback }
    return $null
}

function Get-FlutterCommand {
    if (Get-Command fvm -ErrorAction SilentlyContinue) {
        return [pscustomobject]@{ Exe = 'fvm'; Prefix = @('flutter') }
    }
    $cmd = Get-Command flutter -ErrorAction SilentlyContinue
    if ($cmd) {
        return [pscustomobject]@{ Exe = $cmd.Source; Prefix = @() }
    }
    $root = Get-FlutterRoot
    if ($root) {
        return [pscustomobject]@{ Exe = (Join-Path $root 'bin\flutter.bat'); Prefix = @() }
    }
    throw 'Flutter not found (PATH, FLUTTER_ROOT, or %USERPROFILE%\flutter). Install Flutter 3.47.9 first.'
}

function Get-AndroidSdkRoot {
    foreach ($root in @((Get-Setting 'ANDROID_HOME'), (Get-Setting 'ANDROID_SDK_ROOT'), (Join-Path $env:LOCALAPPDATA 'Android\Sdk'))) {
        if ($root -and (Test-Path $root)) { return $root }
    }
    return $null
}

function Get-AdbCommand {
    $cmd = Get-Command adb -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $sdk = Get-AndroidSdkRoot
    if ($sdk) {
        $p = Join-Path $sdk 'platform-tools\adb.exe'
        if (Test-Path $p) { return $p }
    }
    return $null
}

function Ensure-DevDir {
    if (-not (Test-Path $DevDir)) {
        New-Item -ItemType Directory -Path $DevDir | Out-Null
    }
}

function Resolve-DeviceId([string]$TargetName) {
    switch ($TargetName) {
        'windows' { return 'windows' }
        'pico' { return $PicoSerial }
        'emu' {
            $adb = Get-AdbCommand
            if ($adb) {
                $prevEap = $ErrorActionPreference
                $ErrorActionPreference = 'Continue'
                try {
                    $devLines = & $adb devices -l 2>$null
                }
                finally {
                    $ErrorActionPreference = $prevEap
                }
                $online = @($devLines | Where-Object { $_ -match '^\S+\s+device(\s|$)' })
                $emus = @($online | Where-Object { $_ -match '^\s*emulator-\d+\s+device(\s|$)' })
                $match = @($emus | Where-Object { $_ -match '(?i)swan|pico' } | Select-Object -First 1)
                if ($match.Count -eq 0) {
                    $match = @($emus | Select-Object -First 1)
                }
                if ($match.Count -gt 0) {
                    return (($match[0] -split '\s+')[0])
                }
            }
            return 'emulator-5554'
        }
    }
}

function Format-CmdArg([string]$Value) {
    if ($Value -match '[\s&|<>^]') { return '"' + $Value + '"' }
    return $Value
}

function Invoke-NativeText([scriptblock]$Block) {
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Block 2>&1 | ForEach-Object { "$_" }
        return @{ ExitCode = $LASTEXITCODE; Output = (($out | Where-Object { $_ }) -join "`n") }
    }
    finally {
        $ErrorActionPreference = $prevEap
    }
}

function Invoke-NativeQuiet([scriptblock]$Block) {
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        & $Block *> $null
        return $LASTEXITCODE
    }
    finally {
        $ErrorActionPreference = $prevEap
    }
}

function Ensure-PluginJunctions {
    $depsFile = Join-Path $RepoRoot '.flutter-plugins-dependencies'
    if (-not (Test-Path $depsFile)) { return }
    $deps = Get-Content $depsFile -Raw | ConvertFrom-Json
    foreach ($pair in @(@('windows', 'windows\flutter\ephemeral\.plugin_symlinks'), @('linux', 'linux\flutter\ephemeral\.plugin_symlinks'))) {
        $plat = $pair[0]
        $dir = Join-Path $RepoRoot $pair[1]
        $plugins = @($deps.plugins.$plat)
        if ($plugins.Count -eq 0) { continue }
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        foreach ($p in $plugins) {
            $link = Join-Path $dir $p.name
            if (Test-Path $link) { continue }
            $target = ($p.path -replace '\\{2,}', '\').TrimEnd('\')
            $null = Invoke-NativeQuiet { & cmd.exe /c mklink /J "`"$link`"" "`"$target`"" }
        }
    }
}

function Write-Check([string]$Name, [bool]$Ok, [string]$Detail, [bool]$Critical = $true) {
    if ($Ok) {
        Write-Host ("[PASS] {0}: {1}" -f $Name, $Detail) -ForegroundColor Green
    }
    elseif ($Critical) {
        Write-Host ("[FAIL] {0}: {1}" -f $Name, $Detail) -ForegroundColor Red
        $script:DoctorFailures++
    }
    else {
        Write-Host ("[WARN] {0}: {1}" -f $Name, $Detail) -ForegroundColor Yellow
    }
}

function Invoke-Doctor {
    $script:DoctorFailures = 0
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        Write-Host '=== PiliNaVR Dev Harness Doctor ===' -ForegroundColor Cyan

        $flutterRoot = Get-FlutterRoot
        $f = $null
        try { $f = Get-FlutterCommand } catch { }
        if ($f) {
            $verArgs = @($f.Prefix) + @('--version', '--suppress-analytics')
            $verOut = & $f.Exe @verArgs 2>&1
            $verLine = @($verOut | Where-Object { "$_" -match '^Flutter 3\.' } | Select-Object -First 1)
            $verText = if ($verLine.Count -gt 0) { ("$($verLine[0])" -replace '\s+', ' ').Trim() } else { 'unknown' }
            Write-Check 'Flutter' $true ("{0} | {1}" -f ((@($f.Exe) + @($f.Prefix)) -join ' '), $verText) $false
            if ($verText -match '^Flutter 3\.47\.9\b') {
                Write-Host '[PASS] Flutter version: 3.47.9' -ForegroundColor Green
            }
            else {
                Write-Check 'Flutter version' $false "expected 3.47.9, got: $verText" $true
            }
        }
        else {
            Write-Check 'Flutter' $false 'not found (PATH, FLUTTER_ROOT, or %USERPROFILE%\flutter)' $true
        }

        if ($flutterRoot) {
            $sdkStatus = @(& git -C $flutterRoot status --porcelain 2>$null | Where-Object { $_ })
            if ($sdkStatus.Count -gt 0) {
                Write-Host ("[PASS] Flutter SDK patches: {0} modified file(s) in {1}" -f $sdkStatus.Count, $flutterRoot) -ForegroundColor Green
            }
            else {
                Write-Check 'Flutter SDK patches' $false "not applied; run lib\scripts\patch.ps1 android with FLUTTER_ROOT=$flutterRoot" $true
            }
        }

        $gitCmd = Get-Command git -ErrorAction SilentlyContinue
        if ($gitCmd) {
            Write-Host ("[PASS] git: {0}" -f (& git --version 2>&1)) -ForegroundColor Green
        }
        else {
            Write-Check 'git' $false 'git not found on PATH' $true
        }

        $pyCmd = Get-Command python -ErrorAction SilentlyContinue
        if ($pyCmd) {
            $pyVer = & python --version 2>&1
            Write-Host ("[PASS] python: {0}" -f ("$pyVer" -replace '\s+', ' ')) -ForegroundColor Green
        }
        else {
            Write-Check 'python' $false 'python not found on PATH' $true
        }

        $sdk = Get-AndroidSdkRoot
        if ($sdk) {
            $plat = @(Get-ChildItem (Join-Path $sdk 'platforms') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like 'android-37*' })
            Write-Check 'Android platform 37' ($plat.Count -gt 0) ($(if ($plat.Count -gt 0) { ($plat.Name -join ', ') } else { "missing under $sdk\platforms (sdkmanager 'platforms;android-37.0')" })) $true
            $bt = @(Get-ChildItem (Join-Path $sdk 'build-tools') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '37*' })
            Write-Check 'Android build-tools 37' ($bt.Count -gt 0) ($(if ($bt.Count -gt 0) { ($bt.Name -join ', ') } else { "missing under $sdk\build-tools (sdkmanager 'build-tools;37.0.0')" })) $true
            $ndk = @(Get-ChildItem (Join-Path $sdk 'ndk') -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '28.2*' })
            Write-Check 'Android NDK 28.2' ($ndk.Count -gt 0) ($(if ($ndk.Count -gt 0) { ($ndk.Name -join ', ') } else { "missing under $sdk\ndk (sdkmanager 'ndk;28.2.13676358')" })) $true
        }
        else {
            Write-Check 'Android SDK' $false 'not found (ANDROID_HOME, ANDROID_SDK_ROOT, or %LOCALAPPDATA%\Android\Sdk)' $true
        }

        $javaHome = Get-Setting 'JAVA_HOME'
        $javaExe = $null
        if ($javaHome -and (Test-Path (Join-Path $javaHome 'bin\java.exe'))) { $javaExe = Join-Path $javaHome 'bin\java.exe' }
        elseif (Get-Command java -ErrorAction SilentlyContinue) { $javaExe = (Get-Command java).Source }
        if ($javaExe) {
            $javaVer = (& $javaExe -version 2>&1 | Select-Object -First 1)
            Write-Host ("[PASS] java: {0} ({1})" -f $javaExe, "$javaVer") -ForegroundColor Green
        }
        else {
            Write-Check 'java' $false 'JAVA_HOME not set and java not on PATH' $true
        }

        $nuget = Get-Command nuget -ErrorAction SilentlyContinue
        if (-not $nuget) {
            $nugetExe = Join-Path $env:USERPROFILE '.local\bin\nuget.exe'
            if (Test-Path $nugetExe) { $nuget = $nugetExe }
        }
        if ($nuget) {
            Write-Host '[PASS] nuget: found (needed for Windows target plugins)' -ForegroundColor Green
        }
        else {
            Write-Check 'nuget' $false 'not found; Windows target build needs nuget.exe on PATH' $false
        }

        $adb = Get-AdbCommand
        if ($adb) {
            Write-Host ("[PASS] adb: {0}" -f $adb) -ForegroundColor Green
            $devices = @(& $adb devices 2>$null)
            Write-Host '  devices:' -ForegroundColor Cyan
            foreach ($line in $devices) { Write-Host "    $line" }
        }
        else {
            Write-Check 'adb' $false 'adb not found (PATH or Android SDK platform-tools)' $true
        }

        if (Test-Path $PatchFile) {
            & git -C $RepoRoot apply --reverse --check $PatchFile 2>$null
            if ($LASTEXITCODE -eq 0) {
                Write-Host '[PASS] VR patch: applied in working tree' -ForegroundColor Green
            }
            else {
                & git -C $RepoRoot apply --check $PatchFile 2>$null
                if ($LASTEXITCODE -eq 0) {
                    Write-Host '[PASS] VR patch: clean upstream tree, patch applies' -ForegroundColor Green
                }
                else {
                    Write-Check 'VR patch' $false 'conflict with working tree' $true
                }
            }
        }
        else {
            Write-Check 'VR patch' $false "missing: $PatchFile" $true
        }

        Write-Host "`n--- Active harness session ---" -ForegroundColor Cyan
        $statusOut = & python (Join-Path $RepoRoot 'tool\dev_ctl.py') status 2>&1
        Write-Host (($statusOut | ForEach-Object { "$_" }) -join "`n")
    }
    finally {
        $ErrorActionPreference = $prevEap
    }

    if ($script:DoctorFailures -gt 0) {
        Write-Host "`nDoctor found $($script:DoctorFailures) issue(s)." -ForegroundColor Red
        return 1
    }
    Write-Host "`nAll critical checks passed." -ForegroundColor Green
    return 0
}

Push-Location $RepoRoot
try {
    switch ($Action) {
        'doctor' {
            $rc = Invoke-Doctor
            exit $rc
        }

        'run' {
            Ensure-DevDir
            $f = Get-FlutterCommand
            $device = Resolve-DeviceId $Target
            if ($Target -eq 'windows') { Ensure-PluginJunctions }
            Remove-Item $VmServiceFile, $PidFile, $LauncherPidFile, $LogFile, $ErrFile -ErrorAction SilentlyContinue

            $tokens = @($f.Exe) + @($f.Prefix)
            $tokens += @(
                'run',
                '-d', $device,
                '--debug',
                "--host-vmservice-port=$Port",
                "--vmservice-out-file=$VmServiceFile",
                "--pid-file=$PidFile"
            )

            $flutterRoot = Get-FlutterRoot
            $adb = Get-AdbCommand
            $pathParts = @()
            if ($flutterRoot) { $pathParts += (Join-Path $flutterRoot 'bin') }
            if ($adb) { $pathParts += (Split-Path -Parent $adb) }
            $localBin = Join-Path $env:USERPROFILE '.local\bin'
            if (Test-Path $localBin) { $pathParts += $localBin }

            $cmdLine = ($tokens | ForEach-Object { Format-CmdArg $_ }) -join ' '
            $launchLines = @(
                '@echo off',
                'setlocal',
                "cd /d `"$RepoRoot`""
            )
            if ($flutterRoot) { $launchLines += "set `"FLUTTER_ROOT=$flutterRoot`"" }
            $pubCache = Get-Setting 'PUB_CACHE'
            if ($pubCache) { $launchLines += "set `"PUB_CACHE=$pubCache`"" }
            if ($pathParts.Count -gt 0) {
                $launchLines += ("set `"PATH={0};%PATH%`"" -f ($pathParts -join ';'))
            }
            $launchLines += ("{0} > `"{1}`" 2>&1" -f $cmdLine, $LogFile)
            $launchCmd = Join-Path $DevDir 'launch.cmd'
            [System.IO.File]::WriteAllText($launchCmd, (($launchLines -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))

            Write-Host "Starting Flutter debug session on target '$Target' ($device)..." -ForegroundColor Cyan
            Write-Host "  VM Service Port : $Port (metadata -> .dev/vmservice.json)"
            Write-Host "  Logs            : .dev/flutter.log"
            Write-Host "  AI reload       : .\tool\dev_harness.ps1 reload"

            $cmdArg = '"' + $launchCmd + '"'
            $proc = Start-Process -FilePath $env:ComSpec -ArgumentList @('/d', '/c', $cmdArg) -WorkingDirectory $RepoRoot -WindowStyle Hidden -PassThru
            Set-Content -Path $LauncherPidFile -Value $proc.Id -Encoding ascii
            Write-Host "Launched PID $($proc.Id). First build compiles once; subsequent edits hot-reload in <1s." -ForegroundColor Green
            Write-Host 'Check readiness with: .\tool\dev_harness.ps1 status'
        }

        'reload' {
            python tool\dev_ctl.py reload
            exit $LASTEXITCODE
        }

        'reassemble' {
            python tool\dev_ctl.py reassemble
            exit $LASTEXITCODE
        }

        'status' {
            python tool\dev_ctl.py status
            exit $LASTEXITCODE
        }

        'tree' {
            python tool\dev_ctl.py tree
            exit $LASTEXITCODE
        }

        'logs' {
            $pyArgs = @('tool\dev_ctl.py', 'logs', '--lines', "$Lines")
            if ($Grep) { $pyArgs += @('--grep', $Grep) }
            python @pyArgs
            exit $LASTEXITCODE
        }

        'stop' {
            $pids = @()
            foreach ($pf in @($PidFile, $LauncherPidFile)) {
                if (Test-Path $pf) {
                    $pidVal = (Get-Content $pf -ErrorAction SilentlyContinue | Select-Object -First 1)
                    if ($pidVal -match '^\d+$') { $pids += [int]$pidVal }
                    Remove-Item $pf -ErrorAction SilentlyContinue
                }
            }
            foreach ($p in ($pids | Select-Object -Unique)) {
                $prevEap = $ErrorActionPreference
                $ErrorActionPreference = 'Continue'
                & taskkill.exe /PID $p /T /F *> $null
                Stop-Process -Id $p -Force -ErrorAction SilentlyContinue
                $ErrorActionPreference = $prevEap
                Write-Host "Stopped process tree PID $p" -ForegroundColor Yellow
            }
            Remove-Item $VmServiceFile -ErrorAction SilentlyContinue
            Write-Host 'Harness session cleaned up.' -ForegroundColor Green
        }

        'test' {
            $f = Get-FlutterCommand
            $testArgs = @($f.Prefix) + @('test', $TestPath)
            $prevEap = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                & $f.Exe @testArgs
            }
            finally {
                $ErrorActionPreference = $prevEap
            }
            exit $LASTEXITCODE
        }

        'patch-check' {
            & (Join-Path $RepoRoot 'vr\check_patches.ps1')
            exit $LASTEXITCODE
        }

        'patch-apply' {
            $probe = Invoke-NativeText { & git -C $RepoRoot apply --reverse --check $PatchFile }
            if ($probe.ExitCode -eq 0) {
                Write-Host 'Patch already applied in working tree.' -ForegroundColor Yellow
                exit 0
            }
            $probe = Invoke-NativeText { & git -C $RepoRoot apply --check $PatchFile }
            if ($probe.ExitCode -ne 0) { throw "Patch check failed; resolve conflicts before applying. $($probe.Output)" }
            $apply = Invoke-NativeText { & git -C $RepoRoot apply $PatchFile }
            if ($apply.ExitCode -ne 0) { throw "git apply failed. $($apply.Output)" }
            Write-Host "Applied $PatchFile" -ForegroundColor Green
        }

        'patch-export' {
            Ensure-DevDir
            $outPath = if ($WritePatch) { $PatchFile } else { Join-Path $DevDir '0001-pilinavr-vr-all.candidate.patch' }

            $untracked = @(& git -C $RepoRoot ls-files --others --exclude-standard -- @PatchPathspec | Where-Object { $_ })
            if ($untracked.Count -gt 0) {
                $addRes = Invoke-NativeText { & git -C $RepoRoot add -N -- @untracked }
                if ($addRes.ExitCode -ne 0) { throw "git add -N failed: $($addRes.Output)" }
            }
            $tmpOut = Join-Path $DevDir 'export.tmp.patch'
            $tmpErr = Join-Path $DevDir 'export.err.txt'
            $tmpCmd = Join-Path $DevDir 'export.cmd'
            try {
                $gitExe = (Get-Command git).Source
                $cmdLine = '"{0}" -C "{1}" -c core.quotepath=false diff --no-color --no-ext-diff -- {2} > "{3}" 2> "{4}"' -f $gitExe, $RepoRoot, ($PatchPathspec -join ' '), $tmpOut, $tmpErr
                [System.IO.File]::WriteAllText($tmpCmd, ("@echo off`r`n" + $cmdLine + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
                $diffRes = Invoke-NativeText { & $env:ComSpec /d /c $tmpCmd }
                if ($diffRes.ExitCode -ne 0) {
                    $errText = Get-Content $tmpErr -Raw -ErrorAction SilentlyContinue
                    throw "git diff failed: $errText"
                }
                $text = [System.IO.File]::ReadAllText($tmpOut, [System.Text.Encoding]::UTF8)
            }
            finally {
                if ($untracked.Count -gt 0) {
                    $null = Invoke-NativeQuiet { & git -C $RepoRoot reset -q -- @untracked }
                }
                Remove-Item $tmpOut, $tmpErr, $tmpCmd -ErrorAction SilentlyContinue
            }

            $text = ($text -replace "`r`n", "`n").TrimEnd("`n") + "`n"
            if (-not $text.Trim()) {
                throw 'No diff to export under lib/, android/, assets/, pubspec.yaml. Run patch-apply and make edits first.'
            }
            [System.IO.File]::WriteAllText($outPath, $text, (New-Object System.Text.UTF8Encoding($false)))
            Write-Host "Exported diff -> $outPath" -ForegroundColor Green
            if (-not $WritePatch) {
                Write-Host 'Review it first. Pass -WritePatch to overwrite vr\patches\0001-pilinavr-vr-all.patch.' -ForegroundColor Yellow
            }
        }
    }
}
finally {
    Pop-Location
}
