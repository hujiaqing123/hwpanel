# 硬件指标采集层：CPU / 内存 / 硬盘 / GPU / 网络
#
# 口径与任务管理器（Task Manager）、资源监视器（Resource Monitor）同源：
# 三者底层都是 PDH 性能计数器，本文件用 PdhAddEnglishCounterW 直接挂同一批计数器，
# 自己不再估算，避免“面板 CPU 14% / 任务管理器 9%”这类偏差。
#
# 口径对照（这就是“同步”的核心）：
#   CPU  → \Processor Information(_Total)\% Processor Utility
#          任务管理器显示的就是这支。旧版用 “% Processor Time”（100-空闲），
#          睿频/多核时两者能差好几个百分点，实测 14% vs 9%。
#   内存 → \Memory\Available MBytes，使用中 = 物理总量 - 可用，与任务管理器“使用中”一致。
#   硬盘 → \PhysicalDisk(_Total)\% Idle Time，活动时间 = 100 - 空闲。
#          旧版用 % Disk Time，多请求排队时会超过 100%，和任务管理器对不上。
#   网络 → \Network Interface(*)\Bytes Received/Sent/sec，按“最忙的那张网卡”取
#          （任务管理器默认就是这种行为），排除 Loopback/Teredo/虚拟网卡。
#   GPU  → \GPU Engine(*)\Utilization Percentage，按引擎类型求和后取最大值，
#          这是任务管理器的算法。旧版用 nvidia-smi 的 utilization.gpu（SM 占用），
#          实测 7% vs 引擎口径 2%，差好几倍。
#
# 本机实测约束（写死在这里，避免以后重踩）：
#   1. 面板由 PowerShell 5.1 承载（C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe）。
#   2. 执行策略 Restricted，只能 powershell -ExecutionPolicy Bypass -File 启动，
#      或本文件被 Invoke-Expression 加载。
#   3. 本文件必须存成 UTF-8 带 BOM，否则 5.1 按 GBK 解码会吞掉中文注释的换行。
#   4. WMI 的 Win32_PerfFormattedData_* 每次查询固定 ~300ms，旧版 5 类就是 1.5s/帧，
#      500ms 的定时器等于常年满负荷采样，画面必然滞后。PDH 一次 Collect 实测 5ms。
#      所以默认走 PDH，WMI 只作为兜底。
#   5. PdhGetFormattedCounterArrayW 先探长度时返回 PDH_MORE_DATA = 0x800007D2
#      （不是 0x800007D0），写错拿不到网卡 / GPU 引擎的实例数组。
#   6. nvidia-smi 只在 C:\Windows\System32\nvidia-smi.exe，Get-Command 找不到（PATH 里没有），
#      必须走绝对路径，否则温度/显存总量全是空的。
#   7. 5.1 里 [ref] 传给 C# 的 out 参数不稳定，实例数组统一用 HwPdhSamples 返回。

if (-not ('HwPdhQuery' -as [type])) {
Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class HwPdhNative {
    public const uint FMT_DOUBLE   = 0x00000200;
    public const uint PDH_MORE_DATA = 0x800007D2;

    [DllImport("pdh.dll", CharSet = CharSet.Unicode)]
    public static extern uint PdhOpenQueryW(string dataSource, IntPtr userData, out IntPtr query);
    [DllImport("pdh.dll", CharSet = CharSet.Unicode)]
    public static extern uint PdhAddEnglishCounterW(IntPtr query, string path, IntPtr userData, out IntPtr counter);
    [DllImport("pdh.dll")]
    public static extern uint PdhCollectQueryData(IntPtr query);
    [DllImport("pdh.dll")]
    public static extern uint PdhGetFormattedCounterValue(IntPtr counter, uint fmt, out uint type, out HwPdhValue value);
    [DllImport("pdh.dll", CharSet = CharSet.Unicode)]
    public static extern uint PdhGetFormattedCounterArrayW(IntPtr counter, uint fmt, ref uint bufferSize, ref uint itemCount, IntPtr buffer);
    [DllImport("pdh.dll")]
    public static extern uint PdhCloseQuery(IntPtr query);

    [StructLayout(LayoutKind.Sequential)]
    public struct HwPdhValue { public uint Status; public double Value; }

    [StructLayout(LayoutKind.Sequential)]
    public struct HwPdhItem { public IntPtr Name; public uint Status; public double Value; }
}

public class HwPdhSamples {
    public bool     Ok     = false;
    public string[] Names  = new string[0];
    public double[] Values = new double[0];
    public string   Error  = "";
}

public class HwPdhQuery {
    private IntPtr _q = IntPtr.Zero;
    private Dictionary<string, IntPtr> _map = new Dictionary<string, IntPtr>();
    public string LastError = "ok";
    public bool IsOpen { get { return _q != IntPtr.Zero; } }

    public HwPdhQuery() {
        uint rc = HwPdhNative.PdhOpenQueryW(null, IntPtr.Zero, out _q);
        if (rc != 0) { LastError = "open rc=" + rc; _q = IntPtr.Zero; }
    }

    public bool Add(string path) {
        if (_q == IntPtr.Zero) { LastError = "not open"; return false; }
        IntPtr h;
        uint rc = HwPdhNative.PdhAddEnglishCounterW(_q, path, IntPtr.Zero, out h);
        if (rc != 0) { LastError = "add " + path + " rc=" + rc; return false; }
        _map[path] = h;
        return true;
    }

    public bool Collect() {
        if (_q == IntPtr.Zero) { return false; }
        uint rc = HwPdhNative.PdhCollectQueryData(_q);
        if (rc != 0) { LastError = "collect rc=" + rc; return false; }
        return true;
    }

    // 单实例计数器；取不到返回 NaN（调用方据此走兜底）
    public double Get(string path) {
        IntPtr h;
        if (!_map.TryGetValue(path, out h)) { return double.NaN; }
        HwPdhNative.HwPdhValue v;
        uint t;
        uint rc = HwPdhNative.PdhGetFormattedCounterValue(h, HwPdhNative.FMT_DOUBLE, out t, out v);
        if (rc != 0) { return double.NaN; }
        if ((v.Status & 0x80000000u) != 0) { return double.NaN; }
        return v.Value;
    }

    // 多实例（通配实例名）计数器：网卡列表、GPU 引擎列表、GPU 显存列表
    public HwPdhSamples GetArray(string path) {
        HwPdhSamples r = new HwPdhSamples();
        IntPtr h;
        if (!_map.TryGetValue(path, out h)) { r.Error = "no counter"; return r; }

        uint size = 0;
        uint count = 0;
        uint rc = HwPdhNative.PdhGetFormattedCounterArrayW(h, HwPdhNative.FMT_DOUBLE, ref size, ref count, IntPtr.Zero);
        if (rc != HwPdhNative.PDH_MORE_DATA && rc != 0) { r.Error = "size rc=" + rc; return r; }
        if (size == 0 || count == 0) { r.Ok = true; return r; }

        IntPtr buf = Marshal.AllocHGlobal((int)size);
        try {
            uint size2 = size;
            uint count2 = count;
            rc = HwPdhNative.PdhGetFormattedCounterArrayW(h, HwPdhNative.FMT_DOUBLE, ref size2, ref count2, buf);
            if (rc != 0) { r.Error = "data rc=" + rc; return r; }
            int itemSize = Marshal.SizeOf(typeof(HwPdhNative.HwPdhItem));
            r.Names = new string[count2];
            r.Values = new double[count2];
            for (int i = 0; i < count2; i++) {
                HwPdhNative.HwPdhItem it = (HwPdhNative.HwPdhItem)Marshal.PtrToStructure(
                    new IntPtr(buf.ToInt64() + i * itemSize), typeof(HwPdhNative.HwPdhItem));
                r.Names[i] = Marshal.PtrToStringUni(it.Name);
                r.Values[i] = (it.Status & 0x80000000u) != 0 ? double.NaN : it.Value;
            }
            r.Ok = true;
            return r;
        } finally { Marshal.FreeHGlobal(buf); }
    }

    public void Close() {
        if (_q != IntPtr.Zero) { HwPdhNative.PdhCloseQuery(_q); _q = IntPtr.Zero; }
    }
}
'@ -ReferencedAssemblies @()
}

# ---------- 计数器路径 ----------
$script:P = [ordered]@{
    CpuUtil   = '\Processor Information(_Total)\% Processor Utility'
    MemAvail  = '\Memory\Available MBytes'
    DiskIdle  = '\PhysicalDisk(_Total)\% Idle Time'
    DiskRead  = '\PhysicalDisk(_Total)\Disk Read Bytes/sec'
    DiskWrite = '\PhysicalDisk(_Total)\Disk Write Bytes/sec'
    NetRx     = '\Network Interface(*)\Bytes Received/sec'
    NetTx     = '\Network Interface(*)\Bytes Sent/sec'
    GpuEngine = '\GPU Engine(*)\Utilization Percentage'
    GpuMem    = '\GPU Adapter Memory(*)\Dedicated Usage'
}

# 虚拟/隧道网卡不算进“网络”（任务管理器也不会把 Teredo、vEthernet 当主网卡）
$script:NetSkip = 'Loopback|Pseudo|Teredo|ISATAP|vEthernet|Virtual|VMware|Hyper-V|WAN Miniport|Bluetooth|Wintun|TAP-|Npcap|VPN|Microsoft Wi-Fi Direct'

$script:ReLuid = [regex]'luid_(0x[0-9A-Fa-f]+)_(0x[0-9A-Fa-f]+)'

$Global:S = [ordered]@{
    Hist       = [ordered]@{ cpu = @(); mem = @(); disk = @(); gpu = @(); vram = @(); net = @() }
    Max        = 120
    Pdh        = $null
    PdhErr     = ''
    MemTotMB   = 0.0
    NetTick    = [DateTime]::UtcNow
    NetUp      = 0.0
    NetDown    = 0.0
    NetName    = ''
    GpuName    = ''
    GpuUtil    = 0.0
    GpuMemUsed = 0.0
    GpuMemTot  = 0.0
    GpuTemp    = 0.0
    GpuPower   = 0.0
    GpuClock   = 0.0
    NvsmiOk    = $false
    NvsmiNext  = [DateTime]::MinValue
    NvsmiPath  = ''
    BwTx       = 0.0
    BwRx       = 0.0
    BwOk       = $false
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

function Get-PdhDouble([string]$path) {
    if ($null -eq $Global:S.Pdh) { return [double]::NaN }
    return [double]$Global:S.Pdh.Get($path)
}

function Get-PdhArray([string]$path) {
    if ($null -eq $Global:S.Pdh) { return $null }
    $a = $Global:S.Pdh.GetArray($path)
    if ($null -eq $a) { return $null }
    if (-not $a.Ok) { return $null }
    return $a
}

function Update-Nvsmi {
    # 只负责名称/温度/功耗/时钟/显存总量；利用率走 PDH 引擎口径。
    if ([string]::IsNullOrEmpty($Global:S.NvsmiPath)) {
        if (Test-Path -LiteralPath 'C:\Windows\System32\nvidia-smi.exe') {
            $Global:S.NvsmiPath = 'C:\Windows\System32\nvidia-smi.exe'
        } else {
            $Global:S.NvsmiPath = 'nvidia-smi'
        }
    }
    try {
        $line = (& $Global:S.NvsmiPath --query-gpu=name,utilization.gpu,memory.used,memory.total,temperature.gpu,power.draw,clocks.sm --format=csv,noheader,nounits 2>$null | Select-Object -First 1)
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
}

function Initialize-Sampler {
    $Global:S.PdhErr = ''

    # 物理内存总量：任务管理器/资源监视器都以“可见物理内存”为分母
    if ($Global:S.MemTotMB -le 0) {
        try {
            $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
            $Global:S.MemTotMB = [double]$os.TotalVisibleMemorySize / 1KB
        } catch { $Global:S.MemTotMB = 0.0 }
    }

    # PDH：一次开好全部计数器，之后每帧只 Collect 一次
    try {
        $q = New-Object HwPdhQuery
        if (-not $q.IsOpen) { throw ("PDH 打开失败: " + $q.LastError) }
        $miss = @()
        foreach ($path in @($script:P.CpuUtil, $script:P.MemAvail, $script:P.DiskIdle, $script:P.DiskRead,
                            $script:P.DiskWrite, $script:P.NetRx, $script:P.NetTx,
                            $script:P.GpuEngine, $script:P.GpuMem)) {
            if (-not $q.Add($path)) { $miss += $path }
        }
        if ($miss.Count -gt 0) { $Global:S.PdhErr = 'PDH 缺失: ' + ($miss -join ' | ') }
        $Global:S.Pdh = $q
        # 速率型计数器要两次采样才有值，启动时预热一次
        [void]$q.Collect()
        Start-Sleep -Milliseconds 400
        [void]$q.Collect()
    } catch {
        $Global:S.Pdh = $null
        $Global:S.PdhErr = $_.Exception.Message
    }

    $Global:S.NvsmiNext = [DateTime]::UtcNow
}

function Get-CpuSample {
    # 每帧在这里 Collect 一次，后面几个采样函数直接读同一次快照（顺序不能乱）
    if ($null -ne $Global:S.Pdh) { [void]$Global:S.Pdh.Collect() }

    $cpu = Get-PdhDouble $script:P.CpuUtil
    if ([double]::IsNaN($cpu)) {
        try {
            $pi = Get-CimInstance Win32_PerfFormattedData_Counters_ProcessorInformation -Filter "Name='_Total'" -ErrorAction Stop
            $cpu = [double]$pi.PercentProcessorUtility
            $Global:S.Err = 'cpu: PDH 不可用，回退 WMI 处理器信息'
        } catch {
            try {
                $idle = (Get-CimInstance Win32_PerfFormattedData_PerfOS_Processor -Filter "Name='_Total'" -ErrorAction Stop).PercentIdleTime
                $cpu = 100.0 - [double]$idle
                $Global:S.Err = "cpu: 回退 % Processor Time"
            } catch {
                $cpu = 0.0
                $Global:S.Err = "cpu: $($_.Exception.Message)"
            }
        }
    }
    if ($cpu -lt 0) { $cpu = 0.0 }
    if ($cpu -gt 100) { $cpu = 100.0 }

    Add-Hist 'cpu' $cpu
    $o = [ordered]@{}
    $o.cpu  = [double][math]::Round($cpu, 0)   # 任务管理器是整数百分比
    $o.load = 0
    return $o
}

function Get-MemSample {
    $avail = Get-PdhDouble $script:P.MemAvail
    if ([double]::IsNaN($avail)) {
        try {
            $m = Get-CimInstance Win32_PerfFormattedData_PerfOS_Memory -ErrorAction Stop
            $avail = [double]$m.AvailableMBytes
        } catch { }
    }
    if ([double]::IsNaN($avail)) {
        $Global:S.Err = 'mem: 采集失败'
        return $null
    }
    if ($Global:S.MemTotMB -le 0) {
        try {
            $os = Get-CimInstance Win32_OperatingSystem -ErrorAction Stop
            $Global:S.MemTotMB = [double]$os.TotalVisibleMemorySize / 1KB
        } catch { }
    }
    $tot = $Global:S.MemTotMB
    if ($tot -le 0) { $tot = $avail + 1 }
    $used = $tot - $avail
    if ($used -lt 0) { $used = 0.0 }
    $pct = $used / $tot * 100.0

    Add-Hist 'mem' $pct
    $o = [ordered]@{}
    $o.memPct  = [double][math]::Round($pct, 0)
    $o.memUsed = [math]::Round($used / 1024.0, 1)
    $o.memTot  = [math]::Round($tot / 1024.0, 1)
    return $o
}

function Get-DiskSample {
    $idle = Get-PdhDouble $script:P.DiskIdle
    $rB   = Get-PdhDouble $script:P.DiskRead
    $wB   = Get-PdhDouble $script:P.DiskWrite

    if ([double]::IsNaN($idle)) {
        try {
            $s = Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk -Filter "Name='_Total'" -ErrorAction Stop
            $idle = [double]$s.PercentIdleTime
            if ([double]::IsNaN($rB)) { $rB = [double]$s.DiskReadBytesPerSec }
            if ([double]::IsNaN($wB)) { $wB = [double]$s.DiskWriteBytesPerSec }
        } catch {
            $Global:S.Err = "disk: $($_.Exception.Message)"
            $idle = 100.0
        }
    }
    if ([double]::IsNaN($rB)) { $rB = 0.0 }
    if ([double]::IsNaN($wB)) { $wB = 0.0 }

    # 任务管理器“活动时间” = 100 - 空闲时间（不是 % Disk Time，那个会超 100）
    $act = 100.0 - $idle
    if ($act -lt 0) { $act = 0.0 }
    if ($act -gt 100) { $act = 100.0 }

    Add-Hist 'disk' $act
    $o = [ordered]@{}
    $o.diskAct = [double][math]::Round($act, 0)
    $o.diskR   = [math]::Round($rB / 1MB, 2)
    $o.diskW   = [math]::Round($wB / 1MB, 2)
    return $o
}

function Get-NetworkSample {
    $down = [double]::NaN
    $up   = [double]::NaN
    $name = ''

    $aRx = Get-PdhArray $script:P.NetRx
    $aTx = Get-PdhArray $script:P.NetTx
    if (($null -ne $aRx) -and ($null -ne $aTx)) {
        $best = -1.0
        for ($i = 0; $i -lt $aRx.Names.Count; $i++) {
            $n = [string]$aRx.Names[$i]
            if ($n -match $script:NetSkip) { continue }
            $rx = [double]$aRx.Values[$i]
            if ([double]::IsNaN($rx)) { $rx = 0.0 }
            $tx = 0.0
            for ($j = 0; $j -lt $aTx.Names.Count; $j++) {
                if ($aTx.Names[$j] -eq $n) { $tx = [double]$aTx.Values[$j]; break }
            }
            if ([double]::IsNaN($tx)) { $tx = 0.0 }
            $sum = $rx + $tx
            if ($sum -gt $best) { $best = $sum; $down = $rx; $up = $tx; $name = $n }
        }
        if ($best -lt 0) { $down = 0.0; $up = 0.0 }
    }

    if ([double]::IsNaN($down)) {
        try {
            $best = -1.0
            foreach ($r in @(Get-CimInstance Win32_PerfFormattedData_Tcpip_NetworkInterface -ErrorAction Stop)) {
                if ($r.Name -match $script:NetSkip) { continue }
                $rx = [double]$r.BytesReceivedPerSec
                $tx = [double]$r.BytesSentPerSec
                if (($rx + $tx) -gt $best) { $best = $rx + $tx; $down = $rx; $up = $tx; $name = [string]$r.Name }
            }
            if ([double]::IsNaN($down)) { $down = 0.0; $up = 0.0 }
        } catch {
            $Global:S.Err = "net: $($_.Exception.Message)"
            $down = 0.0
            $up = 0.0
        }
    }

    $Global:S.NetTick = [DateTime]::UtcNow
    $Global:S.NetDown = $down / 1KB
    $Global:S.NetUp   = $up / 1KB
    $Global:S.NetName = $name

    $o = [ordered]@{}
    $o.netUpKB   = [math]::Round($Global:S.NetUp, 1)
    $o.netDownKB = [math]::Round($Global:S.NetDown, 1)
    $o.netName   = $name
    return $o
}

function Get-GpuSample {
    $now = [DateTime]::UtcNow
    if ($now -ge $Global:S.NvsmiNext) {
        $Global:S.NvsmiNext = $now.AddSeconds(5)   # 温度/功耗/显存总量 5 秒一抓，够用且省时
        Update-Nvsmi
    }

    $gpuPct    = [double]::NaN
    $vramUsed  = 0.0
    $primary   = ''

    # 引擎利用率：按 适配器 + 引擎类型 汇总，再取最大（任务管理器算法）
    $perAdapter = @{}
    $aEng = Get-PdhArray $script:P.GpuEngine
    if ($null -ne $aEng) {
        for ($i = 0; $i -lt $aEng.Names.Count; $i++) {
            $nm = [string]$aEng.Names[$i]
            $v  = [double]$aEng.Values[$i]
            if ([double]::IsNaN($v)) { continue }
            $m = $script:ReLuid.Match($nm)
            if (-not $m.Success) { continue }
            $idx = $nm.IndexOf('_engtype_')
            if ($idx -lt 0) { continue }
            $et = $nm.Substring($idx + 9)
            $et = $et -replace '_\d+$', ''       # Security_1 / OFA_0 → 同一类引擎
            $akey = $m.Groups[1].Value + '_' + $m.Groups[2].Value
            if (-not $perAdapter.ContainsKey($akey)) { $perAdapter[$akey] = @{} }
            $bucket = $perAdapter[$akey]
            if ($bucket.ContainsKey($et)) { $bucket[$et] += $v } else { $bucket[$et] = $v }
        }
    }

    # 显存：Dedicated Usage 按适配器归属，用来认出“独显”这张卡
    $memByAdapter = @{}
    $aMem = Get-PdhArray $script:P.GpuMem
    if ($null -ne $aMem) {
        for ($i = 0; $i -lt $aMem.Names.Count; $i++) {
            $nm = [string]$aMem.Names[$i]
            $v  = [double]$aMem.Values[$i]
            if ([double]::IsNaN($v)) { continue }
            $m = $script:ReLuid.Match($nm)
            if (-not $m.Success) { continue }
            $akey = $m.Groups[1].Value + '_' + $m.Groups[2].Value
            $memByAdapter[$akey] = [double]$v / 1MB
        }
    }

    $maxMem = -1.0
    foreach ($k in $memByAdapter.Keys) {
        if ($memByAdapter[$k] -gt $maxMem) { $maxMem = $memByAdapter[$k]; $primary = $k }
    }
    if (($primary -eq '') -and ($perAdapter.Count -gt 0)) {
        $bestU = -1.0
        foreach ($k in $perAdapter.Keys) {
            $mx = 0.0
            foreach ($t in $perAdapter[$k].Keys) { if ($perAdapter[$k][$t] -gt $mx) { $mx = $perAdapter[$k][$t] } }
            if ($mx -gt $bestU) { $bestU = $mx; $primary = $k }
        }
    }

    if (($primary -ne '') -and $perAdapter.ContainsKey($primary)) {
        $mx = 0.0
        foreach ($t in $perAdapter[$primary].Keys) { if ($perAdapter[$primary][$t] -gt $mx) { $mx = $perAdapter[$primary][$t] } }
        $gpuPct = $mx
    }
    if ([double]::IsNaN($gpuPct)) {
        if ($Global:S.NvsmiOk) { $gpuPct = [double]$Global:S.GpuUtil } else { $gpuPct = 0.0 }
    }
    if ($gpuPct -lt 0) { $gpuPct = 0.0 }
    if ($gpuPct -gt 100) { $gpuPct = 100.0 }

    if (($primary -ne '') -and $memByAdapter.ContainsKey($primary)) { $vramUsed = $memByAdapter[$primary] }

    $Global:S.GpuUtil = $gpuPct
    if ($Global:S.GpuMemTot -le 0) { $vramTot = 0.0 } else { $vramTot = [double]$Global:S.GpuMemTot }

    $vramPct = 0.0
    if ($vramTot -gt 0) { $vramPct = $vramUsed / $vramTot * 100.0 }

    Add-Hist 'gpu'  $gpuPct
    Add-Hist 'vram' $vramPct

    $o = [ordered]@{}
    $o.gpuPct   = [double][math]::Round($gpuPct, 0)
    $o.vramMB   = [int]$vramUsed
    $o.vramTot  = [int]$vramTot
    $o.vramPct  = [math]::Round($vramPct, 1)
    $o.gpuTemp  = [math]::Round($Global:S.GpuTemp, 0)
    $o.gpuPower = [math]::Round($Global:S.GpuPower, 1)
    $o.gpuClock = [int]$Global:S.GpuClock
    $o.gpuName  = $Global:S.GpuName
    $o.nvsmiOk  = $Global:S.NvsmiOk
    $o.bwOk     = $Global:S.BwOk
    $o.bwTxMBs  = $Global:S.BwTx
    $o.bwRxMBs  = $Global:S.BwRx
    return $o
}

function Get-TopProcesses {
    # 进程内存排行：任务管理器“内存”列按工作集排序，这里保持同一口径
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
        $o = [ordered]@{}
        $o.name = [string]$p.ProcessName
        $o.mem  = [math]::Round($p.WorkingSet64 / 1GB, 2)
        $out += $o
    }
    return $out
}

Initialize-Sampler
