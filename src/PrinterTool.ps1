<#
.SYNOPSIS
    Lenovo LJ2400 打印机离线安装与状态检测工具。

.DESCRIPTION
    在 Windows 10 / 11 上离线安装 Lenovo LJ2400 激光打印机驱动，并检测
    打印机的 USB 连接、型号识别、驱动安装、打印队列与默认打印机状态。
    驱动文件随工具一起分发，安装过程无需联网。

.PARAMETER Check
    仅检测状态并输出文本，不显示图形界面。

.PARAMETER Install
    静默安装（需要管理员权限），安装完成后输出结果，适用于批量部署。

.PARAMETER Uninstall
    卸载打印队列与驱动库中的驱动包（需要管理员权限）。

.EXAMPLE
    .\PrinterTool.ps1
    以图形界面启动。

.EXAMPLE
    .\PrinterTool.ps1 -Check
    输出当前打印机状态。

.EXAMPLE
    .\PrinterTool.ps1 -Install
    静默安装驱动并创建打印队列。

.EXAMPLE
    .\PrinterTool.ps1 -Uninstall
    卸载打印队列与驱动包。

.NOTES
    项目主页 : https://github.com/ahjy51/-Lenovo-LJ2400-
    许可证   : MIT（driver 目录内的厂商驱动文件版权归联想所有）
    版本     : 1.4
#>
#requires -Version 5.1
[CmdletBinding()]
param([switch]$Check, [switch]$Install, [switch]$Uninstall)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- 配置
$ToolVersion   = '1.4'
$ModelName     = 'Lenovo LJ2400'
$UsbVidPid     = 'VID_17EF&PID_540F'
$UsbPrintModel = 'LenovoLJ2400'

$Root              = $PSScriptRoot
$script:LogBox     = $null
$script:ChkDefault = $null
$script:Busy       = $false

# ============================================================ 原生 PnP 查询
# WMI / Get-PnpDevice 在本机上查询单个设备即需 2~5 秒，会长时间冻结界面，
# 因此改用 cfgmgr32 直接查询，耗时 < 10ms。
$script:PnpCode = @'
using System;
using System.Runtime.InteropServices;

public static class NativePnp
{
    [DllImport("cfgmgr32.dll", CharSet = CharSet.Unicode)]
    private static extern int CM_Locate_DevNodeW(out uint pdnDevInst, string pDeviceID, uint ulFlags);

    [DllImport("cfgmgr32.dll")]
    private static extern int CM_Get_DevNode_Status(out uint pulStatus, out uint pulProblem, uint dnDevInst, uint ulFlags);

    public static int GetStatus(string deviceId, out uint status, out uint problem)
    {
        status = 0;
        problem = 0;
        uint devInst;
        int r = CM_Locate_DevNodeW(out devInst, deviceId, 0);
        if (r != 0) return r;
        return CM_Get_DevNode_Status(out status, out problem, devInst, 0);
    }
}
'@
$script:PnpNative = $false

function Initialize-Pnp {
    try {
        Add-Type -TypeDefinition $script:PnpCode -Language CSharp -ErrorAction Stop
        $script:PnpNative = $true
    } catch {
        $script:PnpNative = $false
    }
}

# 返回 $null 表示设备不存在
function Get-DevNodeState {
    param([string]$DeviceId)
    if ([string]::IsNullOrWhiteSpace($DeviceId)) { return $null }

    if ($script:PnpNative) {
        $st = 0; $pb = 0
        $r = [NativePnp]::GetStatus($DeviceId, [ref]$st, [ref]$pb)
        if ($r -ne 0) { return $null }
        return [pscustomobject]@{
            Present     = $true
            Started     = (($st -band 0x8) -ne 0)
            HasProblem  = (($st -band 0x400) -ne 0)
            Problem     = $pb
            Status      = $(if (($st -band 0x400) -ne 0) { 'Problem' } elseif (($st -band 0x8) -ne 0) { 'OK' } else { 'Stopped' })
        }
    }

    # 兜底：慢速路径
    $d = Get-PnpDevice -InstanceId $DeviceId -ErrorAction SilentlyContinue
    if (-not $d) { return $null }
    return [pscustomobject]@{ Present = $true; Started = ($d.Status -eq 'OK'); HasProblem = ($d.Status -ne 'OK'); Problem = 0; Status = [string]$d.Status }
}

function Test-DevNodePresent {
    param([string]$DeviceId)
    return ($null -ne (Get-DevNodeState -DeviceId $DeviceId))
}

# ============================================================ 快速设备识别
function Get-UsbDeviceId {
    $base = 'HKLM:\SYSTEM\CurrentControlSet\Enum\USB\' + $UsbVidPid
    if (-not (Test-Path $base)) { return $null }
    $inst = Get-ChildItem $base -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $inst) { return $null }
    return ('USB\' + $UsbVidPid + '\' + $inst.PSChildName)
}

function Get-PrinterNodeInfo {
    $base = 'HKLM:\SYSTEM\CurrentControlSet\Enum\USBPRINT'
    if (-not (Test-Path $base)) { return $null }
    $key = Get-ChildItem $base -ErrorAction SilentlyContinue |
           Where-Object { $_.PSChildName -like ($UsbPrintModel + '*') } | Select-Object -First 1
    if (-not $key) { return $null }
    $sub = Get-ChildItem $key.PSPath -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $sub) { return $null }
    $port = ''
    if ($sub.PSChildName -match '(USB\d+)$') { $port = $Matches[1] }
    return [pscustomobject]@{
        DeviceId = 'USBPRINT\' + $key.PSChildName + '\' + $sub.PSChildName
        Port     = $port
    }
}

function Test-ModelNodePresent {
    $n = Get-PrinterNodeInfo
    if (-not $n) { return $false }
    return (Test-DevNodePresent -DeviceId $n.DeviceId)
}

# ============================================================ 基础函数
function Test-Admin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $pr = New-Object Security.Principal.WindowsPrincipal($id)
    return $pr.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Write-Log {
    param([string]$Text)
    $line = '[' + (Get-Date -Format 'HH:mm:ss') + '] ' + $Text
    if ($null -ne $script:LogBox) {
        # 不使用 DoEvents：它会在事件处理过程中派发消息，导致重入与卡顿
        $script:LogBox.AppendText($line + "`r`n")
        $script:LogBox.SelectionStart = $script:LogBox.TextLength
        $script:LogBox.ScrollToCaret()
        $script:LogBox.Refresh()
    }
    Write-Host $line
}

function Get-ArchInfo {
    if ([Environment]::Is64BitOperatingSystem) {
        return [pscustomobject]@{ Arch = 'x64'; Inf = 'LENLJB0A.INF' }
    }
    return [pscustomobject]@{ Arch = 'x86'; Inf = 'LENLJ10A.INF' }
}

function Get-DefaultPrinterName {
    try {
        $dev = (Get-ItemProperty 'HKCU:\Software\Microsoft\Windows NT\CurrentVersion\Windows' -Name Device -ErrorAction Stop).Device
        if ($dev) { return ([string]$dev).Split(',')[0] }
    } catch { }
    return ''
}

# ============================================================ 状态采集
function Get-StatusInfo {
    $info = [pscustomobject]@{
        UsbPresent = $false
        UsbStatus  = ''
        ModelOk    = $false
        Port       = ''
        DriverOk   = $false
        QueueOk    = $false
        QueueStatus = ''
        JobCount   = 0
        IsDefault  = $false
    }

    $usbId = Get-UsbDeviceId
    if ($usbId) {
        $st = Get-DevNodeState -DeviceId $usbId
        if ($st) {
            $info.UsbPresent = $true
            $info.UsbStatus  = $st.Status
        }
    }

    $node = Get-PrinterNodeInfo
    if ($node) {
        if (Test-DevNodePresent -DeviceId $node.DeviceId) { $info.ModelOk = $true }
        $info.Port = $node.Port
    }

    if (Get-PrinterDriver -Name $ModelName -ErrorAction SilentlyContinue) { $info.DriverOk = $true }

    $q = Get-Printer -Name $ModelName -ErrorAction SilentlyContinue
    if ($q) {
        $info.QueueOk     = $true
        $info.QueueStatus = [string]$q.PrinterStatus
        $info.JobCount    = [int]$q.JobCount
        if ([string]::IsNullOrWhiteSpace($info.Port)) { $info.Port = [string]$q.PortName }
    }

    if ((Get-DefaultPrinterName) -eq $ModelName) { $info.IsDefault = $true }

    return $info
}

# ============================================================ 核心操作
function Reset-PrinterDevice {
    for ($i = 1; $i -le 3; $i++) {
        $usbId = Get-UsbDeviceId
        if (-not $usbId -or -not (Test-DevNodePresent -DeviceId $usbId)) {
            Write-Log '  未找到 USB 设备，无法重新枚举'
            return $false
        }
        Write-Log ('  重新枚举设备（第 ' + $i + ' 次）...')
        try { Disable-PnpDevice -InstanceId $usbId -Confirm:$false -ErrorAction Stop }
        catch { Write-Log ('    禁用失败: ' + $_.Exception.Message) }
        Start-Sleep -Seconds 2
        try { Enable-PnpDevice -InstanceId $usbId -Confirm:$false -ErrorAction Stop }
        catch { Write-Log ('    启用失败: ' + $_.Exception.Message) }
        Start-Sleep -Seconds 3

        if (Test-ModelNodePresent) {
            Write-Log '  设备已正确识别'
            return $true
        }
    }

    $usbId = Get-UsbDeviceId
    if ($usbId -and -not (Test-DevNodePresent -DeviceId $usbId)) {
        try { Enable-PnpDevice -InstanceId $usbId -Confirm:$false -ErrorAction Stop; Start-Sleep -Seconds 2 } catch { }
    }
    return (Test-ModelNodePresent)
}

function Invoke-Install {
    $arch   = Get-ArchInfo
    $infDir = Join-Path $Root ('driver\' + $arch.Arch)
    $inf    = Join-Path $infDir $arch.Inf

    Write-Log ('系统架构: ' + $arch.Arch + ' / Windows ' + [Environment]::OSVersion.Version.ToString())
    if (-not (Test-Path $inf)) { throw ('安装包不完整，找不到驱动文件: ' + $inf) }

    Write-Log '检测打印机连接 ...'
    $usbId = Get-UsbDeviceId
    if (-not $usbId -or -not (Test-DevNodePresent -DeviceId $usbId)) {
        throw ('未检测到 Lenovo LJ2400 设备。请确认：' + "`r`n" +
               '   1) 打印机电源已打开；' + "`r`n" +
               '   2) USB 数据线已连接到本机（不是仅充电线）；' + "`r`n" +
               '   3) 可尝试更换一个 USB 接口后点击“刷新状态”。')
    }
    Write-Log '  已检测到 USB 设备'

    if (-not (Test-ModelNodePresent)) {
        Write-Log '系统尚未识别打印机型号，正在重新枚举 USB 设备 ...'
        $null = Reset-PrinterDevice
    }
    if (-not (Test-ModelNodePresent)) {
        Write-Log '提示: 仍未取得型号节点，将尝试强制安装驱动'
    } else {
        Write-Log '  型号节点已就绪'
    }

    Write-Log ('安装驱动: ' + $arch.Inf)
    $output = & pnputil.exe /add-driver $inf /install 2>&1
    foreach ($l in $output) {
        $t = [string]$l
        if ($t.Trim().Length -gt 0) { Write-Log ('  ' + $t.Trim()) }
    }
    Start-Sleep -Seconds 2

    $info = Get-StatusInfo
    if (-not $info.QueueOk) {
        Write-Log '创建打印队列 ...'
        if (-not (Get-PrinterDriver -Name $ModelName -ErrorAction SilentlyContinue)) {
            Add-PrinterDriver -Name $ModelName -ErrorAction Stop
            Write-Log '  已注册打印驱动'
        }
        $port = $info.Port
        if ([string]::IsNullOrWhiteSpace($port)) { $port = 'USB001' }
        Add-Printer -Name $ModelName -DriverName $ModelName -PortName $port -ErrorAction Stop
        Write-Log ('  已创建队列: ' + $ModelName + '  ->  ' + $port)
        Start-Sleep -Seconds 2
        $info = Get-StatusInfo
    } else {
        Write-Log '打印队列已存在，跳过创建'
    }

    $setDefault = $true
    if ($null -ne $script:ChkDefault) { $setDefault = [bool]$script:ChkDefault.Checked }
    if ($setDefault) {
        try {
            $w = Get-CimInstance -ClassName Win32_Printer -ErrorAction Stop |
                 Where-Object { $_.Name -eq $ModelName }
            if ($w) {
                $null = $w | Invoke-CimMethod -MethodName SetDefaultPrinter -ErrorAction Stop
                Write-Log '已设为默认打印机'
            }
        } catch {
            Write-Log ('设置默认打印机失败: ' + $_.Exception.Message)
        }
    }

    if (-not $info.QueueOk) { throw '驱动安装完成，但打印队列仍未创建，请查看上方日志。' }
    Write-Log '安装完成。'
    return $info
}

# 在驱动库中查找本机型对应的 oemXX.inf 发布名称
function Get-PrinterOemInf {
    $txt = ((& pnputil.exe /enum-drivers 2>&1) | Out-String)
    $blocks = [regex]::Split($txt, '(?:\r?\n\s*){2,}')
    foreach ($b in $blocks) {
        if ($b -match 'lenlj' -and $b -match '(oem\d+\.inf)') { return $Matches[1] }
    }
    return $null
}

function Invoke-Uninstall {
    $done = @()

    # 1) 删除打印队列
    if (Get-Printer -Name $ModelName -ErrorAction SilentlyContinue) {
        Write-Log ('删除打印队列: ' + $ModelName)
        Remove-Printer -Name $ModelName -ErrorAction Stop
        $done += '打印队列'
        Start-Sleep -Milliseconds 800
    } else {
        Write-Log '打印队列不存在，跳过'
    }

    # 2) 删除驱动库中的驱动包
    $hadDriver = [bool](Get-PrinterDriver -Name $ModelName -ErrorAction SilentlyContinue)
    $oem = Get-PrinterOemInf
    if ($oem) {
        Write-Log ('删除驱动包: ' + $oem)
        $out = & pnputil.exe /delete-driver $oem /uninstall /force 2>&1
        foreach ($l in $out) {
            $t = [string]$l
            if ($t.Trim().Length -gt 0) { Write-Log ('  ' + $t.Trim()) }
        }
    } elseif ($hadDriver) {
        Write-Log '驱动库中没有对应 INF，仅清理驱动注册项'
    } else {
        Write-Log '驱动未安装，跳过'
    }

    # 3) 重启打印后台服务。
    #    pnputil 删掉驱动包后，spooler 仍会缓存旧的驱动注册项，
    #    不刷新的话状态里会误报"已安装"，也会让后续卸载判断出错。
    if ($oem -or $hadDriver) {
        Write-Log '刷新打印后台服务 ...'
        Restart-Service -Name Spooler -Force -ErrorAction SilentlyContinue
        Start-Sleep -Seconds 3
    }

    # 4) 仍有残留注册项时，用打印管理接口再删一次
    if (Get-PrinterDriver -Name $ModelName -ErrorAction SilentlyContinue) {
        Write-Log '清理残留的驱动注册项 ...'
        try {
            Remove-PrinterDriver -Name $ModelName -ErrorAction Stop
            Write-Log '  已移除'
        } catch {
            Write-Log ('  未能移除: ' + $_.Exception.Message)
        }
        Start-Sleep -Milliseconds 800
    }

    # 5) 结果校验
    $info = Get-StatusInfo
    if ($info.QueueOk)  { throw '打印队列仍然存在，卸载未完成。' }
    if ($info.DriverOk) { throw '驱动仍然残留，卸载未完成（可重启后重试）。' }

    if ($hadDriver -or $oem) {
        $done += '驱动'
        Write-Log '卸载完成。'
    } else {
        Write-Log '没有需要卸载的内容。'
    }
    return $done
}

function Invoke-TestPage {
    $w = Get-CimInstance -ClassName Win32_Printer -ErrorAction Stop |
         Where-Object { $_.Name -eq $ModelName } | Select-Object -First 1
    if (-not $w) { throw '尚未安装打印队列，请先点击“一键安装驱动”。' }
    $r = $w | Invoke-CimMethod -MethodName PrintTestPage -ErrorAction Stop
    if ($r.ReturnValue -eq 0) {
        Write-Log '测试页已发送到打印机'
    } else {
        throw ('打印测试页失败，返回码 ' + $r.ReturnValue)
    }
}

# ============================================================ 界面
function Set-Row {
    param($Label, [string]$Text, [string]$Level)
    $Label.Text = $Text
    switch ($Level) {
        'Good'  { $Label.ForeColor = [System.Drawing.Color]::FromArgb(0, 140, 60) }
        'Warn'  { $Label.ForeColor = [System.Drawing.Color]::FromArgb(200, 120, 0) }
        'Bad'   { $Label.ForeColor = [System.Drawing.Color]::FromArgb(190, 30, 30) }
        default { $Label.ForeColor = [System.Drawing.Color]::FromArgb(70, 70, 70) }
    }
}

function Refresh-Ui {
    if ($script:Busy) { return }
    $script:Busy = $true
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try {
        $i = Get-StatusInfo

        if (-not $i.UsbPresent) {
            Set-Row $script:LblDevice '● 未检测到打印机' 'Bad'
        } elseif ($i.UsbStatus -ne 'OK') {
            Set-Row $script:LblDevice ('● 设备状态异常 (' + $i.UsbStatus + ')') 'Warn'
        } else {
            Set-Row $script:LblDevice '● 已连接' 'Good'
        }

        if ($i.ModelOk) {
            Set-Row $script:LblModel '● Lenovo LJ2400 已识别' 'Good'
        } elseif ($i.UsbPresent) {
            Set-Row $script:LblModel '● 未识别（安装时将自动重新枚举）' 'Warn'
        } else {
            Set-Row $script:LblModel '○ 未识别' 'Bad'
        }

        if ($i.DriverOk) { Set-Row $script:LblDriver '● 已安装' 'Good' }
        else             { Set-Row $script:LblDriver '● 未安装' 'Bad' }

        if ($i.QueueOk) {
            $txt = '● 已就绪 · 端口 ' + $i.Port + ' · 任务 ' + $i.JobCount
            if ($i.QueueStatus -and $i.QueueStatus -ne 'Normal') {
                Set-Row $script:LblQueue ($txt + ' · ' + $i.QueueStatus) 'Warn'
            } else {
                Set-Row $script:LblQueue $txt 'Good'
            }
        } else {
            Set-Row $script:LblQueue '● 未创建' 'Bad'
        }

        if ($i.IsDefault) { Set-Row $script:LblDefault '● 是' 'Good' }
        else              { Set-Row $script:LblDefault '○ 否' 'Dim' }

        # 按钮始终可点：设备未连接时点击会给出明确原因，
        # 而不是把用户锁在一个无法点击的灰色按钮上。
        if ($null -ne $script:BtnInstall) { $script:BtnInstall.Enabled = $true }
        if ($null -ne $script:BtnTest)    { $script:BtnTest.Enabled    = $true }

        Write-Log ('状态已更新 · 用时 ' + $sw.ElapsedMilliseconds + ' ms')
    } catch {
        Write-Log ('刷新状态失败: ' + $_.Exception.Message)
    } finally {
        $sw.Stop()
        $script:Busy = $false
    }
}

function Show-Gui {
    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing
    [System.Windows.Forms.Application]::EnableVisualStyles()

    $fN = New-Object System.Drawing.Font('Microsoft YaHei UI', 9)
    $fB = New-Object System.Drawing.Font('Microsoft YaHei UI', 9, [System.Drawing.FontStyle]::Bold)
    $fT = New-Object System.Drawing.Font('Microsoft YaHei UI', 13, [System.Drawing.FontStyle]::Bold)
    $fS = New-Object System.Drawing.Font('Microsoft YaHei UI', 8)

    $form = New-Object System.Windows.Forms.Form
    $form.Text            = 'Lenovo LJ2400 打印机工具  v' + $ToolVersion
    $form.ClientSize      = New-Object System.Drawing.Size(600, 568)
    $form.StartPosition   = 'CenterScreen'
    $form.FormBorderStyle = 'FixedSingle'
    $form.MaximizeBox     = $false
    $form.Font            = $fN
    $form.BackColor       = [System.Drawing.Color]::White

    $lblTitle = New-Object System.Windows.Forms.Label
    $lblTitle.Text     = 'Lenovo LJ2400 打印机工具'
    $lblTitle.Font     = $fT
    $lblTitle.Location = New-Object System.Drawing.Point(18, 14)
    $lblTitle.Size     = New-Object System.Drawing.Size(560, 30)
    $form.Controls.Add($lblTitle)

    $lblSub = New-Object System.Windows.Forms.Label
    $lblSub.Text      = '离线驱动安装 · 连接状态检测    支持 Windows 10 / 11'
    $lblSub.Font      = $fS
    $lblSub.ForeColor = [System.Drawing.Color]::FromArgb(130, 130, 130)
    $lblSub.Location  = New-Object System.Drawing.Point(21, 45)
    $lblSub.Size      = New-Object System.Drawing.Size(560, 18)
    $form.Controls.Add($lblSub)

    $grp = New-Object System.Windows.Forms.GroupBox
    $grp.Text     = ' 设备状态 '
    $grp.Font     = $fB
    $grp.Location = New-Object System.Drawing.Point(16, 70)
    $grp.Size     = New-Object System.Drawing.Size(568, 168)
    $form.Controls.Add($grp)

    $rows = @(
        @{ Key = 'Device';  Caption = '设备连接' },
        @{ Key = 'Model';   Caption = '型号识别' },
        @{ Key = 'Driver';  Caption = '驱动程序' },
        @{ Key = 'Queue';   Caption = '打印队列' },
        @{ Key = 'Default'; Caption = '默认打印机' }
    )

    $y = 26
    foreach ($r in $rows) {
        $l = New-Object System.Windows.Forms.Label
        $l.Text      = $r.Caption
        $l.Location  = New-Object System.Drawing.Point(18, $y)
        $l.Size      = New-Object System.Drawing.Size(92, 20)
        $l.ForeColor = [System.Drawing.Color]::FromArgb(90, 90, 90)
        $l.BackColor = [System.Drawing.Color]::Transparent
        $grp.Controls.Add($l)

        $v = New-Object System.Windows.Forms.Label
        $v.Text      = '○ 检测中 ...'
        $v.Location  = New-Object System.Drawing.Point(112, $y)
        $v.Size      = New-Object System.Drawing.Size(440, 20)
        $v.ForeColor = [System.Drawing.Color]::FromArgb(70, 70, 70)
        $v.BackColor = [System.Drawing.Color]::Transparent
        $grp.Controls.Add($v)

        switch ($r.Key) {
            'Device'  { $script:LblDevice  = $v }
            'Model'   { $script:LblModel   = $v }
            'Driver'  { $script:LblDriver  = $v }
            'Queue'   { $script:LblQueue   = $v }
            'Default' { $script:LblDefault = $v }
        }
        $y += 27
    }

    $script:BtnRefresh = New-Object System.Windows.Forms.Button
    $script:BtnRefresh.Text     = '刷新状态'
    $script:BtnRefresh.Location = New-Object System.Drawing.Point(16, 250)
    $script:BtnRefresh.Size     = New-Object System.Drawing.Size(120, 34)
    $form.Controls.Add($script:BtnRefresh)

    $script:BtnInstall = New-Object System.Windows.Forms.Button
    $script:BtnInstall.Text     = '一键安装驱动'
    $script:BtnInstall.Location = New-Object System.Drawing.Point(144, 250)
    $script:BtnInstall.Size     = New-Object System.Drawing.Size(140, 34)
    $form.Controls.Add($script:BtnInstall)

    $script:BtnTest = New-Object System.Windows.Forms.Button
    $script:BtnTest.Text     = '打印测试页'
    $script:BtnTest.Location = New-Object System.Drawing.Point(292, 250)
    $script:BtnTest.Size     = New-Object System.Drawing.Size(120, 34)
    $form.Controls.Add($script:BtnTest)

    $script:BtnOpen = New-Object System.Windows.Forms.Button
    $script:BtnOpen.Text     = '系统打印机设置'
    $script:BtnOpen.Location = New-Object System.Drawing.Point(420, 250)
    $script:BtnOpen.Size     = New-Object System.Drawing.Size(164, 34)
    $form.Controls.Add($script:BtnOpen)

    $script:BtnUninstall = New-Object System.Windows.Forms.Button
    $script:BtnUninstall.Text     = '卸载驱动'
    $script:BtnUninstall.Location = New-Object System.Drawing.Point(16, 290)
    $script:BtnUninstall.Size     = New-Object System.Drawing.Size(140, 34)
    $script:BtnUninstall.ForeColor = [System.Drawing.Color]::FromArgb(150, 40, 40)
    $form.Controls.Add($script:BtnUninstall)

    $script:BtnExit = New-Object System.Windows.Forms.Button
    $script:BtnExit.Text     = '退出'
    $script:BtnExit.Location = New-Object System.Drawing.Point(504, 290)
    $script:BtnExit.Size     = New-Object System.Drawing.Size(80, 34)
    $form.Controls.Add($script:BtnExit)

    $script:ChkDefault = New-Object System.Windows.Forms.CheckBox
    $script:ChkDefault.Text     = '安装完成后将 Lenovo LJ2400 设为默认打印机'
    $script:ChkDefault.Location = New-Object System.Drawing.Point(16, 332)
    $script:ChkDefault.Size     = New-Object System.Drawing.Size(400, 22)
    $script:ChkDefault.Checked  = $true
    $form.Controls.Add($script:ChkDefault)

    $lblLog = New-Object System.Windows.Forms.Label
    $lblLog.Text     = '运行日志'
    $lblLog.Font     = $fB
    $lblLog.Location = New-Object System.Drawing.Point(18, 360)
    $lblLog.Size     = New-Object System.Drawing.Size(200, 20)
    $form.Controls.Add($lblLog)

    $script:LogBox = New-Object System.Windows.Forms.TextBox
    $script:LogBox.Multiline   = $true
    $script:LogBox.ReadOnly    = $true
    $script:LogBox.ScrollBars  = 'Vertical'
    $script:LogBox.WordWrap    = $true
    $script:LogBox.Location    = New-Object System.Drawing.Point(16, 380)
    $script:LogBox.Size        = New-Object System.Drawing.Size(568, 160)
    $script:LogBox.BackColor   = [System.Drawing.Color]::FromArgb(250, 250, 250)
    $script:LogBox.BorderStyle = 'FixedSingle'
    $script:LogBox.Font        = New-Object System.Drawing.Font('Microsoft YaHei UI', 8.5)
    $form.Controls.Add($script:LogBox)

    $script:BtnRefresh.Add_Click({
        Write-Log '刷新状态 ...'
        Refresh-Ui
    })

    $script:BtnInstall.Add_Click({
        if ($script:Busy) { return }
        $script:LogBox.Clear()
        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        try {
            $null = Invoke-Install
            Refresh-Ui
            [System.Windows.Forms.MessageBox]::Show('Lenovo LJ2400 安装完成，可以打印了。', '安装成功', 'OK', 'Information') | Out-Null
        } catch {
            Write-Log ('错误: ' + $_.Exception.Message)
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, '安装失败', 'OK', 'Warning') | Out-Null
        } finally {
            $form.Cursor = [System.Windows.Forms.Cursors]::Default
            $script:Busy = $false
            Refresh-Ui
        }
    })

    $script:BtnTest.Add_Click({
        if ($script:Busy) { return }
        $script:Busy = $true
        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        try {
            Invoke-TestPage
            Start-Sleep -Seconds 1
        } catch {
            Write-Log ('错误: ' + $_.Exception.Message)
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, '打印失败', 'OK', 'Warning') | Out-Null
        } finally {
            $form.Cursor = [System.Windows.Forms.Cursors]::Default
            $script:Busy = $false
            Refresh-Ui
        }
    })

    $script:BtnUninstall.Add_Click({
        if ($script:Busy) { return }
        $ans = [System.Windows.Forms.MessageBox]::Show(
            "将删除 Lenovo LJ2400 的打印队列，并从驱动库中移除其驱动包。`r`n`r`n" +
            "打印机设备本身不会被移除；之后重新安装即可恢复。`r`n`r`n确定要卸载吗？",
            '确认卸载驱动',
            [System.Windows.Forms.MessageBoxButtons]::YesNo,
            [System.Windows.Forms.MessageBoxIcon]::Warning,
            [System.Windows.Forms.MessageBoxDefaultButton]::Button2)
        if ($ans -ne [System.Windows.Forms.DialogResult]::Yes) { return }

        $script:LogBox.Clear()
        $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor
        try {
            $null = Invoke-Uninstall
            [System.Windows.Forms.MessageBox]::Show('已卸载 Lenovo LJ2400 的打印队列与驱动包。', '卸载完成', 'OK', 'Information') | Out-Null
        } catch {
            Write-Log ('错误: ' + $_.Exception.Message)
            [System.Windows.Forms.MessageBox]::Show($_.Exception.Message, '卸载失败', 'OK', 'Warning') | Out-Null
        } finally {
            $form.Cursor = [System.Windows.Forms.Cursors]::Default
            $script:Busy = $false
            Refresh-Ui
        }
    })

    $script:BtnOpen.Add_Click({ Start-Process 'ms-settings:printers' })
    $script:BtnExit.Add_Click({ $form.Close() })

    $form.Add_Shown({
        Write-Log ('运行环境: Windows ' + [Environment]::OSVersion.Version.ToString() + ' / ' + (Get-ArchInfo).Arch)
        if (-not (Test-Admin)) { Write-Log '警告: 当前不是管理员，安装功能将不可用' }
        Refresh-Ui
    })

    [void]$form.ShowDialog()
}

# ============================================================ 入口
Initialize-Pnp

if (-not $Check -and -not $Install -and -not $Uninstall -and -not (Test-Admin)) {
    $argLine = '-NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Minimized -File "' + $PSCommandPath + '"'
    try {
        Start-Process -FilePath 'powershell.exe' -Verb RunAs -ArgumentList $argLine -ErrorAction Stop
    } catch {
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.MessageBox]::Show(
            '本工具需要管理员权限才能安装驱动。请在 UAC 提示中选择“是”。',
            '需要管理员权限', 'OK', 'Warning') | Out-Null
    }
    exit
}

if ($Install) {
    if (-not (Test-Admin)) {
        Write-Output 'ERROR: 需要管理员权限才能安装驱动。'
        exit 2
    }
    try {
        $null = Invoke-Install
        $i = Get-StatusInfo
        $d = if ($i.DriverOk) { 'OK' } else { 'FAIL' }
        $q = if ($i.QueueOk) { 'OK/' + $i.Port } else { 'FAIL' }
        Write-Output ('RESULT: 驱动=' + $d + ' 队列=' + $q)
        exit 0
    } catch {
        Write-Output ('RESULT: FAIL - ' + $_.Exception.Message)
        exit 1
    }
}

if ($Uninstall) {
    if (-not (Test-Admin)) {
        Write-Output 'ERROR: 需要管理员权限才能卸载驱动。'
        exit 2
    }
    try {
        $done = Invoke-Uninstall
        $i = Get-StatusInfo
        Write-Output ('RESULT: 已移除=' + $(if ($done.Count -gt 0) { $done -join ',' } else { '无' }) +
                      ' 队列=' + $(if ($i.QueueOk) { '仍存在' } else { '已清除' }) +
                      ' 驱动=' + $(if ($i.DriverOk) { '仍存在' } else { '已清除' }))
        exit 0
    } catch {
        Write-Output ('RESULT: FAIL - ' + $_.Exception.Message)
        exit 1
    }
}

if ($Check) {
    $i = Get-StatusInfo
    Write-Output '=== Lenovo LJ2400 状态 ==='
    if ($i.UsbPresent) { Write-Output ('设备连接   : 已连接 (' + $i.UsbStatus + ')') }      else { Write-Output '设备连接   : 未检测到' }
    if ($i.ModelOk)    { Write-Output '型号识别   : Lenovo LJ2400' }                        else { Write-Output '型号识别   : 未识别' }
    if ($i.DriverOk)   { Write-Output '驱动程序   : 已安装' }                                else { Write-Output '驱动程序   : 未安装' }
    if ($i.QueueOk)    { Write-Output ('打印队列   : 已就绪 · 端口 ' + $i.Port + ' · 任务 ' + $i.JobCount) } else { Write-Output '打印队列   : 未创建' }
    if ($i.IsDefault)  { Write-Output '默认打印机 : 是' }                                    else { Write-Output '默认打印机 : 否' }
    exit 0
}

Show-Gui
