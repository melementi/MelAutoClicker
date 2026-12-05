param([string]$ExpectedVersion)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$iss = Join-Path $root 'installer\MelAutoClicker.iss'
$app = Join-Path $root 'MelAutoClicker.ps1'

$m = [regex]::Match([IO.File]::ReadAllText($iss), '(?m)^#define AppVer "([^"]+)"')
if (-not $m.Success) { throw "No AppVer in $iss" }
$version = $m.Groups[1].Value
Write-Host "Version $version"

if ($ExpectedVersion -and $ExpectedVersion -ne $version) {
    throw "Expected version $ExpectedVersion, but installer\MelAutoClicker.iss has $version."
}
$setupName = "MelAutoClicker-Setup-$version.exe"
if (-not [IO.File]::ReadAllText((Join-Path $root 'README.md')).Contains($setupName)) {
    throw "README.md does not mention $setupName. Update the README to version $version."
}

$tested = $false
foreach ($shell in 'powershell.exe', 'pwsh.exe') {
    if (-not (Get-Command $shell -ErrorAction SilentlyContinue)) { Write-Host "$shell not found, skipped."; continue }
    Write-Host "Self-test on $shell"
    & $shell -NoProfile -ExecutionPolicy Bypass -File $app -SelfTest
    if ($LASTEXITCODE -ne 0) { throw "Self-test failed on $shell." }
    Write-Host "UI compile check on $shell"
    & $shell -NoProfile -ExecutionPolicy Bypass -File $app -UiCheck
    if ($LASTEXITCODE -ne 0) { throw "UI compile check failed on $shell." }
    $tested = $true
}
if (-not $tested) { throw 'Neither powershell.exe nor pwsh.exe was found to run self-tests.' }

$iscc = (Get-Command ISCC.exe -ErrorAction SilentlyContinue).Source
if (-not $iscc) {
    $iscc = @($env:LOCALAPPDATA, ${env:ProgramFiles(x86)}, $env:ProgramFiles) |
        Where-Object { $_ } |
        ForEach-Object { Join-Path $_ 'Programs\Inno Setup 6\ISCC.exe'; Join-Path $_ 'Inno Setup 6\ISCC.exe' } |
        Where-Object { Test-Path -LiteralPath $_ } |
        Select-Object -First 1
}
if (-not $iscc) { throw 'ISCC.exe not found. Install Inno Setup 6.' }

& $iscc /Q $iss
if ($LASTEXITCODE -ne 0) { throw "ISCC failed with exit code $LASTEXITCODE." }

$exe = Join-Path $root "dist\$setupName"
if (-not (Test-Path -LiteralPath $exe)) { throw "Build output $exe not found." }
$hash = (Get-FileHash -LiteralPath $exe -Algorithm SHA256).Hash.ToLowerInvariant()
[IO.File]::WriteAllText("$exe.sha256", "$hash  $setupName`n")
Write-Host "Built $exe"
Write-Host "SHA256 $hash"
