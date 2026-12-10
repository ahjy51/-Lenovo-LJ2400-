# Lenovo LJ2400 打印机工具

[![Platform](https://img.shields.io/badge/platform-Windows%2010%20%7C%2011-0078D6?logo=windows)](https://github.com/ahjy51/-Lenovo-LJ2400-)
[![PowerShell](https://img.shields.io/badge/PowerShell-5.1%2B-5391FE?logo=powershell)](https://github.com/ahjy51/-Lenovo-LJ2400-)
[![License](https://img.shields.io/badge/license-MIT-green)](LICENSE)
[![Release](https://img.shields.io/badge/release-latest-brightgreen)](https://github.com/ahjy51/-Lenovo-LJ2400-/releases/latest)

在 Windows 10 / 11 上**离线**安装联想 LJ2400 激光打印机驱动，并检测打印机工作状态的小工具。
全部逻辑用一个 PowerShell 脚本实现，不依赖任何第三方组件，驱动文件随包分发，安装过程无需联网。

## 为什么需要这个工具

联想 LJ2400 是一台有些年头的 GDI（主机型）黑白激光打印机，把它接到现代 Windows 上会连续踩三个坑：

1. **系统不带驱动**，Windows Update 的驱动库里也搜不到这台机器；
2. **官方驱动是 2011 年的光盘结构**，里面是 `.dl_` / `.ex_` / `.da_` 这类压缩文件，不是能直接安装的 INF 包；
3. **插上打印机后系统常常只认成「USB 打印支持」**，读不到打印机的 IEEE-1284 型号串，导致驱动无法自动匹配，设备管理器里只剩一个「没有连接打印机」的占位节点。

这个工具把这三步都自动化了：内置解包好的 64/32 位驱动、必要时自动重新枚举 USB 设备拿到型号节点、再通过 `pnputil` 装入驱动并创建打印队列。

## 功能

- **一键离线安装** —— 驱动安装、打印队列创建、设为默认打印机，一次完成
- **状态检测** —— 设备连接、型号识别、驱动安装、打印队列、默认打印机五项实时状态
- **自动修复识别失败** —— 检测到只识别为「USB 打印支持」时自动重新枚举设备（最多重试 3 次）
- **64 / 32 位自适应** —— 自动按系统位数选择对应驱动
- **卸载驱动** —— 一键移除打印队列与驱动包，便于反复安装测试或彻底清理
- **命令行模式** —— 支持 `-Check` 状态检测、`-Install` 静默安装与 `-Uninstall` 静默卸载，便于批量部署
- **高速状态读取** —— 通过 `cfgmgr32` 原生接口查询设备状态，单次刷新约 50 ms

## 界面预览

![界面截图](docs/screenshot.png)

> 截图为打印机未连接时的状态；连接正常时各状态项显示为绿色。

| 状态项 | 含义 |
| --- | --- |
| 设备连接 | 是否检测到 LJ2400 的 USB 设备节点 |
| 型号识别 | 系统是否成功读取型号串并生成打印机节点 |
| 驱动程序 | 驱动是否已装入驱动库 |
| 打印队列 | 队列是否可用、端口号、待打印任务数 |
| 默认打印机 | 是否被设为当前用户默认打印机 |

按钮：`刷新状态` / `一键安装驱动` / `打印测试页` / `系统打印机设置` / `卸载驱动` / `退出`

`卸载驱动` 会删除打印队列并从驱动库中移除驱动包，操作前会弹窗二次确认。打印机设备本身不会被移除，重新安装即可恢复。

## 系统要求

- Windows 10 或 Windows 11（x64 / x86）
- PowerShell 5.1（系统自带，无需安装）
- 管理员权限（安装驱动必需，启动时会请求 UAC）

## 使用方法

### 图形界面

1. 从 [Releases](https://github.com/ahjy51/-Lenovo-LJ2400-/releases) 下载 Release 中的 `LJ2400Tool-v*.zip`
2. 解压到任意目录（**必须解压整个文件夹**，不能只取单个文件）
3. 用 USB 数据线连接打印机，打开打印机电源
4. 双击 `安装打印机.cmd`
5. UAC 提示时选择「是」
6. 点击「一键安装驱动」，等待提示安装完成

### 命令行

```powershell
# 仅检测状态，输出文本
powershell -ExecutionPolicy Bypass -File .\PrinterTool.ps1 -Check

# 静默安装（需在管理员 PowerShell 中运行）
powershell -ExecutionPolicy Bypass -File .\PrinterTool.ps1 -Install

# 静默卸载（需管理员 PowerShell）
powershell -ExecutionPolicy Bypass -File .\PrinterTool.ps1 -Uninstall
```

`-Install` 适合批量部署，例如打包进开机脚本：

```powershell
Start-Process powershell -Verb RunAs -ArgumentList `
  '-NoProfile','-ExecutionPolicy','Bypass','-File','C:\LJ2400Tool\PrinterTool.ps1','-Install'
```

## 工作原理

### 1. 设备识别：绕过 WMI

`Get-PnpDevice` 与 `Get-CimInstance Win32_PnPEntity` 在本类场景中非常慢——实测查询**单个**设备就要 2~5 秒，全量枚举更久。如果在 UI 线程里同步调用，界面会整个卡死。

因此工具改用 `cfgmgr32.dll` 的原生接口：

```csharp
CM_Locate_DevNodeW(...)   // 定位设备节点
CM_Get_DevNode_Status(...) // 读取 DN_STARTED / DN_HAS_PROBLEM 标志
```

单次查询约 **7 ms**，且不经过 WMI 服务。若 `Add-Type` 在受限环境中失败，会自动回退到 `Get-PnpDevice`。

### 2. 型号节点：修复「USB 打印支持」

LJ2400 的驱动 INF 依据 `USBPRINT\LenovoLJ24003300` 匹配设备，这个 ID 由打印机上报的 IEEE-1284 型号串生成。部分环境下 Windows 读不到型号串，只会创建 `USBPRINT\UnknownPrinter`（描述为「没有连接打印机」），驱动因此匹配失败。

工具检测到该情况时，会对 USB 设备执行一次禁用/启用，强制系统重新枚举。重新枚举后型号串被正确读取，节点变为 `USBPRINT\LenovoLJ2400\...`，驱动随即可以绑定。

### 3. 驱动安装

```powershell
pnputil /add-driver .\driver\x64\LENLJB0A.INF /install
```

驱动为联想官方发布的 LJ2400/LJ2600 系列 Windows 驱动包（版本 1.1.0.0，Microsoft WHQL 签名），仓库中的 `driver/` 目录已将其解包为可直接安装的 INF 形式。安装成功后系统会自动创建打印队列，若未创建则回退到 `Add-Printer` 手动建队列。

## 常见问题

**提示「未检测到 Lenovo LJ2400 设备」**

- 确认打印机电源已打开、USB 线两端插紧
- 换一个 USB 接口，优先使用主板后置接口，避免扩展坞或前面板
- 确认使用的是数据线，而不是纯充电线
- 换接口后点击「刷新状态」再试

**安装成功但打印没有反应**

- 查看「打印队列」中的任务数是否卡住
- 在「系统打印机设置」中确认打印机没有处于脱机／暂停状态
- 更换 USB 线或接口后重新安装

**提示「安装包不完整，找不到驱动文件」**

- 说明 `driver` 子目录缺失，请完整复制整个文件夹

**32 位 Windows 可以用吗**

- 可以，工具会自动使用 `driver\x86` 中的 32 位驱动

**首次运行被 SmartScreen 拦截**

- 本项目脚本未做数字签名，右键 `安装打印机.cmd` → 属性 → 勾选「解除锁定」即可

**如何卸载**

- 设置 → 打印机和扫描仪 → 删除 Lenovo LJ2400
- 彻底删除驱动包（管理员命令行）：

```powershell
pnputil /enum-drivers            # 找到对应的 oemXX.inf
pnputil /delete-driver oemXX.inf /uninstall /force
```

## 项目结构

```
.
├── src/
│   ├── PrinterTool.ps1      # 主程序（图形界面 + 命令行）
│   ├── 安装打印机.cmd        # 启动器（自动提权）
│   └── 使用说明.txt          # 面向最终用户的说明
├── driver/
│   ├── x64/                 # 64 位驱动（36 个文件）
│   └── x86/                 # 32 位驱动（37 个文件）
├── docs/
│   └── screenshot.png
├── build.ps1                # 组装发布包
└── LICENSE
```

## 构建

```powershell
# 生成 dist\LJ2400Tool-v<版本>.zip
.\build.ps1 -Version 1.3
```

构建脚本会把 `src/` 与 `driver/` 合并成发布目录并压缩，产物结构与 Release 中的 zip 完全一致。

推送 `v*` 标签时，GitHub Actions 会自动执行 `build.ps1` 并把生成的 zip 附加到 Release，无需手动打包。

```bash
git tag v1.2
git push origin v1.2
```

## 许可证

本项目代码以 [MIT](LICENSE) 许可证开源。

`driver/` 目录中的驱动文件由联想（Lenovo）发布，版权归联想所有，此处仅为方便离线部署而一并分发，不在本项目 MIT 许可范围内。使用前请自行确认符合联想的软件许可条款。

## 免责声明

本工具通过修改系统打印机驱动与设备状态来达成安装目的，请自行评估风险。作者不对因使用本工具造成的任何数据丢失、硬件损坏或其他损失承担责任。
