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

try {
    Write-Host '=== Checking vr/apply_branding.py syntax ===' -ForegroundColor Cyan
    $py = Invoke-NativeText { & python -m py_compile vr/apply_branding.py }
    if ($py.ExitCode -ne 0) { throw "py_compile failed ($($py.ExitCode)): $($py.Output)" }
    Write-Host 'OK: apply_branding.py' -ForegroundColor Green

    $patches = @(Get-ChildItem -Path 'vr/patches' -Filter '*.patch' | Sort-Object Name)
    if ($patches.Count -eq 0) {
        Write-Host 'No patch files found in vr/patches/' -ForegroundColor Yellow
        exit 0
    }

    Write-Host "`n=== Checking $($patches.Count) patch(es) with git apply --check ===" -ForegroundColor Cyan
    foreach ($p in $patches) {
        Write-Host "Checking $($p.Name) ..."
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
