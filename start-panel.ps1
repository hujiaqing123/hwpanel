# 启动器：供开机自启调用。用 -NoProfile 缩短启动，Bypass 绕过 Restricted 策略。
# 若已有实例在跑则直接退出，避免开机 + 手动启动产生两个面板。

$ErrorActionPreference = 'SilentlyContinue'

$Dir = Split-Path -Parent $MyInvocation.MyCommand.Path

# 去重：检查是否有别的 powershell 进程正跑着 monitor.ps1
$mine = $PID
$running = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
    Where-Object {
        $_.ProcessId -ne $mine -and
        $_.CommandLine -like '*monitor.ps1*' -and
        $_.CommandLine -notlike '*-SelfTest*'
    })
if ($running.Count -gt 0) {
    exit 0
}

Start-Process `
    -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
    -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$Dir\monitor.ps1`"" `
    -WorkingDirectory $Dir `
    -WindowStyle Hidden
