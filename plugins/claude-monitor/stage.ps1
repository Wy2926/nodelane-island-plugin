#Requires -Version 5.1
# 用系统自带的 csc.exe 编译定位程序，并装配可调试、可打包的运行目录。
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$framework = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319'
$wpf = Join-Path $framework 'WPF'
$plugin = Split-Path -Leaf $PSScriptRoot
$dir = "$PSScriptRoot\target\dev\$plugin"
foreach ($path in "$dir\helpers", "$dir\$plugin.store") { [void][IO.Directory]::CreateDirectory($path) }

& "$framework\csc.exe" /nologo /target:winexe /platform:x64 /optimize+ /codepage:65001 /warnaserror+ `
    "/out:$dir\helpers\cm_focus.exe" "/r:$wpf\UIAutomationClient.dll" "/r:$wpf\UIAutomationTypes.dll" `
    "/r:$wpf\WindowsBase.dll" "$PSScriptRoot\helpers\focus.cs"
if ($LASTEXITCODE) { throw 'cm_focus build failed' }

$lua = Get-ChildItem -LiteralPath $PSScriptRoot -File -Filter '*.lua'
$assets = Get-ChildItem -LiteralPath "$PSScriptRoot\assets" -File
$lua | Copy-Item -Destination $dir
$assets | Copy-Item -Destination "$dir\$plugin.store"
# CLI 会收录整个目录。发现上次构建的残留时停止，避免误签。
$expected = @($lua.Name) + @($assets | ForEach-Object { "$plugin.store/$($_.Name)" }) + 'helpers/cm_focus.exe'
$files = Get-ChildItem -LiteralPath $dir -File -Recurse -Force | ForEach-Object { $_.FullName.Substring($dir.Length + 1).Replace('\', '/') }
if (Compare-Object $expected $files -CaseSensitive) { throw "Unexpected files in $dir" }
Write-Output $dir
