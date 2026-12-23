param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$ExtraArgs
)

# Ensure STA apartment state for WPF
if ([System.Threading.Thread]::CurrentThread.ApartmentState -ne "STA") {
    $relaunchArgs = @("-STA", "-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", "`"$PSCommandPath`"")
    if ($ExtraArgs) { $relaunchArgs += $ExtraArgs }
    Start-Process -FilePath "powershell.exe" -ArgumentList $relaunchArgs -WindowStyle Hidden
    exit 0
}

$ErrorActionPreference = "Continue"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Windows.Forms

# Single-instance guard: if already running (even hidden in tray), wake & focus the existing window!
$script:showEventName = "Local\TikTokChatOverlay_ShowWindow"
$script:mutexName = "Local\TikTokChatOverlay_SingleInstance"
$createdNew = $false
$script:instanceMutex = New-Object System.Threading.Mutex($true, $script:mutexName, [ref]$createdNew)
if (-not $createdNew) {
    try {
        $existingEvent = [System.Threading.EventWaitHandle]::OpenExisting($script:showEventName)
        [void]$existingEvent.Set()
        $existingEvent.Dispose()
    } catch {}
    exit 0
}
$script:showEvent = New-Object System.Threading.EventWaitHandle($false, [System.Threading.EventResetMode]::AutoReset, $script:showEventName)

# Win32 helpers + Fast Native C# HSV Color Wheel Renderer (<1ms, 60 FPS!)
try {
    Add-Type -Namespace Win32Overlay -Name Native -MemberDefinition @"
[System.Runtime.InteropServices.DllImport("shell32.dll", SetLastError = true)]
public static extern void SetCurrentProcessExplicitAppUserModelID([System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.LPWStr)] string AppID);

[System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true)]
public static extern int GetWindowLong(System.IntPtr hWnd, int nIndex);

[System.Runtime.InteropServices.DllImport("user32.dll", SetLastError = true)]
public static extern int SetWindowLong(System.IntPtr hWnd, int nIndex, int dwNewLong);

public static byte[] RenderColorWheelBgra(int size, double val) {
    int stride = size * 4;
    byte[] pixels = new byte[stride * size];
    double cx = (size - 1) / 2.0;
    double cy = (size - 1) / 2.0;
    double radius = size / 2.0 - 1.5;
    for (int y = 0; y < size; y++) {
        double dy = y - cy;
        int rowOff = y * stride;
        for (int x = 0; x < size; x++) {
            double dx = x - cx;
            double dist = System.Math.Sqrt(dx * dx + dy * dy);
            if (dist <= radius + 1.0) {
                double s = dist / radius;
                if (s > 1.0) s = 1.0;
                double h = System.Math.Atan2(dy, dx) * (180.0 / System.Math.PI);
                if (h < 0) h += 360.0;
                double c = val * s;
                double hp = (h % 360.0) / 60.0;
                double xx = c * (1.0 - System.Math.Abs((hp % 2.0) - 1.0));
                double m = val - c;
                double r1 = 0, g1 = 0, b1 = 0;
                if      (hp < 1) { r1 = c;  g1 = xx; b1 = 0;  }
                else if (hp < 2) { r1 = xx; g1 = c;  b1 = 0;  }
                else if (hp < 3) { r1 = 0;  g1 = c;  b1 = xx; }
                else if (hp < 4) { r1 = 0;  g1 = xx; b1 = c;  }
                else if (hp < 5) { r1 = xx; g1 = 0;  b1 = c;  }
                else             { r1 = c;  g1 = 0;  b1 = xx; }
                byte r = (byte)System.Math.Max(0, System.Math.Min(255, (int)System.Math.Round((r1 + m) * 255.0)));
                byte g = (byte)System.Math.Max(0, System.Math.Min(255, (int)System.Math.Round((g1 + m) * 255.0)));
                byte b = (byte)System.Math.Max(0, System.Math.Min(255, (int)System.Math.Round((b1 + m) * 255.0)));
                byte a = (dist <= radius) ? (byte)255 : (byte)System.Math.Max(0, (int)System.Math.Round((1.0 - (dist - radius)) * 255.0));
                int idx = rowOff + (x * 4);
                pixels[idx]     = b;
                pixels[idx + 1] = g;
                pixels[idx + 2] = r;
                pixels[idx + 3] = a;
            }
        }
    }
    return pixels;
}
"@ -ErrorAction SilentlyContinue
    [Win32Overlay.Native]::SetCurrentProcessExplicitAppUserModelID("TikTokChatOverlay.DesktopApp")
} catch {}

$Root = $PSScriptRoot
Set-Location $Root

$BinDir = Join-Path $Root "bin"
$LogDir = Join-Path $Root "logs"
$VenvDir = Join-Path $Root ".venv"
$VenvPython = Join-Path $VenvDir "Scripts\python.exe"
$ConfigPath = Join-Path $Root "config.json"
$VersionPath = Join-Path $Root "version.json"
$UpdaterPath = Join-Path $Root "updater.ps1"
$FieldsPath = Join-Path $Root "static\fields.json"
$FontsDir = Join-Path $Root "static\fonts"
$RequirementsPath = Join-Path $Root "requirements.txt"
$CloudflaredLocal = Join-Path $BinDir "cloudflared.exe"
$AppIconIco = Join-Path $Root "assets\app_icon.ico"
$AppIconPng = Join-Path $Root "assets\app_icon.png"

New-Item -ItemType Directory -Force -Path $BinDir | Out-Null
New-Item -ItemType Directory -Force -Path $LogDir | Out-Null

$script:serverOut = Join-Path $LogDir "server.out.log"
$script:serverErr = Join-Path $LogDir "server.err.log"
$script:cfOut = Join-Path $LogDir "cloudflared.out.log"
$script:cfErr = Join-Path $LogDir "cloudflared.err.log"

$script:serverProc = $null
$script:cfProc = $null
$script:tunnelUrl = ""
$script:tunnelRegistered = $false
$script:tunnelFailed = $false
$script:tunnelProvider = "cloudflare" # cloudflare | cloudflare_http2 | localhostrun
$script:tunnelUrlFoundAt = $null
$script:tunnelVerifyJob = $null
$script:tunnelVerifyRunspace = $null
$script:tunnelVerifyAsync = $null
$script:tiktokActive = $false
$script:tiktokConnected = $false
$script:tiktokActiveUser = ""
$script:connectStartedAt = $null
$script:setupJob = $null
$script:setupRunspace = $null
$script:updateCheckJob = $null
$script:updateCheckRunspace = $null
$script:updateCheckAsync = $null
$script:availableUpdate = $null
$script:localVersionInfo = @{
    version = "1.0.0"
    repo    = "AuTarr101/tiktok_chat_widget"
    branch  = "main"
}
if (Test-Path $VersionPath) {
    try {
        $vRaw = Get-Content $VersionPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($vRaw.version) { $script:localVersionInfo.version = [string]$vRaw.version }
        if ($vRaw.repo)    { $script:localVersionInfo.repo    = [string]$vRaw.repo }
        if ($vRaw.branch)  { $script:localVersionInfo.branch  = [string]$vRaw.branch }
    } catch {}
}
$script:phase = "setup"
$script:phaseStartedAt = Get-Date
$script:cloudflaredExe = ""
$script:port = 8000
$script:allowExit = $false
$script:shownTrayBalloon = $false
$script:trayIcon = $null
$script:overlayErrLog = Join-Path $LogDir "overlay.err.log"

# Desktop Overlay state + existing StreamElements art cache
$script:overlayWin = $null
$script:overlayStack = $null
$script:overlayChrome = $null
$script:overlayDragHint = $null
$script:overlayVisible = $false
$script:overlayLocked = $false
$script:overlayEventSeq = 0
$script:overlayEventHistory = New-Object System.Collections.ArrayList
$script:overlayIdleTimer = $null
$script:overlayIsIdle = $false
$script:lastLocalApplyAt = [DateTime]::MinValue
$script:avatarCache = @{}
$script:overlayFields = @{
    pillBackgroundColor   = "#E0E5FF"
    pillTextColor         = "#7b7f99"
    msgTextColor          = "#ffffff"
    alertBackgroundColor  = "#cad1f0"
    alertTextColor        = "#7b7f99"
    decoColor             = "#fefeff"
    eventHighlightedColor = "#edbadc"
    viewerUsernameColor   = "#848796"
    modUsernameColor      = "#848796"
    subUsernameColor      = "#848796"
    vipUsernameColor      = "#848796"
    streamerUsernameColor = "#848796"
    iconColorStreamer     = "#edbadc"
    iconColorMod          = "#999999"
    iconColorVip          = "#edbadc"
    iconColorSub          = "#848796"
    defaultAvatar         = "https://cdn.streamelements.com/uploads/01kb54rm2vhxa2hxk4wzs6d7dw.png"
    modAvatar             = "https://cdn.streamelements.com/uploads/01kb54rm2ym9a3y4vf7a77avtw.png"
    subAvatar             = "https://cdn.streamelements.com/uploads/01kb54rm3596z7b9kg1jtgt2ha.png"
    vipAvatar             = "https://cdn.streamelements.com/uploads/01kb54rm38hg6fkk06v5azspzb.png"
    streamerAvatar        = "https://cdn.streamelements.com/uploads/01kb54rm3bgv4nk2k7yn5f1ygm.png"
    followAvatar          = "https://cdn.streamelements.com/uploads/01kb54rm33md5bfy48nrjja242.png"
    tipAvatar             = "https://cdn.streamelements.com/uploads/01kb54rm38hg6fkk06v5azspzb.png"
    followMessage         = "Thank you {user}, for the follow!"
    giftMessage           = "Thank you {user} for sending {amount}x {gift}!"
    fontFamily            = "Quicksand"
    inAnimation           = "animate__fadeInUp"
    outAnimation          = "animate__fadeOutUp"
    animationSpeed        = 600
    alignMessages         = "flex"
    messageFontSize       = 15
    messagesLimit         = 7
    hideAfter             = 0
    idleFadeEnabled       = $true
    idleFadeAfter         = 15
    showFollows           = $true
    showTips              = $true
    hideCommands          = "yes"
}

function Load-Config {
    $cfg = @{
        username = ""
        host = "0.0.0.0"
        port = 8000
        reconnect_interval = 15
    }
    if (Test-Path $ConfigPath) {
        try {
            $raw = Get-Content $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($null -ne $raw.username) { $cfg.username = [string]$raw.username }
            if ($null -ne $raw.host) { $cfg.host = [string]$raw.host }
            if ($null -ne $raw.port) { $cfg.port = [int]$raw.port }
            if ($null -ne $raw.reconnect_interval) { $cfg.reconnect_interval = [int]$raw.reconnect_interval }
        } catch {}
    }
    return $cfg
}

function Save-Config {
    param([hashtable]$Config)
    $json = $Config | ConvertTo-Json -Depth 4
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($ConfigPath, $json, $utf8NoBom)
}

function Load-LocalFields {
    if (Test-Path $FieldsPath) {
        try {
            $raw = Get-Content $FieldsPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $raw.PSObject.Properties) {
                $script:overlayFields[$p.Name] = $p.Value
            }
        } catch {}
    }
}

function Save-LocalFields {
    param([hashtable]$Updates)
    try {
        $merged = @{}
        if (Test-Path $FieldsPath) {
            try {
                $raw = Get-Content $FieldsPath -Raw -Encoding UTF8 | ConvertFrom-Json
                foreach ($p in $raw.PSObject.Properties) { $merged[$p.Name] = $p.Value }
            } catch {}
        }
        foreach ($k in $Updates.Keys) { $merged[$k] = $Updates[$k] }
        $json = $merged | ConvertTo-Json -Depth 4
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllText($FieldsPath, $json, $utf8NoBom)
        return $true
    } catch {
        return $false
    }
}

$script:cfg = Load-Config
$script:port = [int]$script:cfg.port
Load-LocalFields

# UTF-8 safe JSON HTTP helper (fixes PowerShell 5.1 mojibake on Thai & emojis)
function Invoke-Utf8Json {
    param(
        [string]$Uri,
        [string]$Method = "GET",
        [string]$Body = "",
        [int]$TimeoutMs = 2000
    )
    $req = [System.Net.HttpWebRequest]::Create($Uri)
    $req.Method = $Method
    $req.Timeout = $TimeoutMs
    $req.ReadWriteTimeout = $TimeoutMs
    if ($Method -ne "GET" -and $Method -ne "HEAD" -and -not [string]::IsNullOrEmpty($Body)) {
        $req.ContentType = "application/json; charset=utf-8"
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($Body)
        $req.ContentLength = $bytes.Length
        $reqStream = $req.GetRequestStream()
        $reqStream.Write($bytes, 0, $bytes.Length)
        $reqStream.Close()
    }
    $resp = $req.GetResponse()
    try {
        $reader = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
        $raw = $reader.ReadToEnd()
        $reader.Close()
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json)
    } finally {
        $resp.Close()
    }
}

function Normalize-TikTokUsername {
    param([string]$Raw)
    $v = if ($Raw) { $Raw.Trim() } else { "" }
    if ($v -match "tiktok\.com/@([A-Za-z0-9._-]+)") {
        $v = $Matches[1]
    }
    $v = $v.Trim().TrimStart("@")
    if ($v.Contains("?")) { $v = $v.Split("?")[0] }
    if ($v.Contains("/")) { $v = $v.Split("/")[0] }
    return $v.Trim()
}

# Cache existing avatar URLs from fields.json (reusing existing art assets only, 3s timeout so UI never stalls)
function Get-AvatarBitmap {
    param([string]$Url)
    if ([string]::IsNullOrWhiteSpace($Url)) { return $null }
    if ($script:avatarCache.ContainsKey($Url)) { return $script:avatarCache[$Url] }
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Timeout = 3000
        $req.ReadWriteTimeout = 3000
        $resp = $req.GetResponse()
        $ms = New-Object System.IO.MemoryStream
        $resp.GetResponseStream().CopyTo($ms)
        $resp.Close()
        $ms.Position = 0
        $bi = New-Object System.Windows.Media.Imaging.BitmapImage
        $bi.BeginInit()
        $bi.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bi.StreamSource = $ms
        $bi.EndInit()
        $bi.Freeze()
        $ms.Dispose()
        $script:avatarCache[$Url] = $bi
        return $bi
    } catch {
        $script:avatarCache[$Url] = $null
        return $null
    }
}

# ==============================================================================
# COLOR HELPERS & INTERACTIVE HSV COLOR WHEEL PICKER
# ==============================================================================
function Convert-HsvToRgb {
    param([double]$H, [double]$S, [double]$V)
    $c = $V * $S
    $hPrime = ($H % 360.0) / 60.0
    $x = $c * (1.0 - [Math]::Abs(($hPrime % 2.0) - 1.0))
    $m = $V - $c
    $r1 = 0.0; $g1 = 0.0; $b1 = 0.0
    if     ($hPrime -lt 1) { $r1 = $c; $g1 = $x; $b1 = 0 }
    elseif ($hPrime -lt 2) { $r1 = $x; $g1 = $c; $b1 = 0 }
    elseif ($hPrime -lt 3) { $r1 = 0;  $g1 = $c; $b1 = $x }
    elseif ($hPrime -lt 4) { $r1 = 0;  $g1 = $x; $b1 = $c }
    elseif ($hPrime -lt 5) { $r1 = $x; $g1 = 0;  $b1 = $c }
    else                   { $r1 = $c; $g1 = 0;  $b1 = $x }
    $r = [byte][Math]::Max(0, [Math]::Min(255, [Math]::Round(($r1 + $m) * 255)))
    $g = [byte][Math]::Max(0, [Math]::Min(255, [Math]::Round(($g1 + $m) * 255)))
    $b = [byte][Math]::Max(0, [Math]::Min(255, [Math]::Round(($b1 + $m) * 255)))
    return [System.Windows.Media.Color]::FromRgb($r, $g, $b)
}

function Convert-RgbToHsv {
    param([System.Windows.Media.Color]$Color)
    $r = $Color.R / 255.0; $g = $Color.G / 255.0; $b = $Color.B / 255.0
    $max = [Math]::Max($r, [Math]::Max($g, $b))
    $min = [Math]::Min($r, [Math]::Min($g, $b))
    $d = $max - $min
    $h = 0.0
    if ($d -gt 0.0001) {
        if ($max -eq $r)     { $h = 60.0 * ((($g - $b) / $d) % 6.0) }
        elseif ($max -eq $g) { $h = 60.0 * ((($b - $r) / $d) + 2.0) }
        else                 { $h = 60.0 * ((($r - $g) / $d) + 4.0) }
    }
    if ($h -lt 0) { $h += 360.0 }
    $s = if ($max -le 0.0001) { 0.0 } else { $d / $max }
    return @{ H = $h; S = $s; V = $max }
}

function Render-ColorWheelBitmap {
    param([int]$Size, [double]$Value)
    $wb = New-Object System.Windows.Media.Imaging.WriteableBitmap($Size, $Size, 96, 96, [System.Windows.Media.PixelFormats]::Bgra32, $null)
    $stride = $Size * 4
    $pixels = [Win32Overlay.Native]::RenderColorWheelBgra($Size, $Value)
    $rect = New-Object System.Windows.Int32Rect(0, 0, $Size, $Size)
    $wb.WritePixels($rect, $pixels, $stride, 0)
    $wb.Freeze()
    return $wb
}

# ==============================================================================
# MAIN CONTROL WINDOW XAML
# ==============================================================================
[xml]$xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="TikTok Chat Overlay"
        Width="520"
        Height="640"
        MinWidth="430"
        MinHeight="460"
        WindowStartupLocation="CenterScreen"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="Transparent"
        ResizeMode="CanResizeWithGrip"
        FontFamily="Segoe UI">

    <WindowChrome.WindowChrome>
        <WindowChrome ResizeBorderThickness="10" CaptionHeight="0" GlassFrameThickness="0" CornerRadius="22"/>
    </WindowChrome.WindowChrome>

    <Window.Resources>
        <!-- Soft Bordered Pill Button Base with smooth micro-transitions -->
        <Style x:Key="PillButton" TargetType="Button">
            <Setter Property="Foreground" Value="#4B3B6B"/>
            <Setter Property="Background" Value="#EDE7F8"/>
            <Setter Property="BorderBrush" Value="#CBBCE6"/>
            <Setter Property="BorderThickness" Value="1.2"/>
            <Setter Property="Padding" Value="13,7"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="RenderTransformOrigin" Value="0.5,0.5"/>
            <Setter Property="RenderTransform">
                <Setter.Value>
                    <ScaleTransform ScaleX="1" ScaleY="1"/>
                </Setter.Value>
            </Setter>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="BtnBorder"
                                Background="{TemplateBinding Background}"
                                BorderBrush="{TemplateBinding BorderBrush}"
                                BorderThickness="{TemplateBinding BorderThickness}"
                                CornerRadius="12"
                                Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Trigger.EnterActions>
                                    <BeginStoryboard>
                                        <Storyboard>
                                            <DoubleAnimation Storyboard.TargetProperty="RenderTransform.ScaleX" To="1.02" Duration="0:0:0.12">
                                                <DoubleAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction>
                                            </DoubleAnimation>
                                            <DoubleAnimation Storyboard.TargetProperty="RenderTransform.ScaleY" To="1.02" Duration="0:0:0.12">
                                                <DoubleAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction>
                                            </DoubleAnimation>
                                            <DoubleAnimation Storyboard.TargetName="BtnBorder" Storyboard.TargetProperty="Opacity" To="0.90" Duration="0:0:0.12"/>
                                        </Storyboard>
                                    </BeginStoryboard>
                                </Trigger.EnterActions>
                                <Trigger.ExitActions>
                                    <BeginStoryboard>
                                        <Storyboard>
                                            <DoubleAnimation Storyboard.TargetProperty="RenderTransform.ScaleX" To="1.0" Duration="0:0:0.14">
                                                <DoubleAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction>
                                            </DoubleAnimation>
                                            <DoubleAnimation Storyboard.TargetProperty="RenderTransform.ScaleY" To="1.0" Duration="0:0:0.14">
                                                <DoubleAnimation.EasingFunction><CubicEase EasingMode="EaseOut"/></DoubleAnimation.EasingFunction>
                                            </DoubleAnimation>
                                            <DoubleAnimation Storyboard.TargetName="BtnBorder" Storyboard.TargetProperty="Opacity" To="1.0" Duration="0:0:0.14"/>
                                        </Storyboard>
                                    </BeginStoryboard>
                                </Trigger.ExitActions>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Trigger.EnterActions>
                                    <BeginStoryboard>
                                        <Storyboard>
                                            <DoubleAnimation Storyboard.TargetProperty="RenderTransform.ScaleX" To="0.97" Duration="0:0:0.06"/>
                                            <DoubleAnimation Storyboard.TargetProperty="RenderTransform.ScaleY" To="0.97" Duration="0:0:0.06"/>
                                        </Storyboard>
                                    </BeginStoryboard>
                                </Trigger.EnterActions>
                                <Trigger.ExitActions>
                                    <BeginStoryboard>
                                        <Storyboard>
                                            <DoubleAnimation Storyboard.TargetProperty="RenderTransform.ScaleX" To="1.0" Duration="0:0:0.10"/>
                                            <DoubleAnimation Storyboard.TargetProperty="RenderTransform.ScaleY" To="1.0" Duration="0:0:0.10"/>
                                        </Storyboard>
                                    </BeginStoryboard>
                                </Trigger.ExitActions>
                            </Trigger>
                            <Trigger Property="IsEnabled" Value="False">
                                <Setter TargetName="BtnBorder" Property="Opacity" Value="0.45"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <Style x:Key="MintButton" TargetType="Button" BasedOn="{StaticResource PillButton}">
            <Setter Property="Background" Value="#E4F8EF"/>
            <Setter Property="BorderBrush" Value="#9DDCC0"/>
            <Setter Property="Foreground" Value="#25644B"/>
        </Style>

        <Style x:Key="LavenderButton" TargetType="Button" BasedOn="{StaticResource PillButton}">
            <Setter Property="Background" Value="#EDE7F8"/>
            <Setter Property="BorderBrush" Value="#CBBCE6"/>
            <Setter Property="Foreground" Value="#4B3B6B"/>
        </Style>

        <Style x:Key="PrimaryPurpleButton" TargetType="Button" BasedOn="{StaticResource PillButton}">
            <Setter Property="Background" Value="#8764B8"/>
            <Setter Property="BorderBrush" Value="#7653A8"/>
            <Setter Property="Foreground" Value="#FFFFFF"/>
        </Style>

        <Style x:Key="NeutralButton" TargetType="Button" BasedOn="{StaticResource PillButton}">
            <Setter Property="Background" Value="#F5F2FA"/>
            <Setter Property="BorderBrush" Value="#E2D9EE"/>
            <Setter Property="Foreground" Value="#524763"/>
        </Style>

        <Style x:Key="BlushButton" TargetType="Button" BasedOn="{StaticResource PillButton}">
            <Setter Property="Background" Value="#FDECE9"/>
            <Setter Property="BorderBrush" Value="#F1B7AD"/>
            <Setter Property="Foreground" Value="#8E3D35"/>
        </Style>

        <!-- Clickable Color Swatch Pill Button -->
        <Style x:Key="ColorSwatchButton" TargetType="Button">
            <Setter Property="Background" Value="#F8F5FC"/>
            <Setter Property="BorderBrush" Value="#E2D9EE"/>
            <Setter Property="BorderThickness" Value="1.1"/>
            <Setter Property="Padding" Value="7,5"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="SwBorder" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="10" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Stretch" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="SwBorder" Property="Background" Value="#F1EBF9"/>
                                <Setter TargetName="SwBorder" Property="BorderBrush" Value="#CBBCE6"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Minimal Window Control Button -->
        <Style x:Key="WinIconButton" TargetType="Button">
            <Setter Property="Width" Value="26"/>
            <Setter Property="Height" Value="26"/>
            <Setter Property="Background" Value="#F5F2FA"/>
            <Setter Property="BorderBrush" Value="#E4DCF0"/>
            <Setter Property="Foreground" Value="#6E657A"/>
            <Setter Property="FontSize" Value="11.5"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="Circle" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="9">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="Circle" Property="Background" Value="#EDE7F8"/>
                                <Setter TargetName="Circle" Property="BorderBrush" Value="#CBBCE6"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Accordion Header Button -->
        <Style x:Key="AccordionHeaderBtn" TargetType="Button">
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="BorderThickness" Value="0"/>
            <Setter Property="Padding" Value="4,6"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="HdrBorder" Background="{TemplateBinding Background}" CornerRadius="9" Padding="{TemplateBinding Padding}">
                            <ContentPresenter HorizontalAlignment="Stretch" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="HdrBorder" Property="Background" Value="#F7F4FB"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Soft Lavender-Tinted Rounded Input -->
        <Style x:Key="CozyTextBox" TargetType="TextBox">
            <Setter Property="Background" Value="#F4EFF9"/>
            <Setter Property="Foreground" Value="#3F364C"/>
            <Setter Property="BorderBrush" Value="#DED5EC"/>
            <Setter Property="BorderThickness" Value="1.2"/>
            <Setter Property="Padding" Value="11,7"/>
            <Setter Property="FontSize" Value="12.5"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="VerticalContentAlignment" Value="Center"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="TextBox">
                        <Border x:Name="TxtBorder" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="11">
                            <ScrollViewer x:Name="PART_ContentHost" Margin="2,0"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsKeyboardFocused" Value="True">
                                <Setter TargetName="TxtBorder" Property="BorderBrush" Value="#A98BD4"/>
                                <Setter TargetName="TxtBorder" Property="Background" Value="#FFFFFF"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Cozy Rounded Pastel ComboBox -->
        <Style x:Key="CozyComboBox" TargetType="ComboBox">
            <Setter Property="Background" Value="#F4EFF9"/>
            <Setter Property="Foreground" Value="#3F364C"/>
            <Setter Property="BorderBrush" Value="#DED5EC"/>
            <Setter Property="BorderThickness" Value="1.2"/>
            <Setter Property="Padding" Value="9,5"/>
            <Setter Property="FontSize" Value="11.5"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="ComboBox">
                        <Grid>
                            <ToggleButton x:Name="ToggleButton"
                                          Focusable="False"
                                          IsChecked="{Binding Path=IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}"
                                          ClickMode="Press"
                                          Cursor="Hand">
                                <ToggleButton.Template>
                                    <ControlTemplate TargetType="ToggleButton">
                                        <Border x:Name="CbBorder" Background="#F4EFF9" BorderBrush="#DED5EC" BorderThickness="1.2" CornerRadius="10" Padding="9,5.5">
                                            <Grid>
                                                <Grid.ColumnDefinitions>
                                                    <ColumnDefinition Width="*"/>
                                                    <ColumnDefinition Width="Auto"/>
                                                </Grid.ColumnDefinitions>
                                                <TextBlock Grid.Column="1" Text="▾" FontSize="11" Foreground="#7C728C" VerticalAlignment="Center" Margin="6,0,0,0"/>
                                            </Grid>
                                        </Border>
                                        <ControlTemplate.Triggers>
                                            <Trigger Property="IsMouseOver" Value="True">
                                                <Setter TargetName="CbBorder" Property="Background" Value="#EFE8F7"/>
                                                <Setter TargetName="CbBorder" Property="BorderBrush" Value="#CBBCE6"/>
                                            </Trigger>
                                        </ControlTemplate.Triggers>
                                    </ControlTemplate>
                                </ToggleButton.Template>
                            </ToggleButton>
                            <ContentPresenter x:Name="ContentSite"
                                              IsHitTestVisible="False"
                                              Content="{TemplateBinding SelectionBoxItem}"
                                              ContentTemplate="{TemplateBinding SelectionBoxItemTemplate}"
                                              Margin="10,5,24,5"
                                              VerticalAlignment="Center"
                                              HorizontalAlignment="Left"/>
                            <Popup x:Name="Popup"
                                   Placement="Bottom"
                                   IsOpen="{TemplateBinding IsDropDownOpen}"
                                   AllowsTransparency="True"
                                   Focusable="False"
                                   PopupAnimation="Slide">
                                <Border MinWidth="{TemplateBinding ActualWidth}" MaxHeight="200" Margin="0,3,0,0"
                                        Background="#FFFFFF" BorderBrush="#DED5EC" BorderThickness="1.2" CornerRadius="11" Padding="3">
                                    <Border.Effect>
                                        <DropShadowEffect BlurRadius="12" ShadowDepth="3" Opacity="0.16" Color="#5B4D6E"/>
                                    </Border.Effect>
                                    <ScrollViewer VerticalScrollBarVisibility="Auto">
                                        <StackPanel IsItemsHost="True"/>
                                    </ScrollViewer>
                                </Border>
                            </Popup>
                        </Grid>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
            <Setter Property="ItemContainerStyle">
                <Setter.Value>
                    <Style TargetType="ComboBoxItem">
                        <Setter Property="Padding" Value="9,6"/>
                        <Setter Property="FontSize" Value="11.5"/>
                        <Setter Property="Foreground" Value="#3F364C"/>
                        <Setter Property="Cursor" Value="Hand"/>
                        <Setter Property="Template">
                            <Setter.Value>
                                <ControlTemplate TargetType="ComboBoxItem">
                                    <Border x:Name="ItemBorder" Background="Transparent" CornerRadius="8" Padding="{TemplateBinding Padding}">
                                        <ContentPresenter/>
                                    </Border>
                                    <ControlTemplate.Triggers>
                                        <Trigger Property="IsHighlighted" Value="True">
                                            <Setter TargetName="ItemBorder" Property="Background" Value="#F1EBF9"/>
                                        </Trigger>
                                        <Trigger Property="IsSelected" Value="True">
                                            <Setter TargetName="ItemBorder" Property="Background" Value="#E8DDF7"/>
                                            <Setter Property="FontWeight" Value="Bold"/>
                                        </Trigger>
                                    </ControlTemplate.Triggers>
                                </ControlTemplate>
                            </Setter.Value>
                        </Setter>
                    </Style>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Mini Stepper Arrow Button (Up / Down by 1) -->
        <Style x:Key="StepperArrowBtn" TargetType="Button">
            <Setter Property="Width" Value="22"/>
            <Setter Property="Height" Value="15"/>
            <Setter Property="Background" Value="Transparent"/>
            <Setter Property="Foreground" Value="#6E657A"/>
            <Setter Property="FontSize" Value="8.5"/>
            <Setter Property="FontWeight" Value="Bold"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="Padding" Value="0"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="Button">
                        <Border x:Name="ArrBg" Background="{TemplateBinding Background}" CornerRadius="4">
                            <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
                        </Border>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsMouseOver" Value="True">
                                <Setter TargetName="ArrBg" Property="Background" Value="#E5DCF5"/>
                                <Setter Property="Foreground" Value="#4B3B6B"/>
                            </Trigger>
                            <Trigger Property="IsPressed" Value="True">
                                <Setter TargetName="ArrBg" Property="Background" Value="#D6C7EE"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Cozy Purple Checkbox -->
        <Style x:Key="CozyCheckBox" TargetType="CheckBox">
            <Setter Property="Foreground" Value="#524763"/>
            <Setter Property="FontSize" Value="12"/>
            <Setter Property="FontWeight" Value="SemiBold"/>
            <Setter Property="Cursor" Value="Hand"/>
            <Setter Property="VerticalContentAlignment" Value="Center"/>
            <Setter Property="Template">
                <Setter.Value>
                    <ControlTemplate TargetType="CheckBox">
                        <Grid Background="Transparent">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <ContentPresenter VerticalAlignment="Center" Margin="0,0,8,0"/>
                            <Border x:Name="Box" Grid.Column="1" Width="18" Height="18" CornerRadius="5"
                                    Background="#F4EFF9" BorderBrush="#CBBCE6" BorderThickness="1.2" VerticalAlignment="Center">
                                <TextBlock x:Name="CheckMark" Text="✓" FontSize="12" FontWeight="Bold"
                                           Foreground="#FFFFFF" HorizontalAlignment="Center" VerticalAlignment="Center"
                                           Visibility="Collapsed"/>
                            </Border>
                        </Grid>
                        <ControlTemplate.Triggers>
                            <Trigger Property="IsChecked" Value="True">
                                <Setter TargetName="Box" Property="Background" Value="#8764B8"/>
                                <Setter TargetName="Box" Property="BorderBrush" Value="#7653A8"/>
                                <Setter TargetName="CheckMark" Property="Visibility" Value="Visible"/>
                            </Trigger>
                        </ControlTemplate.Triggers>
                    </ControlTemplate>
                </Setter.Value>
            </Setter>
        </Style>

        <!-- Hairline Section Divider -->
        <Style x:Key="SectionDivider" TargetType="Border">
            <Setter Property="Height" Value="1"/>
            <Setter Property="Background" Value="#EFEBF5"/>
            <Setter Property="Margin" Value="0,11,0,11"/>
        </Style>
    </Window.Resources>

    <!-- Warm Cream Outer Canvas Frame -->
    <Border Margin="15" CornerRadius="22" Background="#F5F2EE" BorderBrush="#E6E0D8" BorderThickness="1.2" Padding="9">
        <Border.Effect>
            <DropShadowEffect BlurRadius="22" ShadowDepth="5" Opacity="0.14" Color="#5B4D6E"/>
        </Border.Effect>

        <!-- Main Crisp White Rounded Card (Fixed Header + Scrollable Body + Fixed Footer) -->
        <Border Background="#FFFFFF" BorderBrush="#E5DFEC" BorderThickness="1.2" CornerRadius="17" Padding="20,16,20,14">
            <Grid>
                <Grid.RowDefinitions>
                    <RowDefinition Height="Auto"/>
                    <RowDefinition Height="*"/>
                    <RowDefinition Height="Auto"/>
                </Grid.RowDefinitions>

                <!-- Draggable Header (Row 0) -->
                <StackPanel Grid.Row="0">
                    <Grid x:Name="HeaderBar" Background="Transparent" Margin="0,0,0,8">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="Auto"/>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>

                        <Border x:Name="HeaderIconBorder" Width="38" Height="38" CornerRadius="11" Margin="0,0,11,0" BorderBrush="#E5DFEC" BorderThickness="1.2" Background="#F4EFF9">
                            <Grid>
                                <TextBlock x:Name="HeaderFallbackEmoji" Text="🌸" FontSize="18" HorizontalAlignment="Center" VerticalAlignment="Center"/>
                                <Image x:Name="HeaderIconImage" Stretch="UniformToFill" Visibility="Collapsed"/>
                            </Grid>
                        </Border>

                        <StackPanel Grid.Column="1" VerticalAlignment="Center">
                            <StackPanel Orientation="Horizontal">
                                <TextBlock Text="TikTok Chat Overlay" FontSize="15.5" FontWeight="Bold" Foreground="#3F364C"/>
                                <TextBlock x:Name="VersionBadgeText" Text="v1.0.0" FontSize="10.5" FontWeight="SemiBold" Foreground="#A59BB8" VerticalAlignment="Bottom" Margin="7,0,0,2"/>
                            </StackPanel>
                            <TextBlock x:Name="OverlayCountText" Text="0 overlays connected" FontSize="11.5" Foreground="#948AA3"/>
                        </StackPanel>

                        <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
                            <Button x:Name="MinBtn" Content="–" Style="{StaticResource WinIconButton}" Margin="0,0,5,0" ToolTip="Minimize"/>
                            <Button x:Name="MaxBtn" Content="□" Style="{StaticResource WinIconButton}" Margin="0,0,5,0" ToolTip="Maximize / Restore"/>
                            <Button x:Name="CloseBtn" Content="✕" Style="{StaticResource WinIconButton}" ToolTip="Hide to tray (keeps running in background)"/>
                        </StackPanel>
                    </Grid>
                    <Border Style="{StaticResource SectionDivider}" Margin="0,2,0,10"/>
                </StackPanel>

                <!-- Scrollable Main Body (Row 1) -->
                <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Disabled" Padding="0,0,4,0">
                    <StackPanel>

                <!-- ========================================================= -->
                <!-- OPT-IN PASTEL UPDATE BANNER (Hidden unless newer version) -->
                <!-- ========================================================= -->
                <Border x:Name="UpdateBanner" Visibility="Collapsed" Opacity="0" Background="#EDF9F3" BorderBrush="#A6DFC5" BorderThickness="1.2" CornerRadius="12" Padding="12,9" Margin="0,0,0,11">
                    <Grid>
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <StackPanel VerticalAlignment="Center" Margin="0,0,8,0">
                            <TextBlock x:Name="UpdateTitleText" Text="Update available!" FontSize="12" FontWeight="Bold" Foreground="#25644B"/>
                            <TextBlock x:Name="UpdateNotesText" Text="Click Update Now — your settings stay saved." FontSize="10.5" Foreground="#4A7E68" TextTrimming="CharacterEllipsis"/>
                        </StackPanel>
                        <Button x:Name="UpdateNowBtn" Grid.Column="1" Content="Update Now" Style="{StaticResource MintButton}" Padding="11,5" FontSize="11.5" VerticalAlignment="Center" Margin="0,0,5,0"/>
                        <Button x:Name="DismissUpdateBtn" Grid.Column="2" Content="✕" Width="22" Height="22" Background="Transparent" BorderThickness="0" Foreground="#5A8E78" FontSize="11" FontWeight="Bold" Cursor="Hand" VerticalAlignment="Center" ToolTip="Dismiss"/>
                    </Grid>
                </Border>

                <!-- ========================================================= -->
                <!-- BOOT-UP SPINNING LOADER WITH PERCENTAGE & ETA             -->
                <!-- ========================================================= -->
                <Border x:Name="BootLoaderPanel" Background="#F6F2FC" BorderBrush="#E4DCF0" BorderThickness="1" CornerRadius="12" Padding="12,10" Margin="0,0,0,12">
                    <StackPanel>
                        <Grid Margin="0,0,0,7">
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="Auto"/>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>

                            <!-- Spinning Pastel Ring Icon -->
                            <Grid Width="20" Height="20" Margin="0,0,9,0" VerticalAlignment="Center">
                                <Ellipse Width="18" Height="18" Stroke="#E2D9EE" StrokeThickness="2.4" Fill="Transparent"/>
                                <Path x:Name="SpinnerArc"
                                      Data="M 10,1 A 9,9 0 0 1 19,10"
                                      Stroke="#8764B8"
                                      StrokeThickness="2.6"
                                      StrokeStartLineCap="Round"
                                      StrokeEndLineCap="Round"
                                      RenderTransformOrigin="0.5,0.5"
                                      Width="20" Height="20">
                                    <Path.RenderTransform>
                                        <RotateTransform x:Name="SpinnerRotate" Angle="0"/>
                                    </Path.RenderTransform>
                                </Path>
                            </Grid>

                            <StackPanel Grid.Column="1" VerticalAlignment="Center">
                                <TextBlock x:Name="BootStageText" Text="Starting up..." FontSize="12" FontWeight="SemiBold" Foreground="#4B3B6B" TextTrimming="CharacterEllipsis"/>
                                <TextBlock x:Name="BootEtaText" Text="About 15s remaining" FontSize="10.5" Foreground="#8C829B"/>
                            </StackPanel>

                            <TextBlock x:Name="BootPercentText" Grid.Column="2" Text="10%" FontSize="13" FontWeight="Bold" Foreground="#8764B8" VerticalAlignment="Center" Margin="8,0,0,0"/>
                        </Grid>

                        <!-- Responsive Pastel Progress Track -->
                        <Border x:Name="BootProgressTrack" Background="#E8E0F4" Height="5.5" CornerRadius="2.75" ClipToBounds="True">
                            <Border x:Name="BootProgressFill" Background="#8764B8" Height="5.5" CornerRadius="2.75" HorizontalAlignment="Left" Width="36"/>
                        </Border>
                    </StackPanel>
                </Border>

                <!-- ========================================================= -->
                <!-- SECTION 1: TIKTOK LIVE                                    -->
                <!-- ========================================================= -->
                <StackPanel>
                    <Grid Margin="1,0,1,8">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <TextBlock Text="TikTok Live" FontSize="12.5" FontWeight="SemiBold" Foreground="#6E657A" VerticalAlignment="Center"/>
                        <Border x:Name="TikTokStatusPill" Grid.Column="1" Background="#F3EFF9" CornerRadius="9" Padding="8,2.5">
                            <StackPanel Orientation="Horizontal">
                                <Ellipse x:Name="TikTokStatusDot" Width="6" Height="6" Fill="#9A8AC4" VerticalAlignment="Center" Margin="0,0,5,0"/>
                                <TextBlock x:Name="TikTokStatusText" Text="Starting..." FontSize="11" FontWeight="SemiBold" Foreground="#7A7089"/>
                            </StackPanel>
                        </Border>
                    </Grid>

                    <TextBlock Text="TikTok @username" FontSize="11" FontWeight="SemiBold" Foreground="#7C728C" Margin="2,0,0,4"/>
                    <Grid>
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <TextBox x:Name="UsernameBox" Style="{StaticResource CozyTextBox}" ToolTip="Enter @username or paste TikTok live link"/>
                        <Button x:Name="ConnectToggleBtn" Grid.Column="1" Content="Connect" Style="{StaticResource MintButton}" Padding="16,6.5" Margin="8,0,0,0" MinWidth="86"/>
                    </Grid>
                </StackPanel>

                <Border Style="{StaticResource SectionDivider}"/>

                <!-- ========================================================= -->
                <!-- SECTION 2: TRANSPARENT LINK                               -->
                <!-- ========================================================= -->
                <StackPanel>
                    <Grid Margin="1,0,1,6">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <TextBlock Text="Transparent Link" FontSize="12.5" FontWeight="SemiBold" Foreground="#6E657A" VerticalAlignment="Center"/>
                        <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                            <Button x:Name="RetryTunnelBtn" Content="↻ Retry" Style="{StaticResource NeutralButton}" Padding="8,2.5" FontSize="11" Margin="0,0,6,0" Visibility="Collapsed" ToolTip="Reconnect HTTPS tunnel"/>
                            <Border x:Name="TunnelBadge" Background="#F3EFF9" CornerRadius="9" Padding="8,2.5">
                                <TextBlock x:Name="TunnelBadgeText" Text="Starting" FontSize="11" FontWeight="SemiBold" Foreground="#7A7089"/>
                            </Border>
                        </StackPanel>
                    </Grid>

                    <Grid Margin="1,0,0,0">
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <Border x:Name="LinkHighlight" Background="#F3EEFB" CornerRadius="8" Padding="9,5" Cursor="Hand" HorizontalAlignment="Left" ToolTip="Click to copy link">
                            <TextBlock x:Name="TunnelLinkText"
                                       Text="Creating secure HTTPS link..."
                                       FontSize="12.5"
                                       FontWeight="SemiBold"
                                       Foreground="#6B4EA0"
                                       TextTrimming="CharacterEllipsis"/>
                        </Border>
                        <TextBlock x:Name="CopiedInlineText" Grid.Column="1" Text="Copied!" FontSize="11.5" FontWeight="SemiBold" Foreground="#2E7D5B" VerticalAlignment="Center" Margin="8,0,0,0" Visibility="Collapsed" Opacity="0"/>
                    </Grid>
                </StackPanel>

                <Border Style="{StaticResource SectionDivider}"/>

                <!-- ========================================================= -->
                <!-- DROPDOWN 1: CUSTOMIZATIONS (with HSV Color Wheel)         -->
                <!-- ========================================================= -->
                <StackPanel>
                    <Button x:Name="CustomToggleBtn" Style="{StaticResource AccordionHeaderBtn}">
                        <Grid>
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <TextBlock Text="Customizations" FontSize="12.5" FontWeight="SemiBold" Foreground="#524763" VerticalAlignment="Center"/>
                            <TextBlock x:Name="CustomChevron" Grid.Column="1" Text="▸" FontSize="12" Foreground="#8C829B" VerticalAlignment="Center" RenderTransformOrigin="0.5,0.5">
                                <TextBlock.RenderTransform><RotateTransform Angle="0"/></TextBlock.RenderTransform>
                            </TextBlock>
                        </Grid>
                    </Button>

                    <StackPanel x:Name="CustomPanel" Visibility="Collapsed" Margin="2,8,2,6" Opacity="0">
                        <StackPanel.RenderTransform><TranslateTransform Y="-6"/></StackPanel.RenderTransform>

                        <StackPanel>
                            <!-- Free Color Wheel Swatches -->
                            <TextBlock Text="Colors (click a swatch to open smooth inline color wheel)" FontSize="11.5" FontWeight="SemiBold" Foreground="#7C728C" Margin="0,0,0,6"/>
                            <UniformGrid Columns="2" Rows="3" Margin="0,0,0,8">
                                <Button x:Name="PickPillBgBtn" Style="{StaticResource ColorSwatchButton}" Margin="0,0,4,5">
                                    <StackPanel Orientation="Horizontal">
                                        <Border x:Name="SwatchPillBg" Width="18" Height="18" CornerRadius="6" BorderBrush="#D6CCE4" BorderThickness="1" Margin="0,0,7,0"/>
                                        <TextBlock Text="Name Pill" FontSize="12" FontWeight="SemiBold" Foreground="#524763" VerticalAlignment="Center"/>
                                    </StackPanel>
                                </Button>
                                <Button x:Name="PickPillTextBtn" Style="{StaticResource ColorSwatchButton}" Margin="4,0,0,5">
                                    <StackPanel Orientation="Horizontal">
                                        <Border x:Name="SwatchPillText" Width="18" Height="18" CornerRadius="6" BorderBrush="#D6CCE4" BorderThickness="1" Margin="0,0,7,0"/>
                                        <TextBlock Text="Name Text" FontSize="12" FontWeight="SemiBold" Foreground="#524763" VerticalAlignment="Center"/>
                                    </StackPanel>
                                </Button>
                                <Button x:Name="PickMsgColorBtn" Style="{StaticResource ColorSwatchButton}" Margin="0,0,4,5">
                                    <StackPanel Orientation="Horizontal">
                                        <Border x:Name="SwatchMsgColor" Width="18" Height="18" CornerRadius="6" BorderBrush="#D6CCE4" BorderThickness="1" Margin="0,0,7,0"/>
                                        <TextBlock Text="Message" FontSize="12" FontWeight="SemiBold" Foreground="#524763" VerticalAlignment="Center"/>
                                    </StackPanel>
                                </Button>
                                <Button x:Name="PickAlertBgBtn" Style="{StaticResource ColorSwatchButton}" Margin="4,0,0,5">
                                    <StackPanel Orientation="Horizontal">
                                        <Border x:Name="SwatchAlertBg" Width="18" Height="18" CornerRadius="6" BorderBrush="#D6CCE4" BorderThickness="1" Margin="0,0,7,0"/>
                                        <TextBlock Text="Alert Pill" FontSize="12" FontWeight="SemiBold" Foreground="#524763" VerticalAlignment="Center"/>
                                    </StackPanel>
                                </Button>
                                <Button x:Name="PickHighlightBtn" Style="{StaticResource ColorSwatchButton}" Margin="0,0,4,0">
                                    <StackPanel Orientation="Horizontal">
                                        <Border x:Name="SwatchHighlight" Width="18" Height="18" CornerRadius="6" BorderBrush="#D6CCE4" BorderThickness="1" Margin="0,0,7,0"/>
                                        <TextBlock Text="Gift Accent" FontSize="12" FontWeight="SemiBold" Foreground="#524763" VerticalAlignment="Center"/>
                                    </StackPanel>
                                </Button>
                                <Button x:Name="PickDecoBtn" Style="{StaticResource ColorSwatchButton}" Margin="4,0,0,0">
                                    <StackPanel Orientation="Horizontal">
                                        <Border x:Name="SwatchDeco" Width="18" Height="18" CornerRadius="6" BorderBrush="#D6CCE4" BorderThickness="1" Margin="0,0,7,0"/>
                                        <TextBlock Text="Deco Line" FontSize="12" FontWeight="SemiBold" Foreground="#524763" VerticalAlignment="Center"/>
                                    </StackPanel>
                                </Button>
                            </UniformGrid>

                            <!-- Smooth 60 FPS Inline Color Wheel Drawer (No Popup Window!) -->
                            <Border x:Name="InlineWheelDrawer" Visibility="Collapsed" Background="#F8F5FC" BorderBrush="#DFD5EE" BorderThickness="1.2" CornerRadius="14" Padding="12,10" Margin="0,0,0,10">
                                <StackPanel>
                                    <Grid Margin="0,0,0,8">
                                        <TextBlock x:Name="InlineWheelTitle" Text="Editing: Name Pill" FontSize="11.5" FontWeight="Bold" Foreground="#4B3B6B" VerticalAlignment="Center"/>
                                        <Button x:Name="CloseWheelBtn" Content="Done" Style="{StaticResource NeutralButton}" Padding="10,3.5" FontSize="11" HorizontalAlignment="Right"/>
                                    </Grid>
                                    <Grid>
                                        <Grid.ColumnDefinitions>
                                            <ColumnDefinition Width="Auto"/>
                                            <ColumnDefinition Width="*"/>
                                        </Grid.ColumnDefinitions>

                                        <!-- Native C#-rendered HSV Wheel (156x156, <1ms render!) -->
                                        <Canvas x:Name="InlineWheelCanvas" Width="156" Height="156" Background="Transparent" Cursor="Cross" Margin="0,0,14,0">
                                            <Image x:Name="InlineWheelImg" Width="156" Height="156" IsHitTestVisible="False"/>
                                            <Ellipse x:Name="InlineWheelCursor" Width="14" Height="14" Stroke="#FFFFFF" StrokeThickness="2.2" Fill="Transparent" IsHitTestVisible="False">
                                                <Ellipse.Effect>
                                                    <DropShadowEffect BlurRadius="4" ShadowDepth="1" Opacity="0.6" Color="#000000"/>
                                                </Ellipse.Effect>
                                            </Ellipse>
                                        </Canvas>

                                        <!-- Right Controls: Preview, Light Slider, Hex Box -->
                                        <StackPanel Grid.Column="1" VerticalAlignment="Center">
                                            <Grid Margin="0,0,0,10">
                                                <Grid.ColumnDefinitions>
                                                    <ColumnDefinition Width="34"/>
                                                    <ColumnDefinition Width="8"/>
                                                    <ColumnDefinition Width="*"/>
                                                </Grid.ColumnDefinitions>
                                                <Border x:Name="InlinePreviewSwatch" Height="30" CornerRadius="9" BorderBrush="#D6CCE4" BorderThickness="1.2"/>
                                                <TextBox x:Name="InlineHexBox" Grid.Column="2" Style="{StaticResource CozyTextBox}" Padding="9,5" FontSize="12"/>
                                            </Grid>

                                            <TextBlock Text="Brightness" FontSize="11" FontWeight="SemiBold" Foreground="#7C728C" Margin="1,0,0,4"/>
                                            <Slider x:Name="InlineValSlider" Minimum="0.08" Maximum="1.0" Value="1.0" TickFrequency="0.01" IsMoveToPointEnabled="True" Margin="0,0,0,10"/>

                                            <TextBlock Text="Drag wheel or slide Brightness, then click Save &amp; Apply." FontSize="10" Foreground="#948AA3" TextWrapping="Wrap"/>
                                        </StackPanel>
                                    </Grid>
                                </StackPanel>
                            </Border>

                            <!-- 1. Bundled English + Thai Font Preset -->
                            <TextBlock Text="Font (English + Thai bundled offline)" FontSize="11.5" FontWeight="SemiBold" Foreground="#7C728C" Margin="1,0,0,4"/>
                            <ComboBox x:Name="FontCombo" Style="{StaticResource CozyComboBox}" Margin="0,0,0,10">
                                <ComboBoxItem Content="Quicksand + Noto Sans Thai (Default)" Tag="Quicksand"/>
                                <ComboBoxItem Content="Mali — Cute Handwritten (Thai + EN)" Tag="Mali"/>
                                <ComboBoxItem Content="Itim — Playful Rounded (Thai + EN)" Tag="Itim"/>
                                <ComboBoxItem Content="Kanit — Clean Modern (Thai + EN)" Tag="Kanit"/>
                                <ComboBoxItem Content="Baloo 2 + Mali (Cozy EN + Thai)" Tag="Baloo 2, Mali"/>
                                <ComboBoxItem Content="Nunito + Noto Sans Thai (Soft Rounded)" Tag="Nunito"/>
                                <ComboBoxItem Content="Fredoka + Mali (Bubbly EN + Thai)" Tag="Fredoka"/>
                                <ComboBoxItem Content="Poppins + Kanit (Modern EN + Thai)" Tag="Poppins"/>
                                <ComboBoxItem Content="Segoe UI (Windows System)" Tag="Segoe UI"/>
                            </ComboBox>

                            <!-- 2. Enter & Exit Animations -->
                            <Grid Margin="0,0,0,10">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="8"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <StackPanel Grid.Column="0">
                                    <TextBlock Text="Enter Animation" FontSize="11.5" FontWeight="SemiBold" Foreground="#7C728C" Margin="1,0,0,4"/>
                                    <ComboBox x:Name="InAnimCombo" Style="{StaticResource CozyComboBox}">
                                        <ComboBoxItem Content="Fade Up" Tag="animate__fadeInUp"/>
                                        <ComboBoxItem Content="Fade Down" Tag="animate__fadeInDown"/>
                                        <ComboBoxItem Content="Slide Left" Tag="animate__fadeInLeft"/>
                                        <ComboBoxItem Content="Slide Right" Tag="animate__fadeInRight"/>
                                        <ComboBoxItem Content="Bounce Pop" Tag="animate__bounceIn"/>
                                        <ComboBoxItem Content="Zoom Soft" Tag="animate__zoomIn"/>
                                        <ComboBoxItem Content="Fade Only" Tag="animate__fadeIn"/>
                                        <ComboBoxItem Content="None" Tag="none"/>
                                    </ComboBox>
                                </StackPanel>
                                <StackPanel Grid.Column="2">
                                    <TextBlock Text="Exit Animation" FontSize="11.5" FontWeight="SemiBold" Foreground="#7C728C" Margin="1,0,0,4"/>
                                    <ComboBox x:Name="OutAnimCombo" Style="{StaticResource CozyComboBox}">
                                        <ComboBoxItem Content="Fade Up" Tag="animate__fadeOutUp"/>
                                        <ComboBoxItem Content="Fade Down" Tag="animate__fadeOutDown"/>
                                        <ComboBoxItem Content="Fade Out" Tag="animate__fadeOut"/>
                                        <ComboBoxItem Content="Zoom Out" Tag="animate__zoomOut"/>
                                        <ComboBoxItem Content="None" Tag="none"/>
                                    </ComboBox>
                                </StackPanel>
                            </Grid>

                            <!-- 3. Chat Order + Animation Speed -->
                            <Grid Margin="0,0,0,10">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="1.5*"/>
                                    <ColumnDefinition Width="8"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <StackPanel Grid.Column="0">
                                    <TextBlock Text="Chat Order" FontSize="11.5" FontWeight="SemiBold" Foreground="#7C728C" Margin="1,0,0,4"/>
                                    <ComboBox x:Name="ChatOrderCombo" Style="{StaticResource CozyComboBox}">
                                        <ComboBoxItem Content="Bottom → Top (Newest Bottom)" Tag="flex"/>
                                        <ComboBoxItem Content="Top → Bottom (Newest Top)" Tag="block"/>
                                    </ComboBox>
                                </StackPanel>
                                <StackPanel Grid.Column="2">
                                    <TextBlock Text="Anim Speed (ms)" FontSize="11.5" FontWeight="SemiBold" Foreground="#7C728C" Margin="1,0,0,4"/>
                                    <TextBox x:Name="AnimSpeedBox" Style="{StaticResource CozyTextBox}" Padding="9,5" FontSize="12"/>
                                </StackPanel>
                            </Grid>

                            <!-- Sizing Inputs -->
                            <Grid Margin="0,0,0,10">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="8"/>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="8"/>
                                    <ColumnDefinition Width="*"/>
                                </Grid.ColumnDefinitions>
                                <StackPanel Grid.Column="0">
                                    <TextBlock Text="Font (px)" FontSize="11.5" Foreground="#7C728C" Margin="1,0,0,3"/>
                                    <Border Background="#F4EFF9" BorderBrush="#DED5EC" BorderThickness="1.2" CornerRadius="11" Padding="6,2,3,2">
                                        <Grid>
                                            <Grid.ColumnDefinitions>
                                                <ColumnDefinition Width="*"/>
                                                <ColumnDefinition Width="Auto"/>
                                            </Grid.ColumnDefinitions>
                                            <TextBox x:Name="FontSizeBox" Background="Transparent" BorderThickness="0" Foreground="#3F364C" FontSize="12.5" FontWeight="SemiBold" VerticalContentAlignment="Center" Padding="4,0"/>
                                            <StackPanel Grid.Column="1" VerticalAlignment="Center">
                                                <Button x:Name="FontSizeUpBtn" Content="▲" Style="{StaticResource StepperArrowBtn}" ToolTip="Increase font size by 1"/>
                                                <Button x:Name="FontSizeDownBtn" Content="▼" Style="{StaticResource StepperArrowBtn}" ToolTip="Decrease font size by 1"/>
                                            </StackPanel>
                                        </Grid>
                                    </Border>
                                </StackPanel>
                                <StackPanel Grid.Column="2">
                                    <TextBlock Text="Max Msgs" FontSize="11.5" Foreground="#7C728C" Margin="1,0,0,3"/>
                                    <Border Background="#F4EFF9" BorderBrush="#DED5EC" BorderThickness="1.2" CornerRadius="11" Padding="6,2,3,2">
                                        <Grid>
                                            <Grid.ColumnDefinitions>
                                                <ColumnDefinition Width="*"/>
                                                <ColumnDefinition Width="Auto"/>
                                            </Grid.ColumnDefinitions>
                                            <TextBox x:Name="MaxMsgsBox" Background="Transparent" BorderThickness="0" Foreground="#3F364C" FontSize="12.5" FontWeight="SemiBold" VerticalContentAlignment="Center" Padding="4,0"/>
                                            <StackPanel Grid.Column="1" VerticalAlignment="Center">
                                                <Button x:Name="MaxMsgsUpBtn" Content="▲" Style="{StaticResource StepperArrowBtn}" ToolTip="Increase max messages by 1"/>
                                                <Button x:Name="MaxMsgsDownBtn" Content="▼" Style="{StaticResource StepperArrowBtn}" ToolTip="Decrease max messages by 1"/>
                                            </StackPanel>
                                        </Grid>
                                    </Border>
                                </StackPanel>
                                <StackPanel Grid.Column="4">
                                    <TextBlock Text="Hide (sec)" FontSize="11.5" Foreground="#7C728C" Margin="1,0,0,3"/>
                                    <TextBox x:Name="HideAfterBox" Style="{StaticResource CozyTextBox}" Padding="9,5" FontSize="12"/>
                                </StackPanel>
                            </Grid>

                            <!-- Idle Auto-Fade -->
                            <Grid Margin="0,2,0,10">
                                <Grid.ColumnDefinitions>
                                    <ColumnDefinition Width="*"/>
                                    <ColumnDefinition Width="Auto"/>
                                </Grid.ColumnDefinitions>
                                <StackPanel VerticalAlignment="Center" Margin="0,0,8,0">
                                    <CheckBox x:Name="IdleFadeEnabledCheck" Content="Auto-fade chat when idle" Style="{StaticResource CozyCheckBox}" Margin="1,0,0,2"/>
                                    <TextBlock Text="Slowly fades out when quiet; wakes on new activity" FontSize="10.2" Foreground="#A197B2" Margin="1,0,0,0" TextWrapping="Wrap"/>
                                </StackPanel>
                                <StackPanel Grid.Column="1" VerticalAlignment="Center">
                                    <TextBlock Text="After (sec)" FontSize="10.5" Foreground="#7C728C" HorizontalAlignment="Center" Margin="0,0,0,2"/>
                                    <Border x:Name="IdleFadeStepperBorder" Width="82" Background="#F4EFF9" BorderBrush="#DED5EC" BorderThickness="1.2" CornerRadius="11" Padding="6,2,3,2">
                                        <Grid>
                                            <Grid.ColumnDefinitions>
                                                <ColumnDefinition Width="*"/>
                                                <ColumnDefinition Width="Auto"/>
                                            </Grid.ColumnDefinitions>
                                            <TextBox x:Name="IdleFadeBox" Background="Transparent" BorderThickness="0" Foreground="#3F364C" FontSize="12.5" FontWeight="SemiBold" VerticalContentAlignment="Center" Padding="4,0"/>
                                            <StackPanel Grid.Column="1" VerticalAlignment="Center">
                                                <Button x:Name="IdleFadeUpBtn" Content="▲" Style="{StaticResource StepperArrowBtn}" ToolTip="Increase idle fade seconds by 1"/>
                                                <Button x:Name="IdleFadeDownBtn" Content="▼" Style="{StaticResource StepperArrowBtn}" ToolTip="Decrease idle fade seconds by 1"/>
                                            </StackPanel>
                                        </Grid>
                                    </Border>
                                </StackPanel>
                            </Grid>

                            <!-- Toggles -->
                            <CheckBox x:Name="ShowFollowsCheck" Content="Show Follow Alerts" Style="{StaticResource CozyCheckBox}" Margin="1,0,1,6"/>
                            <CheckBox x:Name="ShowGiftsCheck" Content="Show TikTok Gift Alerts" Style="{StaticResource CozyCheckBox}" Margin="1,0,1,6"/>
                            <CheckBox x:Name="HideCommandsCheck" Content="Hide !Commands" Style="{StaticResource CozyCheckBox}" Margin="1,0,1,10"/>
                        </StackPanel>

                        <!-- Save / Reset -->
                        <StackPanel Orientation="Horizontal" Margin="0,2,0,0">
                            <Button x:Name="ApplyCustomBtn" Content="Save &amp; Apply" Style="{StaticResource PrimaryPurpleButton}" Padding="16,7" Margin="0,0,8,0"/>
                            <Button x:Name="ResetCustomBtn" Content="Reset" Style="{StaticResource NeutralButton}" Padding="14,7"/>
                        </StackPanel>
                    </StackPanel>
                </StackPanel>

                <Border Style="{StaticResource SectionDivider}" Margin="0,6,0,6"/>

                <!-- ========================================================= -->
                <!-- DROPDOWN 2: PREVIEW                                       -->
                <!-- ========================================================= -->
                <StackPanel>
                    <Button x:Name="PreviewToggleBtn" Style="{StaticResource AccordionHeaderBtn}">
                        <Grid>
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <TextBlock Text="Preview" FontSize="12.5" FontWeight="SemiBold" Foreground="#524763" VerticalAlignment="Center"/>
                            <TextBlock x:Name="PreviewChevron" Grid.Column="1" Text="▸" FontSize="12" Foreground="#8C829B" VerticalAlignment="Center" RenderTransformOrigin="0.5,0.5">
                                <TextBlock.RenderTransform><RotateTransform Angle="0"/></TextBlock.RenderTransform>
                            </TextBlock>
                        </Grid>
                    </Button>

                    <StackPanel x:Name="PreviewPanel" Visibility="Collapsed" Margin="2,8,2,4" Opacity="0">
                        <StackPanel.RenderTransform><TranslateTransform Y="-6"/></StackPanel.RenderTransform>
                        <UniformGrid Columns="3" Rows="1" Margin="0,0,0,7">
                            <Button x:Name="TestChatBtn" Content="Test Chat" Style="{StaticResource LavenderButton}" Padding="8,7" Margin="0,0,3,0" IsEnabled="False"/>
                            <Button x:Name="TestFollowBtn" Content="Test Follow" Style="{StaticResource NeutralButton}" Padding="8,7" Margin="3,0,3,0" IsEnabled="False"/>
                            <Button x:Name="TestGiftBtn" Content="Test Gift" Style="{StaticResource BlushButton}" Padding="8,7" Margin="3,0,0,0" IsEnabled="False"/>
                        </UniformGrid>
                        <UniformGrid Columns="2" Rows="1">
                            <Button x:Name="OpenPreviewBtn" Content="Open in Browser" Style="{StaticResource NeutralButton}" Margin="0,0,4,0" IsEnabled="False"/>
                            <Button x:Name="CopyLocalBtn" Content="Copy Local URL" Style="{StaticResource NeutralButton}" Margin="4,0,0,0" IsEnabled="False"/>
                        </UniformGrid>
                    </StackPanel>
                </StackPanel>

                <Border Style="{StaticResource SectionDivider}" Margin="0,6,0,6"/>

                <!-- ========================================================= -->
                <!-- DROPDOWN 3: OVERLAY (Desktop Transparent Always-On-Top)   -->
                <!-- ========================================================= -->
                <StackPanel>
                    <Button x:Name="OverlayToggleBtn" Style="{StaticResource AccordionHeaderBtn}">
                        <Grid>
                            <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                                <ColumnDefinition Width="Auto"/>
                            </Grid.ColumnDefinitions>
                            <TextBlock Text="Overlay" FontSize="12.5" FontWeight="SemiBold" Foreground="#524763" VerticalAlignment="Center"/>
                            <Border x:Name="OverlayStatusPill" Grid.Column="1" Background="#F3EFF9" CornerRadius="8" Padding="7,2" Margin="0,0,8,0">
                                <TextBlock x:Name="OverlayStatusText" Text="Off" FontSize="10.5" FontWeight="SemiBold" Foreground="#7A7089"/>
                            </Border>
                            <TextBlock x:Name="OverlayChevron" Grid.Column="2" Text="▸" FontSize="12" Foreground="#8C829B" VerticalAlignment="Center" RenderTransformOrigin="0.5,0.5">
                                <TextBlock.RenderTransform><RotateTransform Angle="0"/></TextBlock.RenderTransform>
                            </TextBlock>
                        </Grid>
                    </Button>

                    <StackPanel x:Name="OverlayPanel" Visibility="Collapsed" Margin="2,8,2,4" Opacity="0">
                        <StackPanel.RenderTransform><TranslateTransform Y="-6"/></StackPanel.RenderTransform>
                        <UniformGrid Columns="2" Rows="1" Margin="0,0,0,9">
                            <Button x:Name="ShowHideOverlayBtn" Content="Show Overlay" Style="{StaticResource MintButton}" Margin="0,0,4,0" IsEnabled="False"/>
                            <Button x:Name="ResetOverlayPosBtn" Content="Reset Position" Style="{StaticResource NeutralButton}" Margin="4,0,0,0"/>
                        </UniformGrid>
                        <CheckBox x:Name="LockOverlayCheck" Content="Lock (Click-Through)" Style="{StaticResource CozyCheckBox}" Margin="1,0,1,2"/>
                    </StackPanel>
                </StackPanel>

                    </StackPanel>
                </ScrollViewer>

                <!-- Low-Key Fixed Footer (Row 2) -->
                <StackPanel Grid.Row="2">
                    <Border Style="{StaticResource SectionDivider}" Margin="0,9,0,8"/>
                    <Grid>
                        <Grid.ColumnDefinitions>
                            <ColumnDefinition Width="*"/>
                            <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>
                        <TextBlock x:Name="StatusMessage" Text="Checking setup..." FontSize="11" Foreground="#9B92AB" TextTrimming="CharacterEllipsis" VerticalAlignment="Center" Margin="2,0,8,0"/>
                        <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
                            <Button x:Name="LogsBtn" Content="Logs" Background="Transparent" BorderThickness="0" Foreground="#9B92AB" FontSize="11" FontWeight="SemiBold" Cursor="Hand" Margin="0,0,12,0" ToolTip="Open logs folder"/>
                            <Button x:Name="QuitBtn" Content="Quit" Background="Transparent" BorderThickness="0" Foreground="#C4858D" FontSize="11" FontWeight="SemiBold" Cursor="Hand" ToolTip="Stop server &amp; exit completely"/>
                        </StackPanel>
                    </Grid>
                </StackPanel>

            </Grid>
        </Border>
    </Border>
</Window>
"@

$reader = New-Object System.Xml.XmlNodeReader $xaml
$window = [Windows.Markup.XamlReader]::Load($reader)

# Grab UI controls
$HeaderBar          = $window.FindName("HeaderBar")
$HeaderIconImage    = $window.FindName("HeaderIconImage")
$HeaderFallbackEmoji= $window.FindName("HeaderFallbackEmoji")
$VersionBadgeText   = $window.FindName("VersionBadgeText")
$OverlayCountText   = $window.FindName("OverlayCountText")
$MinBtn             = $window.FindName("MinBtn")
$MaxBtn             = $window.FindName("MaxBtn")
$CloseBtn           = $window.FindName("CloseBtn")

$UpdateBanner       = $window.FindName("UpdateBanner")
$UpdateTitleText    = $window.FindName("UpdateTitleText")
$UpdateNotesText    = $window.FindName("UpdateNotesText")
$UpdateNowBtn       = $window.FindName("UpdateNowBtn")
$DismissUpdateBtn   = $window.FindName("DismissUpdateBtn")
$VersionBadgeText.Text = "v$($script:localVersionInfo.version)"

$BootLoaderPanel    = $window.FindName("BootLoaderPanel")
$SpinnerArc         = $window.FindName("SpinnerArc")
$BootStageText      = $window.FindName("BootStageText")
$BootEtaText        = $window.FindName("BootEtaText")
$BootPercentText    = $window.FindName("BootPercentText")
$BootProgressTrack  = $window.FindName("BootProgressTrack")
$BootProgressFill   = $window.FindName("BootProgressFill")
$script:bootPercent = 0

$TikTokStatusPill   = $window.FindName("TikTokStatusPill")
$TikTokStatusDot    = $window.FindName("TikTokStatusDot")
$TikTokStatusText   = $window.FindName("TikTokStatusText")
$UsernameBox        = $window.FindName("UsernameBox")
$ConnectToggleBtn   = $window.FindName("ConnectToggleBtn")

$TunnelBadge        = $window.FindName("TunnelBadge")
$TunnelBadgeText    = $window.FindName("TunnelBadgeText")
$RetryTunnelBtn     = $window.FindName("RetryTunnelBtn")
$LinkHighlight      = $window.FindName("LinkHighlight")
$TunnelLinkText     = $window.FindName("TunnelLinkText")
$CopiedInlineText   = $window.FindName("CopiedInlineText")

$CustomToggleBtn    = $window.FindName("CustomToggleBtn")
$CustomChevron      = $window.FindName("CustomChevron")
$CustomPanel        = $window.FindName("CustomPanel")
$PickPillBgBtn      = $window.FindName("PickPillBgBtn")
$PickPillTextBtn    = $window.FindName("PickPillTextBtn")
$PickMsgColorBtn    = $window.FindName("PickMsgColorBtn")
$PickAlertBgBtn     = $window.FindName("PickAlertBgBtn")
$PickHighlightBtn   = $window.FindName("PickHighlightBtn")
$PickDecoBtn        = $window.FindName("PickDecoBtn")
$SwatchPillBg       = $window.FindName("SwatchPillBg")
$SwatchPillText     = $window.FindName("SwatchPillText")
$SwatchMsgColor     = $window.FindName("SwatchMsgColor")
$SwatchAlertBg      = $window.FindName("SwatchAlertBg")
$SwatchHighlight    = $window.FindName("SwatchHighlight")
$SwatchDeco         = $window.FindName("SwatchDeco")
$InlineWheelDrawer  = $window.FindName("InlineWheelDrawer")
$InlineWheelTitle   = $window.FindName("InlineWheelTitle")
$CloseWheelBtn      = $window.FindName("CloseWheelBtn")
$InlineWheelCanvas  = $window.FindName("InlineWheelCanvas")
$InlineWheelImg     = $window.FindName("InlineWheelImg")
$InlineWheelCursor  = $window.FindName("InlineWheelCursor")
$InlinePreviewSwatch= $window.FindName("InlinePreviewSwatch")
$InlineHexBox       = $window.FindName("InlineHexBox")
$InlineValSlider    = $window.FindName("InlineValSlider")
$FontCombo          = $window.FindName("FontCombo")
$InAnimCombo        = $window.FindName("InAnimCombo")
$OutAnimCombo       = $window.FindName("OutAnimCombo")
$ChatOrderCombo     = $window.FindName("ChatOrderCombo")
$AnimSpeedBox       = $window.FindName("AnimSpeedBox")
$FontSizeBox        = $window.FindName("FontSizeBox")
$FontSizeUpBtn      = $window.FindName("FontSizeUpBtn")
$FontSizeDownBtn    = $window.FindName("FontSizeDownBtn")
$MaxMsgsBox         = $window.FindName("MaxMsgsBox")
$MaxMsgsUpBtn       = $window.FindName("MaxMsgsUpBtn")
$MaxMsgsDownBtn     = $window.FindName("MaxMsgsDownBtn")
$HideAfterBox       = $window.FindName("HideAfterBox")
$IdleFadeEnabledCheck  = $window.FindName("IdleFadeEnabledCheck")
$IdleFadeStepperBorder = $window.FindName("IdleFadeStepperBorder")
$IdleFadeBox           = $window.FindName("IdleFadeBox")
$IdleFadeUpBtn         = $window.FindName("IdleFadeUpBtn")
$IdleFadeDownBtn       = $window.FindName("IdleFadeDownBtn")
$ShowFollowsCheck      = $window.FindName("ShowFollowsCheck")
$ShowGiftsCheck     = $window.FindName("ShowGiftsCheck")
$HideCommandsCheck  = $window.FindName("HideCommandsCheck")
$ApplyCustomBtn     = $window.FindName("ApplyCustomBtn")
$ResetCustomBtn     = $window.FindName("ResetCustomBtn")

$PreviewToggleBtn   = $window.FindName("PreviewToggleBtn")
$PreviewChevron     = $window.FindName("PreviewChevron")
$PreviewPanel       = $window.FindName("PreviewPanel")
$TestChatBtn        = $window.FindName("TestChatBtn")
$TestFollowBtn      = $window.FindName("TestFollowBtn")
$TestGiftBtn        = $window.FindName("TestGiftBtn")
$OpenPreviewBtn     = $window.FindName("OpenPreviewBtn")
$CopyLocalBtn       = $window.FindName("CopyLocalBtn")

$OverlayToggleBtn   = $window.FindName("OverlayToggleBtn")
$OverlayChevron     = $window.FindName("OverlayChevron")
$OverlayPanel       = $window.FindName("OverlayPanel")
$OverlayStatusPill  = $window.FindName("OverlayStatusPill")
$OverlayStatusText  = $window.FindName("OverlayStatusText")
$ShowHideOverlayBtn = $window.FindName("ShowHideOverlayBtn")
$ResetOverlayPosBtn = $window.FindName("ResetOverlayPosBtn")
$LockOverlayCheck   = $window.FindName("LockOverlayCheck")

$StatusMessage      = $window.FindName("StatusMessage")
$LogsBtn            = $window.FindName("LogsBtn")
$QuitBtn            = $window.FindName("QuitBtn")

$UsernameBox.Text = $script:cfg.username.Trim().TrimStart("@")

function Set-Brush {
    param([string]$Hex)
    try {
        return (New-Object System.Windows.Media.BrushConverter).ConvertFromString($Hex)
    } catch {
        return (New-Object System.Windows.Media.BrushConverter).ConvertFromString("#E0E5FF")
    }
}

function Animate-Fade {
    param($Element, [double]$From, [double]$To, [int]$Ms = 180)
    $ease = New-Object System.Windows.Media.Animation.CubicEase
    $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
    $anim = New-Object System.Windows.Media.Animation.DoubleAnimation($From, $To, [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds($Ms)))
    $anim.EasingFunction = $ease
    $Element.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $anim)
}

function Set-Status {
    param([string]$Message)
    $StatusMessage.Text = $Message
    Animate-Fade -Element $StatusMessage -From 0.35 -To 1.0 -Ms 180
}

function Start-BootSpinner {
    $spin = New-Object System.Windows.Media.Animation.DoubleAnimation(0, 360, [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(850)))
    $spin.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
    $SpinnerArc.RenderTransform.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $spin)
}

function Set-BootProgress {
    param(
        [int]$Percent,
        [string]$Stage,
        [string]$Eta
    )
    $pct = [Math]::Max(0, [Math]::Min(100, $Percent))
    $script:bootPercent = $pct
    $BootStageText.Text = $Stage
    $BootEtaText.Text = $Eta
    $BootPercentText.Text = "$pct%"
    $trackW = if ($BootProgressTrack -and $BootProgressTrack.ActualWidth -gt 40) { $BootProgressTrack.ActualWidth } else { 420.0 }
    $targetWidth = [Math]::Max(14.0, $trackW * ($pct / 100.0))
    $ease = New-Object System.Windows.Media.Animation.CubicEase
    $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
    $wAnim = New-Object System.Windows.Media.Animation.DoubleAnimation($targetWidth, [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(320)))
    $wAnim.EasingFunction = $ease
    $BootProgressFill.BeginAnimation([System.Windows.FrameworkElement]::WidthProperty, $wAnim)
}

function Hide-BootLoaderSoon {
    $ht = New-Object System.Windows.Threading.DispatcherTimer
    $ht.Interval = [TimeSpan]::FromMilliseconds(950)
    $ht.Add_Tick({
        $this.Stop()
        $fadeOut = New-Object System.Windows.Media.Animation.DoubleAnimation(1, 0, [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(220)))
        $fadeOut.Add_Completed({
            $BootLoaderPanel.Visibility = "Collapsed"
            $SpinnerArc.RenderTransform.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $null)
        })
        $BootLoaderPanel.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fadeOut)
    })
    $ht.Start()
}

function Set-TikTokBadge {
    param([string]$Text, [string]$BgHex, [string]$DotHex, [string]$TextHex)
    $TikTokStatusText.Text = $Text
    $TikTokStatusPill.Background = Set-Brush $BgHex
    $TikTokStatusDot.Fill = Set-Brush $DotHex
    $TikTokStatusText.Foreground = Set-Brush $TextHex
}

function Set-TunnelBadge {
    param([string]$Text, [string]$BgHex, [string]$TextHex)
    $TunnelBadgeText.Text = $Text
    $TunnelBadge.Background = Set-Brush $BgHex
    $TunnelBadgeText.Foreground = Set-Brush $TextHex
}

function Select-ComboByTag {
    param($Combo, [string]$TagValue)
    foreach ($item in $Combo.Items) {
        if ([string]$item.Tag -eq $TagValue) {
            $Combo.SelectedItem = $item
            return
        }
    }
    if ($Combo.Items.Count -gt 0) { $Combo.SelectedIndex = 0 }
}

function Get-ComboTag {
    param($Combo, [string]$DefaultVal)
    if ($Combo.SelectedItem -and $Combo.SelectedItem.Tag) {
        return [string]$Combo.SelectedItem.Tag
    }
    return $DefaultVal
}

function Resolve-OverlayFontFamily {
    param([string]$FontKey)
    $baseUri = [Uri]::new(([System.IO.Path]::GetFullPath($FontsDir).TrimEnd('\') + '\'))
    if (Test-Path $FontsDir) {
        try {
            switch ($FontKey) {
                "Mali"          { return (New-Object System.Windows.Media.FontFamily($baseUri, "./#Mali SemiBold, ./#Noto Sans Thai, Segoe UI")) }
                "Itim"          { return (New-Object System.Windows.Media.FontFamily($baseUri, "./#Itim, ./#Noto Sans Thai, Segoe UI")) }
                "Kanit"         { return (New-Object System.Windows.Media.FontFamily($baseUri, "./#Kanit Medium, ./#Noto Sans Thai, Segoe UI")) }
                "Baloo 2, Mali" { return (New-Object System.Windows.Media.FontFamily($baseUri, "./#Baloo 2, ./#Mali SemiBold, ./#Noto Sans Thai, Segoe UI")) }
                "Nunito"        { return (New-Object System.Windows.Media.FontFamily($baseUri, "./#Nunito, ./#Noto Sans Thai, Segoe UI")) }
                "Fredoka"       { return (New-Object System.Windows.Media.FontFamily($baseUri, "./#Fredoka, ./#Mali SemiBold, ./#Noto Sans Thai, Segoe UI")) }
                "Poppins"       { return (New-Object System.Windows.Media.FontFamily($baseUri, "./#Poppins SemiBold, ./#Kanit Medium, ./#Noto Sans Thai, Segoe UI")) }
                "Segoe UI"      { return (New-Object System.Windows.Media.FontFamily("Segoe UI, Leelawadee UI")) }
                default         { return (New-Object System.Windows.Media.FontFamily($baseUri, "./#Quicksand, ./#Noto Sans Thai, Segoe UI")) }
            }
        } catch {}
    }
    return (New-Object System.Windows.Media.FontFamily("Segoe UI, Leelawadee UI"))
}

function Apply-FontToChildren {
    param($Parent, $FontFamily)
    if ($null -eq $Parent) { return }
    if ($Parent -is [System.Windows.Controls.TextBlock]) {
        $Parent.FontFamily = $FontFamily
    } elseif ($Parent -is [System.Windows.Controls.Panel]) {
        foreach ($ch in $Parent.Children) { Apply-FontToChildren $ch $FontFamily }
    } elseif ($Parent -is [System.Windows.Controls.Decorator]) {
        Apply-FontToChildren $Parent.Child $FontFamily
    }
}

function Test-OverlayIdleFadeEnabled {
    if ($script:overlayFields.ContainsKey("idleFadeEnabled") -and $script:overlayFields["idleFadeEnabled"] -eq $false) {
        return $false
    }
    $sec = 15
    try {
        if ($null -ne $script:overlayFields["idleFadeAfter"] -and [string]$script:overlayFields["idleFadeAfter"] -ne "") {
            $sec = [Math]::Max(0, [Math]::Min(600, [int]$script:overlayFields["idleFadeAfter"]))
        }
    } catch {}
    return ($sec -gt 0)
}

function Update-IdleFadeInputState {
    $enabled = [bool]$IdleFadeEnabledCheck.IsChecked
    $IdleFadeBox.IsEnabled = $enabled
    $IdleFadeUpBtn.IsEnabled = $enabled
    $IdleFadeDownBtn.IsEnabled = $enabled
    $IdleFadeStepperBorder.Opacity = if ($enabled) { 1.0 } else { 0.48 }
}

function Wake-OverlayChat {
    param([switch]$Immediate)
    if ($null -ne $script:overlayIdleTimer) {
        $script:overlayIdleTimer.Stop()
    }
    if ($null -ne $script:overlayStack) {
        if ($Immediate) {
            $script:overlayIsIdle = $false
            $script:overlayStack.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
            $script:overlayStack.Opacity = 1.0
            return
        }
        if ($script:overlayIsIdle -or $script:overlayStack.Opacity -lt 0.99) {
            $script:overlayIsIdle = $false
            $curOp = $script:overlayStack.Opacity
            $dur = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(450))
            $ease = New-Object System.Windows.Media.CubicEase
            $ease.EasingMode = [System.Windows.Media.EasingMode]::EaseOut
            $fadeIn = New-Object System.Windows.Media.Animation.DoubleAnimation($curOp, 1.0, $dur)
            $fadeIn.EasingFunction = $ease
            $stackRef = $script:overlayStack
            $fadeIn.Add_Completed(({
                if ($stackRef) {
                    $stackRef.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
                    $stackRef.Opacity = 1.0
                }
            }).GetNewClosure())
            $script:overlayStack.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fadeIn)
        }
    }
}

function Reset-OverlayIdleTimer {
    Wake-OverlayChat
    if (-not (Test-OverlayIdleFadeEnabled)) { return }
    $idleSec = 15
    try {
        if ($null -ne $script:overlayFields["idleFadeAfter"] -and [string]$script:overlayFields["idleFadeAfter"] -ne "") {
            $idleSec = [Math]::Max(1, [Math]::Min(600, [int]$script:overlayFields["idleFadeAfter"]))
        }
    } catch {}
    if ($null -eq $script:overlayIdleTimer) {
        $script:overlayIdleTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:overlayIdleTimer.Add_Tick({
            param($s, $e)
            $s.Stop()
            if (-not (Test-OverlayIdleFadeEnabled)) {
                Wake-OverlayChat -Immediate
                return
            }
            if ($null -ne $script:overlayStack -and $script:overlayStack.Children.Count -gt 0) {
                $script:overlayIsIdle = $true
                $dur = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(1800))
                $ease = New-Object System.Windows.Media.CubicEase
                $ease.EasingMode = [System.Windows.Media.EasingMode]::EaseInOut
                $fadeOut = New-Object System.Windows.Media.Animation.DoubleAnimation($script:overlayStack.Opacity, 0.0, $dur)
                $fadeOut.EasingFunction = $ease
                $script:overlayStack.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fadeOut)
            }
        })
    }
    $script:overlayIdleTimer.Interval = [TimeSpan]::FromSeconds($idleSec)
    $script:overlayIdleTimer.Start()
}

function Apply-OverlayLayoutSettings {
    if ($null -eq $script:overlayWin) { return }
    $fontKey = [string]$script:overlayFields["fontFamily"]
    $ff = Resolve-OverlayFontFamily -FontKey $fontKey
    $script:overlayWin.FontFamily = $ff
    if ($null -ne $script:overlayStack) {
        $align = [string]$script:overlayFields["alignMessages"]
        $script:overlayStack.VerticalAlignment = if ($align -eq "block") { "Top" } else { "Bottom" }
        # Re-render existing history rows cleanly so colors, fonts, sizes, and order all update live!
        if ($script:overlayVisible -and $script:overlayEventHistory.Count -gt 0) {
            $script:overlayStack.Children.Clear()
            $limit = 7; try { $limit = [Math]::Max(1, [Math]::Min(25, [int]$script:overlayFields["messagesLimit"])) } catch {}
            $startIdx = [Math]::Max(0, $script:overlayEventHistory.Count - $limit)
            for ($i = $startIdx; $i -lt $script:overlayEventHistory.Count; $i++) {
                try { Add-OverlayChatItem -Ev $script:overlayEventHistory[$i] -SkipAnim $true -SkipHistory $true } catch {}
            }
        } else {
            Apply-FontToChildren $script:overlayStack $ff
        }
        if (-not (Test-OverlayIdleFadeEnabled)) {
            Wake-OverlayChat -Immediate
        } elseif ($script:overlayStack.Children.Count -gt 0) {
            Reset-OverlayIdleTimer
        } else {
            Wake-OverlayChat -Immediate
        }
    }
}

function Sync-CustomizationInputs {
    $SwatchPillBg.Background    = Set-Brush ([string]$script:overlayFields["pillBackgroundColor"])
    $SwatchPillText.Background  = Set-Brush ([string]$script:overlayFields["pillTextColor"])
    $SwatchMsgColor.Background  = Set-Brush ([string]$script:overlayFields["msgTextColor"])
    $SwatchAlertBg.Background   = Set-Brush ([string]$script:overlayFields["alertBackgroundColor"])
    $SwatchHighlight.Background = Set-Brush ([string]$script:overlayFields["eventHighlightedColor"])
    $SwatchDeco.Background      = Set-Brush ([string]$script:overlayFields["decoColor"])

    Select-ComboByTag $FontCombo      ([string]$script:overlayFields["fontFamily"])
    Select-ComboByTag $InAnimCombo    ([string]$script:overlayFields["inAnimation"])
    Select-ComboByTag $OutAnimCombo   ([string]$script:overlayFields["outAnimation"])
    Select-ComboByTag $ChatOrderCombo ([string]$script:overlayFields["alignMessages"])
    if (-not $AnimSpeedBox.IsKeyboardFocused) { $AnimSpeedBox.Text = [string]$script:overlayFields["animationSpeed"] }

    if (-not $FontSizeBox.IsKeyboardFocused)  { $FontSizeBox.Text  = [string]$script:overlayFields["messageFontSize"] }
    if (-not $MaxMsgsBox.IsKeyboardFocused)   { $MaxMsgsBox.Text   = [string]$script:overlayFields["messagesLimit"] }
    if (-not $HideAfterBox.IsKeyboardFocused) { $HideAfterBox.Text = [string]$script:overlayFields["hideAfter"] }
    $IdleFadeEnabledCheck.IsChecked = (Test-OverlayIdleFadeEnabled)
    if (-not $IdleFadeBox.IsKeyboardFocused)  {
        $dispIdle = 15
        try {
            $tmpIdle = [int]$script:overlayFields["idleFadeAfter"]
            if ($tmpIdle -gt 0) { $dispIdle = $tmpIdle }
        } catch {}
        $IdleFadeBox.Text = [string]$dispIdle
    }
    Update-IdleFadeInputState
    $ShowFollowsCheck.IsChecked = [bool]$script:overlayFields["showFollows"]
    $ShowGiftsCheck.IsChecked = [bool]$script:overlayFields["showTips"]
    $HideCommandsCheck.IsChecked = ([string]$script:overlayFields["hideCommands"] -eq "yes")
    Apply-OverlayLayoutSettings
}
Sync-CustomizationInputs

# Apply custom icon to Window (Taskbar), Header Badge, and System Tray
if (Test-Path $AppIconIco) {
    try { $window.Icon = [System.Windows.Media.Imaging.BitmapFrame]::Create([Uri]::new($AppIconIco)) } catch {}
    try {
        $script:trayIcon = New-Object System.Windows.Forms.NotifyIcon
        $script:trayIcon.Icon = New-Object System.Drawing.Icon($AppIconIco)
        $script:trayIcon.Text = "TikTok Chat Overlay"
        $script:trayIcon.Visible = $true

        $restoreWin = {
            $window.Show()
            $window.WindowState = "Normal"
            $window.Topmost = $true
            $window.Activate()
            $window.Topmost = $false
            Animate-Fade -Element $window -From 0.0 -To 1.0 -Ms 170
        }

        $trayMenu = New-Object System.Windows.Forms.ContextMenuStrip
        $miShow = $trayMenu.Items.Add("Show Window")
        $miShow.Add_Click($restoreWin)
        $miCopy = $trayMenu.Items.Add("Copy Transparent Link")
        $miCopy.Add_Click({
            if (-not [string]::IsNullOrWhiteSpace($script:tunnelUrl)) {
                try { [System.Windows.Clipboard]::SetText($script:tunnelUrl) } catch {}
            }
        })
        $miQuit = $trayMenu.Items.Add("Stop & Quit")
        $miQuit.Add_Click({ $script:allowExit = $true; $window.Close() })
        $script:trayIcon.ContextMenuStrip = $trayMenu

        $script:trayIcon.Add_MouseClick({
            param($s, $e)
            if ($e.Button -eq [System.Windows.Forms.MouseButtons]::Left) { & $restoreWin }
        })
        $script:trayIcon.Add_DoubleClick($restoreWin)
    } catch {}
}

if (Test-Path $AppIconPng) {
    try {
        $bi = New-Object System.Windows.Media.Imaging.BitmapImage
        $bi.BeginInit()
        $bi.UriSource = [Uri]::new($AppIconPng)
        $bi.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bi.EndInit()
        $HeaderIconImage.Source = $bi
        $HeaderIconImage.Visibility = "Visible"
        $HeaderFallbackEmoji.Visibility = "Collapsed"
    } catch {}
}

# ==============================================================================
# TRANSPARENT DESKTOP OVERLAY WINDOW (Matches full floral StreamElements art!)
# ==============================================================================
function Ensure-OverlayWindow {
    if ($null -ne $script:overlayWin) { return }

    [xml]$ovXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="TikTok Desktop Overlay"
        Width="410"
        Height="500"
        MinWidth="270"
        MinHeight="200"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="Transparent"
        Topmost="True"
        ShowInTaskbar="False"
        ResizeMode="CanResizeWithGrip"
        FontFamily="Segoe UI">
    <Border x:Name="OverlayChrome"
            Background="#18FFFFFF"
            BorderBrush="#99B8A9E0"
            BorderThickness="1.5"
            CornerRadius="16"
            Padding="14">
        <Grid>
            <Grid.RowDefinitions>
                <RowDefinition Height="Auto"/>
                <RowDefinition Height="*"/>
            </Grid.RowDefinitions>
            <Border x:Name="DragHintBar" Background="#D8EDE7F8" CornerRadius="9" Padding="9,3.5" HorizontalAlignment="Center" Margin="0,0,0,8">
                <TextBlock Text="Drag to move • Resize corner • Lock when ready" FontSize="10.5" FontWeight="SemiBold" Foreground="#524763"/>
            </Border>
            <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Hidden" HorizontalScrollBarVisibility="Disabled">
                <StackPanel x:Name="ChatStack" VerticalAlignment="Bottom"/>
            </ScrollViewer>
        </Grid>
    </Border>
</Window>
"@
    $ovReader = New-Object System.Xml.XmlNodeReader $ovXaml
    $script:overlayWin = [Windows.Markup.XamlReader]::Load($ovReader)
    $script:overlayStack = $script:overlayWin.FindName("ChatStack")
    $script:overlayChrome = $script:overlayWin.FindName("OverlayChrome")
    $script:overlayDragHint = $script:overlayWin.FindName("DragHintBar")

    $script:overlayWin.Add_MouseLeftButtonDown({
        if (-not $script:overlayLocked -and $_.ChangedButton -eq "Left") {
            try { $script:overlayWin.DragMove() } catch {}
        }
    })

    Reset-OverlayPosition
    Apply-OverlayLayoutSettings
}

function Reset-OverlayPosition {
    if ($null -eq $script:overlayWin) { return }
    $wa = [System.Windows.SystemParameters]::WorkArea
    $script:overlayWin.Width = 410
    $script:overlayWin.Height = 500
    $script:overlayWin.Left = [Math]::Max(20, $wa.Right - 434)
    $script:overlayWin.Top = [Math]::Max(20, $wa.Bottom - 524)
}

function Apply-OverlayLockState {
    if ($null -eq $script:overlayWin) { return }
    $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($script:overlayWin)).Handle
    if ($hwnd -ne [IntPtr]::Zero) {
        $GWL_EXSTYLE = -20
        $WS_EX_TRANSPARENT = 0x20
        $WS_EX_LAYERED = 0x80000
        $exStyle = [Win32Overlay.Native]::GetWindowLong($hwnd, $GWL_EXSTYLE)
        if ($script:overlayLocked) {
            [void][Win32Overlay.Native]::SetWindowLong($hwnd, $GWL_EXSTYLE, ($exStyle -bor $WS_EX_LAYERED -bor $WS_EX_TRANSPARENT))
        } else {
            [void][Win32Overlay.Native]::SetWindowLong($hwnd, $GWL_EXSTYLE, ($exStyle -band (-bnot $WS_EX_TRANSPARENT)))
        }
    }

    if ($script:overlayLocked) {
        $script:overlayChrome.Background = [System.Windows.Media.Brushes]::Transparent
        $script:overlayChrome.BorderThickness = [System.Windows.Thickness]::new(0)
        $script:overlayDragHint.Visibility = "Collapsed"
        $script:overlayWin.ResizeMode = "NoResize"
    } else {
        $script:overlayChrome.Background = Set-Brush "#18FFFFFF"
        $script:overlayChrome.BorderThickness = [System.Windows.Thickness]::new(1.5)
        $script:overlayDragHint.Visibility = "Visible"
        $script:overlayWin.ResizeMode = "CanResizeWithGrip"
    }
}

function Build-HighlightedRuns {
    param(
        [System.Windows.Controls.TextBlock]$TextBlock,
        [string]$Template,
        [string]$User,
        [string]$Amount,
        [string]$GiftName,
        [string]$HighlightHex
    )
    $hlBrush = Set-Brush $HighlightHex
    $parts = [regex]::Split($Template, "(\{user\}|\{amount\}|\{gift\})")
    foreach ($part in $parts) {
        if ($part -eq "{user}") {
            $r = New-Object System.Windows.Documents.Run($User)
            $r.Foreground = $hlBrush; $r.FontWeight = "Bold"
            [void]$TextBlock.Inlines.Add($r)
        } elseif ($part -eq "{amount}") {
            $r = New-Object System.Windows.Documents.Run($Amount)
            $r.Foreground = $hlBrush; $r.FontWeight = "Bold"
            [void]$TextBlock.Inlines.Add($r)
        } elseif ($part -eq "{gift}") {
            $r = New-Object System.Windows.Documents.Run($GiftName)
            $r.Foreground = $hlBrush; $r.FontWeight = "Bold"
            [void]$TextBlock.Inlines.Add($r)
        } elseif ($part.Length -gt 0) {
            [void]$TextBlock.Inlines.Add((New-Object System.Windows.Documents.Run($part)))
        }
    }
}

function Add-OverlayChatItem {
    param(
        [PSCustomObject]$Ev,
        [bool]$SkipAnim = $false,
        [bool]$SkipHistory = $false
    )
    if ($null -eq $script:overlayStack -or -not $script:overlayVisible) { return }

    $evType = [string]$Ev.type
    if ($evType -eq "clear") {
        Wake-OverlayChat -Immediate
        $script:overlayStack.Children.Clear()
        $script:overlayEventHistory.Clear()
        return
    }
    if ($evType -eq "config_update" -and $Ev.fieldData) {
        # Skip redundant echo of our own Save & Apply so delayed polling never overwrites UI edits or double-renders
        if (((Get-Date) - $script:lastLocalApplyAt).TotalSeconds -lt 2.0) { return }
        foreach ($p in $Ev.fieldData.PSObject.Properties) {
            $script:overlayFields[$p.Name] = $p.Value
        }
        Sync-CustomizationInputs
        return
    }

    # Filter rules matching widget.js BEFORE adding to history so disabled alerts don't leak into history
    if ($evType -eq "follow" -and -not [bool]$script:overlayFields["showFollows"]) { return }
    if (($evType -eq "gift" -or $evType -eq "tip") -and -not [bool]$script:overlayFields["showTips"]) { return }
    if ($evType -eq "comment" -and [string]$script:overlayFields["hideCommands"] -eq "yes" -and ([string]$Ev.text).StartsWith("!")) { return }

    if (-not $SkipHistory) {
        [void]$script:overlayEventHistory.Add($Ev)
        while ($script:overlayEventHistory.Count -gt 25) {
            $script:overlayEventHistory.RemoveAt(0)
        }
    }

    $pillBg   = [string]($script:overlayFields["pillBackgroundColor"]); if (-not $pillBg)   { $pillBg = "#E0E5FF" }
    $pillTxt  = [string]($script:overlayFields["pillTextColor"]);       if (-not $pillTxt)  { $pillTxt = "#7b7f99" }
    $msgTxt   = [string]($script:overlayFields["msgTextColor"]);        if (-not $msgTxt)   { $msgTxt = "#ffffff" }
    $alertBg  = [string]($script:overlayFields["alertBackgroundColor"]);if (-not $alertBg)  { $alertBg = "#cad1f0" }
    $alertTxt = [string]($script:overlayFields["alertTextColor"]);      if (-not $alertTxt) { $alertTxt = "#7b7f99" }
    $decoCol  = [string]($script:overlayFields["decoColor"]);           if (-not $decoCol)  { $decoCol = "#fefeff" }
    $hlCol    = [string]($script:overlayFields["eventHighlightedColor"]);if (-not $hlCol)   { $hlCol = "#edbadc" }

    $fontSize = 15; try { $fontSize = [Math]::Max(10, [Math]::Min(48, [int]$script:overlayFields["messageFontSize"])) } catch {}
    $limit    = 7;  try { $limit    = [Math]::Max(1,  [Math]::Min(25, [int]$script:overlayFields["messagesLimit"])) } catch {}

    # Pick exact existing StreamElements art avatar URL from fields.json (ZERO new art assets!)
    $avatarUrl = [string]$script:overlayFields["defaultAvatar"]
    if ($evType -eq "follow") {
        if ($script:overlayFields["followAvatar"]) { $avatarUrl = [string]$script:overlayFields["followAvatar"] }
    } elseif ($evType -eq "gift" -or $evType -eq "tip") {
        if ($script:overlayFields["tipAvatar"]) { $avatarUrl = [string]$script:overlayFields["tipAvatar"] }
    } else {
        if ($Ev.isStreamer -and $script:overlayFields["streamerAvatar"]) { $avatarUrl = [string]$script:overlayFields["streamerAvatar"] }
        elseif ($Ev.isMod -and $script:overlayFields["modAvatar"])       { $avatarUrl = [string]$script:overlayFields["modAvatar"] }
        elseif ($Ev.isVip -and $script:overlayFields["vipAvatar"])       { $avatarUrl = [string]$script:overlayFields["vipAvatar"] }
        elseif ($Ev.isSub -and $script:overlayFields["subAvatar"])       { $avatarUrl = [string]$script:overlayFields["subAvatar"] }
    }

    # 2-Column Floral Timeline Row (mirrors static/index.html + static/style.css)
    $rowGrid = New-Object System.Windows.Controls.Grid
    $rowGrid.Margin = [System.Windows.Thickness]::new(0, 0, 0, 10)
    $rowGrid.RenderTransformOrigin = [System.Windows.Point]::new(0.5, 0.5)
    $translate = New-Object System.Windows.Media.TranslateTransform(0, 0)
    $scale = New-Object System.Windows.Media.ScaleTransform(1, 1)
    $tGroup = New-Object System.Windows.Media.TransformGroup
    [void]$tGroup.Children.Add($scale)
    [void]$tGroup.Children.Add($translate)
    $rowGrid.RenderTransform = $tGroup

    $col0 = New-Object System.Windows.Controls.ColumnDefinition; $col0.Width = [System.Windows.GridLength]::new(66)
    $col1 = New-Object System.Windows.Controls.ColumnDefinition; $col1.Width = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    [void]$rowGrid.ColumnDefinitions.Add($col0)
    [void]$rowGrid.ColumnDefinitions.Add($col1)

    # --- LEFT COLUMN: Existing Floral Avatar + Deco + Dotted Timeline + Flower/Heart ---
    $leftGrid = New-Object System.Windows.Controls.Grid
    $leftGrid.Margin = [System.Windows.Thickness]::new(0, 0, 12, 0)
    $r0 = New-Object System.Windows.Controls.RowDefinition; $r0.Height = [System.Windows.GridLength]::Auto
    $r1 = New-Object System.Windows.Controls.RowDefinition; $r1.Height = New-Object System.Windows.GridLength(1, [System.Windows.GridUnitType]::Star)
    $r2 = New-Object System.Windows.Controls.RowDefinition; $r2.Height = [System.Windows.GridLength]::Auto
    [void]$leftGrid.RowDefinitions.Add($r0)
    [void]$leftGrid.RowDefinitions.Add($r1)
    [void]$leftGrid.RowDefinitions.Add($r2)

    # Avatar 52x52 with existing StreamElements PNG art
    $avatarHost = New-Object System.Windows.Controls.Grid
    $avatarHost.Width = 52; $avatarHost.Height = 52
    $avatarBorder = New-Object System.Windows.Controls.Border
    $avatarBorder.Width = 50; $avatarBorder.Height = 50
    $avatarBorder.CornerRadius = [System.Windows.CornerRadius]::new(12)
    $bmp = Get-AvatarBitmap -Url $avatarUrl
    if ($null -ne $bmp) {
        $imgBrush = New-Object System.Windows.Media.ImageBrush($bmp)
        $imgBrush.Stretch = [System.Windows.Media.Stretch]::UniformToFill
        $avatarBorder.Background = $imgBrush
    } else {
        $avatarBorder.Background = Set-Brush $pillBg
    }
    [void]$avatarHost.Children.Add($avatarBorder)

    # Decorative ring accents matching .ring-deco
    $decoBrush = Set-Brush $decoCol
    $decoShadow = New-Object System.Windows.Media.Effects.DropShadowEffect
    $decoShadow.BlurRadius = 3; $decoShadow.ShadowDepth = 1; $decoShadow.Opacity = 0.55; $decoShadow.Color = [System.Windows.Media.Colors]::Black

    if ($evType -eq "comment") {
        $leafL = New-Object System.Windows.Controls.TextBlock
        $leafL.Text = "✦"; $leafL.FontSize = 9; $leafL.Foreground = $decoBrush; $leafL.Effect = $decoShadow
        $leafL.HorizontalAlignment = "Left"; $leafL.VerticalAlignment = "Center"; $leafL.Margin = [System.Windows.Thickness]::new(-3, 0, 0, 0)
        $leafT = New-Object System.Windows.Controls.TextBlock
        $leafT.Text = "✦"; $leafT.FontSize = 9; $leafT.Foreground = $decoBrush; $leafT.Effect = $decoShadow
        $leafT.HorizontalAlignment = "Right"; $leafT.VerticalAlignment = "Top"; $leafT.Margin = [System.Windows.Thickness]::new(0, -3, 10, 0)
        [void]$avatarHost.Children.Add($leafL)
        [void]$avatarHost.Children.Add($leafT)
    }
    [System.Windows.Controls.Grid]::SetRow($avatarHost, 0)
    [void]$leftGrid.Children.Add($avatarHost)

    # Vertical dotted line matching .timeline-line (PowerShell 5.1-safe DoubleCollection)
    $dottedLine = New-Object System.Windows.Shapes.Line
    $dottedLine.X1 = 0; $dottedLine.X2 = 0; $dottedLine.Y1 = 2; $dottedLine.Y2 = 22
    $dottedLine.Stroke = $decoBrush
    $dottedLine.StrokeThickness = 2
    $dottedLine.Opacity = 0.72
    $dashArr = New-Object System.Windows.Media.DoubleCollection
    $dashArr.Add(2.0)
    $dashArr.Add(2.5)
    $dottedLine.StrokeDashArray = $dashArr
    $dottedLine.HorizontalAlignment = "Center"
    $dottedLine.VerticalAlignment = "Stretch"
    [System.Windows.Controls.Grid]::SetRow($dottedLine, 1)
    [void]$leftGrid.Children.Add($dottedLine)

    # Bottom flower / heart matching .timeline-flower
    $flower = New-Object System.Windows.Controls.TextBlock
    $flower.Text = if ($evType -eq "comment") { "✿" } else { "♥" }
    $flower.FontSize = 11.5
    $flower.Foreground = $decoBrush
    $flower.Effect = $decoShadow
    $flower.HorizontalAlignment = "Center"
    $flower.Margin = [System.Windows.Thickness]::new(0, 2, 0, 0)
    [System.Windows.Controls.Grid]::SetRow($flower, 2)
    [void]$leftGrid.Children.Add($flower)

    [System.Windows.Controls.Grid]::SetColumn($leftGrid, 0)
    [void]$rowGrid.Children.Add($leftGrid)

    # --- RIGHT COLUMN: Badge Pills + Message Content ---
    $rightStack = New-Object System.Windows.Controls.StackPanel
    $rightStack.Margin = [System.Windows.Thickness]::new(0, 3, 0, 0)

    $pillShadow = New-Object System.Windows.Media.Effects.DropShadowEffect
    $pillShadow.BlurRadius = 6; $pillShadow.ShadowDepth = 1.5; $pillShadow.Opacity = 0.22; $pillShadow.Color = [System.Windows.Media.Colors]::Black

    $msgShadow = New-Object System.Windows.Media.Effects.DropShadowEffect
    $msgShadow.BlurRadius = 5; $msgShadow.ShadowDepth = 1.2; $msgShadow.Opacity = 0.78; $msgShadow.Color = [System.Windows.Media.Colors]::Black

    $headerWrap = New-Object System.Windows.Controls.WrapPanel
    $headerWrap.Margin = [System.Windows.Thickness]::new(0, 0, 0, 5)

    $nick = if ($Ev.nickname) { [string]$Ev.nickname } else { [string]$Ev.username }

    if ($evType -eq "follow" -or $evType -eq "gift" -or $evType -eq "tip") {
        # Alert Badge Pill
        $alertPill = New-Object System.Windows.Controls.Border
        $alertPill.Background = Set-Brush $alertBg
        $alertPill.CornerRadius = [System.Windows.CornerRadius]::new(13)
        $alertPill.Padding = [System.Windows.Thickness]::new(11, 3.5, 11, 3.5)
        $alertPill.Effect = $pillShadow

        $labelTxt = if ($evType -eq "follow") { "FOLLOW  🔔" } else {
            $gName = if ($Ev.giftName) { [string]$Ev.giftName } else { "GIFT" }
            "$($gName.ToUpper())  🔔"
        }
        $lbl = New-Object System.Windows.Controls.TextBlock
        $lbl.Text = $labelTxt
        $lbl.Foreground = Set-Brush $alertTxt
        $lbl.FontSize = 12
        $lbl.FontWeight = "Bold"
        $alertPill.Child = $lbl
        [void]$headerWrap.Children.Add($alertPill)
        [void]$rightStack.Children.Add($headerWrap)

        # Highlighted Alert Message
        $msgTb = New-Object System.Windows.Controls.TextBlock
        $msgTb.Foreground = Set-Brush $msgTxt
        $msgTb.FontSize = $fontSize
        $msgTb.FontWeight = "SemiBold"
        $msgTb.TextWrapping = "Wrap"
        $msgTb.Effect = $msgShadow

        if ($evType -eq "follow") {
            $tpl = [string]($script:overlayFields["followMessage"]); if (-not $tpl) { $tpl = "Thank you {user}, for the follow!" }
            Build-HighlightedRuns -TextBlock $msgTb -Template $tpl -User $nick -Amount "1" -GiftName "" -HighlightHex $hlCol
        } else {
            $tpl = [string]($script:overlayFields["giftMessage"]); if (-not $tpl) { $tpl = "Thank you {user} for sending {amount}x {gift}!" }
            $amt = if ($null -ne $Ev.amount) { [string]$Ev.amount } else { "1" }
            $gName = if ($Ev.giftName) { [string]$Ev.giftName } else { "Gift" }
            Build-HighlightedRuns -TextBlock $msgTb -Template $tpl -User $nick -Amount $amt -GiftName $gName -HighlightHex $hlCol
        }
        [void]$rightStack.Children.Add($msgTb)
    } else {
        # Username Pill + Deco Flower
        $userPill = New-Object System.Windows.Controls.Border
        $userPill.Background = Set-Brush $pillBg
        $userPill.CornerRadius = [System.Windows.CornerRadius]::new(13)
        $userPill.Padding = [System.Windows.Thickness]::new(11, 3.5, 11, 3.5)
        $userPill.Margin = [System.Windows.Thickness]::new(0, 0, 5, 0)
        $userPill.Effect = $pillShadow

        $uInner = New-Object System.Windows.Controls.StackPanel
        $uInner.Orientation = "Horizontal"
        $uName = New-Object System.Windows.Controls.TextBlock
        $uName.Text = $nick
        $uName.Foreground = Set-Brush $pillTxt
        $uName.FontSize = 12.5
        $uName.FontWeight = "Bold"
        $uDeco = New-Object System.Windows.Controls.TextBlock
        $uDeco.Text = " ✿"
        $uDeco.Foreground = $decoBrush
        $uDeco.FontSize = 11.5
        $uDeco.VerticalAlignment = "Center"
        [void]$uInner.Children.Add($uName)
        [void]$uInner.Children.Add($uDeco)
        $userPill.Child = $uInner
        [void]$headerWrap.Children.Add($userPill)

        # Role Badge Pills matching widget.js applyBadges
        $addRoleChip = {
            param([string]$IconTxt, [string]$ColorHex)
            $chip = New-Object System.Windows.Controls.Border
            $chip.Background = Set-Brush $pillBg
            $chip.CornerRadius = [System.Windows.CornerRadius]::new(13)
            $chip.Padding = [System.Windows.Thickness]::new(7, 3, 7, 3)
            $chip.Margin = [System.Windows.Thickness]::new(0, 0, 4, 0)
            $chip.Effect = $pillShadow
            $ic = New-Object System.Windows.Controls.TextBlock
            $ic.Text = $IconTxt; $ic.Foreground = Set-Brush $ColorHex; $ic.FontSize = 11.5; $ic.FontWeight = "Bold"
            $chip.Child = $ic
            [void]$headerWrap.Children.Add($chip)
        }
        if ($Ev.isStreamer) { & $addRoleChip "🎥" ([string]$script:overlayFields["iconColorStreamer"]) }
        if ($Ev.isMod)      { & $addRoleChip "🛡️" ([string]$script:overlayFields["iconColorMod"]) }
        if ($Ev.isVip)      { & $addRoleChip "👑" ([string]$script:overlayFields["iconColorVip"]) }
        if ($Ev.isSub)      { & $addRoleChip "✓"  ([string]$script:overlayFields["iconColorSub"]) }

        [void]$rightStack.Children.Add($headerWrap)

        # Chat Message Text
        $msgTb = New-Object System.Windows.Controls.TextBlock
        $msgTb.Text = [string]$Ev.text
        $msgTb.Foreground = Set-Brush $msgTxt
        $msgTb.FontSize = $fontSize
        $msgTb.FontWeight = "SemiBold"
        $msgTb.TextWrapping = "Wrap"
        $msgTb.Effect = $msgShadow
        [void]$rightStack.Children.Add($msgTb)
    }

    [System.Windows.Controls.Grid]::SetColumn($rightStack, 1)
    [void]$rowGrid.Children.Add($rightStack)

    # Apply bundled English + Thai FontFamily directly to every TextBlock in this row
    $rowFont = Resolve-OverlayFontFamily -FontKey ([string]$script:overlayFields["fontFamily"])
    Apply-FontToChildren $rightStack $rowFont

    # Chat Order: Bottom->Top ("flex") appends at bottom; Top->Bottom ("block") inserts at top
    $align = [string]$script:overlayFields["alignMessages"]
    if ($align -eq "block") {
        $script:overlayStack.VerticalAlignment = "Top"
        $script:overlayStack.Children.Insert(0, $rowGrid)
    } else {
        $script:overlayStack.VerticalAlignment = "Bottom"
        [void]$script:overlayStack.Children.Add($rowGrid)
    }

    # Enter Animation matching fields.json (inAnimation + animationSpeed)
    $inAnim = [string]$script:overlayFields["inAnimation"]; if (-not $inAnim) { $inAnim = "animate__fadeInUp" }
    $animMs = 600; try { $animMs = [Math]::Max(120, [Math]::Min(1800, [int]$script:overlayFields["animationSpeed"])) } catch {}
    $dur = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds($animMs))
    $ease = New-Object System.Windows.Media.Animation.CubicEase
    $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut

    if (-not $SkipAnim -and $inAnim -ne "none") {
        $rowGrid.Opacity = 0
        $fadeIn = New-Object System.Windows.Media.Animation.DoubleAnimation(0, 1, $dur)
        $fadeIn.EasingFunction = $ease
        $rowGrid.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fadeIn)

        switch ($inAnim) {
            "animate__fadeInUp" {
                $a = New-Object System.Windows.Media.Animation.DoubleAnimation(18, 0, $dur); $a.EasingFunction = $ease
                $translate.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $a)
            }
            "animate__fadeInDown" {
                $a = New-Object System.Windows.Media.Animation.DoubleAnimation(-18, 0, $dur); $a.EasingFunction = $ease
                $translate.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $a)
            }
            "animate__fadeInLeft" {
                $a = New-Object System.Windows.Media.Animation.DoubleAnimation(-26, 0, $dur); $a.EasingFunction = $ease
                $translate.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $a)
            }
            "animate__fadeInRight" {
                $a = New-Object System.Windows.Media.Animation.DoubleAnimation(26, 0, $dur); $a.EasingFunction = $ease
                $translate.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $a)
            }
            "animate__bounceIn" {
                $bEase = New-Object System.Windows.Media.Animation.BackEase
                $bEase.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
                $bEase.Amplitude = 0.55
                $sx = New-Object System.Windows.Media.Animation.DoubleAnimation(0.72, 1.0, $dur); $sx.EasingFunction = $bEase
                $sy = New-Object System.Windows.Media.Animation.DoubleAnimation(0.72, 1.0, $dur); $sy.EasingFunction = $bEase
                $scale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $sx)
                $scale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $sy)
            }
            "animate__zoomIn" {
                $sx = New-Object System.Windows.Media.Animation.DoubleAnimation(0.84, 1.0, $dur); $sx.EasingFunction = $ease
                $sy = New-Object System.Windows.Media.Animation.DoubleAnimation(0.84, 1.0, $dur); $sy.EasingFunction = $ease
                $scale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $sx)
                $scale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $sy)
            }
        }
    }

    while ($script:overlayStack.Children.Count -gt $limit) {
        if ($align -eq "block") {
            $script:overlayStack.Children.RemoveAt($script:overlayStack.Children.Count - 1)
        } else {
            $script:overlayStack.Children.RemoveAt(0)
        }
    }

    $hideSec = 0; try { $hideSec = [int]$script:overlayFields["hideAfter"] } catch {}
    if ($hideSec -gt 0) {
        $ht = New-Object System.Windows.Threading.DispatcherTimer
        $ht.Interval = [TimeSpan]::FromSeconds($hideSec)
        $ht.Tag = @{ Row = $rowGrid; Trans = $translate; Scale = $scale }
        $ht.Add_Tick({
            param($sender, $e)
            $sender.Stop()
            $ctx = $sender.Tag
            if (-not $ctx) { return }
            $targetRow = $ctx.Row
            $targetTrans = $ctx.Trans
            $targetScale = $ctx.Scale
            if (-not ($script:overlayStack -and $script:overlayStack.Children.Contains($targetRow))) { return }
            $outAnim = [string]$script:overlayFields["outAnimation"]
            if (-not $outAnim -or $outAnim -eq "none") {
                $script:overlayStack.Children.Remove($targetRow)
                return
            }
            $outMs = 450; try { $outMs = [Math]::Max(120, [Math]::Min(1200, [int]$script:overlayFields["animationSpeed"])) } catch {}
            $outDur = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds($outMs))
            $outFade = New-Object System.Windows.Media.Animation.DoubleAnimation(1, 0, $outDur)
            $stackRef = $script:overlayStack
            $rowToRemove = $targetRow
            $outFade.Add_Completed(({
                if ($stackRef -and $stackRef.Children.Contains($rowToRemove)) {
                    $stackRef.Children.Remove($rowToRemove)
                }
            }).GetNewClosure())
            $targetRow.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $outFade)
            if ($outAnim -eq "animate__fadeOutUp") {
                $targetTrans.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, (New-Object System.Windows.Media.Animation.DoubleAnimation(0, -16, $outDur)))
            } elseif ($outAnim -eq "animate__fadeOutDown") {
                $targetTrans.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, (New-Object System.Windows.Media.Animation.DoubleAnimation(0, 16, $outDur)))
            } elseif ($outAnim -eq "animate__zoomOut") {
                $targetScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, (New-Object System.Windows.Media.Animation.DoubleAnimation(1.0, 0.82, $outDur)))
                $targetScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, (New-Object System.Windows.Media.Animation.DoubleAnimation(1.0, 0.82, $outDur)))
            }
        })
        $ht.Start()
    }
    if (-not $SkipHistory) {
        Reset-OverlayIdleTimer
    }
}

function Set-OverlayVisible {
    param([bool]$Visible)
    $script:overlayVisible = $Visible
    if ($Visible) {
        Ensure-OverlayWindow
        Wake-OverlayChat -Immediate
        $script:overlayWin.Opacity = 0
        $script:overlayWin.Show()
        Apply-OverlayLockState
        Animate-Fade -Element $script:overlayWin -From 0.0 -To 1.0 -Ms 200
        $ShowHideOverlayBtn.Content = "Hide Overlay"
        $ShowHideOverlayBtn.Style = $window.FindResource("BlushButton")
        $OverlayStatusText.Text = "Running"
        $OverlayStatusPill.Background = Set-Brush "#E4F8EF"
        $OverlayStatusText.Foreground = Set-Brush "#25644B"
        try {
            $evRes = Invoke-Utf8Json -Uri "http://127.0.0.1:$($script:port)/events?since=0" -TimeoutMs 1500
            if ($evRes) {
                $script:overlayEventSeq = [int]$evRes.seq
                if ($evRes.events -and $script:overlayStack.Children.Count -eq 0) {
                    $recent = @($evRes.events | Where-Object { $_.type -ne "config_update" -and $_.type -ne "clear" } | Select-Object -Last 3)
                    foreach ($rev in $recent) {
                        try { Add-OverlayChatItem -Ev $rev } catch {}
                    }
                }
            }
        } catch {}
        Set-Status "Desktop overlay active — drag to position, then Lock for click-through."
    } else {
        if ($null -ne $script:overlayWin) { $script:overlayWin.Hide() }
        $ShowHideOverlayBtn.Content = "Show Overlay"
        $ShowHideOverlayBtn.Style = $window.FindResource("MintButton")
        $OverlayStatusText.Text = "Off"
        $OverlayStatusPill.Background = Set-Brush "#F3EFF9"
        $OverlayStatusText.Foreground = Set-Brush "#7A7089"
        Set-Status "Desktop overlay hidden."
    }
}

# ==============================================================================
# SERVER & CLOUDFLARED LIFECYCLE
# ==============================================================================
function Stop-StaleWorkspaceProcesses {
    try {
        $procs = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue
        foreach ($p in $procs) {
            if ($p.ProcessId -eq $PID) { continue }
            $cmd = [string]$p.CommandLine
            $exe = [string]$p.ExecutablePath
            if (($exe -and $exe.StartsWith($Root, [System.StringComparison]::OrdinalIgnoreCase)) -or
                ($cmd -and $cmd -match "server\.py" -and $cmd.IndexOf($Root, [System.StringComparison]::OrdinalIgnoreCase) -ge 0)) {
                if ($p.Name -match "^(python|cloudflared)") {
                    Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
                }
            }
        }
    } catch {}
}

function Test-PortInUse {
    param([int]$Port)
    try {
        $listeners = [System.Net.NetworkInformation.IPGlobalProperties]::GetIPGlobalProperties().GetActiveTcpListeners()
        foreach ($ep in $listeners) {
            if ($ep.Port -eq $Port) { return $true }
        }
    } catch {}
    return $false
}

function Find-AvailablePort {
    param([int]$PreferredPort = 8000)
    for ($p = $PreferredPort; $p -lt ($PreferredPort + 100); $p++) {
        if (-not (Test-PortInUse -Port $p)) {
            return $p
        }
    }
    return $PreferredPort
}

function Start-LocalServer {
    if ($script:serverProc -and -not $script:serverProc.HasExited) {
        try { Stop-Process -Id $script:serverProc.Id -Force -ErrorAction SilentlyContinue } catch {}
        Start-Sleep -Milliseconds 350
    }
    $script:port = Find-AvailablePort -PreferredPort ([int]$script:cfg.port)
    Remove-Item $script:serverOut, $script:serverErr -ErrorAction SilentlyContinue
    $serverArgs = @("server.py", "--port", "$($script:port)")
    if ($ExtraArgs) { $serverArgs += $ExtraArgs }
    $script:serverProc = Start-Process -FilePath $VenvPython `
        -ArgumentList $serverArgs `
        -WorkingDirectory $Root `
        -WindowStyle Hidden `
        -RedirectStandardOutput $script:serverOut `
        -RedirectStandardError $script:serverErr `
        -PassThru
}

function Stop-TunnelVerifier {
    if ($script:tunnelVerifyJob) {
        try { $script:tunnelVerifyJob.Stop(); $script:tunnelVerifyJob.Dispose() } catch {}
        $script:tunnelVerifyJob = $null
    }
    if ($script:tunnelVerifyRunspace) {
        try { $script:tunnelVerifyRunspace.Close(); $script:tunnelVerifyRunspace.Dispose() } catch {}
        $script:tunnelVerifyRunspace = $null
    }
    $script:tunnelVerifyAsync = $null
}

# Verify Cloudflare Quick Tunnel via DoH (avoids Windows negative DNS caching!) + HTTPS /health check
function Start-TunnelVerification {
    param([string]$Url)
    Stop-TunnelVerifier
    $rs = [RunspaceFactory]::CreateRunspace()
    $rs.Open()
    $ps = [PowerShell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
        param([string]$TargetUrl)
        try {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12 -bor 12288
        } catch {
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        }
        $hostName = ([Uri]$TargetUrl).Host
        $dohUrl = "https://1.1.1.1/dns-query?name=$hostName&type=A"

        # Step 1: Wait until Cloudflare 1.1.1.1 DoH confirms A record exists (up to 40s)
        $dnsLive = $false
        for ($i = 0; $i -lt 20; $i++) {
            try {
                $req = [System.Net.HttpWebRequest]::Create($dohUrl)
                $req.Accept = "application/dns-json"
                $req.Timeout = 4000
                $resp = $req.GetResponse()
                $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
                $json = $sr.ReadToEnd() | ConvertFrom-Json
                $sr.Close(); $resp.Close()
                if ($json.Status -eq 0 -and $json.Answer -and $json.Answer.Count -gt 0) {
                    $dnsLive = $true
                    break
                }
            } catch {}
            Start-Sleep -Seconds 2
        }

        if (-not $dnsLive) {
            return @{ Ok = $false; Reason = "DNS did not propagate in time" }
        }

        # Step 2: Flush local Windows DNS cache (best-effort) so stale NXDOMAIN won't linger
        try { Start-Process -FilePath "ipconfig.exe" -ArgumentList "/flushdns" -WindowStyle Hidden -Wait -ErrorAction SilentlyContinue } catch {}

        # Step 3: Verify actual HTTPS reachability on /health (up to ~25s; re-flush DNS if ISP lags)
        for ($j = 0; $j -lt 10; $j++) {
            try {
                $hReq = [System.Net.HttpWebRequest]::Create("$TargetUrl/health")
                $hReq.Timeout = 5000
                $hResp = $hReq.GetResponse()
                $code = [int]$hResp.StatusCode
                $hResp.Close()
                if ($code -eq 200) {
                    return @{ Ok = $true; Reason = "OK" }
                }
            } catch {
                $msg = $_.Exception.Message
                if ($j -eq 2 -or $j -eq 5 -or ($msg -match "resolved|name")) {
                    try { Start-Process -FilePath "ipconfig.exe" -ArgumentList "/flushdns" -WindowStyle Hidden -Wait -ErrorAction SilentlyContinue } catch {}
                }
            }
            Start-Sleep -Milliseconds 2500
        }
        return @{ Ok = $false; Reason = "HTTPS health check failed" }
    }).AddArgument($Url)

    $script:tunnelVerifyRunspace = $rs
    $script:tunnelVerifyJob = $ps
    $script:tunnelVerifyAsync = $ps.BeginInvoke()
}

function Start-FallbackSshTunnel {
    Stop-TunnelVerifier
    if ($script:cfProc -and -not $script:cfProc.HasExited) {
        try { Stop-Process -Id $script:cfProc.Id -Force -ErrorAction SilentlyContinue } catch {}
        Start-Sleep -Milliseconds 250
    }
    Remove-Item $script:cfOut, $script:cfErr -ErrorAction SilentlyContinue
    $script:tunnelProvider = "localhostrun"
    $script:tunnelUrl = ""
    $script:tunnelRegistered = $false
    $script:tunnelFailed = $false
    $script:tunnelUrlFoundAt = $null
    $script:phaseStartedAt = Get-Date
    $RetryTunnelBtn.Visibility = "Collapsed"
    $TunnelLinkText.Text = "Connecting backup HTTPS tunnel..."
    $TunnelLinkText.Foreground = Set-Brush "#948AA3"
    Set-TunnelBadge -Text "Fallback..." -BgHex "#FFF4E4" -TextHex "#8A5E25"
    Set-BootProgress -Percent 68 -Stage "Cloudflare busy — switching to backup tunnel..." -Eta "About 4–6s remaining"
    Set-Status "Cloudflare busy — switching to instant backup HTTPS tunnel..."

    $sshExe = (Get-Command ssh.exe -ErrorAction SilentlyContinue).Source
    if (-not $sshExe) { $sshExe = "$env:SystemRoot\System32\OpenSSH\ssh.exe" }
    if (-not (Test-Path $sshExe)) {
        throw "Backup tunnel unavailable (ssh.exe not found)."
    }

    $script:cfProc = Start-Process -FilePath $sshExe `
        -ArgumentList @("-T", "-n", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=NUL", "-o", "ConnectTimeout=8", "-o", "ServerAliveInterval=25", "-o", "ServerAliveCountMax=3", "-o", "ExitOnForwardFailure=yes", "-R", "80:127.0.0.1:$($script:port)", "nokey@localhost.run", "--", "--output=json") `
        -WorkingDirectory $Root `
        -WindowStyle Hidden `
        -RedirectStandardOutput $script:cfOut `
        -RedirectStandardError $script:cfErr `
        -PassThru -ErrorAction Stop
}

function Start-CloudflaredTunnel {
    param([string]$Protocol = "quic")
    Stop-TunnelVerifier
    if ($script:cfProc -and -not $script:cfProc.HasExited) {
        try { Stop-Process -Id $script:cfProc.Id -Force -ErrorAction SilentlyContinue } catch {}
        Start-Sleep -Milliseconds 350
    }
    Remove-Item $script:cfOut, $script:cfErr -ErrorAction SilentlyContinue
    $script:tunnelProvider = if ($Protocol -eq "http2") { "cloudflare_http2" } else { "cloudflare" }
    $script:tunnelUrl = ""
    $script:tunnelRegistered = $false
    $script:tunnelFailed = $false
    $script:tunnelUrlFoundAt = $null
    $script:phaseStartedAt = Get-Date
    $RetryTunnelBtn.Visibility = "Collapsed"
    $TunnelLinkText.Text = if ($Protocol -eq "http2") { "Retrying Cloudflare (TCP/HTTP2)..." } else { "Preparing verified HTTPS link..." }
    $TunnelLinkText.Foreground = Set-Brush "#948AA3"
    Set-TunnelBadge -Text "Starting" -BgHex "#F3EFF9" -TextHex "#7A7089"

    $cfArgs = @("tunnel", "--no-autoupdate")
    if ($Protocol -eq "http2") { $cfArgs += @("--protocol", "http2") }
    $cfArgs += @("--url", "http://127.0.0.1:$($script:port)")

    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            $script:cfProc = Start-Process -FilePath $script:cloudflaredExe `
                -ArgumentList $cfArgs `
                -WorkingDirectory $Root `
                -WindowStyle Hidden `
                -RedirectStandardOutput $script:cfOut `
                -RedirectStandardError $script:cfErr `
                -PassThru -ErrorAction Stop
            break
        } catch {
            if ($attempt -eq 5) { throw }
            Start-Sleep -Seconds 1
        }
    }
}

function Try-NextTunnelTier {
    param([string]$FailStage = "Tunnel failed")
    Stop-TunnelVerifier
    if ($script:tunnelProvider -eq "cloudflare") {
        try {
            Set-BootProgress -Percent 64 -Stage "Retrying Cloudflare over TCP (HTTP/2)..." -Eta "About 6–10s remaining"
            Set-Status "Cloudflare QUIC failed — retrying over TCP (HTTP/2)..."
            Start-CloudflaredTunnel -Protocol "http2"
            return
        } catch {}
    }
    if ($script:tunnelProvider -eq "cloudflare" -or $script:tunnelProvider -eq "cloudflare_http2") {
        try {
            Start-FallbackSshTunnel
            return
        } catch {}
    }
    # Keep local server + TikTok Live + Desktop Overlay running even if public tunnel failed!
    $script:tunnelFailed = $true
    $script:phase = "running"
    $RetryTunnelBtn.Visibility = "Visible"
    $TunnelLinkText.Text = "Tunnel disconnected — click Retry"
    $TunnelLinkText.Foreground = Set-Brush "#B8554B"
    Set-BootProgress -Percent 100 -Stage $FailStage -Eta "Click Retry or check internet"
    $BootProgressFill.Background = Set-Brush "#D9756C"
    Set-TunnelBadge -Text "Disconnected" -BgHex "#FDECE9" -TextHex "#8E3D35"
    Set-Status "HTTPS tunnel could not connect — click Retry (local overlay still works)."
}

function Cleanup-Processes {
    Stop-TunnelVerifier
    if ($null -ne $script:overlayWin) {
        try { $script:overlayWin.Close() } catch {}
        $script:overlayWin = $null
    }
    if ($script:trayIcon) {
        try { $script:trayIcon.Visible = $false; $script:trayIcon.Dispose() } catch {}
        $script:trayIcon = $null
    }
    if ($script:cfProc -and -not $script:cfProc.HasExited) {
        try { Stop-Process -Id $script:cfProc.Id -Force -ErrorAction SilentlyContinue } catch {}
    }
    if ($script:serverProc -and -not $script:serverProc.HasExited) {
        try { Stop-Process -Id $script:serverProc.Id -Force -ErrorAction SilentlyContinue } catch {}
    }
    if ($script:updateCheckJob) {
        try { $script:updateCheckJob.Stop(); $script:updateCheckJob.Dispose() } catch {}
        $script:updateCheckJob = $null
    }
    if ($script:updateCheckRunspace) {
        try { $script:updateCheckRunspace.Close(); $script:updateCheckRunspace.Dispose() } catch {}
        $script:updateCheckRunspace = $null
    }
    if ($script:setupJob) {
        try { $script:setupJob.Stop(); $script:setupJob.Dispose() } catch {}
    }
    if ($script:setupRunspace) {
        try { $script:setupRunspace.Close(); $script:setupRunspace.Dispose() } catch {}
    }
    if ($script:showEvent) {
        try { $script:showEvent.Dispose() } catch {}
        $script:showEvent = $null
    }
    if ($script:instanceMutex) {
        try { $script:instanceMutex.ReleaseMutex(); $script:instanceMutex.Dispose() } catch {}
        $script:instanceMutex = $null
    }
}

function Start-BackgroundSetup {
    $script:phase = "setup"
    $script:phaseStartedAt = Get-Date
    Set-Status "Checking Python & Cloudflare setup..."
    Set-TikTokBadge -Text "Starting" -BgHex "#F3EFF9" -DotHex "#9A8AC4" -TextHex "#7A7089"

    $rs = [RunspaceFactory]::CreateRunspace()
    $rs.Open()
    $ps = [PowerShell]::Create()
    $ps.Runspace = $rs

    [void]$ps.AddScript({
        param($Root, $VenvDir, $VenvPython, $RequirementsPath, $CloudflaredLocal, $LogDir)
        $ErrorActionPreference = "Continue"
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

        function Find-SystemPython {
            foreach ($cmd in @("py", "python", "python3")) {
                $found = Get-Command $cmd -ErrorAction SilentlyContinue
                if ($found) {
                    try {
                        if ($cmd -eq "py") {
                            $ver = & py -3 --version 2>&1
                            if ($LASTEXITCODE -eq 0 -and $ver -match "Python 3\.") { return @{ Exe = "py"; Args = @("-3") } }
                        } else {
                            $ver = & $cmd --version 2>&1
                            if ($LASTEXITCODE -eq 0 -and $ver -match "Python 3\.") { return @{ Exe = $cmd; Args = @() } }
                        }
                    } catch {}
                }
            }
            # Fallback: scan standard Windows Python install locations (useful right after winget install)
            foreach ($base in @("$env:LocalAppData\Programs\Python", "$env:ProgramFiles")) {
                if (Test-Path $base) {
                    $dirs = Get-ChildItem -Path $base -Directory -Filter "Python3*" -ErrorAction SilentlyContinue | Sort-Object Name -Descending
                    foreach ($d in $dirs) {
                        $exe = Join-Path $d.FullName "python.exe"
                        if (Test-Path $exe) {
                            try {
                                $ver = & $exe --version 2>&1
                                if ($LASTEXITCODE -eq 0 -and $ver -match "Python 3\.") { return @{ Exe = $exe; Args = @() } }
                            } catch {}
                        }
                    }
                }
            }
            return $null
        }

        if (-not (Test-Path $VenvPython)) {
            $sysPy = Find-SystemPython
            if (-not $sysPy) {
                $winget = Get-Command winget -ErrorAction SilentlyContinue
                if ($winget) {
                    & winget install --id Python.Python.3.12 -e --source winget --accept-package-agreements --accept-source-agreements | Out-Null
                    $env:Path = [System.Environment]::GetEnvironmentVariable("Path", "Machine") + ";" + [System.Environment]::GetEnvironmentVariable("Path", "User")
                    $sysPy = Find-SystemPython
                }
            }
            if (-not $sysPy) { throw "Python 3.10+ not found. Please install Python from python.org and relaunch." }
            $createArgs = @(); $createArgs += $sysPy.Args; $createArgs += @("-m", "venv", $VenvDir)
            & $sysPy.Exe @createArgs | Out-Null
            if ($LASTEXITCODE -ne 0 -or -not (Test-Path $VenvPython)) { throw "Failed to create Python virtual environment (.venv)." }
        }

        $checkProc = Start-Process -FilePath $VenvPython `
            -ArgumentList @("-c", '"import fastapi,uvicorn,TikTokLive"') `
            -NoNewWindow -Wait -PassThru `
            -RedirectStandardOutput (Join-Path $LogDir "check.out.log") `
            -RedirectStandardError (Join-Path $LogDir "check.err.log")
        if ($checkProc.ExitCode -ne 0) {
            & $VenvPython -m pip install --upgrade pip --quiet | Out-Null
            & $VenvPython -m pip install -r $RequirementsPath | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Failed to install Python packages from requirements.txt." }
        }

        $cfExe = $null
        if (Test-Path $CloudflaredLocal) {
            $cfExe = $CloudflaredLocal
        } else {
            $inPath = Get-Command cloudflared -ErrorAction SilentlyContinue
            if ($inPath) { $cfExe = $inPath.Source }
            else {
                $downloadUrl = "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.exe"
                $tmpFile = "$CloudflaredLocal.tmp"
                Remove-Item $tmpFile -Force -ErrorAction SilentlyContinue
                Invoke-WebRequest -Uri $downloadUrl -OutFile $tmpFile -UseBasicParsing -ErrorAction Stop
                Move-Item -Path $tmpFile -Destination $CloudflaredLocal -Force
                Unblock-File -Path $CloudflaredLocal -ErrorAction SilentlyContinue
                $cfExe = $CloudflaredLocal
            }
        }
        return @{ CloudflaredExe = $cfExe }
    }).AddArgument($Root).AddArgument($VenvDir).AddArgument($VenvPython).AddArgument($RequirementsPath).AddArgument($CloudflaredLocal).AddArgument($LogDir)

    $script:setupRunspace = $rs
    $script:setupJob = $ps
    $script:setupAsync = $ps.BeginInvoke()
}

# Non-blocking background GitHub update check (0ms impact on boot, silently skipped if offline)
function Start-UpdateCheck {
    $rs = [RunspaceFactory]::CreateRunspace()
    $rs.Open()
    $ps = [PowerShell]::Create()
    $ps.Runspace = $rs
    [void]$ps.AddScript({
        param([string]$LocalVer, [string]$Repo, [string]$Branch)
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        try {
            $url = "https://raw.githubusercontent.com/$Repo/$Branch/version.json?t=$([DateTime]::UtcNow.Ticks)"
            $req = [System.Net.HttpWebRequest]::Create($url)
            $req.UserAgent = "TikTokChatOverlay-UpdateCheck"
            $req.Timeout = 5000
            $resp = $req.GetResponse()
            $sr = New-Object System.IO.StreamReader($resp.GetResponseStream(), [System.Text.Encoding]::UTF8)
            $raw = $sr.ReadToEnd()
            $sr.Close(); $resp.Close()
            $remote = $raw | ConvertFrom-Json
            if ($remote -and $remote.version) {
                $rVer = [System.Version]::Parse(([string]$remote.version).TrimStart('v'))
                $lVer = [System.Version]::Parse(([string]$LocalVer).TrimStart('v'))
                if ($rVer -gt $lVer) {
                    return @{
                        HasUpdate = $true
                        Version   = [string]$remote.version
                        Notes     = if ($remote.notes) { [string]$remote.notes } else { "New improvements & fixes — your settings stay saved." }
                        Repo      = if ($remote.repo) { [string]$remote.repo } else { $Repo }
                        Branch    = if ($remote.branch) { [string]$remote.branch } else { $Branch }
                    }
                }
            }
        } catch {}
        return @{ HasUpdate = $false }
    }).AddArgument($script:localVersionInfo.version).AddArgument($script:localVersionInfo.repo).AddArgument($script:localVersionInfo.branch)

    $script:updateCheckRunspace = $rs
    $script:updateCheckJob = $ps
    $script:updateCheckAsync = $ps.BeginInvoke()
}

# ==============================================================================
# UI INTERACTIONS & SMOOTH TRANSITIONS
# ==============================================================================
$HeaderBar.Add_MouseLeftButtonDown({
    if ($_.ChangedButton -eq "Left") {
        if ($_.ClickCount -eq 2) {
            $window.WindowState = if ($window.WindowState -eq "Maximized") { "Normal" } else { "Maximized" }
        } else {
            $window.DragMove()
        }
    }
})
$MinBtn.Add_Click({ $window.WindowState = "Minimized" })
$MaxBtn.Add_Click({
    $window.WindowState = if ($window.WindowState -eq "Maximized") { "Normal" } else { "Maximized" }
})
$CloseBtn.Add_Click({ $window.Close() })
$QuitBtn.Add_Click({ $script:allowExit = $true; $window.Close() })

$window.Add_Closing({
    if (-not $script:allowExit -and $script:trayIcon) {
        $_.Cancel = $true
        $window.Hide()
        if (-not $script:shownTrayBalloon) {
            $script:shownTrayBalloon = $true
            try {
                $script:trayIcon.BalloonTipTitle = "TikTok Chat Overlay"
                $script:trayIcon.BalloonTipText = "Still running in the background! Reopen from the ^ tray arrow or by double-clicking the Desktop shortcut."
                $script:trayIcon.ShowBalloonTip(3500)
            } catch {}
        }
        return
    }
    Cleanup-Processes
})

$window.Opacity = 0
$window.Add_Loaded({
    Animate-Fade -Element $window -From 0.0 -To 1.0 -Ms 220
    Start-BootSpinner
    Set-BootProgress -Percent 12 -Stage "Checking Python & Cloudflare..." -Eta "Usually ~12–18 seconds"
    Start-BackgroundSetup
    Start-UpdateCheck
})

$DismissUpdateBtn.Add_Click({
    $UpdateBanner.Visibility = "Collapsed"
})

$UpdateNowBtn.Add_Click({
    if (-not (Test-Path $UpdaterPath)) {
        Set-Status "Updater script not found (updater.ps1)."
        return
    }
    $repo   = if ($script:availableUpdate -and $script:availableUpdate.Repo)   { $script:availableUpdate.Repo }   else { $script:localVersionInfo.repo }
    $branch = if ($script:availableUpdate -and $script:availableUpdate.Branch) { $script:availableUpdate.Branch } else { $script:localVersionInfo.branch }
    $tVer   = if ($script:availableUpdate -and $script:availableUpdate.Version){ $script:availableUpdate.Version } else { "" }

    $uArgs = @("-STA", "-NoProfile", "-ExecutionPolicy", "Bypass", "-WindowStyle", "Hidden", "-File", "`"$UpdaterPath`"", "-ParentPid", "$PID", "-Repo", "`"$repo`"", "-Branch", "`"$branch`"")
    if ($tVer) { $uArgs += @("-TargetVersion", "`"$tVer`"") }
    Start-Process -FilePath "powershell.exe" -ArgumentList $uArgs -WindowStyle Hidden
    $script:allowExit = $true
    $window.Close()
})

# Smooth Animated Accordion Toggle (chevron rotation + smooth panel glide/fade)
function Toggle-Section {
    param($Panel, $Chevron)
    $ease = New-Object System.Windows.Media.Animation.CubicEase
    $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
    $rot = $Chevron.RenderTransform
    $trans = $Panel.RenderTransform

    if ($Panel.Visibility -eq "Visible") {
        $rotAnim = New-Object System.Windows.Media.Animation.DoubleAnimation(90, 0, [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(160)))
        $rotAnim.EasingFunction = $ease
        $rot.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $rotAnim)
        $Panel.Visibility = "Collapsed"
        $Panel.Opacity = 0
    } else {
        $Panel.Visibility = "Visible"
        $rotAnim = New-Object System.Windows.Media.Animation.DoubleAnimation(0, 90, [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(180)))
        $rotAnim.EasingFunction = $ease
        $rot.BeginAnimation([System.Windows.Media.RotateTransform]::AngleProperty, $rotAnim)

        $fadeAnim = New-Object System.Windows.Media.Animation.DoubleAnimation(0, 1, [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(200)))
        $fadeAnim.EasingFunction = $ease
        $Panel.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fadeAnim)

        $glideAnim = New-Object System.Windows.Media.Animation.DoubleAnimation(-7, 0, [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(200)))
        $glideAnim.EasingFunction = $ease
        $trans.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $glideAnim)
    }
}
$CustomToggleBtn.Add_Click({ Toggle-Section $CustomPanel $CustomChevron })
$PreviewToggleBtn.Add_Click({ Toggle-Section $PreviewPanel $PreviewChevron })
$OverlayToggleBtn.Add_Click({ Toggle-Section $OverlayPanel $OverlayChevron })

# Unified Smart Connect / Stop / Switch Toggle Button
function Update-ConnectButtonState {
    $typed = Normalize-TikTokUsername $UsernameBox.Text
    if (-not $script:tiktokActive) {
        $ConnectToggleBtn.Content = "Connect"
        $ConnectToggleBtn.Style = $window.FindResource("MintButton")
    } elseif ($typed -and $script:tiktokActiveUser -and ($typed.ToLower() -ne $script:tiktokActiveUser.ToLower())) {
        $ConnectToggleBtn.Content = "Switch"
        $ConnectToggleBtn.Style = $window.FindResource("MintButton")
    } else {
        $ConnectToggleBtn.Content = "Stop"
        $ConnectToggleBtn.Style = $window.FindResource("BlushButton")
    }
}

$UsernameBox.Add_TextChanged({ Update-ConnectButtonState })

function Invoke-ConnectAction {
    $newUser = Normalize-TikTokUsername $UsernameBox.Text
    $UsernameBox.Text = $newUser
    if ([string]::IsNullOrWhiteSpace($newUser)) {
        Set-Status "Enter a TikTok @username first."
        return
    }
    $script:cfg.username = $newUser
    Save-Config -Config $script:cfg

    if ($script:phase -eq "running" -or $script:phase -eq "starting_tunnel") {
        try {
            $prevActiveUser = ([string]$script:tiktokActiveUser).Trim().ToLower()
            $body = @{ username = $newUser } | ConvertTo-Json -Compress
            $res = Invoke-Utf8Json -Uri "http://127.0.0.1:$($script:port)/tiktok/connect" -Method "POST" -Body $body -TimeoutMs 2000
            if ($prevActiveUser -and $prevActiveUser -ne $newUser.ToLower()) {
                if ($null -ne $script:overlayStack) { $script:overlayStack.Children.Clear() }
                $script:overlayEventHistory.Clear()
            }
            $script:tiktokActive = $true
            $script:tiktokConnected = $false
            $script:tiktokActiveUser = $newUser
            $script:connectStartedAt = Get-Date
            $script:lastHealthPoll = (Get-Date).AddSeconds(-10)
            Set-TikTokBadge -Text "Connecting..." -BgHex "#FFF4E4" -DotHex "#DC963D" -TextHex "#8A5E25"
            Update-ConnectButtonState
            Set-Status "Connecting to @$newUser..."
        } catch {
            Set-Status "Server is still starting — try again in a moment."
        }
    } else {
        Set-Status "Saved @$newUser — will connect once ready."
    }
}

function Invoke-StopAction {
    try {
        Invoke-Utf8Json -Uri "http://127.0.0.1:$($script:port)/tiktok/stop" -Method "POST" -Body "{}" -TimeoutMs 2000 | Out-Null
        $script:tiktokActive = $false
        $script:tiktokConnected = $false
        $script:connectStartedAt = $null
        $script:lastHealthPoll = (Get-Date).AddSeconds(-10)
        Set-TikTokBadge -Text "Disconnected" -BgHex "#F3EFF9" -DotHex "#9A8AC4" -TextHex "#7A7089"
        Update-ConnectButtonState
        Set-Status "Disconnected from TikTok Live."
    } catch {
        Set-Status "Could not stop TikTok listener."
    }
}

$ConnectToggleBtn.Add_Click({
    $typed = Normalize-TikTokUsername $UsernameBox.Text
    $isSwitch = $script:tiktokActive -and $typed -and $script:tiktokActiveUser -and ($typed.ToLower() -ne $script:tiktokActiveUser.ToLower())
    if ($script:tiktokActive -and -not $isSwitch) {
        Invoke-StopAction
    } else {
        Invoke-ConnectAction
    }
})

$UsernameBox.Add_KeyDown({
    if ($_.Key -eq "Return") {
        Invoke-ConnectAction
    }
})

$RetryTunnelBtn.Add_Click({
    if ($script:phase -eq "running" -or $script:phase -eq "error") {
        $script:tunnelFailed = $false
        $script:phase = "starting_tunnel"
        $script:phaseStartedAt = Get-Date
        $BootLoaderPanel.Visibility = "Visible"
        $BootLoaderPanel.Opacity = 1.0
        $BootProgressFill.Background = Set-Brush "#8764B8"
        Set-BootProgress -Percent 60 -Stage "Reconnecting HTTPS tunnel..." -Eta "About 6–12s remaining"
        Set-Status "Reconnecting HTTPS tunnel..."
        try {
            Start-CloudflaredTunnel -Protocol "quic"
        } catch {
            Try-NextTunnelTier -FailStage "Tunnel failed to start"
        }
    }
})

# Clickable Highlighted Transparent Link (only active once verified!)
$LinkHighlight.Add_MouseEnter({
    if ($script:tunnelRegistered -and -not [string]::IsNullOrWhiteSpace($script:tunnelUrl)) {
        $LinkHighlight.Background = Set-Brush "#E9E0F7"
        $TunnelLinkText.TextDecorations = [System.Windows.TextDecorations]::Underline
    }
})
$LinkHighlight.Add_MouseLeave({
    $LinkHighlight.Background = Set-Brush "#F3EEFB"
    $TunnelLinkText.TextDecorations = $null
})
$LinkHighlight.Add_MouseLeftButtonUp({
    if ($script:tunnelRegistered -and -not [string]::IsNullOrWhiteSpace($script:tunnelUrl)) {
        try {
            [System.Windows.Clipboard]::SetText($script:tunnelUrl)
            $CopiedInlineText.Visibility = "Visible"
            Animate-Fade -Element $CopiedInlineText -From 0.0 -To 1.0 -Ms 160
            Set-Status "Copied verified HTTPS link to clipboard."
            $rt = New-Object System.Windows.Threading.DispatcherTimer
            $rt.Interval = [TimeSpan]::FromSeconds(2)
            $rt.Add_Tick({
                $this.Stop()
                $CopiedInlineText.Visibility = "Collapsed"
            })
            $rt.Start()
        } catch {}
    } else {
        Set-Status "Still verifying link DNS — ready in a few seconds..."
    }
})

# ==============================================================================
# INLINE 60 FPS HSV COLOR WHEEL CONTROLLER (ZERO POPUP, ZERO LAG!)
# ==============================================================================
$script:wheelState = @{
    ActiveKey = $null
    ActiveLabel = ""
    ActiveSwatch = $null
    ActiveBtn = $null
    H = 230.0
    S = 0.15
    V = 1.0
    Dragging = $false
    Updating = $false
    Size = 156
}

$script:allSwatchBtns = @($PickPillBgBtn, $PickPillTextBtn, $PickMsgColorBtn, $PickAlertBgBtn, $PickHighlightBtn, $PickDecoBtn)

function Update-InlineWheelUi {
    param([bool]$RedrawWheel = $false)
    $script:wheelState.Updating = $true
    try {
        $col = Convert-HsvToRgb -H $script:wheelState.H -S $script:wheelState.S -V $script:wheelState.V
        $hex = "#{0:X2}{1:X2}{2:X2}" -f $col.R, $col.G, $col.B
        $brush = New-Object System.Windows.Media.SolidColorBrush($col)

        $InlinePreviewSwatch.Background = $brush
        if (-not $InlineHexBox.IsKeyboardFocused) { $InlineHexBox.Text = $hex }
        if ($RedrawWheel) {
            $InlineWheelImg.Source = Render-ColorWheelBitmap -Size $script:wheelState.Size -Value $script:wheelState.V
        }

        $rad = $script:wheelState.Size / 2.0 - 1.5
        $cx = ($script:wheelState.Size - 1) / 2.0
        $cy = ($script:wheelState.Size - 1) / 2.0
        $angRad = $script:wheelState.H * ([Math]::PI / 180.0)
        $px = $cx + ([Math]::Cos($angRad) * $script:wheelState.S * $rad) - 7
        $py = $cy + ([Math]::Sin($angRad) * $script:wheelState.S * $rad) - 7
        [System.Windows.Controls.Canvas]::SetLeft($InlineWheelCursor, $px)
        [System.Windows.Controls.Canvas]::SetTop($InlineWheelCursor, $py)

        # Live update selected swatch & overlayFields immediately
        if ($script:wheelState.ActiveKey) {
            $k = $script:wheelState.ActiveKey
            $script:overlayFields[$k] = $hex
            if ($script:wheelState.ActiveSwatch) { $script:wheelState.ActiveSwatch.Background = $brush }
            if ($k -eq "pillTextColor") {
                $script:overlayFields["alertTextColor"]        = $hex
                $script:overlayFields["viewerUsernameColor"]   = $hex
                $script:overlayFields["modUsernameColor"]      = $hex
                $script:overlayFields["subUsernameColor"]      = $hex
                $script:overlayFields["vipUsernameColor"]      = $hex
                $script:overlayFields["streamerUsernameColor"] = $hex
            }
        }
    } finally {
        $script:wheelState.Updating = $false
    }
}

function Pick-InlineWheelPoint {
    param([System.Windows.Point]$Pt)
    $cx = ($script:wheelState.Size - 1) / 2.0
    $cy = ($script:wheelState.Size - 1) / 2.0
    $rad = $script:wheelState.Size / 2.0 - 1.5
    $dx = $Pt.X - $cx
    $dy = $Pt.Y - $cy
    $dist = [Math]::Sqrt($dx * $dx + $dy * $dy)
    $script:wheelState.S = [Math]::Min(1.0, $dist / $rad)
    $ang = [Math]::Atan2($dy, $dx) * (180.0 / [Math]::PI)
    if ($ang -lt 0) { $ang += 360.0 }
    $script:wheelState.H = $ang
    Update-InlineWheelUi -RedrawWheel $false
}

function Open-SwatchPicker {
    param([string]$FieldKey, [string]$Label, $SwatchEl, $BtnEl)
    # Toggle off if clicking the already-active swatch
    if ($InlineWheelDrawer.Visibility -eq "Visible" -and $script:wheelState.ActiveKey -eq $FieldKey) {
        $InlineWheelDrawer.Visibility = "Collapsed"
        $script:wheelState.ActiveKey = $null
        foreach ($b in $script:allSwatchBtns) { $b.BorderBrush = Set-Brush "#E2D9EE" }
        return
    }

    foreach ($b in $script:allSwatchBtns) { $b.BorderBrush = Set-Brush "#E2D9EE" }
    $BtnEl.BorderBrush = Set-Brush "#8764B8"

    $script:wheelState.ActiveKey = $FieldKey
    $script:wheelState.ActiveLabel = $Label
    $script:wheelState.ActiveSwatch = $SwatchEl
    $script:wheelState.ActiveBtn = $BtnEl
    $InlineWheelTitle.Text = "Editing: $Label"

    $currentHex = [string]$script:overlayFields[$FieldKey]
    $initColor = [System.Windows.Media.Colors]::Lavender
    try { $initColor = [System.Windows.Media.ColorConverter]::ConvertFromString($currentHex) } catch {}
    $hsv = Convert-RgbToHsv -Color $initColor
    $script:wheelState.H = [double]$hsv.H
    $script:wheelState.S = [double]$hsv.S
    $script:wheelState.V = [Math]::Max(0.08, [double]$hsv.V)

    $script:wheelState.Updating = $true
    $InlineValSlider.Value = $script:wheelState.V
    $script:wheelState.Updating = $false

    $InlineWheelDrawer.Visibility = "Visible"
    Animate-Fade -Element $InlineWheelDrawer -From 0.0 -To 1.0 -Ms 160
    Update-InlineWheelUi -RedrawWheel $true
    Set-Status "Picking $Label — drag wheel or Brightness, then Save & Apply."
}

$CloseWheelBtn.Add_Click({
    $InlineWheelDrawer.Visibility = "Collapsed"
    $script:wheelState.ActiveKey = $null
    foreach ($b in $script:allSwatchBtns) { $b.BorderBrush = Set-Brush "#E2D9EE" }
})

$InlineWheelCanvas.Add_MouseLeftButtonDown({
    $script:wheelState.Dragging = $true
    [void]$InlineWheelCanvas.CaptureMouse()
    Pick-InlineWheelPoint ($_.GetPosition($InlineWheelCanvas))
})
$InlineWheelCanvas.Add_MouseMove({
    if ($script:wheelState.Dragging) {
        Pick-InlineWheelPoint ($_.GetPosition($InlineWheelCanvas))
    }
})
$InlineWheelCanvas.Add_MouseLeftButtonUp({
    $script:wheelState.Dragging = $false
    $InlineWheelCanvas.ReleaseMouseCapture()
})

$InlineValSlider.Add_ValueChanged({
    if ($script:wheelState.Updating) { return }
    $script:wheelState.V = [double]$InlineValSlider.Value
    Update-InlineWheelUi -RedrawWheel $true
})

$InlineHexBox.Add_TextChanged({
    if ($script:wheelState.Updating) { return }
    $txt = $InlineHexBox.Text.Trim()
    if ($txt -match "^[0-9A-Fa-f]{6}$") { $txt = "#$txt" }
    if ($txt -match "^#[0-9A-Fa-f]{6}$") {
        try {
            $parsed = [System.Windows.Media.ColorConverter]::ConvertFromString($txt)
            $nhsv = Convert-RgbToHsv -Color $parsed
            $script:wheelState.H = [double]$nhsv.H
            $script:wheelState.S = [double]$nhsv.S
            $script:wheelState.V = [Math]::Max(0.08, [double]$nhsv.V)
            $script:wheelState.Updating = $true
            $InlineValSlider.Value = $script:wheelState.V
            $script:wheelState.Updating = $false
            Update-InlineWheelUi -RedrawWheel $true
        } catch {}
    }
})

$PickPillBgBtn.Add_Click({    Open-SwatchPicker "pillBackgroundColor"   "Name Pill"   $SwatchPillBg    $PickPillBgBtn })
$PickPillTextBtn.Add_Click({  Open-SwatchPicker "pillTextColor"         "Name Text"   $SwatchPillText  $PickPillTextBtn })
$PickMsgColorBtn.Add_Click({  Open-SwatchPicker "msgTextColor"          "Message"     $SwatchMsgColor  $PickMsgColorBtn })
$PickAlertBgBtn.Add_Click({   Open-SwatchPicker "alertBackgroundColor"  "Alert Pill"  $SwatchAlertBg   $PickAlertBgBtn })
$PickHighlightBtn.Add_Click({ Open-SwatchPicker "eventHighlightedColor" "Gift Accent" $SwatchHighlight $PickHighlightBtn })
$PickDecoBtn.Add_Click({      Open-SwatchPicker "decoColor"             "Deco Line"   $SwatchDeco      $PickDecoBtn })

# Stepper Up/Down (+1 / -1) helpers for Font Size & Max Messages
function Step-IntBox {
    param($Box, [int]$Delta, [int]$Min, [int]$Max, [int]$DefaultVal)
    $val = $DefaultVal
    try { $val = [int]$Box.Text } catch {}
    $val = [Math]::Max($Min, [Math]::Min($Max, $val + $Delta))
    $Box.Text = [string]$val
}

$FontSizeUpBtn.Add_Click({   Step-IntBox $FontSizeBox  1 10 48 15 })
$FontSizeDownBtn.Add_Click({ Step-IntBox $FontSizeBox -1 10 48 15 })
$MaxMsgsUpBtn.Add_Click({    Step-IntBox $MaxMsgsBox   1  1 25  7 })
$MaxMsgsDownBtn.Add_Click({  Step-IntBox $MaxMsgsBox  -1  1 25  7 })
$IdleFadeUpBtn.Add_Click({   Step-IntBox $IdleFadeBox  1  1 600 15 })
$IdleFadeDownBtn.Add_Click({ Step-IntBox $IdleFadeBox -1  1 600 15 })
$IdleFadeEnabledCheck.Add_Checked({
    $v = 15; try { $v = [int]$IdleFadeBox.Text } catch {}
    if ($v -le 0) { $IdleFadeBox.Text = "15" }
    Update-IdleFadeInputState
})
$IdleFadeEnabledCheck.Add_Unchecked({
    Update-IdleFadeInputState
})

$FontSizeBox.Add_KeyDown({
    if ($_.Key -eq "Up")       { Step-IntBox $FontSizeBox  1 10 48 15; $_.Handled = $true }
    elseif ($_.Key -eq "Down") { Step-IntBox $FontSizeBox -1 10 48 15; $_.Handled = $true }
})
$MaxMsgsBox.Add_KeyDown({
    if ($_.Key -eq "Up")       { Step-IntBox $MaxMsgsBox   1  1 25  7; $_.Handled = $true }
    elseif ($_.Key -eq "Down") { Step-IntBox $MaxMsgsBox  -1  1 25  7; $_.Handled = $true }
})
$IdleFadeBox.Add_KeyDown({
    if ($_.Key -eq "Up")       { Step-IntBox $IdleFadeBox  1  1 600 15; $_.Handled = $true }
    elseif ($_.Key -eq "Down") { Step-IntBox $IdleFadeBox -1  1 600 15; $_.Handled = $true }
})

$ApplyCustomBtn.Add_Click({
    $fontSz = 15;  try { $fontSz = [Math]::Max(10,  [Math]::Min(48,   [int]$FontSizeBox.Text)) } catch {}
    $maxM   = 7;   try { $maxM   = [Math]::Max(1,   [Math]::Min(25,   [int]$MaxMsgsBox.Text)) } catch {}
    $hideS  = 0;   try { $hideS  = [Math]::Max(0,   [Math]::Min(600,  [int]$HideAfterBox.Text)) } catch {}
    $idleOn = [bool]$IdleFadeEnabledCheck.IsChecked
    $idleS  = 15;  try { $idleS  = [Math]::Max(1,   [Math]::Min(600,  [int]$IdleFadeBox.Text)) } catch {}
    $animSp = 600; try { $animSp = [Math]::Max(120, [Math]::Min(1800, [int]$AnimSpeedBox.Text)) } catch {}

    $FontSizeBox.Text  = [string]$fontSz
    $MaxMsgsBox.Text   = [string]$maxM
    $HideAfterBox.Text = [string]$hideS
    $IdleFadeBox.Text  = [string]$idleS
    $AnimSpeedBox.Text = [string]$animSp

    $updates = @{
        pillBackgroundColor   = [string]$script:overlayFields["pillBackgroundColor"]
        pillTextColor         = [string]$script:overlayFields["pillTextColor"]
        viewerUsernameColor   = [string]$script:overlayFields["pillTextColor"]
        modUsernameColor      = [string]$script:overlayFields["pillTextColor"]
        subUsernameColor      = [string]$script:overlayFields["pillTextColor"]
        vipUsernameColor      = [string]$script:overlayFields["pillTextColor"]
        streamerUsernameColor = [string]$script:overlayFields["pillTextColor"]
        msgTextColor          = [string]$script:overlayFields["msgTextColor"]
        alertBackgroundColor  = [string]$script:overlayFields["alertBackgroundColor"]
        alertTextColor        = [string]$script:overlayFields["alertTextColor"]
        eventHighlightedColor = [string]$script:overlayFields["eventHighlightedColor"]
        decoColor             = [string]$script:overlayFields["decoColor"]
        fontFamily            = Get-ComboTag $FontCombo      "Quicksand"
        inAnimation           = Get-ComboTag $InAnimCombo    "animate__fadeInUp"
        outAnimation          = Get-ComboTag $OutAnimCombo   "animate__fadeOutUp"
        alignMessages         = Get-ComboTag $ChatOrderCombo "flex"
        animationSpeed        = $animSp
        messageFontSize       = $fontSz
        messagesLimit         = $maxM
        hideAfter             = $hideS
        idleFadeEnabled       = $idleOn
        idleFadeAfter         = $idleS
        showFollows           = [bool]$ShowFollowsCheck.IsChecked
        showTips              = [bool]$ShowGiftsCheck.IsChecked
        hideCommands          = if ($HideCommandsCheck.IsChecked) { "yes" } else { "no" }
    }
    $script:lastLocalApplyAt = Get-Date
    foreach ($k in $updates.Keys) { $script:overlayFields[$k] = $updates[$k] }
    Apply-OverlayLayoutSettings
    try {
        $jsonBody = $updates | ConvertTo-Json -Depth 4
        Invoke-Utf8Json -Uri "http://127.0.0.1:$($script:port)/fields" -Method "POST" -Body $jsonBody -TimeoutMs 2500 | Out-Null
        Set-Status "Saved & applied customizations live!"
    } catch {
        if (Save-LocalFields -Updates $updates) {
            Set-Status "Saved customizations locally (will sync when server is ready)."
        } else {
            Set-Status "Could not save customizations."
        }
    }
})

$ResetCustomBtn.Add_Click({
    $script:overlayFields["pillBackgroundColor"]   = "#E0E5FF"
    $script:overlayFields["pillTextColor"]         = "#7b7f99"
    $script:overlayFields["viewerUsernameColor"]   = "#848796"
    $script:overlayFields["modUsernameColor"]      = "#848796"
    $script:overlayFields["subUsernameColor"]      = "#848796"
    $script:overlayFields["vipUsernameColor"]      = "#848796"
    $script:overlayFields["streamerUsernameColor"] = "#848796"
    $script:overlayFields["msgTextColor"]          = "#ffffff"
    $script:overlayFields["alertBackgroundColor"]  = "#cad1f0"
    $script:overlayFields["alertTextColor"]        = "#7b7f99"
    $script:overlayFields["eventHighlightedColor"] = "#edbadc"
    $script:overlayFields["decoColor"]             = "#fefeff"
    $script:overlayFields["fontFamily"]            = "Quicksand"
    $script:overlayFields["inAnimation"]           = "animate__fadeInUp"
    $script:overlayFields["outAnimation"]          = "animate__fadeOutUp"
    $script:overlayFields["alignMessages"]         = "flex"
    $script:overlayFields["animationSpeed"]        = 600
    $script:overlayFields["messageFontSize"]       = 15
    $script:overlayFields["messagesLimit"]         = 7
    $script:overlayFields["hideAfter"]             = 0
    $script:overlayFields["idleFadeEnabled"]       = $true
    $script:overlayFields["idleFadeAfter"]         = 15
    $script:overlayFields["showFollows"]           = $true
    $script:overlayFields["showTips"]              = $true
    $script:overlayFields["hideCommands"]          = "yes"
    Sync-CustomizationInputs
    $ApplyCustomBtn.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
})

# Preview Actions (Chat, Follow, TikTok Gift)
$TestChatBtn.Add_Click({
    try {
        $res = Invoke-Utf8Json -Uri "http://127.0.0.1:$($script:port)/test" -TimeoutMs 2000
        Set-Status "Sent test chat from $($res.payload.nickname)."
    } catch { Set-Status "Could not send test chat." }
})

$TestFollowBtn.Add_Click({
    try {
        $res = Invoke-Utf8Json -Uri "http://127.0.0.1:$($script:port)/test?event_type=follow" -TimeoutMs 2000
        Set-Status "Sent test follow for $($res.payload.nickname)."
    } catch { Set-Status "Could not send test follow." }
})

$TestGiftBtn.Add_Click({
    try {
        $res = Invoke-Utf8Json -Uri "http://127.0.0.1:$($script:port)/test?event_type=gift" -TimeoutMs 2000
        Set-Status "Sent test gift: $($res.payload.amount)x $($res.payload.giftName) from $($res.payload.nickname)."
    } catch { Set-Status "Could not send test gift." }
})

$OpenPreviewBtn.Add_Click({
    Start-Process "http://localhost:$($script:port)"
    Set-Status "Opened local browser preview."
})

$CopyLocalBtn.Add_Click({
    try {
        [System.Windows.Clipboard]::SetText("http://localhost:$($script:port)")
        Set-Status "Copied http://localhost:$($script:port)"
    } catch {}
})

# Desktop Overlay Actions
$ShowHideOverlayBtn.Add_Click({ Set-OverlayVisible -Visible (-not $script:overlayVisible) })
$ResetOverlayPosBtn.Add_Click({ Ensure-OverlayWindow; Reset-OverlayPosition; Set-Status "Reset desktop overlay position." })
$LockOverlayCheck.Add_Checked({ $script:overlayLocked = $true; Apply-OverlayLockState; Set-Status "Desktop overlay locked (click-through)." })
$LockOverlayCheck.Add_Unchecked({ $script:overlayLocked = $false; Apply-OverlayLockState; Set-Status "Desktop overlay unlocked (drag to move)." })
$LogsBtn.Add_Click({ Start-Process "explorer.exe" -ArgumentList "`"$LogDir`"" })

# ==============================================================================
# MAIN STATE MACHINE & LIVE SYNC TIMERS
# ==============================================================================
$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(650)
$script:lastHealthPoll = (Get-Date).AddSeconds(-10)

$timer.Add_Tick({
    if ($script:showEvent -and $script:showEvent.WaitOne(0)) {
        $window.Show()
        $window.WindowState = "Normal"
        $window.Topmost = $true
        $window.Activate()
        $window.Topmost = $false
        Animate-Fade -Element $window -From 0.0 -To 1.0 -Ms 170
    }

    # Check if background GitHub update check finished
    if ($script:updateCheckAsync -and $script:updateCheckAsync.IsCompleted) {
        try {
            $uRes = $script:updateCheckJob.EndInvoke($script:updateCheckAsync)
            if ($uRes -and $uRes[0].HasUpdate) {
                $script:availableUpdate = $uRes[0]
                $UpdateTitleText.Text = "Update v$($uRes[0].Version) available"
                $UpdateNotesText.Text = $uRes[0].Notes
                $UpdateBanner.Visibility = "Visible"
                Animate-Fade -Element $UpdateBanner -From 0.0 -To 1.0 -Ms 240
            }
        } catch {}
        try { $script:updateCheckJob.Dispose() } catch {}
        try { $script:updateCheckRunspace.Close(); $script:updateCheckRunspace.Dispose() } catch {}
        $script:updateCheckJob = $null
        $script:updateCheckRunspace = $null
        $script:updateCheckAsync = $null
    }

    switch ($script:phase) {
        "setup" {
            $el = [int]((Get-Date) - $script:phaseStartedAt).TotalSeconds
            if ($el -ge 2 -and $script:bootPercent -lt 26) {
                $p = [Math]::Min(26, 12 + ($el * 2))
                Set-BootProgress -Percent $p -Stage "Checking Python & Cloudflare..." -Eta "First-time install can take ~1 min"
            }
            if ($script:setupAsync -and $script:setupAsync.IsCompleted) {
                try {
                    $result = $script:setupJob.EndInvoke($script:setupAsync)
                    if ($script:setupJob.Streams.Error.Count -gt 0 -and -not $result) {
                        throw $script:setupJob.Streams.Error[0].ToString()
                    }
                    $script:cloudflaredExe = $result[0].CloudflaredExe
                    $script:setupJob.Dispose(); $script:setupJob = $null
                    $script:setupRunspace.Close(); $script:setupRunspace.Dispose(); $script:setupRunspace = $null

                    $script:phase = "starting_server"
                    $script:phaseStartedAt = Get-Date
                    Set-BootProgress -Percent 35 -Stage "Starting local overlay server..." -Eta "About 10–15s remaining"
                    Set-Status "Starting local overlay server..."
                    Stop-StaleWorkspaceProcesses
                    Start-LocalServer
                } catch {
                    $script:phase = "error"
                    Set-BootProgress -Percent 100 -Stage "Setup failed" -Eta "Click Logs to inspect"
                    $BootProgressFill.Background = Set-Brush "#D9756C"
                    Set-TikTokBadge -Text "Setup error" -BgHex "#FDECE9" -DotHex "#C96A60" -TextHex "#8E3D35"
                    Set-Status "$_"
                }
            }
        }

        "starting_server" {
            if ($script:serverProc -and $script:serverProc.HasExited) {
                $script:phase = "error"
                Set-BootProgress -Percent 100 -Stage "Local server stopped" -Eta "Click Logs for details"
                $BootProgressFill.Background = Set-Brush "#D9756C"
                Set-TikTokBadge -Text "Error" -BgHex "#FDECE9" -DotHex "#C96A60" -TextHex "#8E3D35"
                Set-Status "Local server exited unexpectedly. Check Logs."
                return
            }
            $el = [int]((Get-Date) - $script:phaseStartedAt).TotalSeconds
            if ($script:bootPercent -lt 52) {
                Set-BootProgress -Percent ([Math]::Min(52, 35 + $el * 3)) -Stage "Starting local overlay server..." -Eta "About $([Math]::Max(8, 14 - $el))s remaining"
            }
            try {
                $health = Invoke-Utf8Json -Uri "http://127.0.0.1:$($script:port)/health" -TimeoutMs 1000
                if ($health.status -eq "ok") {
                    $TestChatBtn.IsEnabled = $true
                    $TestFollowBtn.IsEnabled = $true
                    $TestGiftBtn.IsEnabled = $true
                    $OpenPreviewBtn.IsEnabled = $true
                    $CopyLocalBtn.IsEnabled = $true
                    $ShowHideOverlayBtn.IsEnabled = $true
                    $script:overlayEventSeq = [int]$health.event_seq

                    $script:phase = "starting_tunnel"
                    $script:phaseStartedAt = Get-Date
                    Set-BootProgress -Percent 58 -Stage "Creating secure HTTPS tunnel..." -Eta "About 8–12s remaining"
                    Set-Status "Creating secure HTTPS link..."
                    Start-CloudflaredTunnel
                }
            } catch {
                if (((Get-Date) - $script:phaseStartedAt).TotalSeconds -gt 20) {
                    $script:phase = "error"
                    Set-BootProgress -Percent 100 -Stage "Server timed out" -Eta "Click Logs for details"
                    $BootProgressFill.Background = Set-Brush "#D9756C"
                    Set-Status "Timed out waiting for local server."
                }
            }
        }

        "starting_tunnel" {
            if ($script:cfProc -and $script:cfProc.HasExited) {
                Try-NextTunnelTier -FailStage "Tunnel exited"
                return
            }
            $combined = ""
            if (Test-Path $script:cfErr) { $combined += (Get-Content $script:cfErr -Raw -ErrorAction SilentlyContinue) }
            if (Test-Path $script:cfOut) { $combined += (Get-Content $script:cfOut -Raw -ErrorAction SilentlyContinue) }

            if ($script:tunnelProvider -eq "localhostrun") {
                if (-not $script:tunnelUrl -and $combined -match "(https://[a-zA-Z0-9.-]+\.lhr\.life)") {
                    $script:tunnelUrl = $Matches[1]
                    $script:tunnelUrlFoundAt = Get-Date
                    $TunnelLinkText.Text = "Verifying backup HTTPS link..."
                    $TunnelLinkText.Foreground = Set-Brush "#948AA3"
                    Set-TunnelBadge -Text "Verifying..." -BgHex "#FFF4E4" -TextHex "#8A5E25"
                    Set-BootProgress -Percent 85 -Stage "Verifying HTTPS link..." -Eta "Almost ready (~2s)"
                    Start-TunnelVerification -Url $script:tunnelUrl
                }
            } else {
                if (-not $script:tunnelUrl -and $combined -match "(https://[a-zA-Z0-9-]+\.trycloudflare\.com)") {
                    $script:tunnelUrl = $Matches[1]
                    $script:tunnelUrlFoundAt = Get-Date
                    $TunnelLinkText.Text = "Verifying link (DNS warming up)..."
                    $TunnelLinkText.Foreground = Set-Brush "#948AA3"
                    Set-TunnelBadge -Text "Verifying..." -BgHex "#FFF4E4" -TextHex "#8A5E25"
                    Set-BootProgress -Percent 72 -Stage "Verifying HTTPS link DNS..." -Eta "About 5–10s remaining"
                    Set-Status "Verifying HTTPS link so TikTok Live Studio accepts it..."
                }

                if ($script:tunnelUrl -and -not $script:tunnelVerifyAsync -and ($combined -match "Registered tunnel connection")) {
                    Start-TunnelVerification -Url $script:tunnelUrl
                }
            }

            if ($script:tunnelUrl -and $script:tunnelUrlFoundAt) {
                $vEl = [int]((Get-Date) - $script:tunnelUrlFoundAt).TotalSeconds
                $estPct = [Math]::Min(95, 72 + [int]($vEl * 1.5))
                $rem = [Math]::Max(2, 14 - $vEl)
                if ($estPct -gt $script:bootPercent) {
                    Set-BootProgress -Percent $estPct -Stage "Verifying HTTPS link DNS..." -Eta "About ~${rem}s remaining"
                }
            }

            if ($script:tunnelVerifyAsync -and $script:tunnelVerifyAsync.IsCompleted) {
                $vRes = $null
                try { $vRes = $script:tunnelVerifyJob.EndInvoke($script:tunnelVerifyAsync) } catch {}
                Stop-TunnelVerifier
                if ($vRes -and $vRes[0].Ok) {
                    $script:tunnelRegistered = $true
                    $script:tunnelFailed = $false
                    $RetryTunnelBtn.Visibility = "Collapsed"
                    $TunnelLinkText.Text = $script:tunnelUrl
                    $TunnelLinkText.Foreground = Set-Brush "#6B4EA0"
                    Set-TunnelBadge -Text "Running" -BgHex "#E4F8EF" -TextHex "#25644B"
                    Set-BootProgress -Percent 100 -Stage "All set! Ready to stream" -Eta "Verified link copied to clipboard"
                    $BootProgressFill.Background = Set-Brush "#42A97D"
                    Hide-BootLoaderSoon
                    try { [System.Windows.Clipboard]::SetText($script:tunnelUrl) } catch {}
                    Set-Status "Verified HTTPS link ready & copied — paste into TikTok Live Studio."
                    $script:phase = "running"
                } else {
                    Try-NextTunnelTier -FailStage "Tunnel verification failed"
                }
            } elseif (-not $script:tunnelUrl -and (((Get-Date) - $script:phaseStartedAt).TotalSeconds -gt 20)) {
                Try-NextTunnelTier -FailStage "Tunnel timed out"
            } elseif ($script:tunnelUrl -and -not $script:tunnelVerifyAsync -and (((Get-Date) - $script:tunnelUrlFoundAt).TotalSeconds -gt 18)) {
                # URL printed but tunnel never registered (e.g., QUIC blocked by router/firewall)
                Try-NextTunnelTier -FailStage "Tunnel registration timed out"
            }
        }

        "running" {
            if ($script:serverProc -and $script:serverProc.HasExited) {
                Set-TikTokBadge -Text "Server stopped" -BgHex "#FDECE9" -DotHex "#C96A60" -TextHex "#8E3D35"
                Set-Status "Local server stopped. Check Logs."
                return
            }
            if (-not $script:tunnelFailed -and $script:cfProc -and $script:cfProc.HasExited) {
                Set-TunnelBadge -Text "Reconnecting" -BgHex "#FFF4E4" -TextHex "#8A5E25"
                Set-Status "HTTPS tunnel closed. Reopening..."
                $script:phase = "starting_tunnel"
                $script:phaseStartedAt = Get-Date
                Start-CloudflaredTunnel -Protocol "quic"
                return
            }
        }
    }

    # Poll /health whenever local server is up (fast 0.65s while connecting, 2.0s once settled)
    if ($script:phase -eq "running" -or $script:phase -eq "starting_tunnel") {
        $pollGap = if ($script:tiktokActive -and -not $script:tiktokConnected) { 0.65 } else { 2.0 }
        if (((Get-Date) - $script:lastHealthPoll).TotalSeconds -ge $pollGap) {
            $script:lastHealthPoll = Get-Date
            try {
                $h = Invoke-Utf8Json -Uri "http://127.0.0.1:$($script:port)/health" -TimeoutMs 1500
                $count = [int]$h.connected_overlays + $(if ($script:overlayVisible) { 1 } else { 0 })
                $OverlayCountText.Text = if ($count -eq 1) { "1 overlay connected" } else { "$count overlays connected" }

                $script:tiktokActive = [bool]$h.tiktok_active
                $script:tiktokConnected = [bool]$h.tiktok_connected
                $script:tiktokActiveUser = [string]$h.username
                $tkPhase = [string]$h.tiktok_phase
                $tkDetail = [string]$h.tiktok_detail

                if (-not $script:tiktokActive) {
                    $script:connectStartedAt = $null
                    Set-TikTokBadge -Text "Disconnected" -BgHex "#F3EFF9" -DotHex "#9A8AC4" -TextHex "#7A7089"
                } elseif ($script:tiktokConnected -or $tkPhase -eq "connected") {
                    $script:connectStartedAt = $null
                    Set-TikTokBadge -Text "Connected" -BgHex "#E4F8EF" -DotHex "#37A176" -TextHex "#25644B"
                } elseif ($tkPhase -eq "offline") {
                    Set-TikTokBadge -Text "Offline (retrying)" -BgHex "#FFF4E4" -DotHex "#DC963D" -TextHex "#8A5E25"
                    if ($tkDetail) { $StatusMessage.Text = $tkDetail }
                } elseif ($tkPhase -eq "retrying") {
                    Set-TikTokBadge -Text "Retrying..." -BgHex "#FFF4E4" -DotHex "#DC963D" -TextHex "#8A5E25"
                    if ($tkDetail) { $StatusMessage.Text = $tkDetail }
                } else {
                    $elapsedTxt = ""
                    if ($script:connectStartedAt) {
                        $secs = [int][Math]::Floor(((Get-Date) - $script:connectStartedAt).TotalSeconds)
                        if ($secs -ge 1) { $elapsedTxt = " ($($secs)s)" }
                    }
                    Set-TikTokBadge -Text "Connecting$elapsedTxt" -BgHex "#FFF4E4" -DotHex "#DC963D" -TextHex "#8A5E25"
                }
                Update-ConnectButtonState
            } catch {}
        }
    }
})

# Fast 300ms UTF-8 event poller to keep Desktop Overlay in real-time sync with TikTok Live Studio
$overlayPollTimer = New-Object System.Windows.Threading.DispatcherTimer
$overlayPollTimer.Interval = [TimeSpan]::FromMilliseconds(300)
$overlayPollTimer.Add_Tick({
    if ($script:overlayVisible -and ($script:phase -eq "running" -or $script:phase -eq "starting_tunnel")) {
        try {
            $res = Invoke-Utf8Json -Uri "http://127.0.0.1:$($script:port)/events?since=$($script:overlayEventSeq)" -TimeoutMs 1500
            if ($res -and $null -ne $res.seq) {
                $script:overlayEventSeq = [int]$res.seq
            }
            if ($res -and $res.events) {
                foreach ($ev in $res.events) {
                    try {
                        Add-OverlayChatItem -Ev $ev
                    } catch {
                        try {
                            Add-Content -Path $script:overlayErrLog -Value ("$(Get-Date -Format 's') Overlay render error: $_") -Encoding UTF8
                        } catch {}
                    }
                }
            }
        } catch {}
    }
})

$timer.Start()
$overlayPollTimer.Start()
[void]$window.ShowDialog()
$overlayPollTimer.Stop()
$timer.Stop()
Cleanup-Processes
