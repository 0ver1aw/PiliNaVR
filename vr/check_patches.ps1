$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
Push-Location $repoRoot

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

function Resolve-Python {
    $candidates = @()
    $cmd = Get-Command python -ErrorAction SilentlyContinue
    if ($cmd) { $candidates += $cmd.Source }
    if ($env:LOCALAPPDATA) {
        $found = Get-ChildItem -Path (Join-Path $env:LOCALAPPDATA 'Programs\Python\Python*\python.exe') -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending
        foreach ($item in $found) { $candidates += $item.FullName }
    }
    foreach ($py in $candidates) {
        $probe = Invoke-NativeText { & $py -c "import sys; print(sys.version_info[0])" }
        if ($probe.ExitCode -eq 0 -and $probe.Output.Trim() -match '^\d+$') {
            return $py
        }
    }
    throw "No usable Python interpreter found (Windows Store alias skipped)."
}

function Assert-PatchHygiene([string]$PatchPath) {
    $bytes = [System.IO.File]::ReadAllBytes($PatchPath)
    if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
        throw "Patch has UTF-8 BOM: $PatchPath. Export as UTF-8 without BOM."
    }
    if ($bytes -contains 0x0D) {
        throw "Patch contains CR (CRLF) bytes: $PatchPath. Normalize to LF."
    }
    $text = [System.Text.Encoding]::UTF8.GetString($bytes)
    $testDiffs = @([regex]::Matches($text, '(?m)^diff --git a/test/.*$') | ForEach-Object { $_.Value })
    if ($testDiffs.Count -gt 0) {
        throw "Patch must exclude test/ files (keep tests in PiliNaVR repo main): $($testDiffs -join '; '). Regenerate with: git diff HEAD -- . ':!test'"
    }
    $badModes = @([regex]::Matches($text, '(?m)^new file mode (?!100644\b)(\d+)$') | ForEach-Object { $_.Value })
    if ($badModes.Count -gt 0) {
        throw "Patch contains non-100644 new file mode: $($badModes -join '; ')"
    }
}

try {
    Write-Host '=== Checking vr/apply_branding.py syntax ===' -ForegroundColor Cyan
    $pythonExe = Resolve-Python
    $py = Invoke-NativeText { & $pythonExe -m py_compile vr/apply_branding.py }
    if ($py.ExitCode -ne 0) { throw "py_compile failed ($($py.ExitCode)): $($py.Output)" }
    Write-Host "OK: apply_branding.py ($pythonExe)" -ForegroundColor Green

    $patches = @(Get-ChildItem -Path 'vr/patches' -Filter '*.patch' | Sort-Object Name)
    if ($patches.Count -eq 0) {
        Write-Host 'No patch files found in vr/patches/' -ForegroundColor Yellow
        exit 0
    }

    Write-Host "`n=== Checking $($patches.Count) patch(es) for hygiene & git apply --check ===" -ForegroundColor Cyan
    foreach ($p in $patches) {
        Write-Host "Checking $($p.Name) ..."
        Assert-PatchHygiene $p.FullName
        $forward = Invoke-NativeText { & git apply --check $p.FullName }
        if ($forward.ExitCode -eq 0) {
            Write-Host "OK: $($p.Name) (applies to clean tree)" -ForegroundColor Green
            continue
        }
        $reverse = Invoke-NativeText { & git apply --reverse --check $p.FullName }
        if ($reverse.ExitCode -eq 0) {
            Write-Host "OK: $($p.Name) (already applied in working tree)" -ForegroundColor Green
            continue
        }
        throw "Patch conflict: $($p.Name)`n$($forward.Output)"
    }

    Write-Host "`nAll VR patches and branding script passed pre-check." -ForegroundColor Green
    exit 0
}
finally {
    Pop-Location
}
