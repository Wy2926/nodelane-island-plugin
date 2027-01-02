# 只检查定位程序的参数和退出码，不切换窗口。参数为 stage.ps1 返回的目录。
param([Parameter(Mandatory)][string]$Dir)
$ErrorActionPreference = 'Stop'
function Check([string]$Arguments, [int]$Expected) {
    $p = Start-Process "$Dir\helpers\cm_focus.exe" -ArgumentList $Arguments -PassThru -Wait
    if ($p.ExitCode -ne $Expected) { throw "cm_focus $Arguments -> $($p.ExitCode), expected $Expected" }
}
# 2147483644 不是有效的进程 ID。
Check 'abc' 1
Check '2147483644' 1
Check '--seen 2147483644 abc' 0x40000000
'ok'
