<#
.SYNOPSIS
    组装 Lenovo LJ2400 打印机工具的发布包。

.DESCRIPTION
    将 src/ 中的程序与 driver/ 中的驱动合并为 LJ2400Tool 目录，
    并压缩为 dist\LJ2400打印机工具-v<版本>.zip。
    产物结构与 GitHub Release 中提供的压缩包完全一致。

.PARAMETER Version
    版本号，会写入发布包文件名。

.EXAMPLE
    .\build.ps1
    .\build.ps1 -Version 1.3
#>
[CmdletBinding()]
param(
    [string]$Version = '1.3'
)

$ErrorActionPreference = 'Stop'

$root  = $PSScriptRoot
$src   = Join-Path $root 'src'
$drv   = Join-Path $root 'driver'
$dist  = Join-Path $root 'dist'
$stage = Join-Path $dist 'LJ2400Tool'

# ---- 前置检查 -------------------------------------------------------
$required = @(
    (Join-Path $src 'PrinterTool.ps1'),
    (Join-Path $src '安装打印机.cmd'),
    (Join-Path $drv 'x64\LENLJB0A.INF'),
    (Join-Path $drv 'x86\LENLJ10A.INF')
)
foreach ($p in $required) {
    if (-not (Test-Path $p)) { throw "缺少必需文件：$p" }
}

$ps1 = Join-Path $src 'PrinterTool.ps1'
$err = $null
[void][System.Management.Automation.Language.Parser]::ParseFile($ps1, [ref]$null, [ref]$err)
if ($err -and $err.Count -gt 0) { throw "PrinterTool.ps1 存在语法错误：$($err[0].Message)" }

# ---- 组装 -----------------------------------------------------------
Write-Host '清理旧的构建目录 ...'
if (Test-Path $stage) { Remove-Item $stage -Recurse -Force }
New-Item -ItemType Directory -Path $stage -Force | Out-Null

Write-Host '复制程序文件 ...'
Copy-Item (Join-Path $src '*') $stage -Force

Write-Host '复制驱动文件 ...'
Copy-Item $drv (Join-Path $stage 'driver') -Recurse -Force

# ---- 打包 -----------------------------------------------------------
$zip = Join-Path $dist ('LJ2400Tool-v{0}.zip' -f $Version)
if (Test-Path $zip) { Remove-Item $zip -Force }

# 说明：Compress-Archive 在 Windows PowerShell 下会把条目分隔符写成反斜杠，
# 生成的 zip 不符合 ZIP 规范（macOS / Linux 解压会变成平铺文件），
# 因此这里手工写入以正斜杠分隔的条目。
Write-Host '正在压缩 ...'
Add-Type -AssemblyName System.IO.Compression
Add-Type -AssemblyName System.IO.Compression.FileSystem

$stream = [System.IO.File]::Open($zip, [System.IO.FileMode]::Create)
try {
    $archive = New-Object System.IO.Compression.ZipArchive($stream, [System.IO.Compression.ZipArchiveMode]::Create)
    try {
        foreach ($file in (Get-ChildItem $stage -Recurse -File)) {
            $relative  = $file.FullName.Substring($stage.Length).TrimStart('\', '/')
            $entryName = 'LJ2400Tool/' + ($relative -replace '\\', '/')
            [void][System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $archive, $file.FullName, $entryName,
                [System.IO.Compression.CompressionLevel]::Optimal)
        }
    } finally { $archive.Dispose() }
} finally { $stream.Dispose() }

$sizeMB = [math]::Round((Get-Item $zip).Length / 1MB, 2)
$files  = (Get-ChildItem $stage -Recurse -File | Measure-Object).Count

Write-Host ''
Write-Host ('发布包 : ' + $zip)
Write-Host ('大小   : ' + $sizeMB + ' MB')
Write-Host ('文件数 : ' + $files)
