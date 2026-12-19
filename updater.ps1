param(
    [int]$ParentPid = 0,
    [string]$Repo = "AuTarr101/tiktok_chat_widget",
    [string]$Branch = "main",
    [string]$TargetVersion = "",
    [switch]$NoRelaunch
)

# Ensure STA for tiny pastel progress window
if ([System.Threading.Thread]::CurrentThread.ApartmentState -ne "STA") {
    $a = @("-STA", "-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", "`"$PSCommandPath`"", "-ParentPid", "$ParentPid", "-Repo", "`"$Repo`"", "-Branch", "`"$Branch`"")
    if ($TargetVersion) { $a += @("-TargetVersion", "`"$TargetVersion`"") }
    if ($NoRelaunch) { $a += "-NoRelaunch" }
    Start-Process -FilePath "powershell.exe" -ArgumentList $a -WindowStyle Hidden
    exit 0
}

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.IO.Compression.FileSystem

$Root = $PSScriptRoot
$LogDir = Join-Path $Root "logs"
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
$UpdateLog = Join-Path $LogDir "updater.log"

function Write-UpdateLog {
    param([string]$Msg)
    try { Add-Content -Path $UpdateLog -Value ("$(Get-Date -Format 's') $Msg") -Encoding UTF8 } catch {}
}

# Tiny cozy pastel update progress dialog
[xml]$uXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Updating TikTok Chat Overlay"
        Width="380"
        SizeToContent="Height"
        WindowStartupLocation="CenterScreen"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="Transparent"
        ResizeMode="NoResize"
        Topmost="True"
        FontFamily="Segoe UI">
    <Border Margin="14" CornerRadius="20" Background="#F5F2EE" BorderBrush="#E6E0D8" BorderThickness="1.2" Padding="8">
        <Border.Effect>
            <DropShadowEffect BlurRadius="18" ShadowDepth="4" Opacity="0.16" Color="#5B4D6E"/>
        </Border.Effect>
        <Border Background="#FFFFFF" BorderBrush="#E5DFEC" BorderThickness="1.2" CornerRadius="15" Padding="18,16">
            <StackPanel>
                <TextBlock x:Name="TitleText" Text="Updating TikTok Chat Overlay..." FontSize="14" FontWeight="Bold" Foreground="#3F364C" Margin="0,0,0,4"/>
                <TextBlock x:Name="StageText" Text="Preparing update..." FontSize="11.5" Foreground="#7C728C" Margin="0,0,0,12" TextWrapping="Wrap"/>
                <Border Background="#E8E0F4" Height="6" CornerRadius="3" ClipToBounds="True">
                    <Border x:Name="BarFill" Background="#8764B8" Height="6" CornerRadius="3" HorizontalAlignment="Left" Width="30"/>
                </Border>
            </StackPanel>
        </Border>
    </Border>
</Window>
"@

$win = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $uXaml))
$TitleText = $win.FindName("TitleText")
$StageText = $win.FindName("StageText")
$BarFill   = $win.FindName("BarFill")

if ($TargetVersion) {
    $TitleText.Text = "Updating to v$TargetVersion..."
}

function Set-UiStep {
    param([int]$Pct, [string]$Text)
    $StageText.Text = $Text
    $BarFill.Width = [Math]::Max(16, 300.0 * ($Pct / 100.0))
    $win.Dispatcher.Invoke([Action]{}, [System.Windows.Threading.DispatcherPriority]::Background)
    Write-UpdateLog "[$Pct%] $Text"
}

function Merge-FieldsJson {
    param([string]$UserPath, [string]$NewDefaultPath)
    if (-not (Test-Path $NewDefaultPath)) { return }
    if (-not (Test-Path $UserPath)) {
        Copy-Item -Path $NewDefaultPath -Destination $UserPath -Force
        return
    }
    try {
        $newObj  = Get-Content $NewDefaultPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $userObj = Get-Content $UserPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $merged = [ordered]@{}
        # Start with new default keys so new features work cleanly
        foreach ($p in $newObj.PSObject.Properties) {
            $merged[$p.Name] = $p.Value
        }
        # Preserve all user-customized values on top
        foreach ($p in $userObj.PSObject.Properties) {
            $merged[$p.Name] = $p.Value
        }
        $json = $merged | ConvertTo-Json -Depth 6
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($UserPath, $json, $utf8NoBom)
        Write-UpdateLog "Merged static/fields.json (preserved user customizations + added new default keys)."
    } catch {
        Write-UpdateLog "Warning: Could not merge fields.json ($_); keeping user's existing file untouched."
    }
}

$win.Show()
$tmpDir = Join-Path $env:TEMP ("tiktok_overlay_update_" + [Guid]::NewGuid().ToString("N"))

try {
    Set-UiStep 12 "Waiting for app to close cleanly..."
    if ($ParentPid -gt 0) {
        for ($i = 0; $i -lt 25; $i++) {
            $alive = Get-Process -Id $ParentPid -ErrorAction SilentlyContinue
            if (-not $alive) { break }
            Start-Sleep -Milliseconds 200
        }
        try { Stop-Process -Id $ParentPid -Force -ErrorAction SilentlyContinue } catch {}
    }

    # Stop any lingering server.py / cloudflared / ssh processes from this folder
    try {
        $procs = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue
        foreach ($p in $procs) {
            if ($p.ProcessId -eq $PID) { continue }
            $cmd = [string]$p.CommandLine
            $exe = [string]$p.ExecutablePath
            if (($exe -and $exe.StartsWith($Root, [System.StringComparison]::OrdinalIgnoreCase)) -or
                ($cmd -and $cmd.IndexOf($Root, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -and $cmd -match "server\.py|launcher\.ps1|localhost\.run")) {
                if ($p.Name -match "^(python|cloudflared|ssh|powershell)") {
                    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
                }
            }
        }
    } catch {}
    Start-Sleep -Milliseconds 400

    # Download latest archive ZIP from GitHub
    Set-UiStep 32 "Downloading latest update from GitHub..."
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
    $zipPath = Join-Path $tmpDir "update.zip"
    $extractDir = Join-Path $tmpDir "extracted"
    $zipUrl = "https://github.com/$Repo/archive/refs/heads/$Branch.zip"

    $wc = New-Object System.Net.WebClient
    $wc.Headers.Add("User-Agent", "TikTokChatOverlay-Updater")
    $wc.DownloadFile($zipUrl, $zipPath)
    $wc.Dispose()

    # Extract archive
    Set-UiStep 56 "Extracting files..."
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $extractDir)
    $sourceRoot = (Get-ChildItem -Path $extractDir -Directory | Select-Object -First 1).FullName
    if (-not $sourceRoot) { throw "Downloaded archive was empty." }

    # Hash current requirements.txt to check if pip needs updating
    $reqPath = Join-Path $Root "requirements.txt"
    $oldReqHash = if (Test-Path $reqPath) { (Get-FileHash $reqPath -Algorithm SHA256).Hash } else { "" }

    # Copy updated files while preserving user's personal config & environments
    Set-UiStep 74 "Applying update (preserving your settings)..."
    $preserveDirs = @(".venv", "bin", "logs", ".git", "__pycache__")
    $preserveFiles = @("config.json", "static\fields.json")

    $allNewFiles = Get-ChildItem -Path $sourceRoot -Recurse -File
    foreach ($file in $allNewFiles) {
        $rel = $file.FullName.Substring($sourceRoot.Length).TrimStart('\')
        $topSeg = $rel.Split('\')[0]
        if ($preserveDirs -contains $topSeg) { continue }

        $dest = Join-Path $Root $rel
        if ($rel -ieq "config.json" -and (Test-Path $dest)) {
            continue
        }
        if ($rel -ieq "static\fields.json") {
            Merge-FieldsJson -UserPath $dest -NewDefaultPath $file.FullName
            continue
        }

        $destDir = Split-Path -Parent $dest
        if (-not (Test-Path $destDir)) { New-Item -ItemType Directory -Force -Path $destDir | Out-Null }
        Copy-Item -Path $file.FullName -Destination $dest -Force
    }

    # Reinstall Python packages only if requirements.txt changed
    $newReqHash = if (Test-Path $reqPath) { (Get-FileHash $reqPath -Algorithm SHA256).Hash } else { "" }
    $venvPython = Join-Path $Root ".venv\Scripts\python.exe"
    if ($oldReqHash -ne $newReqHash -and (Test-Path $venvPython)) {
        Set-UiStep 88 "Updating Python packages..."
        & $venvPython -m pip install -r $reqPath --quiet | Out-Null
    }

    Set-UiStep 100 "Update complete! Relaunching..."
    Start-Sleep -Milliseconds 650
    $win.Close()

    if (-not $NoRelaunch) {
        $vbs = Join-Path $Root "launch_hidden.vbs"
        if (Test-Path $vbs) {
            Start-Process -FilePath "wscript.exe" -ArgumentList "`"$vbs`"" -WorkingDirectory $Root
        } else {
            Start-Process -FilePath (Join-Path $Root "start.bat") -WorkingDirectory $Root
        }
    }
} catch {
    Write-UpdateLog "UPDATE FAILED: $_"
    $BarFill.Background = (New-Object System.Windows.Media.BrushConverter).ConvertFromString("#D9756C")
    $TitleText.Text = "Update could not complete"
    $StageText.Text = "Your existing files were kept safe. Error: $($_.Exception.Message)"
    Start-Sleep -Seconds 4
    $win.Close()
} finally {
    Remove-Item -Path $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
}
