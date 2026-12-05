param(
    [string]$InstallDir = (Join-Path $(if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { [Environment]::GetFolderPath('LocalApplicationData') }) 'Programs\MelAutoClicker'),
    [string]$ShortcutDir = [Environment]::GetFolderPath('Programs'),
    [switch]$RemoveProfiles,
    [switch]$KeepProfiles
)

$ErrorActionPreference = 'Stop'

function Test-MelRunning {
    try {
        $m = [System.Threading.Mutex]::OpenExisting('Local\MelAutoClicker')
        $m.Dispose()
        return $true
    } catch [System.Threading.WaitHandleCannotBeOpenedException] {
        return $false
    } catch [System.UnauthorizedAccessException] {
        return $true
    }
}

function Remove-MelLink([string]$Dir, [string]$AppDir) {
    $p = Join-Path $Dir 'MelAutoClicker.lnk'
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) { return }
    $shell = New-Object -ComObject WScript.Shell
    try {
        $lnkArgs = [string]$shell.CreateShortcut($p).Arguments
    } finally {
        [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
    }
    $quoted = '"' + (Join-Path $AppDir 'MelAutoClicker.ps1') + '"'
    if ($lnkArgs.IndexOf($quoted, [StringComparison]::OrdinalIgnoreCase) -lt 0) {
        Write-Host "Skipped $p (points to another install)"
        return
    }
    Remove-Item -LiteralPath $p -Force
    Write-Host "Removed $p"
}

try {
    if ($RemoveProfiles -and $KeepProfiles) { throw 'Use only one of -RemoveProfiles and -KeepProfiles.' }
    if (Test-MelRunning) { throw 'MelAutoClicker is running. Close it and run the uninstaller again.' }

    if (-not $PSBoundParameters.ContainsKey('InstallDir') -and $PSScriptRoot -and
        (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'MelAutoClicker.ps1') -PathType Leaf) -and
        -not (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'install.ps1') -PathType Leaf) -and
        -not (Test-Path -LiteralPath (Join-Path $PSScriptRoot '.git'))) {
        $InstallDir = $PSScriptRoot
    }

    $InstallDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($InstallDir)
    $ShortcutDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ShortcutDir)
    $installExists = Test-Path -LiteralPath $InstallDir
    if ($installExists -and -not (Test-Path -LiteralPath (Join-Path $InstallDir 'MelAutoClicker.ps1') -PathType Leaf)) {
        throw "$InstallDir does not contain MelAutoClicker.ps1. Nothing was removed."
    }
    if ($installExists -and (Test-Path -LiteralPath (Join-Path $InstallDir 'unins000.exe') -PathType Leaf)) {
        throw "$InstallDir was installed by the Setup program. Uninstall it from Settings > Apps > Installed apps. Nothing was removed."
    }

    Remove-MelLink $ShortcutDir $InstallDir
    Remove-MelLink ([Environment]::GetFolderPath('Desktop')) $InstallDir

    if ($installExists) {
        $root = $InstallDir.TrimEnd('\')
        $isInside = { param($p) $p = $p.TrimEnd('\'); $p.Equals($root, [StringComparison]::OrdinalIgnoreCase) -or $p.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase) }
        if (& $isInside (Get-Location).ProviderPath) {
            Set-Location ([System.IO.Path]::GetTempPath())
        }
        if (& $isInside ([Environment]::CurrentDirectory)) {
            [Environment]::CurrentDirectory = [System.IO.Path]::GetTempPath()
        }
        foreach ($name in 'MelAutoClicker.ps1', 'MelAutoClicker.ico', 'README.md', 'uninstall.ps1', 'LICENSE') {
            $f = Join-Path $InstallDir $name
            if (Test-Path -LiteralPath $f -PathType Leaf) { Remove-Item -LiteralPath $f -Force }
        }
        if (Get-ChildItem -LiteralPath $InstallDir -Force | Select-Object -First 1) {
            Write-Host "Removed the app files from $InstallDir. The folder holds other files and was kept."
        } else {
            Remove-Item -LiteralPath $InstallDir -Force
            Write-Host "Removed $InstallDir"
        }
    } else {
        Write-Host "$InstallDir not found, skipped."
    }

    $appData = if ($env:APPDATA) { $env:APPDATA } else { [Environment]::GetFolderPath('ApplicationData') }
    $profiles = Join-Path $appData 'MelAutoClicker'
    if (Test-Path -LiteralPath $profiles) {
        $remove = $false
        if ($RemoveProfiles) { $remove = $true }
        elseif (-not $KeepProfiles) {
            try { $remove = ((Read-Host "Delete saved profiles in $profiles ? (Y/N)") -match '^\s*[Yy]') } catch { $remove = $false }
        }
        if ($remove) {
            Remove-Item -LiteralPath $profiles -Recurse -Force
            Write-Host "Removed $profiles"
        } else {
            Write-Host "Kept $profiles"
        }
    }
    Write-Host 'MelAutoClicker uninstalled.'
} catch {
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
