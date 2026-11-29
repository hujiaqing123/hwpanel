# 硬件指标采集层：CPU / 内存 / 硬盘 / GPU / 网络
#
# 本机实测约束（写死在这里，避免以后重踩）：
#   1. 只有 PowerShell 5.1（C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe），
#      没有 pwsh 7。工具链里的 "pwsh" 只是别名，实际是 5.1。
#   2. 执行策略 Restricted，脚本不能点引入，只能由调用方用
#      powershell -ExecutionPolicy Bypass -File 启动，或本文件被 Invoke-Expression 加载。
#   3. 本文件必须存成 UTF-8 带 BOM。5.1 的 Get-Content 默认按 GBK(代码页936) 解码，
#      无 BOM 的 UTF-8 中文注释会被曲解并吞掉换行，导致"哈希字面量不完整"之类的假语法错误。
#   4. 5.1 哈希表字面量里，若某个值是函数调用，其后不能用逗号直接接下一个键。
#      因此所有返回哈希表都先建 $o 再逐项赋值。
#   5. GPU Engine 性能计数器在 5.1 下不可用：ReadCategory() 返回 0 条目，
#      ReadSingleInstance() 方法不存在，CounterData 类型加载失败，且实例名有 474 个、
#      单次读取 130-370ms。所以 GPU 利用率/显存/温度一律走 nvidia-smi（实测 63-93ms）。
#      显存带宽只在低频(默认 5 秒)用单实例计数器尽力采样，失败就留空。

$Global:S = [ordered]@{
    Hist       = [ordered]@{ cpu = @(); mem = @(); disk = @(); gpu = @(); vram = @(); net = @() }
    Max        = 120
    NetTick    = [DateTime]::UtcNow
    NvsmiNext  = [DateTime]::MinValue
    BwNext     = [DateTime]::MinValue
    BwEverySec = 5
    NetUp      = 0.0
    NetDown    = 0.0
    GpuName    = ''
    GpuUtil    = 0.0
    GpuMemUsed = 0.0
    GpuMemTot  = 0.0
    GpuTemp    = 0.0
    GpuPower   = 0.0
    GpuClock   = 0.0
    NvsmiOk    = $false
    NvsmiTries = 0
    BwTx       = 0.0
    BwRx       = 0.0
    BwOk       = $false
    BwPrev     = [ordered]@{ txf = @{}; rxf = @{} }
    BwLast     = $null
    Err        = ''
}

function Add-Hist([string]$key, [double]$value) {
    $q = $Global:S.Hist[$key]
    $q += [double]$value
    while ($q.Count -gt $Global:S.Max) {
        $q = @($q[1..($q.Count - 1)])
    }
    $Global:S.Hist[$key] = $q
}

function Get-CpuSample {
    $idle = $null
    try {
        $idle = (Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -ErrorAction Stop).PercentIdleTime
    } catch {
        $Global:S.Err = "cpu: $($_.Exception.Message)"
    }
    if ($null -eq $idle) { $idle = 100 }
    $cpu = 100 - [double]$idle
    if ($cpu -lt 0) { $cpu = 0 }
    if ($cpu -gt 100) { $cpu = 100 }
    Add-Hist 'cpu' $cpu
    $r = [math]::Round($cpu, 1)

    # 系统队列长度（比核心数更有信息量：持续高于核心数说明 CPU 排队）
    $load = 0.0
    try {
        $sq = Get-CimInstance Win32_PerfFormattedData_PerfOS_System -ErrorAction Stop
        $load = [double]$sq.ProcessQueueLength
    } catch { }

    $o = [ordered]@{}
    $o.cpu  = $r
    $o.load = [int]$load
    return $o
}

function Get-MemSample {
    $os = $null
    try {
        $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
    } catch {
        $Global:S.Err = "mem: $($_.Exception.Message)"
        return $null
    }
    $totGB  = [double]$os.TotalVisibleMemorySize / 1MB
    $freeGB = [double]$os.FreePhysicalMemory / 1MB
    $usedGB = $totGB - $freeGB
    $pct = 0.0
    if ($totGB -gt 0) { $pct = $usedGB / $totGB * 100.0 }
    Add-Hist 'mem' $pct
    $rPct  = [math]::Round($pct, 1)
    $rUsed = [math]::Round($usedGB, 1)
    $rTot  = [math]::Round($totGB, 1)
    $o = [ordered]@{}
    $o.memPct  = $rPct
    $o.memUsed = $rUsed
    $o.memTot  = $rTot
    return $o
}

function Get-DiskSample {
    $s = $null
    try {
        $s = Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Filter "Name='_Total'" -ErrorAction Stop
    } catch {
        $Global:S.Err = "disk: $($_.Exception.Message)"
    }
    $rMB = 0.0; $wMB = 0.0; $act = 0.0
    if ($null -ne $s) {
        # 格式化类计数器已给出速率，无需自行差分
        $rMB = [double]$s.DiskReadBytesPerSec / 1MB
        $wMB = [double]$s.DiskWriteBytesPerSec / 1MB
        $act = [double]$s.PercentDiskTime
        if ($act -gt 100) { $act = 100 }
        if ($act -lt 0) { $act = 0 }
    }
    Add-Hist 'disk' $act
    $rR = [math]::Round($rMB, 2)
    $rW = [math]::Round($wMB, 2)
    $rA = [math]::Round($act, 1)
    $o = [ordered]@{}
    $o.diskR   = $rR
    $o.diskW   = $rW
    $o.diskAct = $rA
    return $o
}

function Update-Nvsmi {
    # 一次调用拿全 GPU 数据。实测 63-93ms，所以只在需要时调（默认约每 1 秒）。
    try {
        $line = (& nvidia-smi --query-gpu=name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw,clocks.sm --format=csv,noheader,nounits 2>$null | Select-Object -First 1)
        if ($line) {
            $p = $line -split ','
            if ($p.Count -ge 7) {
                $Global:S.GpuName    = $p[0].Trim()
                $Global:S.GpuUtil    = [double]$p[1].Trim()
                $Global:S.GpuMemUsed = [double]$p[2].Trim()
                $Global:S.GpuMemTot  = [double]$p[3].Trim()
                $Global:S.GpuTemp    = [double]$p[4].Trim()
                $Global:S.GpuPower   = [double]$p[5].Trim()
                $Global:S.GpuClock   = [double]$p[6].Trim()
                $Global:S.NvsmiOk    = $true
            }
        }
    } catch {
        $Global:S.NvsmiOk = $false
        $Global:S.Err = "nvsmi: $($_.Exception.Message)"
    }
    $Global:S.NvsmiTries += 1
}

function Update-GpuBandwidth {
    # 尽力采样显存带宽：GPU Engine 计数器在 5.1 下不可靠，失败就保持 BwOk=$false。
    $now = [DateTime]::UtcNow
    try {
        $cat = New-Object System.Diagnostics.PerformanceCounterCategory('GPU Engine')
        $names = @($cat.GetInstanceNames() | Where-Object { $_ -like '*engtype_Copy' } | Select-Object -First 4)
        $seenTxf = [ordered]@{}
        $seenRxf = [ordered]@{}
        foreach ($n in $names) {
            $ct = New-Object System.Diagnostics.PerformanceCounter('GPU Engine', 'Total Transferred Bytes', $n)
            $cr = New-Object System.Diagnostics.PerformanceCounter('GPU Engine', 'Total Received Bytes', $n)
            $seenTxf[$n] = [double]$ct.NextValue()
            $seenRxf[$n] = [double]$cr.NextValue()
            $ct.Dispose(); $cr.Dispose()
        }
        $dt = 1.0
        if ($null -ne $Global:S.BwLast) {
            $dt = [math]::Max(0.5, ($now - $Global:S.BwLast).TotalSeconds)
            $tx = 0.0; $rx = 0.0
            foreach ($k in $seenTxf.Keys) {
                if ($Global:S.BwPrev.txf.Contains($k)) {
                    $d = $seenTxf[$k] - $Global:S.BwPrev.txf[$k]
                    if ($d -gt 0) { $tx += $d }
                }
            }
            foreach ($k in $seenRxf.Keys) {
                if ($Global:S.BwPrev.rxf.Contains($k)) {
                    $d = $seenRxf[$k] - $Global:S.BwPrev.rxf[$k]
                    if ($d -gt 0) { $rx += $d }
                }
            }
            $Global:S.BwTx = [math]::Round(($tx / $dt) / 1MB, 1)
            $Global:S.BwRx = [math]::Round(($rx / $dt) / 1MB, 1)
            $Global:S.BwOk = $true
        }
        $Global:S.BwPrev.txf = $seenTxf
        $Global:S.BwPrev.rxf = $seenRxf
        $Global:S.BwLast = $now
    } catch {
        $Global:S.BwOk = $false
    }
}

function Get-GpuSample {
    $now = [DateTime]::UtcNow

    if ($now -ge $Global:S.NvsmiNext) {
        $Global:S.NvsmiNext = $now.AddMilliseconds(900)
        Update-Nvsmi
    }
    if ($now -ge $Global:S.BwNext) {
        $Global:S.BwNext = $now.AddSeconds($Global:S.BwEverySec)
        Update-GpuBandwidth
    }

    $gpuPct = $Global:S.GpuUtil
    if ($gpuPct -gt 100) { $gpuPct = 100 }
    if ($gpuPct -lt 0) { $gpuPct = 0 }

    $vramPct = 0.0
    if ($Global:S.GpuMemTot -gt 0) {
        $vramPct = $Global:S.GpuMemUsed / $Global:S.GpuMemTot * 100.0
    }

    Add-Hist 'gpu'  $gpuPct
    Add-Hist 'vram' $vramPct

    $rGpu  = [math]::Round($gpuPct, 1)
    $rVPct = [math]::Round($vramPct, 1)
    $rTemp = [math]::Round($Global:S.GpuTemp, 0)
    $rPow  = [math]::Round($Global:S.GpuPower, 1)

    $o = [ordered]@{}
    $o.gpuPct   = $rGpu
    $o.vramMB   = [int]$Global:S.GpuMemUsed
    $o.vramTot  = [int]$Global:S.GpuMemTot
    $o.vramPct  = $rVPct
    $o.gpuTemp  = $rTemp
    $o.gpuPower = $rPow
    $o.gpuClock = [int]$Global:S.GpuClock
    $o.gpuName  = $Global:S.GpuName
    $o.nvsmiOk  = $Global:S.NvsmiOk
    $o.bwOk     = $Global:S.BwOk
    $o.bwTxMBs  = $Global:S.BwTx
    $o.bwRxMBs  = $Global:S.BwRx
    return $o
}

function Get-NetworkSample {
    $up = 0.0; $down = 0.0
    try {
        $rows = @(Get-CimInstance Win32_PerfFormattedData_Tcpip_NetworkInterface -ErrorAction Stop)
        foreach ($r in $rows) {
            $up   += [double]$r.BytesSentPerSec
            $down += [double]$r.BytesReceivedPerSec
        }
    } catch {
        $Global:S.Err = "net: $($_.Exception.Message)"
    }
    $Global:S.NetTick = [DateTime]::UtcNow
    $Global:S.NetUp   = $up / 1KB
    $Global:S.NetDown = $down / 1KB
    $rU = [math]::Round($Global:S.NetUp, 1)
    $rD = [math]::Round($Global:S.NetDown, 1)
    $o = [ordered]@{}
    $o.netUpKB   = $rU
    $o.netDownKB = $rD
    return $o
}

function Get-TopProcesses {
    $rows = @()
    try {
        $rows = @(Get-Process -ErrorAction Stop |
            Where-Object { $_.WorkingSet64 -gt 0 } |
            Sort-Object -Property @{ Expression = { $_.WorkingSet64 } } -Descending |
            Select-Object -First 6)
    } catch {
        return @()
    }
    $out = @()
    foreach ($p in $rows) {
        $m = [math]::Round($p.WorkingSet64 / 1GB, 2)
        $o = [ordered]@{}
        $o.name = [string]$p.ProcessName
        $o.mem  = $m
        $out += $o
    }
    return $out
}
