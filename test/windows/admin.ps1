# Checks running shells as administrator. Ghostty's single instance is
# separate for elevated and unelevated processes: the instance's message
# window is titled with its class, plus "-elevated" when elevated. An
# unelevated Ghostty offers "New Window as Administrator" in its window
# menu (and the tab menus); an elevated one doesn't, and marks its window
# visually (an amber administrator shield badge in the tab bar, amber
# window border, UAC shield taskbar overlay, and "Administrator: " title).
#
# Run elevated (as on CI runners, where starting as administrator needs no
# consent), it also picks a shell from that submenu, which the elevated
# Ghostty starts with the "runas" verb: the new Ghostty hands its window to
# the running elevated instance, so a second window must open there.
# Unelevated, that would ask for consent, so it's skipped.
#
#     ./admin.ps1 -Exe zig-out/bin/ghostty.exe

param(
    [Parameter(Mandatory)] [string]$Exe,
    [int]$TimeoutSeconds = 30
)

$ErrorActionPreference = 'Stop'
$Exe = (Resolve-Path $Exe).Path
$class = "com.example.ghostty-admin-test"
$elevated = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)

Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes, System.Drawing
Add-Type -Namespace GhosttyAdmin -Name Win32 -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)] public struct RECT { public int l, t, r, b; }
[DllImport("user32.dll")] public static extern bool PostMessageW(System.IntPtr h, uint m, System.IntPtr w, System.IntPtr l);
[DllImport("user32.dll")] public static extern System.IntPtr SendMessageW(System.IntPtr h, uint m, System.IntPtr w, System.IntPtr l);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern System.IntPtr FindWindowExW(System.IntPtr parent, System.IntPtr after, string cls, string title);
[DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(System.IntPtr h, out uint pid);
[DllImport("user32.dll")] public static extern bool IsWindowVisible(System.IntPtr h);
[DllImport("user32.dll")] public static extern bool GetWindowRect(System.IntPtr h, out RECT r);
[DllImport("user32.dll")] public static extern bool PrintWindow(System.IntPtr h, System.IntPtr dc, uint flags);
[DllImport("user32.dll")] public static extern uint GetDpiForWindow(System.IntPtr h);
[DllImport("user32.dll")] public static extern System.IntPtr SetThreadDpiAwarenessContext(System.IntPtr context);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(System.IntPtr h, System.Text.StringBuilder s, int max);
[DllImport("user32.dll")] public static extern System.IntPtr GetSystemMenu(System.IntPtr h, bool revert);
[DllImport("user32.dll")] public static extern int GetMenuItemCount(System.IntPtr m);
[DllImport("user32.dll")] public static extern System.IntPtr GetSubMenu(System.IntPtr m, int pos);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetMenuStringW(System.IntPtr m, uint item, System.Text.StringBuilder s, int max, uint flags);
'@
$W = [GhosttyAdmin.Win32]
[void]$W::SetThreadDpiAwarenessContext([IntPtr]-4)   # per monitor v2, like Ghostty

function Windows([string]$windowClass, [int]$processId, [switch]$Visible) {
    $h = [IntPtr]::Zero
    while (($h = $W::FindWindowExW([IntPtr]::Zero, $h, $windowClass, [NullString]::Value)) -ne [IntPtr]::Zero) {
        $id = 0; [void]$W::GetWindowThreadProcessId($h, [ref]$id)
        if ($id -eq $processId -and (-not $Visible -or $W::IsWindowVisible($h))) { $h }
    }
}

# The labels of a menu's items, without access keys or shortcuts, each
# submenu's items after it, indented two more spaces.
function MenuLabels([IntPtr]$menu, [string]$indent = '') {
    for ($i = 0; $i -lt $W::GetMenuItemCount($menu); $i++) {
        $text = New-Object System.Text.StringBuilder 256
        [void]$W::GetMenuStringW($menu, $i, $text, 256, 0x400)   # MF_BYPOSITION
        "$indent$($text.ToString().Replace('&', '').Split("`t")[0])"
        $sub = $W::GetSubMenu($menu, $i)
        if ($sub -ne [IntPtr]::Zero) { MenuLabels $sub "$indent  " }
    }
}

$p = Start-Process $Exe -PassThru -ArgumentList '--config-default-files=false', '--window-save-state=never', "--class=$class", '-e', 'cmd.exe'
try {
    $window = $null
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    while (-not $window -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 200
        $window = Windows 'GhosttyWindow' $p.Id -Visible | Select-Object -First 1
    }
    if (-not $window) { throw "no Ghostty window" }
    Start-Sleep 2

    # The instance's identity.
    $want = if ($elevated) { "$class-elevated" } else { $class }
    $message = $W::FindWindowExW([IntPtr]::Zero, [IntPtr]::Zero, 'GhosttyMessage', $want)
    $owner = 0; [void]$W::GetWindowThreadProcessId($message, [ref]$owner)
    if ($message -eq [IntPtr]::Zero -or $owner -ne $p.Id) { throw "no message window titled '$want' (elevated: $elevated)" }
    "instance: $want"

    # Visual cues: elevated windows reserve room for the administrator shield
    # badge before the first tab, paint it in amber, and prefix their title.
    $bar = $W::FindWindowExW($window, [IntPtr]::Zero, 'GhosttyTabBar', [NullString]::Value)
    if ($bar -eq [IntPtr]::Zero -or -not $W::IsWindowVisible($bar)) { throw "no visible tab bar" }
    $br = New-Object GhosttyAdmin.Win32+RECT; [void]$W::GetWindowRect($bar, [ref]$br)
    $dpi = $W::GetDpiForWindow($window)
    $AE = [System.Windows.Automation.AutomationElement]
    $tab = $AE::FromHandle($bar).FindFirst(
        [System.Windows.Automation.TreeScope]::Children,
        (New-Object System.Windows.Automation.PropertyCondition($AE::ControlTypeProperty, [System.Windows.Automation.ControlType]::TabItem)))
    if (-not $tab) { throw "no tab item in the tab bar" }
    $inset = ($tab.Current.BoundingRectangle.Left - $br.l) * 96.0 / $dpi
    if ($elevated) {
        if ($inset -lt 30) { throw "elevated window's first tab starts at $([math]::Round($inset, 1)) pt, leaving no room for the administrator badge" }
        # Check the painted badge is warm amber against the neutral bar.
        $wr = New-Object GhosttyAdmin.Win32+RECT; [void]$W::GetWindowRect($window, [ref]$wr)
        $bitmap = New-Object System.Drawing.Bitmap ($wr.r - $wr.l), ($wr.b - $wr.t)
        $g = [System.Drawing.Graphics]::FromImage($bitmap)
        $dc = $g.GetHdc(); [void]$W::PrintWindow($window, $dc, 2); $g.ReleaseHdc($dc); $g.Dispose()
        $ox = $br.l - $wr.l; $oy = $br.t - $wr.t
        $bx = $ox + [int](14 * $dpi / 96); $by = $oy + [int](23 * $dpi / 96)
        $badgePixel = $bitmap.GetPixel($bx, $by)
        $barPixel = $bitmap.GetPixel($ox + [int](($br.r - $br.l) * 0.7), $oy + 2)
        $bitmap.Dispose()
        if ($badgePixel.ToArgb() -eq $barPixel.ToArgb() -or $badgePixel.R -le $badgePixel.B) {
            throw "elevated badge pixel ($($badgePixel.R),$($badgePixel.G),$($badgePixel.B)) isn't distinct amber over bar ($($barPixel.R),$($barPixel.G),$($barPixel.B))"
        }
        $titleBuf = New-Object System.Text.StringBuilder 256
        [void]$W::GetWindowTextW($window, $titleBuf, $titleBuf.Capacity)
        if ($titleBuf.ToString() -notlike 'Administrator: *') {
            throw "elevated window title '$($titleBuf.ToString())' doesn't start with 'Administrator: '"
        }
        "elevated visuals: first tab at $([math]::Round($inset, 1)) pt, badge rgb($($badgePixel.R),$($badgePixel.G),$($badgePixel.B)), title '$($titleBuf.ToString())'"
    } else {
        if ($inset -ge 20) { throw "unelevated window's first tab starts at $([math]::Round($inset, 1)) pt (unexpected badge offset)" }
        "unelevated visuals: first tab at $([math]::Round($inset, 1)) pt (no administrator badge)"
    }

    # The window menu is built when it opens (WM_INITMENUPOPUP).
    $menu = $W::GetSystemMenu($window, $false)
    [void]$W::SendMessageW($window, 0x0117, $menu, [IntPtr](1 -shl 16))   # WM_INITMENUPOPUP, a system menu
    $labels = @(MenuLabels $menu)
    $admin = [array]::IndexOf(@($labels | ForEach-Object { $_.Trim() }), 'New Window as Administrator')
    if ($elevated) {
        if ($admin -ge 0) { throw "an elevated Ghostty offers 'New Window as Administrator'" }
        "the window menu has no administrator items, as it shouldn't elevated"
    } else {
        if ($admin -lt 0) { throw "no 'New Window as Administrator' in the window menu:`n$($labels -join "`n")" }
        # The submenu's items follow it, indented further.
        $shells = @()
        for ($i = $admin + 1; $i -lt $labels.Count -and $labels[$i] -match '^\s{4}'; $i++) {
            if ($labels[$i].Trim()) { $shells += $labels[$i].Trim() }
        }
        if ($shells -notcontains 'Command Prompt') { throw "the administrator submenu has no Command Prompt:`n$($labels -join "`n")" }
        "the window menu offers as administrator: $($shells -join ', ')"
        "skipped starting one: unelevated, Windows would ask for consent"
        return
    }

    # Elevated: run the first shell after the configured one (cmd) as
    # administrator from the window menu. Its command ID is Menu.zig's: the
    # shells' IDs start at 0x100, a block of 0x100 per target (tab, window,
    # admin), shifted left by 4 in the system menu.
    $id = ((0x100 + 2 * 0x100) + 1) -shl 4
    [void]$W::PostMessageW($window, 0x0112, [IntPtr]$id, [IntPtr]::Zero)   # WM_SYSCOMMAND
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $count = 1
    while ($count -lt 2 -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 200
        $count = @(Windows 'GhosttyWindow' $p.Id -Visible).Count
    }
    if ($count -lt 2) { throw "no second window opened in the elevated instance" }
    Start-Sleep 2
    $others = @(Get-Process ghostty -ErrorAction SilentlyContinue | Where-Object { $_.Id -ne $p.Id -and $_.Path -eq $Exe })
    if ($others.Count) { throw "the elevated launch kept running as its own instance ($($others.Id -join ', '))" }
    "a shell run as administrator opened in the elevated instance"
} finally {
    Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue
}
