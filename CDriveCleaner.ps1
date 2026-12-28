<#
  C드라이브 정리 (Windows 11 / Windows PowerShell 5.1 이상)
  실행: "CDriveCleaner_실행.cmd" 더블클릭
  -Auto    : 화면 없이 예약된 항목만 정리 (주간 자동 정리가 사용)
  -LibOnly : 함수만 불러오기 (내부 작업용)
#>
param(
    [switch]$Auto,
    [switch]$LibOnly,
    [switch]$Elevated,
    [string]$UserHome = $env:USERPROFILE
)

$ErrorActionPreference = 'Stop'
$Sys        = $env:SystemDrive
$InstallDir = Join-Path $env:ProgramFiles 'CDriveCleaner'
$ConfigPath = Join-Path $InstallDir 'config.json'
$LogDir     = Join-Path $InstallDir 'logs'
$TaskName   = 'CDriveCleaner Weekly'
$KeepHours  = 24
$BigFileMB  = 500

# ---------------------------------------------------------------- 파일 엔진
# 링크(정션/심볼릭)는 절대 따라가지 않는다. 임시 폴더 밖의 원본을 지우지 않기 위해서다.
if (-not ('CdcFs' -as [type])) {
Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Collections.Generic;

public class CdcResult { public long Bytes; public long Files; public long Skipped; }
public class CdcBig { public string Path; public long Bytes; public DateTime Modified; }

public static class CdcFs
{
    public static volatile bool Cancel;
    public static long Scanned;

    static bool IsLink(FileSystemInfo f) { return (f.Attributes & FileAttributes.ReparsePoint) != 0; }

    static FileSystemInfo[] Children(DirectoryInfo d)
    {
        try { return d.GetFileSystemInfos(); } catch (Exception) { return null; }
    }

    static bool Old(FileSystemInfo f, DateTime cutoff)
    {
        return f.LastWriteTimeUtc < cutoff && f.CreationTimeUtc < cutoff;
    }

    // 폴더 안에 사용 중인 파일이 하나라도 있으면 실행 중인 프로그램의 폴더로 본다.
    static bool InUse(DirectoryInfo d)
    {
        FileSystemInfo[] kids = Children(d);
        if (kids == null) return false;
        foreach (FileSystemInfo k in kids)
        {
            if (Cancel) return true;
            try
            {
                if (IsLink(k)) continue;
                DirectoryInfo sub = k as DirectoryInfo;
                if (sub != null) { if (InUse(sub)) return true; continue; }
                using (new FileStream(k.FullName, FileMode.Open, FileAccess.Read, FileShare.None)) { }
            }
            catch (UnauthorizedAccessException) { }
            catch (FileNotFoundException) { }
            catch (DirectoryNotFoundException) { }
            catch (PathTooLongException) { }
            catch (IOException) { return true; }
            catch (Exception) { }
        }
        return false;
    }

    static void Walk(DirectoryInfo d, DateTime cutoff, bool delete, CdcResult r)
    {
        FileSystemInfo[] kids = Children(d);
        if (kids == null) { r.Skipped++; return; }
        foreach (FileSystemInfo k in kids)
        {
            if (Cancel) return;
            try { One(k, cutoff, delete, r); } catch (Exception) { r.Skipped++; }
        }
    }

    static void One(FileSystemInfo k, DateTime cutoff, bool delete, CdcResult r)
    {
        if (IsLink(k)) return;
        DirectoryInfo sub = k as DirectoryInfo;
        if (sub != null)
        {
            bool old = Old(sub, cutoff);   // 내용을 지우면 수정 시각이 바뀌므로 먼저 확인
            Walk(sub, cutoff, delete, r);
            if (delete && old && !Cancel)
            {
                try { if (sub.GetFileSystemInfos().Length == 0) sub.Delete(false); } catch (Exception) { }
            }
            return;
        }
        FileInfo f = (FileInfo)k;
        if (!Old(f, cutoff)) return;
        long len = f.Length;
        if (delete)
        {
            if ((f.Attributes & FileAttributes.ReadOnly) != 0) f.Attributes = FileAttributes.Normal;
            f.Delete();
        }
        r.Bytes += len; r.Files++;
    }

    public static CdcResult Run(string root, DateTime cutoffUtc, bool delete, bool protectInUse, string exclude)
    {
        CdcResult r = new CdcResult();
        DirectoryInfo d = new DirectoryInfo(root);
        if (!d.Exists || IsLink(d)) return r;
        FileSystemInfo[] kids = Children(d);
        if (kids == null) { r.Skipped++; return r; }
        string ex = String.IsNullOrEmpty(exclude) ? null : exclude.TrimEnd('\\', '/') + Path.DirectorySeparatorChar;
        foreach (FileSystemInfo k in kids)
        {
            if (Cancel) break;
            if (ex != null && ex.StartsWith(k.FullName + Path.DirectorySeparatorChar, StringComparison.OrdinalIgnoreCase)) continue;
            try
            {
                DirectoryInfo sub = k as DirectoryInfo;
                if (delete && protectInUse && sub != null && !IsLink(k) && InUse(sub)) { r.Skipped++; continue; }
                One(k, cutoffUtc, delete, r);
            }
            catch (Exception) { r.Skipped++; }
        }
        return r;
    }

    public static CdcBig[] Big(string root, long min, int top)
    {
        List<CdcBig> found = new List<CdcBig>();
        Stack<DirectoryInfo> todo = new Stack<DirectoryInfo>();
        todo.Push(new DirectoryInfo(root));
        Scanned = 0;
        while (todo.Count > 0 && !Cancel)
        {
            FileSystemInfo[] kids = Children(todo.Pop());
            if (kids == null) continue;
            foreach (FileSystemInfo k in kids)
            {
                try
                {
                    if (IsLink(k)) continue;
                    DirectoryInfo sub = k as DirectoryInfo;
                    if (sub != null) { todo.Push(sub); continue; }
                    Scanned++;
                    if ((k.Attributes & FileAttributes.Offline) != 0) continue;
                    long len = ((FileInfo)k).Length;
                    if (len >= min) found.Add(new CdcBig { Path = k.FullName, Bytes = len, Modified = k.LastWriteTime });
                }
                catch (Exception) { }
            }
        }
        found.Sort(delegate(CdcBig a, CdcBig b) { return b.Bytes.CompareTo(a.Bytes); });
        if (found.Count > top) found.RemoveRange(top, found.Count - top);
        return found.ToArray();
    }
}
'@
}

# ---------------------------------------------------------------- 공통 함수
function Format-Size([double]$b) {
    if ($b -ge 1GB) { return ('{0:N1} GB' -f ($b / 1GB)) }
    if ($b -ge 1MB) { return ('{0:N0} MB' -f ($b / 1MB)) }
    if ($b -gt 0)   { return ('{0:N0} KB' -f [math]::Ceiling($b / 1KB)) }
    return '0'
}

function Test-Admin {
    $p = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

# 관리자 승인을 다른 계정으로 했으면 True
function Test-OtherAccount { return ($UserHome.TrimEnd('\') -ne $env:USERPROFILE.TrimEnd('\')) }

function Get-Drive { return New-Object IO.DriveInfo("$Sys\") }

function New-Item2($Id, $Group, $Name, $Desc, $Paths, [hashtable]$Opt) {
    $o = @{ Kind = 'files'; Hours = 0; Admin = $false; On = $false; Auto = $true; InUse = $false; Procs = @() }
    if ($Opt) { foreach ($k in $Opt.Keys) { $o[$k] = $Opt[$k] } }
    [pscustomobject]@{
        Id = $Id; Group = $Group; Name = $Name; Desc = $Desc; Paths = @($Paths); Kind = $o.Kind; Hours = $o.Hours
        Admin = $o.Admin; On = $o.On; Auto = $o.Auto; InUse = $o.InUse; Procs = $o.Procs
    }
}

function Get-BrowserCachePaths([string]$UserData) {
    $out = @()
    if (Test-Path -LiteralPath $UserData) {
        foreach ($d in (Get-ChildItem -LiteralPath $UserData -Directory -Force -ErrorAction SilentlyContinue)) {
            if ($d.Name -eq 'Default' -or $d.Name -like 'Profile *') {
                foreach ($c in 'Cache', 'Code Cache', 'GPUCache') { $out += (Join-Path $d.FullName $c) }
            }
        }
    }
    return $out
}

function Get-CleanItems {
    $local = Join-Path $UserHome 'AppData\Local'
    $win   = $env:SystemRoot
    $wer   = Join-Path $env:ProgramData 'Microsoft\Windows\WER'
    $sid   = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value

    New-Item2 'userTemp' '임시파일' '사용자 임시파일' "%TEMP% 폴더. 최근 $KeepHours`시간 파일은 남김" (Join-Path $local 'Temp') @{ Hours = $KeepHours; On = $true; InUse = $true }
    New-Item2 'winTemp' '임시파일' '윈도우 시스템 임시파일' "Windows\Temp 폴더. 최근 $KeepHours`시간 파일은 남김" (Join-Path $win 'Temp') @{ Hours = $KeepHours; On = $true; InUse = $true; Admin = $true }

    New-Item2 'wu' '윈도우 시스템' '업데이트 다운로드 캐시' '설치가 끝난 업데이트 파일. 필요하면 다시 받음' (Join-Path $win 'SoftwareDistribution\Download') @{ Kind = 'wu'; On = $true; Admin = $true }
    New-Item2 'do' '윈도우 시스템' '전송 최적화 캐시' '다른 PC와 나누려고 보관한 업데이트 조각' (Join-Path $win 'ServiceProfiles\NetworkService\AppData\Local\Microsoft\Windows\DeliveryOptimization\Cache') @{ Kind = 'do'; On = $true; Admin = $true }
    New-Item2 'wer' '윈도우 시스템' '오류 보고서와 앱 충돌 기록' '프로그램이 멈췄을 때 남은 기록' @((Join-Path $wer 'ReportArchive'), (Join-Path $wer 'ReportQueue'), (Join-Path $local 'Microsoft\Windows\WER\ReportArchive'), (Join-Path $local 'Microsoft\Windows\WER\ReportQueue'), (Join-Path $local 'CrashDumps')) @{ On = $true; Admin = $true }
    New-Item2 'dism' '윈도우 시스템' '이전 버전 구성 요소 (DISM)' '교체된 업데이트 구성 요소 정리. 10분 넘게 걸릴 수 있고 중간에 멈출 수 없음' @() @{ Kind = 'dism'; Admin = $true; Auto = $false }

    New-Item2 'chrome' '휴지통과 브라우저' 'Chrome 캐시' '로그인과 방문 기록은 유지. Chrome을 닫아야 정리됨' (Get-BrowserCachePaths (Join-Path $local 'Google\Chrome\User Data')) @{ On = $true; Procs = @('chrome') }
    New-Item2 'edge' '휴지통과 브라우저' 'Edge 캐시' '로그인과 방문 기록은 유지. Edge를 닫아야 정리됨' (Get-BrowserCachePaths (Join-Path $local 'Microsoft\Edge\User Data')) @{ On = $true; Procs = @('msedge') }
    New-Item2 'recycle' '휴지통과 브라우저' "휴지통 ($Sys)" '비우면 되돌릴 수 없음. 켜기 전에 휴지통을 확인할 것' "$Sys\`$Recycle.Bin\$sid" @{ Kind = 'recycle'; Auto = $false }

    New-Item2 'npm' '개발 캐시' 'npm 캐시' '다음 설치 때 다시 다운로드' (Join-Path $local 'npm-cache\_cacache')
    New-Item2 'yarn' '개발 캐시' 'Yarn 캐시' '다음 설치 때 다시 다운로드' (Join-Path $local 'Yarn\Cache')
    New-Item2 'pip' '개발 캐시' 'pip 캐시' '다음 설치 때 다시 다운로드' (Join-Path $local 'pip\cache')
    New-Item2 'gradle' '개발 캐시' 'Gradle 캐시' '다음 빌드가 오래 걸림. Android Studio를 닫고 정리할 것' (Join-Path $UserHome '.gradle\caches') @{ Kind = 'gradle' }
}

function Invoke-Files($Item, [bool]$Delete) {
    $cut = [DateTime]::MaxValue
    if ($Item.Hours -gt 0) { $cut = [DateTime]::UtcNow.AddHours(-$Item.Hours) }
    $sum = New-Object CdcResult
    foreach ($p in $Item.Paths) {
        if (-not $p) { continue }
        $r = [CdcFs]::Run($p, $cut, $Delete, $Item.InUse, $PSScriptRoot)
        $sum.Bytes += $r.Bytes; $sum.Files += $r.Files; $sum.Skipped += $r.Skipped
    }
    return $sum
}

# 결과: Bytes(지운 용량, 모르면 -1), Skipped, Note
function Invoke-CleanItem($Item) {
    $res = [pscustomobject]@{ Bytes = [long]0; Skipped = [long]0; Note = '' }
    if ($Item.Admin -and -not (Test-Admin)) { $res.Note = '관리자 권한이 없어 건너뜀'; return $res }
    if ($Item.Procs.Count -and (Get-Process -Name $Item.Procs -ErrorAction SilentlyContinue)) {
        $res.Note = '브라우저가 실행 중이라 건너뜀. 닫고 다시 정리할 것'; return $res
    }

    switch ($Item.Kind) {
        'wu' {
            $pending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') -or
                       (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending')
            if ($pending) { $res.Note = '업데이트 재시작 대기 중이라 건너뜀. 재부팅 후 다시 정리할 것'; return $res }
            $stopped = @()
            try {
                foreach ($s in 'wuauserv', 'bits') {
                    $svc = Get-Service -Name $s -ErrorAction SilentlyContinue
                    if ($svc -and $svc.Status -ne 'Stopped') { $stopped += $s; Stop-Service -Name $s -Force -WarningAction SilentlyContinue }
                }
                $r = Invoke-Files $Item $true
                $res.Bytes = $r.Bytes; $res.Skipped = $r.Skipped
            } finally {
                foreach ($s in $stopped) { Start-Service -Name $s -ErrorAction SilentlyContinue -WarningAction SilentlyContinue }
            }
        }
        'do' {
            $before = (Invoke-Files $Item $false).Bytes
            Delete-DeliveryOptimizationCache -Force | Out-Null
            $res.Bytes = [math]::Max(0, $before - (Invoke-Files $Item $false).Bytes)
        }
        'recycle' {
            if (Test-OtherAccount) { $res.Note = '다른 관리자 계정으로 실행 중이라 건너뜀'; return $res }
            $before = (Invoke-Files $Item $false).Bytes
            if ($before -gt 0) {
                Clear-RecycleBin -DriveLetter $Sys.Substring(0, 1) -Force -ErrorAction SilentlyContinue
                $res.Bytes = [math]::Max(0, $before - (Invoke-Files $Item $false).Bytes)
            }
        }
        'dism' {
            $a = (Get-Drive).AvailableFreeSpace
            & "$env:SystemRoot\System32\dism.exe" /Online /Cleanup-Image /StartComponentCleanup /NoRestart | Out-Null
            $code = $LASTEXITCODE
            if ($code -ne 0 -and $code -ne 3010) { throw "DISM 오류 코드 $code" }
            $res.Bytes = [math]::Max(0, (Get-Drive).AvailableFreeSpace - $a)
            if ($code -eq 3010) { $res.Note = '재부팅하면 정리가 마무리됨' }
        }
        default {
            if ($Item.Kind -eq 'gradle') {
                $busy = Get-CimInstance Win32_Process -Filter "Name='java.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match 'Gradle(Daemon|Wrapper)' }
                if ($busy) { $res.Note = 'Gradle이 실행 중이라 건너뜀. gradlew --stop 후 다시 정리할 것'; return $res }
            }
            $r = Invoke-Files $Item $true
            $res.Bytes = $r.Bytes; $res.Skipped = $r.Skipped
        }
    }
    return $res
}

function Get-FileHint([string]$p) {
    $n = [IO.Path]::GetFileName($p).ToLower()
    if ($n -eq 'hiberfil.sys') { return '최대 절전 모드용. 직접 삭제 금지, 가이드의 끄는 법 참고' }
    if ($n -eq 'pagefile.sys' -or $n -eq 'swapfile.sys') { return '윈도우 가상 메모리. 삭제 금지' }
    if ($n -like '*.vhdx') { return 'WSL·Docker 등의 가상 디스크. 삭제하면 안의 데이터가 모두 사라짐' }
    if ($n -eq 'memory.dmp') { return '블루스크린 기록. 분석할 일이 없으면 지워도 됨' }
    if ($p -like "$env:SystemRoot\*") { return '윈도우 시스템 파일. 삭제 금지' }
    if ($p -like "$env:ProgramFiles*") { return '설치된 프로그램. 설정의 앱 제거를 이용할 것' }
    if ($p -like '*\Downloads\*') { return '다운로드 파일. 필요 없으면 지워도 됨' }
    return ''
}

# WSL·Docker 가상 디스크 (크기와 관계없이 표시)
function Get-VirtualDisks {
    $files = @()
    if (-not (Test-OtherAccount)) {
        foreach ($k in (Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction SilentlyContinue)) {
            $base = [string]$k.GetValue('BasePath')
            if ($base) { $files += (Get-ChildItem -LiteralPath ($base -replace '^\\\\\?\\', '') -Filter *.vhdx -Force -ErrorAction SilentlyContinue) }
        }
    }
    $docker = Join-Path $UserHome 'AppData\Local\Docker\wsl'
    if (Test-Path -LiteralPath $docker) { $files += (Get-ChildItem -LiteralPath $docker -Filter *.vhdx -Recurse -Force -ErrorAction SilentlyContinue) }
    return @($files | Where-Object { $_ } | Sort-Object FullName -Unique)
}

function Get-BigRows {
    $rows = @{}
    foreach ($f in [CdcFs]::Big("$Sys\", $BigFileMB * 1MB, 60)) { $rows[$f.Path.ToLower()] = [pscustomobject]@{ P = $f.Path; B = $f.Bytes } }
    foreach ($f in (Get-VirtualDisks)) { $rows[$f.FullName.ToLower()] = [pscustomobject]@{ P = $f.FullName; B = $f.Length } }
    $old = "$Sys\Windows.old"
    if (Test-Path -LiteralPath $old) { $rows[$old.ToLower()] = [pscustomobject]@{ P = $old; B = [CdcFs]::Run($old, [DateTime]::MaxValue, $false, $false, '').Bytes } }
    foreach ($r in ($rows.Values | Sort-Object B -Descending)) {
        $hint = Get-FileHint $r.P
        if ($r.P -eq $old) { $hint = '이전 윈도우. 설정 > 시스템 > 저장소 > 임시 파일에서 삭제' }
        [pscustomobject]@{ Size = (Format-Size $r.B); Path = $r.P; Hint = $hint }
    }
}

function Get-WeeklyTask { return Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue }

function Register-Weekly([string[]]$Ids, [DayOfWeek]$Day, [int]$Hour) {
    # 관리자 권한으로 실행되는 예약이라, 일반 권한으로 고칠 수 없는 Program Files에 복사본을 둔다.
    New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null
    $target = Join-Path $InstallDir 'CDriveCleaner.ps1'
    if ($PSCommandPath -ne $target) { Copy-Item -LiteralPath $PSCommandPath -Destination $target -Force }
    @{ Items = @($Ids); UserHome = $UserHome } | ConvertTo-Json | Set-Content -LiteralPath $ConfigPath -Encoding UTF8
    $ps  = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $act = New-ScheduledTaskAction -Execute $ps -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$target`" -Auto"
    $tri = New-ScheduledTaskTrigger -Weekly -DaysOfWeek $Day -At ([DateTime]::Today.AddHours($Hour))
    $pri = New-ScheduledTaskPrincipal -UserId ([Security.Principal.WindowsIdentity]::GetCurrent().Name) -LogonType Interactive -RunLevel Highest
    $set = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 2)
    Register-ScheduledTask -TaskName $TaskName -Action $act -Trigger $tri -Principal $pri -Settings $set -Force | Out-Null
}

function Unregister-Weekly {
    if (Get-WeeklyTask) { Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false }
    # 이 스크립트가 만든 파일만 지운다. 설치 폴더에서 실행 중이면 남겨 둔다.
    if ($PSScriptRoot -ne $InstallDir) {
        foreach ($p in (Join-Path $InstallDir 'CDriveCleaner.ps1'), $ConfigPath) { if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force } }
    }
}

if ($LibOnly) { return }

# ---------------------------------------------------------------- 자동 정리
if ($Auto) {
    $cfg = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $UserHome = $cfg.UserHome
    New-Item -ItemType Directory -Path $LogDir -Force | Out-Null
    $log = Join-Path $LogDir ('auto-{0:yyyyMMdd-HHmmss}.log' -f (Get-Date))
    $a = (Get-Drive).AvailableFreeSpace
    $lines = @()
    foreach ($it in @(Get-CleanItems | Where-Object { $_.Auto -and $cfg.Items -contains $_.Id })) {
        try { $r = Invoke-CleanItem $it; $lines += ('{0}: {1} 정리, {2}개 건너뜀 {3}' -f $it.Name, (Format-Size $r.Bytes), $r.Skipped, $r.Note) }
        catch { $lines += ('{0}: 실패 - {1}' -f $it.Name, $_.Exception.Message) }
    }
    $b = (Get-Drive).AvailableFreeSpace
    $lines += ('남은 공간: {0} -> {1}' -f (Format-Size $a), (Format-Size $b))
    $lines | Set-Content -LiteralPath $log -Encoding UTF8
    Get-ChildItem -LiteralPath $LogDir -Filter 'auto-*.log' | Sort-Object Name -Descending | Select-Object -Skip 10 | Remove-Item -Force
    return
}

# ---------------------------------------------------------------- 화면
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$Caption = 'C드라이브 정리'
function Show-Box($Text, $Buttons = 'OK', $Icon = 'Information') {
    if ($script:Win) { return [Windows.MessageBox]::Show($script:Win, $Text, $Caption, $Buttons, $Icon) }
    return [Windows.MessageBox]::Show($Text, $Caption, $Buttons, $Icon)
}

try {

if (-not (Test-Admin) -and -not $Elevated) {
    $exe  = (Get-Process -Id $PID).Path
    $argv = "-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File `"$PSCommandPath`" -Elevated -UserHome `"$($UserHome.TrimEnd('\'))`""
    try { Start-Process -FilePath $exe -ArgumentList $argv -Verb RunAs -WindowStyle Hidden; return }
    catch { }   # 승인을 거절하면 일반 권한으로 계속
}
$IsAdmin = Test-Admin

[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="C드라이브 정리" Width="860" Height="760" MinWidth="640" MinHeight="560"
        WindowStartupLocation="CenterScreen" Background="#F3F3F3" Foreground="#1B1B1B"
        FontFamily="Malgun Gothic, Segoe UI" FontSize="14" UseLayoutRounding="True">
  <Window.Resources>
    <Style x:Key="Focus"><Setter Property="Control.Template"><Setter.Value><ControlTemplate>
      <Rectangle Margin="-3" Stroke="#1B1B1B" StrokeThickness="2" RadiusX="7" RadiusY="7"/></ControlTemplate></Setter.Value></Setter></Style>
    <Style TargetType="Button">
      <Setter Property="Background" Value="#FFFFFF"/><Setter Property="Foreground" Value="#1B1B1B"/>
      <Setter Property="BorderBrush" Value="#8A8A8A"/><Setter Property="Padding" Value="16,0"/>
      <Setter Property="MinHeight" Value="36"/><Setter Property="FocusVisualStyle" Value="{StaticResource Focus}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="5" Padding="{TemplateBinding Padding}">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Opacity" Value="0.88"/></Trigger>
          <Trigger Property="IsPressed" Value="True"><Setter TargetName="B" Property="Opacity" Value="0.72"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Background" Value="#E3E3E3"/><Setter TargetName="B" Property="BorderBrush" Value="#C8C8C8"/><Setter Property="Foreground" Value="#6B6B6B"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Primary" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="#005FB8"/><Setter Property="BorderBrush" Value="#005FB8"/><Setter Property="Foreground" Value="#FFFFFF"/><Setter Property="FontWeight" Value="Bold"/>
    </Style>
    <Style x:Key="Nav" TargetType="RadioButton">
      <Setter Property="Foreground" Value="#5A5A5A"/><Setter Property="FocusVisualStyle" Value="{StaticResource Focus}"/><Setter Property="Margin" Value="0,0,24,0"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RadioButton">
        <Border x:Name="B" Background="Transparent" BorderThickness="0,0,0,3" BorderBrush="Transparent" Padding="0,8">
          <ContentPresenter/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter Property="Foreground" Value="#1B1B1B"/></Trigger>
          <Trigger Property="IsChecked" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="#005FB8"/><Setter Property="Foreground" Value="#1B1B1B"/><Setter Property="FontWeight" Value="Bold"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
  </Window.Resources>
  <Grid>
    <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
    <StackPanel Margin="24,20,24,12">
      <DockPanel>
        <TextBlock x:Name="Total" DockPanel.Dock="Right" VerticalAlignment="Bottom" Foreground="#5A5A5A" Margin="12,0,0,5"/>
        <TextBlock x:Name="Free" FontSize="28" FontWeight="Bold"/>
      </DockPanel>
      <Border Height="14" CornerRadius="7" Background="#D5D5D5" Margin="0,10,0,8">
        <Grid x:Name="Gauge"><Grid.ColumnDefinitions><ColumnDefinition Width="1*"/><ColumnDefinition Width="1*"/></Grid.ColumnDefinitions>
          <Border x:Name="Used" CornerRadius="7" Background="#005FB8"/></Grid>
      </Border>
      <TextBlock x:Name="Notice" TextWrapping="Wrap" Foreground="#9A4A00" Visibility="Collapsed"/>
    </StackPanel>
    <StackPanel Grid.Row="1" Orientation="Horizontal" Margin="24,0">
      <RadioButton x:Name="NavClean" Style="{StaticResource Nav}" GroupName="N" IsChecked="True">정리</RadioButton>
      <RadioButton x:Name="NavBig" Style="{StaticResource Nav}" GroupName="N">큰 파일</RadioButton>
      <RadioButton x:Name="NavAuto" Style="{StaticResource Nav}" GroupName="N">자동 정리</RadioButton>
    </StackPanel>
    <Border Grid.Row="2" Background="#FFFFFF" BorderBrush="#D5D5D5" BorderThickness="0,1">
      <Grid>
        <ScrollViewer x:Name="PageClean" VerticalScrollBarVisibility="Auto" Focusable="False"><StackPanel x:Name="List" Margin="24,4,24,20"/></ScrollViewer>
        <DockPanel x:Name="PageBig" Margin="24,16" Visibility="Collapsed">
          <DockPanel DockPanel.Dock="Top" Margin="0,0,0,12">
            <Button x:Name="BtnReveal" DockPanel.Dock="Right" IsEnabled="False" Margin="8,0,0,0">폴더 열기</Button>
            <Button x:Name="BtnBig" DockPanel.Dock="Right" Margin="12,0,0,0">큰 파일 찾기</Button>
            <TextBlock TextWrapping="Wrap" VerticalAlignment="Center" Foreground="#5A5A5A">500 MB 이상인 파일과 WSL·Docker 가상 디스크를 보여줘. 여기서는 아무것도 지우지 않아.</TextBlock>
          </DockPanel>
          <ListView x:Name="BigList" BorderBrush="#D5D5D5" ScrollViewer.HorizontalScrollBarVisibility="Auto">
            <ListView.ItemContainerStyle><Style TargetType="ListViewItem"><Setter Property="Padding" Value="4,7"/></Style></ListView.ItemContainerStyle>
            <ListView.View><GridView>
              <GridViewColumn Header="크기" Width="90" DisplayMemberBinding="{Binding Size}"/>
              <GridViewColumn Header="위치" Width="350" DisplayMemberBinding="{Binding Path}"/>
              <GridViewColumn Header="참고" Width="420" DisplayMemberBinding="{Binding Hint}"/>
            </GridView></ListView.View>
          </ListView>
        </DockPanel>
        <ScrollViewer x:Name="PageAuto" VerticalScrollBarVisibility="Auto" Visibility="Collapsed" Focusable="False">
          <StackPanel Margin="24,20" MaxWidth="640" HorizontalAlignment="Left">
            <TextBlock x:Name="AutoState" FontSize="18" FontWeight="Bold" TextWrapping="Wrap"/>
            <TextBlock x:Name="AutoNext" Foreground="#5A5A5A" Margin="0,4,0,20" TextWrapping="Wrap"/>
            <StackPanel Orientation="Horizontal">
              <TextBlock VerticalAlignment="Center" Margin="0,0,8,0">매주</TextBlock>
              <ComboBox x:Name="Day" Width="100" Height="36" VerticalContentAlignment="Center" AutomationProperties.Name="요일"/>
              <ComboBox x:Name="Hour" Width="100" Height="36" VerticalContentAlignment="Center" Margin="8,0" AutomationProperties.Name="시각"/>
              <Button x:Name="BtnAutoOn" Style="{StaticResource Primary}">자동 정리 켜기</Button>
              <Button x:Name="BtnAutoOff" Margin="8,0,0,0">끄기</Button>
            </StackPanel>
            <TextBlock Margin="0,20,0,4" FontWeight="Bold">켤 때 저장되는 항목</TextBlock>
            <TextBlock x:Name="AutoItems" TextWrapping="Wrap" LineHeight="22"/>
            <TextBlock Margin="0,12,0,0" TextWrapping="Wrap" LineHeight="22" Foreground="#5A5A5A">정리 탭에서 체크한 항목을 그대로 써. 휴지통과 DISM은 자동 정리에서 항상 빠져. 로그인한 상태에서 실행되고, 그 시간에 PC가 꺼져 있었으면 다음에 켰을 때 실행돼.</TextBlock>
            <TextBlock Margin="0,20,0,4" FontWeight="Bold">마지막 자동 정리 기록</TextBlock>
            <TextBlock x:Name="AutoLog" TextWrapping="Wrap" LineHeight="22" Foreground="#5A5A5A"/>
          </StackPanel>
        </ScrollViewer>
      </Grid>
    </Border>
    <Grid Grid.Row="3" Margin="24,14">
      <Grid.ColumnDefinitions><ColumnDefinition/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <StackPanel VerticalAlignment="Center" Margin="0,0,16,0">
        <TextBlock x:Name="Status" TextWrapping="Wrap" AutomationProperties.LiveSetting="Polite"/>
        <ProgressBar x:Name="Bar" Height="4" Margin="0,8,0,0" Foreground="#005FB8" Background="#D5D5D5" BorderThickness="0" Visibility="Hidden"/>
      </StackPanel>
      <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
        <Button x:Name="BtnCancel" Visibility="Collapsed">중지</Button>
        <Button x:Name="BtnScan" Margin="8,0,0,0">다시 검사</Button>
        <Button x:Name="BtnClean" Style="{StaticResource Primary}" Margin="8,0,0,0" MinWidth="150">정리하기</Button>
      </StackPanel>
    </Grid>
  </Grid>
</Window>
'@
$Win = [Windows.Markup.XamlReader]::Load((New-Object Xml.XmlNodeReader $xaml))
$UI = @{}
foreach ($n in 'Total','Free','Gauge','Used','Notice','NavClean','NavBig','NavAuto','PageClean','List','PageBig','BtnReveal','BtnBig','BigList','PageAuto',
               'AutoState','AutoNext','Day','Hour','BtnAutoOn','BtnAutoOff','AutoItems','AutoLog','Status','Bar','BtnCancel','BtnScan','BtnClean') { $UI[$n] = $Win.FindName($n) }

function Get-Brush($c) { return (New-Object Windows.Media.BrushConverter).ConvertFromString($c) }

$Items = @(Get-CleanItems)
$Rows  = @{}     # Id -> Check, Size, Note, Bytes
$State = @{ Busy = $false; Job = $null; Mode = ''; FreeBefore = 0 }

function Update-Drive {
    $d = Get-Drive
    $pct = 100.0 * $d.AvailableFreeSpace / $d.TotalSize
    $UI.Free.Text  = "$(Format-Size $d.AvailableFreeSpace) 남음"
    $UI.Total.Text = '{0} 전체 {1} 중 {2:N0}% 사용' -f $Sys, (Format-Size $d.TotalSize), (100 - $pct)
    $UI.Gauge.ColumnDefinitions[0].Width = New-Object Windows.GridLength((100 - $pct), 'Star')
    $UI.Gauge.ColumnDefinitions[1].Width = New-Object Windows.GridLength($pct, 'Star')
    $c = '#005FB8'; if ($pct -lt 10) { $c = '#C42B1C' }
    $UI.Used.Background = Get-Brush $c
}

function Get-CheckedIds { return @($Items | Where-Object { $Rows[$_.Id].Check.IsChecked } | ForEach-Object { $_.Id }) }

function Update-Selection {
    $sum = [long]0; $ids = Get-CheckedIds
    foreach ($i in $ids) { if ($Rows[$i].Bytes -gt 0) { $sum += $Rows[$i].Bytes } }
    $label = '정리하기'; if ($sum -gt 0) { $label = "약 $(Format-Size $sum) 정리하기" }
    $UI.BtnClean.Content = $label
    $UI.BtnClean.IsEnabled = (-not $State.Busy) -and $ids.Count -gt 0
    $names = @($Items | Where-Object { $_.Auto -and $ids -contains $_.Id } | ForEach-Object { $_.Name })
    $UI.AutoItems.Text = $(if ($names.Count) { $names -join ', ' } else { '선택한 항목이 없어. 정리 탭에서 먼저 골라줘.' })
    $UI.BtnAutoOn.IsEnabled = (-not $State.Busy) -and $IsAdmin -and (-not (Test-OtherAccount)) -and $names.Count -gt 0
}

function Set-Busy([bool]$b) {
    $State.Busy = $b
    foreach ($r in $Rows.Values) { $r.Check.IsEnabled = (-not $b) -and $r.Allowed }
    $UI.BtnScan.IsEnabled = -not $b; $UI.BtnBig.IsEnabled = -not $b
    $UI.BtnCancel.IsEnabled = $true
    $UI.BtnCancel.Visibility = $(if ($b) { 'Visible' } else { 'Collapsed' })
    $UI.Bar.Visibility = $(if ($b) { 'Visible' } else { 'Hidden' })
    Update-Selection
}

function Update-Auto {
    $t = $null; try { $t = Get-WeeklyTask } catch { }
    $UI.BtnAutoOff.IsEnabled = [bool]$t -and $IsAdmin
    if ($t) {
        $UI.AutoState.Text = '주간 자동 정리가 켜져 있어'
        $next = $null; try { $next = ($t | Get-ScheduledTaskInfo).NextRunTime } catch { }
        $UI.AutoNext.Text = $(if ($next) { '다음 실행: {0:yyyy-MM-dd HH:mm}. 요일이나 항목을 바꾸려면 다시 켜기를 눌러.' -f $next } else { '요일이나 항목을 바꾸려면 다시 켜기를 눌러.' })
        $UI.BtnAutoOn.Content = '이 설정으로 다시 켜기'
    } else {
        $UI.AutoState.Text = '주간 자동 정리가 꺼져 있어'
        $UI.AutoNext.Text = '요일과 시각을 고르고 켜면 창 없이 알아서 정리해.'
        if (-not $IsAdmin) { $UI.AutoNext.Text = '관리자 권한으로 다시 실행해야 켤 수 있어.' }
        elseif (Test-OtherAccount) { $UI.AutoNext.Text = '지금 로그인한 계정이 관리자가 아니라서 자동 정리는 켤 수 없어.' }
        $UI.BtnAutoOn.Content = '자동 정리 켜기'
    }
    $last = Get-ChildItem -LiteralPath $LogDir -Filter 'auto-*.log' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
    $UI.AutoLog.Text = $(if ($last) { ('{0:yyyy-MM-dd HH:mm}' -f $last.LastWriteTime) + "`n" + (Get-Content -LiteralPath $last.FullName -Raw -Encoding UTF8).Trim() } else { '아직 없음' })
}

# --- 항목 목록
$group = ''
foreach ($it in $Items) {
    if ($it.Group -ne $group) {
        $group = $it.Group
        $h = New-Object Windows.Controls.TextBlock -Property @{ Text = $group; FontWeight = 'Bold'; FontSize = 16; Margin = '0,18,0,4' }
        [void]$UI.List.Children.Add($h)
    }
    $g = New-Object Windows.Controls.Grid
    $g.ColumnDefinitions.Add((New-Object Windows.Controls.ColumnDefinition))
    $g.ColumnDefinitions.Add((New-Object Windows.Controls.ColumnDefinition -Property @{ Width = 'Auto' }))
    $s = New-Object Windows.Controls.StackPanel
    $t = New-Object Windows.Controls.TextBlock -Property @{ Text = $it.Name; TextWrapping = 'Wrap' }
    $d = New-Object Windows.Controls.TextBlock -Property @{ Text = $it.Desc; TextWrapping = 'Wrap'; FontSize = 12; Foreground = (Get-Brush '#5A5A5A'); Margin = '0,2,0,0' }
    [void]$s.Children.Add($t); [void]$s.Children.Add($d)
    $z = New-Object Windows.Controls.TextBlock -Property @{ Text = '-'; FontWeight = 'Bold'; Margin = '16,0,0,0'; VerticalAlignment = 'Center'; TextAlignment = 'Right' }
    [Windows.Controls.Grid]::SetColumn($z, 1)
    [void]$g.Children.Add($s); [void]$g.Children.Add($z)
    $c = New-Object Windows.Controls.CheckBox -Property @{ Content = $g; HorizontalContentAlignment = 'Stretch'; VerticalContentAlignment = 'Center'; Padding = '10,8,0,8' }
    [Windows.Automation.AutomationProperties]::SetName($c, $it.Name)
    $ok = $IsAdmin -or -not $it.Admin
    if ($it.Id -eq 'recycle' -and (Test-OtherAccount)) { $ok = $false }
    $c.IsEnabled = $ok; $c.IsChecked = $ok -and $it.On
    if (-not $ok) { $d.Text = '관리자 권한으로 실행해야 정리할 수 있음'; if ($it.Id -eq 'recycle') { $d.Text = '다른 관리자 계정으로 실행 중이라 비울 수 없음' } }
    $c.Add_Click({ Update-Selection })
    $Rows[$it.Id] = @{ Check = $c; Size = $z; Note = $d; Desc = $d.Text; Bytes = [long]0; Allowed = $ok }
    [void]$UI.List.Children.Add($c)
}

# --- 백그라운드 작업: 화면이 멈추지 않도록 별도 실행 공간에서 돌리고 큐로 결과를 받는다
$Queue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[object]'
$Work = {
    param($Path, $UserHomeArg, $Mode, $Ids, $Q)
    try {
        . $Path -LibOnly -UserHome $UserHomeArg
        if ($Mode -eq 'big') {
            $Q.Enqueue(@{ T = 'big'; Rows = @(Get-BigRows) })
        } else {
            $list = @(Get-CleanItems)
            if ($Mode -eq 'clean') { $list = @($list | Where-Object { $Ids -contains $_.Id }) }
            $n = 0
            foreach ($it in $list) {
                if ([CdcFs]::Cancel) { break }
                $Q.Enqueue(@{ T = 'step'; Name = $it.Name; Kind = $it.Kind; N = $n; Of = $list.Count }); $n++
                try {
                    if ($Mode -eq 'scan') {
                        $b = [long]-1; if ($it.Kind -ne 'dism') { $b = (Invoke-Files $it $false).Bytes }
                        $Q.Enqueue(@{ T = 'size'; Id = $it.Id; Bytes = $b })
                    } else {
                        $r = Invoke-CleanItem $it
                        $Q.Enqueue(@{ T = 'cleaned'; Id = $it.Id; Bytes = $r.Bytes; Skipped = $r.Skipped; Note = $r.Note })
                    }
                } catch { $Q.Enqueue(@{ T = 'fail'; Id = $it.Id; Msg = $_.Exception.Message }) }
            }
        }
    } catch { $Q.Enqueue(@{ T = 'fatal'; Msg = $_.Exception.Message }) }
    $Q.Enqueue(@{ T = 'done'; Canceled = [CdcFs]::Cancel })
}

function Start-Work($Mode, $Ids) {
    [CdcFs]::Cancel = $false
    $State.Mode = $Mode; $State.Freed = [long]0; $State.Problems = 0; $State.FreeBefore = (Get-Drive).AvailableFreeSpace
    Set-Busy $true
    $UI.Bar.IsIndeterminate = ($Mode -eq 'big'); $UI.Bar.Value = 0
    $ps = [PowerShell]::Create()
    [void]$ps.AddScript($Work.ToString()).AddArgument($PSCommandPath).AddArgument($UserHome).AddArgument($Mode).AddArgument($Ids).AddArgument($Queue)
    $State.Job = $ps
    [void]$ps.BeginInvoke()
}

function Receive-Work($e) {
    switch ($e.T) {
        'step' {
            $UI.Status.Text = $(if ($State.Mode -eq 'scan') { "검사 중: $($e.Name)" } else { "정리 중: $($e.Name)" })
            $UI.Bar.Maximum = $e.Of; $UI.Bar.Value = $e.N
            $UI.Bar.IsIndeterminate = ($e.Kind -eq 'dism' -and $State.Mode -eq 'clean')
        }
        'size' {
            $r = $Rows[$e.Id]; $r.Bytes = $e.Bytes; $r.Note.Text = $r.Desc
            $r.Size.Text = $(if ($e.Bytes -lt 0) { '실행해야 알 수 있음' } else { Format-Size $e.Bytes })
            Update-Selection
        }
        'cleaned' {
            $r = $Rows[$e.Id]; $State.Freed += $e.Bytes; $r.Bytes = [long]0
            $r.Size.Text = "$(Format-Size $e.Bytes) 정리됨"
            if ($e.Note) { $r.Note.Text = $e.Note; if ($e.Bytes -eq 0) { $r.Size.Text = '건너뜀'; $State.Problems++ } }
            elseif ($e.Skipped) { $r.Note.Text = "사용 중이거나 잠긴 항목 $($e.Skipped)개는 남겨 둠" }
        }
        'fail'  { $r = $Rows[$e.Id]; $r.Size.Text = '실패'; $r.Note.Text = $e.Msg; $State.Problems++ }
        'fatal' { $State.Fatal = $e.Msg }
        'big'   { $UI.BigList.ItemsSource = @($e.Rows); $State.BigCount = @($e.Rows).Count }
        'done'  {
            $State.Job.Dispose(); $State.Job = $null
            Update-Drive; Set-Busy $false
            if ($State.Fatal) { $UI.Status.Text = "작업 실패: $($State.Fatal)"; $State.Fatal = $null; return }
            if ($State.Mode -eq 'scan') { $UI.Status.Text = '검사 끝. 지울 항목을 골라줘.' }
            elseif ($State.Mode -eq 'big') { $UI.Status.Text = "큰 항목 $($State.BigCount)개를 찾았어." }
            else {
                $UI.Status.Text = '{0} 정리했어. 남은 공간 {1} → {2}' -f (Format-Size $State.Freed), (Format-Size $State.FreeBefore), (Format-Size (Get-Drive).AvailableFreeSpace)
                if ($State.Problems) { $UI.Status.Text += ". 확인할 항목 $($State.Problems)개는 목록에 표시했어." }
            }
            if ($e.Canceled) { $UI.Status.Text = '중지했어. ' + $UI.Status.Text }
        }
    }
}

$Timer = New-Object Windows.Threading.DispatcherTimer
$Timer.Interval = [TimeSpan]::FromMilliseconds(120)
$Timer.Add_Tick({
    $e = $null
    while ($Queue.TryDequeue([ref]$e)) { Receive-Work $e }
    if ($State.Busy -and $State.Mode -eq 'big') { $UI.Status.Text = '큰 파일 찾는 중: {0:N0}개 확인' -f [CdcFs]::Scanned }
})

# --- 버튼
$ShowPage = {
    $UI.PageClean.Visibility = $(if ($UI.NavClean.IsChecked) { 'Visible' } else { 'Collapsed' })
    $UI.PageBig.Visibility   = $(if ($UI.NavBig.IsChecked)   { 'Visible' } else { 'Collapsed' })
    $UI.PageAuto.Visibility  = $(if ($UI.NavAuto.IsChecked)  { 'Visible' } else { 'Collapsed' })
    $v = $(if ($UI.NavClean.IsChecked) { 'Visible' } else { 'Collapsed' })
    $UI.BtnScan.Visibility = $v; $UI.BtnClean.Visibility = $v
}
foreach ($n in 'NavClean', 'NavBig', 'NavAuto') { $UI[$n].Add_Checked($ShowPage) }
$UI.BtnScan.Add_Click({ Start-Work 'scan' @() })
$UI.BtnBig.Add_Click({ Start-Work 'big' @() })
$UI.BtnCancel.Add_Click({ [CdcFs]::Cancel = $true; $UI.BtnCancel.IsEnabled = $false; $UI.Status.Text = '지금 처리 중인 항목까지만 하고 멈출게.' })
$UI.BtnClean.Add_Click({
    $ids = Get-CheckedIds
    $names = @($Items | Where-Object { $ids -contains $_.Id } | ForEach-Object { '- ' + $_.Name })
    $msg = "아래 항목을 영구 삭제할게. 되돌릴 수 없어.`n`n" + ($names -join "`n")
    if ($ids -contains 'dism') { $msg += "`n`nDISM은 10분 넘게 걸릴 수 있고 시작하면 멈출 수 없어." }
    if ((Show-Box $msg 'OKCancel' 'Warning') -eq 'OK') { Start-Work 'clean' $ids }
})
$UI.BigList.Add_SelectionChanged({ $UI.BtnReveal.IsEnabled = ($UI.BigList.SelectedItem -ne $null) })
$Reveal = { if ($UI.BigList.SelectedItem) { Start-Process explorer.exe -ArgumentList "/select,`"$($UI.BigList.SelectedItem.Path)`"" } }
$UI.BtnReveal.Add_Click($Reveal)
$UI.BigList.Add_MouseDoubleClick($Reveal)

$DayNames = '일요일', '월요일', '화요일', '수요일', '목요일', '금요일', '토요일'
foreach ($n in $DayNames) { [void]$UI.Day.Items.Add($n) }
foreach ($n in 0..23) { [void]$UI.Hour.Items.Add(('{0:00}:00' -f $n)) }
$UI.Day.SelectedIndex = 0; $UI.Hour.SelectedIndex = 13
$UI.BtnAutoOn.Add_Click({
    try {
        $ids = @($Items | Where-Object { $_.Auto -and $Rows[$_.Id].Check.IsChecked } | ForEach-Object { $_.Id })
        Register-Weekly $ids ([DayOfWeek]$UI.Day.SelectedIndex) $UI.Hour.SelectedIndex
        $UI.Status.Text = '매주 {0} {1}에 자동으로 정리할게.' -f $UI.Day.SelectedItem, $UI.Hour.SelectedItem
    } catch { [void](Show-Box "자동 정리를 켜지 못했어.`n`n$($_.Exception.Message)" 'OK' 'Error') }
    Update-Auto
})
$UI.BtnAutoOff.Add_Click({
    try { Unregister-Weekly; $UI.Status.Text = '자동 정리를 껐어.' }
    catch { [void](Show-Box "자동 정리를 끄지 못했어.`n`n$($_.Exception.Message)" 'OK' 'Error') }
    Update-Auto
})

$Win.Add_ContentRendered({ $Timer.Start(); Start-Work 'scan' @() })
$Win.Add_Closing({
    param($s, $e)
    if ($State.Busy -and $State.Mode -eq 'clean') {
        $e.Cancel = $true
        [void](Show-Box '정리 중이야. 중지를 누르거나 끝난 뒤에 닫아줘.')
    } else { [CdcFs]::Cancel = $true; $Timer.Stop() }
})

if (-not $IsAdmin) { $UI.Notice.Text = '관리자 권한 없이 실행 중이라 윈도우 시스템 항목은 정리할 수 없어. 모두 정리하려면 창을 닫고 다시 실행해서 승인 창에서 예를 눌러.'; $UI.Notice.Visibility = 'Visible' }
elseif (Test-OtherAccount) { $UI.Notice.Text = "다른 관리자 계정으로 승인했어. 임시파일과 캐시는 $UserHome 기준으로 정리해."; $UI.Notice.Visibility = 'Visible' }
Update-Drive; Update-Auto; Update-Selection
[void]$Win.ShowDialog()

} catch {
    [void](Show-Box "실행 중 문제가 생겼어.`n`n$($_.Exception.Message)`n$($_.InvocationInfo.PositionMessage)" 'OK' 'Error')
}
