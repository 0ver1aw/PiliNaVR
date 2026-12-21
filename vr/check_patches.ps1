$ErrorActionPreference = 'Stop'

$repoRoot = Split-Path -Parent $PSScriptRoot
Push-Location $repoRoot

try {
    Write-Host '=== Checking vr/apply_branding.py syntax ===' -ForegroundColor Cyan
    python -m py_compile vr/apply_branding.py
    if ($LASTEXITCODE -ne 0) { throw "py_compile failed ($LASTEXITCODE)" }
    Write-Host 'OK: apply_branding.py' -ForegroundColor Green

    $patches = Get-ChildItem -Path 'vr/patches' -Filter '*.patch' | Sort-Object Name
    if ($patches.Count -eq 0) {
        Write-Host 'No patch files found in vr/patches/' -ForegroundColor Yellow
        exit 0
    }

    Write-Host "`n=== Checking $($patches.Count) patch(es) with git apply --check ===" -ForegroundColor Cyan
    foreach ($p in $patches) {
        Write-Host "Checking $($p.Name) ..."
        git apply --check --verbose $p.FullName
        if ($LASTEXITCODE -ne 0) {
            throw "Patch conflict: $($p.Name)"
        }
        Write-Host "OK: $($p.Name)" -ForegroundColor Green
    }

    Write-Host "`nAll VR patches and branding script passed pre-check." -ForegroundColor Green
}
finally {
    Pop-Location
}
