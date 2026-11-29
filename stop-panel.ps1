# 停止硬件监控面板：结束所有正在运行 monitor.ps1 的 powershell 进程。
# 用法： powershell -NoProfile -ExecutionPolicy Bypass -File stop-panel.ps1

$ErrorActionPreference = 'SilentlyContinue'

$targets = @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
    Where-Object {
        $_.CommandLine -like '*monitor.ps1*' -and
        $_.CommandLine -notlike '*SelfTest*' -and
        $_.CommandLine -notlike '*-Command*' -and
        $_.ProcessId -ne $PID
    })

if ($targets.Count -eq 0) {
    Write-Output '没有在运行的面板实例。'
    exit 0
}

foreach ($t in $targets) {
    Stop-Process -Id $t.ProcessId -Force
    Write-Output "已停止 PID $($t.ProcessId)"
}
Write-Output "共停止 $($targets.Count) 个实例。"
