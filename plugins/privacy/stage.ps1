#Requires -Version 5.1
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$framework = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319'
$compiler = Join-Path $framework 'csc.exe'
$plugin = Split-Path -Leaf $PSScriptRoot
$source = "$PSScriptRoot\helpers"
$icon = "$PSScriptRoot\assets\icon.png"
$lua = Get-ChildItem -LiteralPath $PSScriptRoot -File -Filter '*.lua'
# 图标、脚本和辅助程序源码都随包签入，拒绝指向插件目录外的链接。
$inputs = Get-Item -LiteralPath $source, "$PSScriptRoot\assets", $icon
foreach ($file in $inputs + $lua + (Get-ChildItem -LiteralPath $source -Force)) {
    if ($file.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "Invalid input: $file" }
}
$dir = "$PSScriptRoot\target\dev\$plugin"
$lib = [IO.Directory]::CreateDirectory("$dir\helpers").FullName
$build = Get-Content -LiteralPath "$PSScriptRoot\build.json" -Raw -Encoding UTF8 | ConvertFrom-Json
$expected = @("$plugin.store/icon.png") + $lua.Name + $build.artifacts

# 辅助程序只依赖系统 .NET Framework 4.8，不需要额外运行库。
$opts = '/nologo', '/target:winexe', '/platform:x64', '/optimize+', '/codepage:65001'
& $compiler @opts "/out:$lib\privacy_probe.exe" "$source\privacy_probe.cs"
if ($LASTEXITCODE) { throw 'privacy_probe build failed' }

[void][IO.Directory]::CreateDirectory("$dir\$plugin.store")
Copy-Item -LiteralPath $icon -Destination "$dir\$plugin.store"
$lua | Copy-Item -Destination $dir
# 公共打包脚本会收录整个目录。发现多余文件时停止，避免签入上次构建的残留或删除本地文件。
$files = Get-ChildItem -LiteralPath $dir -File -Recurse -Force | ForEach-Object { $_.FullName.Substring($dir.Length + 1).Replace('\', '/') }
if (Compare-Object $expected $files -CaseSensitive) { throw "Unexpected files in $dir" }
Write-Output $dir