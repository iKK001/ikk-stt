# Installs or updates Bettina App for the current user (no administrator
# rights needed). Run it again to update. AGPL-3.0-or-later.
#
#   irm https://raw.githubusercontent.com/iKK001/ikk-stt/main/install.ps1 | iex
#
# What it does: downloads the newest release from GitHub, checks its
# SHA-256 against the value published with it, unpacks it into
# %LOCALAPPDATA%\Programs\ikk-stt, adds a Start menu entry and lists the
# app under Settings > Apps > Installed apps, from where it can be removed.
# Settings and stored keys are not touched.

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$repo    = 'iKK001/ikk-stt'
$asset   = 'ikk-stt-windows-x64.zip'
$exe     = 'ikk-stt.exe'
$name    = 'ikk-stt'   # folder, program file and registry key
$shown   = 'Bettina'   # the name people see
$target  = Join-Path $env:LOCALAPPDATA "Programs\$name"
$base    = "https://github.com/$repo/releases/latest/download"

if (-not [Environment]::Is64BitOperatingSystem) {
    throw "$shown needs 64-bit Windows."
}

$work = Join-Path ([IO.Path]::GetTempPath()) ("$name-" + [Guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $work | Out-Null
try {
    $zip = Join-Path $work $asset
    Write-Host "Downloading $shown ..."
    Invoke-WebRequest -Uri "$base/$asset" -OutFile $zip -UseBasicParsing

    # The release publishes the zip's SHA-256 next to it.
    $sumFile = Join-Path $work "$asset.sha256"
    Invoke-WebRequest -Uri "$base/$asset.sha256" -OutFile $sumFile -UseBasicParsing
    $expected = ((Get-Content $sumFile -Raw).Trim() -split '\s+')[0].ToLower()
    $actual = (Get-FileHash -Path $zip -Algorithm SHA256).Hash.ToLower()
    if ($expected -ne $actual) {
        throw "The download does not match its published SHA-256 (expected $expected, got $actual). Nothing was installed."
    }

    $fresh = Join-Path $work 'app'
    Expand-Archive -Path $zip -DestinationPath $fresh
    if (-not (Test-Path (Join-Path $fresh $exe))) {
        throw "The release does not contain $exe. Nothing was installed."
    }

    # A running copy holds its files: close it first.
    Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($exe)) -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -and $_.Path.StartsWith($target, [StringComparison]::OrdinalIgnoreCase) } |
        ForEach-Object {
            Write-Host "Closing the running $shown ..."
            $_ | Stop-Process -Force
            $_.WaitForExit(5000) | Out-Null
        }

    if (Test-Path $target) {
        Remove-Item -Path $target -Recurse -Force
    }
    New-Item -ItemType Directory -Path (Split-Path $target) -Force | Out-Null
    Move-Item -Path $fresh -Destination $target

    # Start menu entry.
    $programs = [Environment]::GetFolderPath('Programs')
    $link = Join-Path $programs "$shown.lnk"
    # The entry of versions that showed the project's name.
    $oldLink = Join-Path $programs "$name.lnk"
    if (Test-Path $oldLink) { Remove-Item -Path $oldLink -Force }
    $shell = New-Object -ComObject WScript.Shell
    $shortcut = $shell.CreateShortcut($link)
    $shortcut.TargetPath = Join-Path $target $exe
    $shortcut.WorkingDirectory = $target
    $shortcut.Description = 'Dictation for people with impaired speech'
    $shortcut.Save()

    $version = ''
    $versionFile = Join-Path $target 'VERSION.txt'
    if (Test-Path $versionFile) { $version = ' ' + (Get-Content $versionFile -Raw).Trim() }

    # Listed under Settings > Apps > Installed apps (for this user), with
    # the uninstall script that came in the release as its "Uninstall".
    $remover = Join-Path $target 'uninstall.ps1'
    if (Test-Path $remover) {
        $key = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\$name"
        New-Item -Path $key -Force | Out-Null
        $quoted = $remover.Replace("'", "''")
        $run = "powershell.exe -NoProfile -ExecutionPolicy Bypass -Command `"& '$quoted'; Read-Host 'Press Enter to close'`""
        $sizeKb = [int](((Get-ChildItem $target -Recurse -File | Measure-Object Length -Sum).Sum) / 1KB)
        Set-ItemProperty -Path $key -Name DisplayName -Value $shown
        Set-ItemProperty -Path $key -Name DisplayVersion -Value $version.Trim()
        Set-ItemProperty -Path $key -Name DisplayIcon -Value (Join-Path $target $exe)
        Set-ItemProperty -Path $key -Name InstallLocation -Value $target
        Set-ItemProperty -Path $key -Name UninstallString -Value $run
        Set-ItemProperty -Path $key -Name EstimatedSize -Value $sizeKb -Type DWord
        Set-ItemProperty -Path $key -Name NoModify -Value 1 -Type DWord
        Set-ItemProperty -Path $key -Name NoRepair -Value 1 -Type DWord
    }

    # Windows keeps the icons of the programs it has shown. After an update
    # that brings a new icon, the Start menu and a pinned taskbar entry
    # would go on showing the former one: have the shell read them again.
    # Nothing of the installation depends on it.
    try {
        $signature = '[DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern void SHChangeNotify(int eventId, uint flags, string item1, IntPtr item2); [DllImport("shell32.dll")] public static extern void SHChangeNotify(int eventId, uint flags, IntPtr item1, IntPtr item2);'
        $shellIcons = Add-Type -Namespace IkkStt -Name ShellIcons -MemberDefinition $signature -PassThru
        # SHCNE_UPDATEITEM with SHCNF_PATHW: this file has changed.
        $shellIcons::SHChangeNotify(0x00002000, 0x0005, [string](Join-Path $target $exe), [IntPtr]::Zero)
        $shellIcons::SHChangeNotify(0x00002000, 0x0005, [string]$link, [IntPtr]::Zero)
        # SHCNE_ASSOCCHANGED: icons may have changed, drop the kept ones.
        $shellIcons::SHChangeNotify(0x08000000, 0x0000, [IntPtr]::Zero, [IntPtr]::Zero)
        $refresh = Join-Path $env:SystemRoot 'System32\ie4uinit.exe'
        if (Test-Path $refresh) { & $refresh -show }
    } catch { }
    Write-Host ""
    Write-Host "$shown$version is installed in $target"
    Write-Host "Start it from the Start menu ($shown), or run:"
    Write-Host "  & '$(Join-Path $target $exe)'"
    Write-Host "To remove it: Settings > Apps > Installed apps > $shown > Uninstall, or run:"
    Write-Host "  irm https://raw.githubusercontent.com/$repo/main/uninstall.ps1 | iex"
}
finally {
    Remove-Item -Path $work -Recurse -Force -ErrorAction SilentlyContinue
}
