param(
    [switch]$Quiet,
    [switch]$IncludeStartup
)

$ErrorActionPreference = "Stop"
$Root = $PSScriptRoot
$TargetBat = Join-Path $Root "start.bat"

if (-not (Test-Path $TargetBat)) {
    throw "Could not find start.bat in $Root"
}

$WshShell = New-Object -ComObject WScript.Shell

function New-OverlayShortcut {
    param([string]$ShortcutPath)
    $Shortcut = $WshShell.CreateShortcut($ShortcutPath)
    $Shortcut.TargetPath = $TargetBat
    $Shortcut.WorkingDirectory = $Root
    $Shortcut.Description = "One-click launcher for TikTok Live Chat Overlay"
    $CustomIcon = Join-Path $Root "assets\app_icon.ico"
    if (Test-Path $CustomIcon) {
        $Shortcut.IconLocation = "$CustomIcon,0"
    } else {
        $Shortcut.IconLocation = "$env:SystemRoot\System32\shell32.dll,14"
    }
    $Shortcut.Save()
}

# 1. Always create Desktop shortcut
$DesktopDir = [Environment]::GetFolderPath("Desktop")
$DesktopShortcut = Join-Path $DesktopDir "TikTok Chat Overlay.lnk"
New-OverlayShortcut -ShortcutPath $DesktopShortcut

# 2. Optionally create Windows Startup shortcut (runs automatically when PC boots up)
$addStartup = $IncludeStartup.IsPresent
if (-not $Quiet -and -not $IncludeStartup) {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        $result = [System.Windows.Forms.MessageBox]::Show(
            "Desktop shortcut created:`n$DesktopShortcut`n`nDo you also want TikTok Chat Overlay to launch automatically when this PC boots up?",
            "TikTok Chat Overlay - Shortcut Setup",
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Question
        )
        if ($result -eq [System.Windows.Forms.DialogResult]::Yes) {
            $addStartup = $true
        }
    } catch {
        $ans = Read-Host "Also auto-start when Windows boots up? (y/N)"
        if ($ans -match "^[yY]") { $addStartup = $true }
    }
}

if ($addStartup) {
    $StartupDir = [Environment]::GetFolderPath("Startup")
    $StartupShortcut = Join-Path $StartupDir "TikTok Chat Overlay.lnk"
    New-OverlayShortcut -ShortcutPath $StartupShortcut
    if (-not $Quiet) {
        try {
            Add-Type -AssemblyName System.Windows.Forms
            [System.Windows.Forms.MessageBox]::Show(
                "Done! Shortcuts created on your Desktop and in Windows Startup.`n`nDesktop: $DesktopShortcut`nStartup: $StartupShortcut",
                "TikTok Chat Overlay - Shortcut Setup",
                [System.Windows.Forms.MessageBoxButtons]::OK,
                [System.Windows.Forms.MessageBoxIcon]::Information
            ) | Out-Null
        } catch {
            Write-Host "Created Desktop and Startup shortcuts."
        }
    }
} else {
    Write-Host "Created Desktop shortcut: $DesktopShortcut"
}
