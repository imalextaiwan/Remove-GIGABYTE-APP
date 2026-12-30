<#
.SYNOPSIS
  一鍵移除 Windows 上所有 GIGABYTE(技嘉)安裝的軟體。

.DESCRIPTION
  依序:建立還原點 → 移除排程工作 → 停止服務 → 結束程序 → 移除 Store App
  → 靜默執行每個解除安裝程式 → 清除殘留服務 / 開機啟動 / 資料夾 / 捷徑 / 登錄
  → 重新掃描,確認是否還有殘留。
  不會移除硬體驅動程式(顯示卡、音效、網路、晶片組等)。

.PARAMETER DryRun
  只列出會被移除的項目,不做任何變更(不需系統管理員權限)。

.PARAMETER PurgeUserData
  一併刪除使用者設定資料夾(%APPDATA% / %LOCALAPPDATA% 下的 GIGABYTE、GiMATE)。

.PARAMETER NoRestorePoint
  不建立系統還原點。
#>
param(
    [switch]$DryRun,
    [switch]$PurgeUserData,
    [switch]$NoRestorePoint
)

$NamePattern = 'GIGA-?BYTE|AORUS|GiMATE'
# System32\GIGABYTE*:主機板 BIOS 會在開機時自動放入的 GigabyteUpdateService.exe 等程式
$PathPattern = '\\GIGABYTE\\|\\GiMATE|\\System32\\GIGABYTE'

$IsAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $DryRun -and -not $IsAdmin) {
    Write-Host '需要系統管理員權限。請改用 Remove-GIGABYTE.bat 執行(會跳出 UAC 視窗)。' -ForegroundColor Red
    exit 1
}

if (-not $DryRun) {
    $LogFile = Join-Path $PSScriptRoot ('Remove-GIGABYTE_{0:yyyyMMdd_HHmmss}.log' -f (Get-Date))
    try { Start-Transcript -LiteralPath $LogFile -ErrorAction Stop | Out-Null } catch { $LogFile = $null }
}

$script:Failed = @()
$script:DeleteOnReboot = @()
$script:RanUninstallers = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)

# 解除安裝程式即使加了 /S 仍可能跳出「Will uninstall / Uninstall Success」等確認視窗,
# 由這段自動按「是 / 確定」;若視窗內容提到重新開機則選「稍後」或按「否 / 取消」,避免電腦被重開。
# 只處理本腳本啟動的解除安裝程式及其子孫。不可用 Un_A.exe、~nsu 之類的檔名判斷:那是所有 NSIS 軟體共用的名稱,
# 會把使用者剛好開著的別家解除安裝視窗也按下去。
$RebootPattern = 'restart|reboot|重新啟動|重新開機|重開機|重启'
$RebootLaterPattern = 'later|manually|稍後|稍后|自行|手動'
# 子孫程序中,要等它跑完才能處理下一個的(被重新開啟的瀏覽器、檔案總管、GIGABYTE 主程式等則不等)
$UninstallerPattern = '\\Te?mp\\|\\InstallShield Installation Information\\|\\(msiexec|cmd|wscript|cscript|mshta|powershell)\.exe$|\\[^\\]*(unins|setup|remove)[^\\]*$'
if (-not $DryRun) {
    Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;

public static class GbtNative {
    delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] static extern bool EnumChildWindows(IntPtr parent, EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] static extern bool IsWindowEnabled(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowLong(IntPtr h, int index);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr h, out int pid);
    [DllImport("user32.dll")] static extern IntPtr GetDlgItem(IntPtr h, int id);
    [DllImport("user32.dll")] static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
    [DllImport("user32.dll")] static extern IntPtr SendMessageTimeout(IntPtr h, uint msg, IntPtr w, IntPtr l, uint flags, uint ms, out IntPtr result);
    [DllImport("kernel32.dll")] static extern IntPtr OpenProcess(uint access, bool inherit, int pid);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr h);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool QueryFullProcessImageName(IntPtr h, int flags, StringBuilder s, ref int size);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr CreateJobObject(IntPtr security, string name);
    [DllImport("kernel32.dll")] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
    [DllImport("kernel32.dll")] static extern bool QueryInformationJobObject(IntPtr job, int infoClass, IntPtr info, int size, IntPtr returned);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool MoveFileEx(string from, IntPtr to, int flags);

    public static string ProcessPath(int pid) {
        IntPtr h = OpenProcess(0x1000, false, pid);
        if (h == IntPtr.Zero) return "";
        try {
            var sb = new StringBuilder(1024); int n = sb.Capacity;
            return QueryFullProcessImageName(h, 0, sb, ref n) ? sb.ToString() : "";
        } finally { CloseHandle(h); }
    }

    // 把自己放進 job 之後,往後啟動的程序和它們的子孫都會自動歸在裡面;中間的程序就算一閃即逝,也不會追丟
    static readonly IntPtr Job = CreateJobObject(IntPtr.Zero, null);
    static GbtNative() { AssignProcessToJobObject(Job, new IntPtr(-1) /* 目前的程序 */); }
    public static int[] JobProcesses() {
        const int max = 1024;
        IntPtr info = Marshal.AllocHGlobal(8 + max * IntPtr.Size);
        try {
            Marshal.WriteInt32(info, 4, 0);
            QueryInformationJobObject(Job, 3 /* JobObjectBasicProcessIdList */, info, 8 + max * IntPtr.Size, IntPtr.Zero);
            var pids = new int[Marshal.ReadInt32(info, 4)];
            for (int i = 0; i < pids.Length; i++) pids[i] = (int)Marshal.ReadIntPtr(info, 8 + i * IntPtr.Size);
            return pids;
        } finally { Marshal.FreeHGlobal(info); }
    }

    static string Text(IntPtr h) { var sb = new StringBuilder(1024); GetWindowText(h, sb, sb.Capacity); return sb.ToString(); }
    static string ClassName(IntPtr h) { var sb = new StringBuilder(64); GetClassName(h, sb, sb.Capacity); return sb.ToString(); }

    // 把「立即重新開機」選項取消、改選「稍後」(預設常是「立即」,直接按完成會馬上重開機);視窗上沒有這類選項則回傳 false
    static bool ChooseRebootLater(List<IntPtr> children, Regex reboot, Regex later) {
        bool found = false; IntPtr result;
        foreach (var c in children) {
            int type = GetWindowLong(c, -16) & 0xF;     // 2, 3=核取方塊 4, 9=選項按鈕
            if ((type != 2 && type != 3 && type != 4 && type != 9) || ClassName(c) != "Button" || !IsWindowVisible(c)) continue;
            string text = Text(c);
            if (!reboot.IsMatch(text)) continue;
            SendMessageTimeout(c, 0x00F1 /* BM_SETCHECK */, (IntPtr)(later.IsMatch(text) ? 1 : 0), IntPtr.Zero, 2, 1000, out result);
            found = true;
        }
        return found;
    }

    // 找出解除安裝程式 (root) 及其子孫的對話框 (#32770) 並按下按鈕;回傳處理過的視窗說明
    public static string[] ClickAll(int root, int[] family, string pathPattern, string rebootPattern, string laterPattern) {
        var result = new List<string>();
        var rxPath = new Regex(pathPattern, RegexOptions.IgnoreCase);
        var rxReboot = new Regex(rebootPattern, RegexOptions.IgnoreCase);
        var rxLater = new Regex(laterPattern, RegexOptions.IgnoreCase);
        EnumWindows((h, l) => {
            if (!IsWindowVisible(h) || ClassName(h) != "#32770") return true;
            int pid; GetWindowThreadProcessId(h, out pid);
            if (pid != root && (Array.IndexOf(family, pid) < 0 || !rxPath.IsMatch(ProcessPath(pid)))) return true;
            var children = new List<IntPtr>();
            EnumChildWindows(h, (c, l2) => { children.Add(c); return true; }, IntPtr.Zero);
            string body = Regex.Replace(string.Join(" ", children.ConvertAll<string>(Text).ToArray()), @"\s+", " ").Trim();
            // 6=是 1=確定 / 完成 2=取消 / 確定 5=略過 7=否
            int[] order = { 6, 1, 2, 5 };
            if (rxReboot.IsMatch(Text(h) + " " + body)) order = ChooseRebootLater(children, rxReboot, rxLater) ? new[] { 1, 2 } : new[] { 7, 2, 1 };
            foreach (int id in order) {
                IntPtr btn = GetDlgItem(h, id);
                if (btn != IntPtr.Zero && IsWindowVisible(btn) && IsWindowEnabled(btn)) {
                    PostMessage(h, 0x0111 /* WM_COMMAND */, (IntPtr)id, btn);
                    result.Add("[" + Text(h) + "] " + body + " -> " + Text(btn));
                    break;
                }
            }
            return true;
        }, IntPtr.Zero);
        return result.ToArray();
    }

    public static bool DeleteOnReboot(string path) { return MoveFileEx(path, IntPtr.Zero, 4 /* MOVEFILE_DELAY_UNTIL_REBOOT */); }
}
'@
}

function Invoke-DialogClicker([int]$ProcessId, [int[]]$Family) {
    foreach ($c in [GbtNative]::ClickAll($ProcessId, $Family, "$UninstallerPattern|$PathPattern", $RebootPattern, $RebootLaterPattern)) {
        Write-Host "     自動點選:$c" -ForegroundColor DarkGray
    }
}

function Write-Step([string]$Text) { Write-Host "`n=== $Text ===" -ForegroundColor Cyan }

function Invoke-Action([string]$Description, [scriptblock]$Action) {
    if ($DryRun) { Write-Host "  [預覽] $Description" -ForegroundColor Yellow; return }
    Write-Host "  -> $Description"
    try { & $Action }
    catch {
        Write-Host "     失敗:$($_.Exception.Message)" -ForegroundColor Red
        $script:Failed += "${Description}:$($_.Exception.Message)"
    }
}

# ---------- 偵測 ----------

$UninstallKeys = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall',
    'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall'
)

$RunKeys = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Run',
    'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run'
)

function Get-GigabyteUninstallEntries {
    # 逐項只讀需要的值。不能用 Get-ItemProperty:只要有一個別家軟體寫壞了登錄值,它就會整批中斷,變成什麼都找不到
    foreach ($key in Get-ChildItem -LiteralPath $UninstallKeys -ErrorAction SilentlyContinue) {
        $v = @{ PSPath = $key.PSPath }
        foreach ($n in 'DisplayName', 'Publisher', 'UninstallString', 'QuietUninstallString', 'WindowsInstaller') { $v[$n] = "$($key.GetValue($n))" }
        # MSI 產品代碼:寫在解除安裝指令裡,或就是機碼名稱
        $v.ProductCode = if (($v.UninstallString -match 'msiexec' -or $v.WindowsInstaller -eq '1') -and
            "$($v.UninstallString) $($key.PSChildName)" -match '\{[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\}') { $Matches[0] }
        $key.Close()
        if ($v.DisplayName -and ($v.Publisher -match $NamePattern -or $v.DisplayName -match $NamePattern -or $v.UninstallString -match $PathPattern)) {
            [pscustomobject]$v
        }
    }
}

function Get-GigabyteServices {
    Get-CimInstance Win32_Service -ErrorAction SilentlyContinue |
        Where-Object { $_.PathName -match $PathPattern -or $_.DisplayName -match $NamePattern }
}

function Get-GigabyteTasks {
    Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object {
        $_.TaskPath -match $NamePattern -or $_.TaskName -match $NamePattern -or
        ((@($_.Actions) | ForEach-Object { "$($_.Execute) $($_.Arguments)" }) -join ' ') -match $PathPattern
    }
}

function Get-GigabyteAppx {
    $all = if ($IsAdmin) { Get-AppxPackage -AllUsers -ErrorAction SilentlyContinue } else { Get-AppxPackage -ErrorAction SilentlyContinue }
    $all | Where-Object { $_.Name -match $NamePattern -or $_.Publisher -match $NamePattern }
}

function Get-GigabyteProcesses {
    Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path -match $PathPattern }
}

function Get-GigabyteRunEntries {
    foreach ($key in Get-Item -LiteralPath $RunKeys -ErrorAction SilentlyContinue) {
        foreach ($n in $key.GetValueNames()) {
            if ($n -and "$($key.GetValue($n))" -match $PathPattern) { [pscustomobject]@{ PSPath = $key.PSPath; Name = $n } }
        }
    }
}

# ---------- 工具 ----------

function Split-CommandLine([string]$CommandLine) {
    $CommandLine = [Environment]::ExpandEnvironmentVariables($CommandLine).Trim()
    if ($CommandLine -match '^"([^"]+)"\s*(.*)$') { return @($Matches[1], $Matches[2]) }
    $CommandLine = $CommandLine.TrimStart('"')      # 少了右引號也照常處理
    if ($CommandLine -match '^(.+?\.(exe|bat|cmd))(\s.*)?$') { return @($Matches[1], "$($Matches[3])".Trim()) }
    return @($CommandLine, '')
}

function Test-NsisUninstaller([string]$Exe) {
    try { [Text.Encoding]::ASCII.GetString([IO.File]::ReadAllBytes($Exe)) -match 'Nullsoft' } catch { $false }
}

function Test-InnoUninstaller([string]$Exe) { $Exe -match '\\unins\d{3}\.exe$' }

function Invoke-Uninstaller([string]$Exe, [string]$Arguments, [string]$RegistryPath) {
    if (-not [IO.File]::Exists($Exe)) { throw "找不到解除安裝程式:$Exe" }
    [void]$script:RanUninstallers.Add($Exe)
    if (Test-NsisUninstaller $Exe) {
        if ($Arguments -cnotmatch '(^|\s)/S(\s|$)') { $Arguments = "$Arguments /S".Trim() }
        # _?= 讓 NSIS 在原地執行並等它跑完(否則它會複製到 TEMP 後立刻返回)
        $Arguments = "$Arguments _?=$(Split-Path -Parent $Exe)".Trim()
    }
    elseif (Test-InnoUninstaller $Exe) {
        $Arguments = "$Arguments /VERYSILENT /SUPPRESSMSGBOXES /NORESTART".Trim()
    }
    $start = @{ FilePath = $Exe; PassThru = $true }
    if ($Arguments) { $start.ArgumentList = $Arguments }        # PowerShell 5.1 不接受空的 -ArgumentList
    $before = [GbtNative]::JobProcesses()       # 先前留下來的程序,不算在這一個頭上
    $p = Start-Process @start
    $null = $p.Handle
    $deadline = (Get-Date).AddMinutes(10)
    do {
        Start-Sleep -Milliseconds 300
        $exited = $p.HasExited      # 要在清點子程序之前先看,才不會漏掉它結束前一刻才啟動的分身
        $family = @([GbtNative]::JobProcesses() | Where-Object { $_ -ne $p.Id -and $before -notcontains $_ })
        Invoke-DialogClicker $p.Id $family
        # InstallShield / Inno Setup 等會把自己複製到 TEMP 再執行,本尊先結束;要等分身也跑完才能處理下一個
        $working = @($family | Where-Object { [GbtNative]::ProcessPath($_) -match $UninstallerPattern })
        if ((Get-Date) -gt $deadline) {
            @($p.Id) + $working | ForEach-Object { Stop-Process -Id $_ -Force -ErrorAction SilentlyContinue }
            throw '逾時 10 分鐘,已強制結束'
        }
    } while (-not $exited -or $working.Count -gt 0)
    # 1605 / 1614=產品本來就沒安裝 1641 / 3010=成功,需重新開機
    if ($p.ExitCode -notin 0, 1605, 1614, 1641, 3010) { throw "結束代碼 $($p.ExitCode)" }
    if ($p.ExitCode -eq 1605 -and $RegistryPath -and (Test-Path -LiteralPath $RegistryPath)) {
        Remove-Item -LiteralPath $RegistryPath -Recurse -Force -ErrorAction Stop       # Windows Installer 已無此產品,只剩登錄項目
    }
}

function Remove-Leftover([string]$Path) {
    foreach ($wait in 0, 1, 3) {        # 剛結束的程序可能還佔著檔案,稍候重試
        Start-Sleep -Seconds $wait
        Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
        if (-not (Test-Path -LiteralPath $Path)) { return }
    }
    # 仍被佔用(例如載入中的驅動程式):登記到下次開機時刪除,先檔案、後資料夾(由深到淺)
    $items = @(Get-ChildItem -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue | ForEach-Object FullName | Sort-Object Length -Descending) + $Path
    foreach ($i in $items) { if (-not [GbtNative]::DeleteOnReboot($i)) { throw "檔案使用中:$i" } }
    $script:DeleteOnReboot += $Path
    Write-Host '     使用中,已排定在下次開機時刪除' -ForegroundColor DarkYellow
}

function Get-UninstallPriority($Entry) {
    $u = "$($Entry.UninstallString)"
    if ($u -match '\\Control Center\\Lib\\') { 0 }        # 子元件先移除
    elseif ($u -match '\\Control Center\\uninst\.exe') { 2 }  # 主程式最後
    else { 1 }
}

function Stop-GigabyteProcesses {
    foreach ($p in @(Get-GigabyteProcesses)) {
        $path = $p.Path
        if (-not $path) { continue }        # 主程序一結束,子程序常會跟著消失
        Invoke-Action "結束程序 $($p.Name) ($path)" {
            Stop-Process -InputObject $p -Force -ErrorAction SilentlyContinue
            if (-not $p.WaitForExit(5000)) { throw '無法結束' }
        }
    }
}

function Remove-GigabyteTasks {
    foreach ($t in Get-GigabyteTasks) {
        Invoke-Action "刪除排程工作 $($t.TaskPath)$($t.TaskName)" {
            Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false -ErrorAction Stop
        }
    }
}

# ================= 開始 =================

if ($DryRun) {
    Write-Host '【預覽模式】只列出項目,不會做任何變更。' -ForegroundColor Yellow
}
else {
    Write-Host '開始移除所有 GIGABYTE 軟體…' -ForegroundColor Green
}

if (-not $DryRun -and -not $NoRestorePoint) {
    Write-Step '建立系統還原點'
    # Windows 預設 24 小時內只建一個還原點,被擋下時只給警告、不報錯;先暫時解除限制,有警告就當成沒建立
    $srKey = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\SystemRestore'
    $srName = 'SystemRestorePointCreationFrequency'
    $srOld = (Get-ItemProperty -LiteralPath $srKey -Name $srName -ErrorAction SilentlyContinue).$srName
    try {
        Set-ItemProperty -LiteralPath $srKey -Name $srName -Value 0 -Type DWord -ErrorAction SilentlyContinue
        Checkpoint-Computer -Description 'Before removing GIGABYTE software' -RestorePointType APPLICATION_UNINSTALL -ErrorAction Stop -WarningAction SilentlyContinue -WarningVariable warning
        if ($warning) { throw "$warning" }
        Write-Host '  已建立還原點'
    }
    catch { Write-Host "  略過(系統保護可能未開啟):$($_.Exception.Message)" -ForegroundColor DarkYellow }
    finally {
        if ($null -eq $srOld) { Remove-ItemProperty -LiteralPath $srKey -Name $srName -ErrorAction SilentlyContinue }
        else { Set-ItemProperty -LiteralPath $srKey -Name $srName -Value $srOld -ErrorAction SilentlyContinue }
    }
}

Write-Step '1. 移除排程工作(避免程式被重新啟動)'
Remove-GigabyteTasks

Write-Step '2. 停止並停用服務'
foreach ($s in Get-GigabyteServices) {
    Invoke-Action "停止服務 $($s.Name) [$($s.DisplayName)]" {
        Set-Service -Name $s.Name -StartupType Disabled -ErrorAction SilentlyContinue      # 先停用,避免停止後又自動啟動
        if ($s.State -ne 'Stopped') { Stop-Service -Name $s.Name -Force -ErrorAction Stop }
    }
}

Write-Step '3. 結束執行中的程序'
Stop-GigabyteProcesses

Write-Step '4. 移除 Microsoft Store App'
foreach ($a in Get-GigabyteAppx) {
    Invoke-Action "移除 App $($a.Name) ($($a.PackageFullName))" {
        if ($IsAdmin) { Remove-AppxPackage -Package $a.PackageFullName -AllUsers -ErrorAction Stop }
        else { Remove-AppxPackage -Package $a.PackageFullName -ErrorAction Stop }
    }
}
if ($IsAdmin) {
    Get-AppxProvisionedPackage -Online -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match $NamePattern } |
        ForEach-Object {
            $pp = $_
            Invoke-Action "移除預載 App $($pp.DisplayName)" { Remove-AppxProvisionedPackage -Online -PackageName $pp.PackageName -ErrorAction Stop | Out-Null }
        }
}

Write-Step '5. 執行解除安裝程式(靜默)'
$entries = @(Get-GigabyteUninstallEntries | Sort-Object @{ Expression = { Get-UninstallPriority $_ } }, DisplayName)
if ($entries.Count -eq 0) { Write-Host '  (沒有找到已安裝的 GIGABYTE 程式)' }
foreach ($e in $entries) {
    if (-not $DryRun -and -not (Test-Path -LiteralPath $e.PSPath)) {
        Write-Host "  略過 $($e.DisplayName)(已被其他解除安裝程式一併移除)"
        continue
    }
    $exe, $arg = Split-CommandLine $(if ($e.QuietUninstallString) { $e.QuietUninstallString } else { $e.UninstallString })
    if ($e.ProductCode) {
        Invoke-Action "解除安裝 $($e.DisplayName) (MSI)" {
            Invoke-Uninstaller "$env:SystemRoot\System32\msiexec.exe" "/x $($e.ProductCode) /qn /norestart" $e.PSPath
        }
    }
    elseif ($e.UninstallString -match '([A-Za-z]:\\[^"]*\\GiMATE_ai)\\uninstall\.bat') {
        # 官方 bat 會跳出確認視窗,這裡直接做它做的事
        $dir = $Matches[1]
        Invoke-Action "解除安裝 $($e.DisplayName)" {
            Get-Process GiMATE_ai, GiMATE_llm, GiMATE_heartbeat -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $dir) { Remove-Leftover $dir }
            Remove-Item -LiteralPath $e.PSPath -Recurse -Force -ErrorAction Stop
        }
    }
    elseif (-not [IO.File]::Exists($exe)) {
        Write-Host "  略過 $($e.DisplayName)(找不到解除安裝程式)"
    }
    else {
        Invoke-Action "解除安裝 $($e.DisplayName)  <$exe>" {
            Invoke-Uninstaller $exe $arg
            # NSIS 用 _?= 執行時刪不掉自己;已解除登記且資料夾只剩它時,整個資料夾一併移除
            $dir = Split-Path -Parent $exe
            $rest = @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue)
            if (-not (Test-Path -LiteralPath $e.PSPath) -and $rest.Count -eq 1 -and $rest[0].FullName -eq $exe) { Remove-Leftover $dir }
        }
    }
}

Write-Step '6. 執行資料夾內其餘的解除安裝程式'
$InstallRoots = @("$env:ProgramFiles\GIGABYTE", "${env:ProgramFiles(x86)}\GIGABYTE") | Where-Object { Test-Path -LiteralPath $_ }
$leftUninst = @()
if ($InstallRoots) {
    $leftUninst = @(Get-ChildItem -Path $InstallRoots -Recurse -File -Include 'uninst*.exe', 'Uninstall *.exe', 'unins???.exe' -ErrorAction SilentlyContinue |
        Where-Object { -not $script:RanUninstallers.Contains($_.FullName) -and ((Test-InnoUninstaller $_.FullName) -or (Test-NsisUninstaller $_.FullName)) } |
        Sort-Object { $_.FullName.Length } -Descending)
}
if ($DryRun) {
    # 預覽時只列出「不在已安裝清單中」的
    $known = @($entries | ForEach-Object { (Split-CommandLine $_.UninstallString)[0] })
    $leftUninst = @($leftUninst | Where-Object { $known -notcontains $_.FullName })
}
if ($leftUninst.Count -eq 0) { Write-Host '  (無)' }
foreach ($f in $leftUninst) {
    if (-not [IO.File]::Exists($f.FullName)) { continue }       # 已被前一個解除安裝程式一併移除
    Invoke-Action "解除安裝 $($f.Directory.Name)  <$($f.FullName)>" { Invoke-Uninstaller $f.FullName '' }
}

Write-Step '7. 清除殘留的程序 / 服務 / 排程 / 開機啟動'
Stop-GigabyteProcesses
foreach ($s in Get-GigabyteServices) {
    Invoke-Action "刪除殘留服務 $($s.Name)" {
        if ($s.State -ne 'Stopped') { Stop-Service -Name $s.Name -Force -ErrorAction SilentlyContinue }
        $out = & sc.exe delete $s.Name 2>&1
        if ($LASTEXITCODE -notin 0, 1060, 1072) { throw "$out" }        # 1060=已不存在 1072=已標記刪除,重新開機後消失
    }
}
if (-not $DryRun) { Remove-GigabyteTasks }
foreach ($r in Get-GigabyteRunEntries) {
    Invoke-Action "刪除開機啟動項目 $($r.Name)" { Remove-ItemProperty -LiteralPath $r.PSPath -Name $r.Name -ErrorAction Stop }
}

Write-Step '8. 刪除殘留資料夾與捷徑'
$roots = @(
    "$env:ProgramFiles\GIGABYTE",
    "${env:ProgramFiles(x86)}\GIGABYTE",
    "$env:ProgramData\GIGABYTE",
    "$env:ProgramData\GiMATE_ai"
)
# 外層的 @() 不能省:只剩一個資料夾時會變成字串,後面的 += 就成了字串相接,結果什麼都刪不到
$leftovers = @($roots | Where-Object { Test-Path -LiteralPath $_ })
$leftovers += @(Get-ChildItem -Path "$env:SystemRoot\System32\GIGABYTE*.exe" -File -ErrorAction SilentlyContinue | ForEach-Object FullName)

# 捷徑:名稱符合,或名稱看不出來但指向上述資料夾
$startMenus = @("$env:ProgramData\Microsoft\Windows\Start Menu\Programs", "$env:APPDATA\Microsoft\Windows\Start Menu\Programs")
$desktops = @("$env:PUBLIC\Desktop", [Environment]::GetFolderPath('Desktop')) | Where-Object { $_ }
$links = @(Get-ChildItem -Path $startMenus -Recurse -ErrorAction SilentlyContinue) + @(Get-ChildItem -Path $desktops -Filter *.lnk -ErrorAction SilentlyContinue)
$inRoots = '^(' + (($roots | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')\\'
$shell = New-Object -ComObject WScript.Shell -ErrorAction SilentlyContinue
foreach ($l in $links) {
    $target = if ($shell -and $l.Extension -eq '.lnk') { $shell.CreateShortcut($l.FullName).TargetPath }
    if ($target -eq "$PSScriptRoot\Remove-GIGABYTE.bat") { continue }       # 使用者替本工具建的捷徑
    if ($l.Name -match $NamePattern -or $target -match $inRoots) { $leftovers += $l.FullName }
}

$userData = @(Get-ChildItem -Path $env:APPDATA, $env:LOCALAPPDATA -Directory -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -match $NamePattern } | ForEach-Object FullName)
if ($PurgeUserData) { $leftovers += $userData }

if ($leftovers.Count -eq 0) { Write-Host '  (無)' }
foreach ($path in $leftovers) {
    if (-not (Test-Path -LiteralPath $path)) { continue }       # 已隨上層資料夾一起刪除
    Invoke-Action "刪除 $path" { Remove-Leftover $path }
}
if (-not $PurgeUserData -and $userData.Count -gt 0) {
    Write-Host '  保留使用者設定資料(加 -PurgeUserData 才會刪除):' -ForegroundColor DarkGray
    $userData | ForEach-Object { Write-Host "    $_" -ForegroundColor DarkGray }
}

Write-Step '9. 清除失效的「已安裝的應用程式」項目'
$orphans = @(Get-GigabyteUninstallEntries | Where-Object {
        $exe = (Split-CommandLine $_.UninstallString)[0]
        -not $_.ProductCode -and (-not $exe -or ($exe -match '^[A-Za-z]:\\' -and -not [IO.File]::Exists($exe)))
    })
if ($orphans.Count -eq 0) { Write-Host $(if ($DryRun) { '  (實際執行後才會判斷)' } else { '  (無)' }) }
foreach ($o in $orphans) {
    Invoke-Action "刪除登錄項目 $($o.DisplayName)" { Remove-Item -LiteralPath $o.PSPath -Recurse -Force -ErrorAction Stop }
}

# ================= 結果 =================

Write-Step '結果'
if ($DryRun) {
    Write-Host '以上為預覽。實際移除請雙擊 Remove-GIGABYTE.bat。' -ForegroundColor Yellow
    exit 0
}

# 以重新掃描到的實際狀態為準;過程中的錯誤只供參考(例如解除安裝程式回報失敗,但殘留已在後面的步驟清掉)
$remain = @(
    Get-GigabyteUninstallEntries | ForEach-Object { "程式:$($_.DisplayName)" }
    Get-GigabyteAppx | ForEach-Object { "App:$($_.Name)" }
    Get-GigabyteServices | ForEach-Object { "服務:$($_.Name)" }
    Get-GigabyteTasks | ForEach-Object { "排程工作:$($_.TaskPath)$($_.TaskName)" }
    Get-GigabyteRunEntries | ForEach-Object { "開機啟動:$($_.Name)" }
    $leftovers | Where-Object { $script:DeleteOnReboot -notcontains $_ -and (Test-Path -LiteralPath $_) } | ForEach-Object { "檔案:$_" }
)
if ($remain.Count -eq 0) {
    Write-Host '所有 GIGABYTE 軟體都已移除。建議重新開機。' -ForegroundColor Green
}
else {
    Write-Host '以下項目未能移除。請重新開機後再執行一次 Remove-GIGABYTE.bat:' -ForegroundColor Yellow
    $remain | ForEach-Object { Write-Host "  $_" }
}
if ($script:DeleteOnReboot.Count -gt 0) {
    Write-Host '以下檔案使用中,會在下次開機時自動刪除(重新開機前請勿重裝 GIGABYTE 軟體):' -ForegroundColor Yellow
    $script:DeleteOnReboot | ForEach-Object { Write-Host "  $_" }
}
if ($script:Failed.Count -gt 0) {
    Write-Host '過程中發生的錯誤(供參考):' -ForegroundColor DarkYellow
    $script:Failed | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkYellow }
}
if ((Get-CimInstance Win32_BaseBoard -ErrorAction SilentlyContinue).Manufacturer -match $NamePattern) {
    Write-Host "`n提醒:技嘉主機板的 BIOS 預設會在開機時放回下載程式,再次提示安裝 GIGABYTE 軟體。要徹底停用,請進 BIOS 關閉:" -ForegroundColor Yellow
    Write-Host '  Settings > IO Ports > Gigabyte Utilities Downloader Configuration(較舊的主機板稱為 APP Center Download & Install)'
}
if ($LogFile) {
    Write-Host "`n記錄檔:$LogFile"
    Stop-Transcript | Out-Null
}
