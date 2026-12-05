param(
    [string]$InstallDir,
    [string]$ShortcutDir,
    [switch]$Desktop,
    [string]$Version
)

& {
    param($InstallDirArg, $ShortcutDirArg, $DesktopArg, $VersionArg)

    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $repo = 'melementi/MelAutoClicker'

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

    function Get-MelLatestTag([string]$RepoName) {
        try {
            $req = [System.Net.HttpWebRequest]::Create("https://github.com/$RepoName/releases/latest")
            $req.AllowAutoRedirect = $false
            $req.Timeout = 10000
            $req.UserAgent = 'MelAutoClicker-Installer'
            $resp = $req.GetResponse()
            try {
                $loc = $resp.Headers['Location']
            } finally {
                $resp.Close()
            }
            if ($loc -match '/releases/tag/([^/?#]+)$') { return $Matches[1] }
        } catch { }
        (Invoke-RestMethod -UseBasicParsing -Headers @{ 'User-Agent' = 'MelAutoClicker-Installer' } -Uri "https://api.github.com/repos/$RepoName/releases/latest").tag_name
    }

    function Resolve-MelPath([string]$Path) {
        $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
    }

    function New-MelLink([string]$Dir, [string]$AppDir) {
        if (-not (Test-Path -LiteralPath $Dir)) { [void](New-Item -ItemType Directory -Path $Dir -Force) }
        $path = Join-Path $Dir 'MelAutoClicker.lnk'
        $shell = New-Object -ComObject WScript.Shell
        try {
            $link = $shell.CreateShortcut($path)
            $link.TargetPath = Join-Path $env:WINDIR 'System32\conhost.exe'
            $link.Arguments = '--headless powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "' + (Join-Path $AppDir 'MelAutoClicker.ps1') + '"'
            $link.WorkingDirectory = $AppDir
            $ico = Join-Path $AppDir 'MelAutoClicker.ico'
            $link.IconLocation = if (Test-Path -LiteralPath $ico -PathType Leaf) { $ico + ',0' } else { (Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe') + ',0' }
            $link.WindowStyle = 7
            $link.Save()
        } finally {
            [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
        }
        $path
    }

    # The install folder that an existing MelAutoClicker.lnk in $Dir starts, or $null.
    function Get-MelLinkAppDir([string]$Dir) {
        $path = Join-Path $Dir 'MelAutoClicker.lnk'
        if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
        $shell = New-Object -ComObject WScript.Shell
        try {
            $lnkArgs = [string]$shell.CreateShortcut($path).Arguments
        } finally {
            [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell)
        }
        if ($lnkArgs -match '-File "([^"]+)\\MelAutoClicker\.ps1"') { return $Matches[1] }
        $null
    }

    # Refuse to repoint a shortcut that still starts another install that exists.
    function Assert-MelLinkFree([string]$Dir, [string]$AppDir) {
        $other = Get-MelLinkAppDir $Dir
        if (-not $other -or $other.TrimEnd('\') -eq $AppDir.TrimEnd('\')) { return }
        if (-not (Test-Path -LiteralPath (Join-Path $other 'MelAutoClicker.ps1') -PathType Leaf)) { return }
        throw "The shortcut $(Join-Path $Dir 'MelAutoClicker.lnk') starts another install in $other. Uninstall that one first, or pick another folder with -ShortcutDir."
    }

    function Install-MelAutoClicker {
        if (Test-MelRunning) { throw 'MelAutoClicker is running. Close it and run the installer again.' }

        $localAppData = if ($env:LOCALAPPDATA) { $env:LOCALAPPDATA } else { [Environment]::GetFolderPath('LocalApplicationData') }
        $defaultInstall = Join-Path $localAppData 'Programs\MelAutoClicker'
        $defaultShortcut = [Environment]::GetFolderPath('Programs')
        $customInstall = [bool]$InstallDirArg
        $customShortcut = [bool]$ShortcutDirArg
        $installDir = Resolve-MelPath $(if ($customInstall) { $InstallDirArg } else { $defaultInstall })
        $shortcutDir = Resolve-MelPath $(if ($customShortcut) { $ShortcutDirArg } else { $defaultShortcut })

        if (Test-Path -LiteralPath $installDir) {
            if (-not (Test-Path -LiteralPath $installDir -PathType Container)) { throw "$installDir is a file, not a folder." }
            if (Test-Path -LiteralPath (Join-Path $installDir 'unins000.exe') -PathType Leaf) {
                throw "$installDir was installed by the Setup program. Update it with the Setup program, or uninstall it first from Settings > Apps > Installed apps."
            }
            $hasApp = Test-Path -LiteralPath (Join-Path $installDir 'MelAutoClicker.ps1') -PathType Leaf
            $isEmpty = -not (Get-ChildItem -LiteralPath $installDir -Force | Select-Object -First 1)
            if (-not $hasApp -and -not $isEmpty) { throw "$installDir is not empty and has no MelAutoClicker.ps1. Pick an empty folder or a new one with -InstallDir." }
        }

        Assert-MelLinkFree $shortcutDir $installDir
        if ($DesktopArg) { Assert-MelLinkFree ([Environment]::GetFolderPath('Desktop')) $installDir }

        $localRoot = $null
        # Install local files only from a git clone. Elsewhere, a stray old MelAutoClicker.ps1 must not win over the release.
        if (-not $VersionArg -and $PSScriptRoot -and
            (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'MelAutoClicker.ps1') -PathType Leaf) -and
            (Test-Path -LiteralPath (Join-Path $PSScriptRoot '.git'))) { $localRoot = $PSScriptRoot }

        $stage = Join-Path ([System.IO.Path]::GetTempPath()) ('MelAutoClicker-install-' + [guid]::NewGuid().ToString('N'))
        [void](New-Item -ItemType Directory -Path $stage)
        try {
            $required = @('MelAutoClicker.ps1', 'README.md', 'uninstall.ps1')
            $optional = @('MelAutoClicker.ico', 'LICENSE')
            if ($localRoot) {
                Write-Warning "Installing the local files of the clone in $localRoot, not the latest release. Use -Version to install a release."
                Write-Host "Source: local files in $localRoot"
                foreach ($f in $required + $optional) {
                    $src = Join-Path $localRoot $f
                    if (Test-Path -LiteralPath $src -PathType Leaf) { Copy-Item -LiteralPath $src -Destination (Join-Path $stage $f) }
                    elseif ($f -eq 'MelAutoClicker.ps1') { throw "Missing $src" }
                    elseif ($required -contains $f) { Write-Warning "$f not found next to the installer, skipped." }
                }
            } else {
                try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch { }
                $tag = $VersionArg
                if (-not $tag) {
                    try {
                        $tag = Get-MelLatestTag $repo
                    } catch {
                        throw "Could not read the latest release: $($_.Exception.Message)"
                    }
                    if (-not $tag) { throw 'Could not determine the latest release tag.' }
                }
                if ($tag -notmatch '^[\w.\-]+$' -or $tag -match '\.\.') { throw "Bad version '$tag'." }
                $baseUrl = "https://raw.githubusercontent.com/$repo/$tag/"
                Write-Host "Source: $baseUrl"
                foreach ($f in $required + $optional) {
                    try {
                        Invoke-WebRequest -UseBasicParsing -Uri "$baseUrl$f" -OutFile (Join-Path $stage $f)
                    } catch {
                        if ($optional -contains $f -and [int]$_.Exception.Response.StatusCode -eq 404) { Remove-Item -LiteralPath (Join-Path $stage $f) -Force -ErrorAction SilentlyContinue; continue }
                        throw "Download of $f failed: $($_.Exception.Message)"
                    }
                }

                $sumsDir = Join-Path $stage 'sums'
                [void](New-Item -ItemType Directory -Path $sumsDir)
                $sumsFile = Join-Path $sumsDir 'SHA256SUMS.txt'
                $sumsUrl = "https://github.com/$repo/releases/download/$tag/SHA256SUMS.txt"
                $haveSums = $true
                try {
                    Invoke-WebRequest -UseBasicParsing -Uri $sumsUrl -OutFile $sumsFile
                } catch {
                    if ([int]$_.Exception.Response.StatusCode -ne 404) { throw "Download of SHA256SUMS.txt failed: $($_.Exception.Message)" }
                    $haveSums = $false
                    Write-Warning "Release $tag has no SHA256SUMS.txt, so the downloaded files were not verified."
                }
                if ($haveSums) {
                    $sums = @{}
                    foreach ($line in [IO.File]::ReadAllLines($sumsFile)) {
                        if ($line -match '^([0-9a-fA-F]{64}) [ *](.+)$') { $sums[$Matches[2].Trim()] = $Matches[1] }
                    }
                    foreach ($item in Get-ChildItem -LiteralPath $stage -File) {
                        if (-not $sums.ContainsKey($item.Name)) { throw "$($item.Name) is not listed in SHA256SUMS.txt of release $tag. Nothing was installed." }
                        $hash = (Get-FileHash -LiteralPath $item.FullName -Algorithm SHA256).Hash
                        if ($hash -ne $sums[$item.Name]) { throw "$($item.Name) does not match SHA256SUMS.txt of release $tag. Nothing was installed." }
                    }
                    Write-Host "Verified the downloaded files against $sumsUrl"
                }
            }

            if (-not (Test-Path -LiteralPath $installDir)) { [void](New-Item -ItemType Directory -Path $installDir -Force) }
            foreach ($item in Get-ChildItem -LiteralPath $stage -File) {
                Copy-Item -LiteralPath $item.FullName -Destination (Join-Path $installDir $item.Name) -Force
                Write-Host "Installed $(Join-Path $installDir $item.Name)"
            }

            Write-Host "Shortcut $(New-MelLink $shortcutDir $installDir)"
            if ($DesktopArg) {
                Write-Host "Shortcut $(New-MelLink ([Environment]::GetFolderPath('Desktop')) $installDir)"
            }
        } finally {
            Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
        }
        $hint = 'powershell -NoProfile -ExecutionPolicy Bypass -File "' + (Join-Path $installDir 'uninstall.ps1') + '"'
        if ($customInstall) { $hint += ' -InstallDir "' + $installDir + '"' }
        if ($customShortcut) { $hint += ' -ShortcutDir "' + $shortcutDir + '"' }
        Write-Host 'MelAutoClicker installed. Start it from the Start Menu.'
        Write-Host "Uninstall: $hint"
    }

    try {
        Install-MelAutoClicker
    } catch {
        Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
        if ($PSCommandPath) { exit 1 }
        $global:LASTEXITCODE = 1
    }
} $InstallDir $ShortcutDir $Desktop $Version
