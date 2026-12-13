# Lists a Ghostty that isn't installed from the MSIX (a zip install or a
# build in zig-out) in Settings > System > Advanced > Terminal, Windows 11's
# default terminal application setting, and lets Windows start it there.
#
# Settings only lists packaged apps, so this registers a small package with
# an external location: its manifest names the folder's bin\ghostty.exe as
# the COM server that takes console sessions (apprt/win32/Handoff.zig) and
# declares the two app extensions Settings looks for, like the MSIX's. The
# Ghostty files stay where they are. An unsigned package like this needs
# Developer Mode (Settings > System > Advanced).
#
# Usage, with the folder that has bin\ghostty.exe (default: the folder this
# script is in, as in the zip, or the checkout's zig-out):
#
#     powershell -ExecutionPolicy Bypass -File default-terminal.ps1 [-Path <folder>]
#     powershell -ExecutionPolicy Bypass -File default-terminal.ps1 -Unregister
#
# Then pick "Ghostty (unofficial Windows build)" in Settings > System >
# Advanced > Terminal. Windows Terminal must be installed: its OpenConsole
# is the console host that hands sessions to Ghostty.

param(
    [string]$Path,
    [switch]$Unregister
)

$ErrorActionPreference = "Stop"
$name = "GhosttyWindowsUnofficial.DefaultTerminal"
$displayName = "Ghostty (unofficial Windows build)"
$root = Join-Path $env:LOCALAPPDATA "ghostty-windows-unofficial\default-terminal"

$existing = Get-AppxPackage $name
if ($existing) {
    Remove-AppxPackage $existing.PackageFullName
    Write-Host "Removed the registration of $($existing.InstallLocation)."
}
if ($Unregister) {
    if (Test-Path $root) { Remove-Item -Recurse -Force $root }
    return
}

if (Get-AppxPackage GhosttyWindowsUnofficial) {
    throw "The Ghostty MSIX is installed and already offers itself as the default terminal; remove it first (both can't serve the same class)."
}
if (-not (Get-AppxPackage Microsoft.WindowsTerminal)) {
    throw "Windows Terminal isn't installed. Its OpenConsole is the console host that hands console sessions to Ghostty."
}

if (-not $Path) {
    $candidates = @($PSScriptRoot, (Join-Path $PSScriptRoot "..\..\zig-out"))
    $Path = $candidates | Where-Object { Test-Path (Join-Path $_ "bin\ghostty.exe") } | Select-Object -First 1
    if (-not $Path) { throw "No bin\ghostty.exe next to this script or in zig-out; pass -Path." }
}
$Path = (Resolve-Path $Path).Path
$exe = Join-Path $Path "bin\ghostty.exe"
if (-not (Test-Path $exe)) { throw "$exe doesn't exist." }

# The package's own files: its manifest, logos, and the app extensions'
# public folder, which they must name.
if (Test-Path $root) { Remove-Item -Recurse -Force $root }
New-Item -ItemType Directory -Force (Join-Path $root "Assets"), (Join-Path $root "Public") | Out-Null
Set-Content -LiteralPath (Join-Path $root "Public\README.txt") "Ghostty's terminal handoff (Windows' default terminal application)."
Add-Type -AssemblyName System.Drawing
$source = ([System.Drawing.Icon]::ExtractAssociatedIcon($exe)).ToBitmap()
foreach ($logo in @(@("Square44x44Logo.png", 44), @("StoreLogo.png", 50), @("Square150x150Logo.png", 150))) {
    $bitmap = New-Object System.Drawing.Bitmap $logo[1], $logo[1]
    $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
    $graphics.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $graphics.DrawImage($source, 0, 0, $logo[1], $logo[1])
    $graphics.Dispose()
    $bitmap.Save((Join-Path $root "Assets\$($logo[0])"), [System.Drawing.Imaging.ImageFormat]::Png)
    $bitmap.Dispose()
}

# The class and extensions are the MSIX's (dist/windows/package.ps1). The
# application is only there because extensions belong to one; it has no
# Start menu entry.
$arch = switch ($env:PROCESSOR_ARCHITECTURE) { "ARM64" { "arm64" } default { "x64" } }
@"
<?xml version="1.0" encoding="utf-8"?>
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"
         xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10"
         xmlns:uap3="http://schemas.microsoft.com/appx/manifest/uap/windows10/3"
         xmlns:uap10="http://schemas.microsoft.com/appx/manifest/uap/windows10/10"
         xmlns:com="http://schemas.microsoft.com/appx/manifest/com/windows10"
         xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities"
         IgnorableNamespaces="uap uap3 uap10 com rescap">
  <Identity Name="$name"
            Publisher="CN=Unofficial Build"
            Version="1.0.0.0"
            ProcessorArchitecture="$arch" />
  <Properties>
    <DisplayName>$displayName</DisplayName>
    <PublisherDisplayName>Unofficial build</PublisherDisplayName>
    <Logo>Assets\StoreLogo.png</Logo>
    <uap10:AllowExternalContent>true</uap10:AllowExternalContent>
  </Properties>
  <Dependencies>
    <TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.22000.0" MaxVersionTested="10.0.26100.0" />
  </Dependencies>
  <Resources>
    <Resource Language="en-us" />
  </Resources>
  <Capabilities>
    <rescap:Capability Name="runFullTrust" />
    <rescap:Capability Name="unvirtualizedResources" />
  </Capabilities>
  <Applications>
    <Application Id="App" Executable="bin\ghostty.exe"
                 uap10:TrustLevel="mediumIL" uap10:RuntimeBehavior="win32App">
      <uap:VisualElements DisplayName="$displayName"
                          Description="Ghostty as Windows' default terminal application."
                          BackgroundColor="transparent"
                          AppListEntry="none"
                          Square150x150Logo="Assets\Square150x150Logo.png"
                          Square44x44Logo="Assets\Square44x44Logo.png" />
      <Extensions>
        <com:Extension Category="windows.comServer">
          <com:ComServer>
            <com:ExeServer DisplayName="Ghostty terminal handoff" Executable="bin\ghostty.exe">
              <com:Class Id="7EC9F94F-09DD-4C7F-A79B-57532EBAFCDD" />
            </com:ExeServer>
          </com:ComServer>
        </com:Extension>
        <uap3:Extension Category="windows.appExtension">
          <uap3:AppExtension Name="com.microsoft.windows.terminal.host" Id="Terminal"
                             DisplayName="$displayName" PublicFolder="Public">
            <uap3:Properties>
              <Clsid>{7EC9F94F-09DD-4C7F-A79B-57532EBAFCDD}</Clsid>
            </uap3:Properties>
          </uap3:AppExtension>
        </uap3:Extension>
        <uap3:Extension Category="windows.appExtension">
          <uap3:AppExtension Name="com.microsoft.windows.console.host" Id="OpenConsole"
                             DisplayName="Windows Terminal's OpenConsole" PublicFolder="Public">
            <uap3:Properties>
              <Clsid>{2EACA947-7F5F-4CFA-BA87-8F7FBEEFBE69}</Clsid>
            </uap3:Properties>
          </uap3:AppExtension>
        </uap3:Extension>
      </Extensions>
    </Application>
  </Applications>
</Package>
"@ | Set-Content -Encoding utf8 (Join-Path $root "AppxManifest.xml")

Add-AppxPackage -Register (Join-Path $root "AppxManifest.xml") -ExternalLocation $Path
# Which folder is registered, for install.ps1 -Uninstall.
Set-Content -LiteralPath (Join-Path $root "location.txt") $Path
Write-Host "Registered $Path. Pick '$displayName' in Settings > System > Advanced > Terminal."
