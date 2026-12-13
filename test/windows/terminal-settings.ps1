# Checks that the installed MSIX is offered as a default terminal
# application in Settings > System > Advanced > Terminal (Windows 11).
#
# Settings builds that list the way microsoft/terminal's
# src/propslib/DelegationConfig.cpp does: it opens the AppExtensionCatalogs
# `com.microsoft.windows.terminal.host` and
# `com.microsoft.windows.console.host`, reads each extension's `Clsid`
# property, and lists a terminal only if a console extension from the same
# package goes with it. This does the same and expects Ghostty's pair:
# Ghostty's handoff class with Windows Terminal's OpenConsole. It reads and
# changes nothing else.
#
# Needs Windows PowerShell (5.1), which can call WinRT:
#
#     powershell -File test\windows\terminal-settings.ps1

param([string]$PackageName = "GhosttyWindowsUnofficial")

$ErrorActionPreference = 'Stop'
$ghosttyClsid = '{7EC9F94F-09DD-4C7F-A79B-57532EBAFCDD}'
$openConsoleClsid = '{2EACA947-7F5F-4CFA-BA87-8F7FBEEFBE69}'

$package = Get-AppxPackage $PackageName
if (-not $package) { throw "the MSIX ($PackageName) isn't installed" }

Add-Type -AssemblyName System.Runtime.WindowsRuntime
$null = [Windows.ApplicationModel.AppExtensions.AppExtensionCatalog, Windows.ApplicationModel.AppExtensions, ContentType = WindowsRuntime]
$null = [Windows.Foundation.Collections.IPropertySet, Windows.Foundation.Collections, ContentType = WindowsRuntime]
$asTask = [System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
    $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
    $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
}
function Await($operation, [type]$resultType) {
    $task = $asTask.MakeGenericMethod($resultType).Invoke($null, @($operation))
    if (-not $task.Wait(30000)) { throw "a WinRT call timed out" }
    Write-Output -NoEnumerate $task.Result
}

# Each extension in a catalog: its package's family name and display name,
# and the CLSID in its properties (`Clsid`, whose text is the GUID).
function Get-Extensions([string]$name) {
    $catalog = [Windows.ApplicationModel.AppExtensions.AppExtensionCatalog]::Open($name)
    $extensions = Await $catalog.FindAllAsync() ([System.Collections.Generic.IReadOnlyList[Windows.ApplicationModel.AppExtensions.AppExtension]])
    foreach ($extension in $extensions) {
        $properties = Await $extension.GetExtensionPropertiesAsync() ([Windows.Foundation.Collections.IPropertySet])
        $clsid = $null
        $value = $null
        if ($properties -and $properties.TryGetValue('Clsid', [ref]$value) -and $value) {
            $text = $null
            if ($value.TryGetValue('#text', [ref]$text)) { $clsid = "$text".Trim() }
        }
        [pscustomobject]@{
            Family = $extension.Package.Id.FamilyName
            Name   = $extension.Package.DisplayName
            Clsid  = $clsid
        }
    }
}

$terminals = @(Get-Extensions 'com.microsoft.windows.terminal.host')
$consoles = @(Get-Extensions 'com.microsoft.windows.console.host')

# The choices Settings offers after its two built-in ones ("Let Windows
# decide" and Windows Console Host): each terminal with the first console
# from its package.
$choices = foreach ($terminal in $terminals) {
    $console = $consoles | Where-Object { $_.Family -eq $terminal.Family } | Select-Object -First 1
    if ($console) {
        [pscustomobject]@{
            Name     = $terminal.Name
            Family   = $terminal.Family
            Console  = $console.Clsid
            Terminal = $terminal.Clsid
        }
    }
}
$choices | Format-Table -AutoSize | Out-String | Write-Host

$ours = $choices | Where-Object { $_.Family -eq $package.PackageFamilyName }
if (-not $ours) { throw "Ghostty isn't among the default terminal choices" }
if ($ours.Terminal -ne $ghosttyClsid) { throw "Ghostty's terminal class is $($ours.Terminal), expected $ghosttyClsid" }
if ($ours.Console -ne $openConsoleClsid) { throw "Ghostty's console class is $($ours.Console), expected $openConsoleClsid" }
Write-Host "Settings lists '$($ours.Name)' as a default terminal application."
