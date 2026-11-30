# 硬件监控悬浮条（横向 · 半透明玻璃 · 圆角 · 鼠标穿透 · 中文界面）
# 用法： powershell -NoProfile -ExecutionPolicy Bypass -File monitor.ps1
#
# 视觉：深色玻璃底 + 竖向微光渐变 + 圆角细边框 + 每项迷你趋势曲线，紧凑窄条。
# 行为：右上角悬浮、置顶、半透明、鼠标穿透（不拦截点击）、不在任务栏/Alt-Tab。
#       穿透后无法点击，退出只能靠 stop-panel.ps1（开机自启，常驻后台）。
#
# 重要教训（不要再犯）：
#   - 绝对不要给 $form.Region 赋一个 1x1 矩形。曾写过 Region = Rectangle(0,0,1,1) 想做圆角，
#     结果整个窗口可绘制区被裁成 1 像素：窗口样式/位置/置顶全正常、IsWindowVisible=True，
#     但屏幕上完全看不到内容，排查代价极大。要做圆角必须用覆盖整窗的 GraphicsPath。
#   - 本机截屏 API（CopyFromScreen / PrintWindow）取不到 WinForms 内容，验证渲染只能靠
#     面板自己把帧写盘（见 -SelfTest）。
#   - 半透明用 WS_EX_LAYERED + SetLayeredWindowAttributes（整窗统一 alpha），不要用
#     $form.Opacity（WinForms 的 Opacity 在 FormBorderStyle=None 下行为不稳）。
#   - 鼠标穿透用 WS_EX_TRANSPARENT + WS_EX_LAYERED 组合，单加 TRANSPARENT 无效。
#   - 圆角用 GraphicsPath 生成覆盖整窗的圆角矩形 Region（不是 1x1），配合自绘边框。

$ErrorActionPreference = 'Stop'

$script:Dir = Split-Path -Parent $MyInvocation.MyCommand.Path
$code = Get-Content (Join-Path $Dir 'collector.ps1') -Raw
Invoke-Expression $code

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

# ---------- Win32 互操作：半透明 + 鼠标穿透 ----------
if (-not ('HwWin32' -as [type])) {
Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class HwWin32 {
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr hWnd, int nIndex);
    [DllImport("user32.dll")] public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);
    [DllImport("user32.dll")] public static extern bool SetLayeredWindowAttributes(IntPtr hWnd, uint crKey, byte bAlpha, uint dwFlags);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hAfter, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern IntPtr SetProcessDpiAwarenessContext(IntPtr value);

    public const uint SWP_NOMOVE     = 0x0002;
    public const uint SWP_NOZORDER   = 0x0004;
    public const uint SWP_NOACTIVATE = 0x0010;

    public const int GWL_EXSTYLE = -20;
    public const int WS_EX_TRANSPARENT = 0x00000020;  // 鼠标穿透
    public const int WS_EX_LAYERED     = 0x00080000;  // 分层窗口（半透明前提）
    public const int WS_EX_TOOLWINDOW  = 0x00000080;  // 不在任务栏/Alt-Tab 显示
    public const uint LWA_ALPHA = 0x00000002;

    // 注意：本机 LWA_COLORKEY 与 LWA_ALPHA 组合失效，会整片显示底色，不要用色键。
    // 半透明只走整窗统一 alpha；底色由玻璃填充铺满整窗盖住。
    public static void SetTransparentClickThrough(IntPtr hWnd, byte alpha) {
        int ex = GetWindowLong(hWnd, GWL_EXSTYLE);
        ex |= WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW;
        SetWindowLong(hWnd, GWL_EXSTYLE, ex);
        SetLayeredWindowAttributes(hWnd, 0, alpha, LWA_ALPHA);
    }

    // 声明进程 DPI 感知：避免系统把窗口位图拉伸导致发虚马赛克。优先 PerMonitorV2，旧系统回退 System。
    public static void EnableDpiAwareness() {
        try {
            // -4 = PER_MONITOR_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2
            if (SetProcessDpiAwarenessContext((IntPtr)(-4)) != IntPtr.Zero) { return; }
        } catch { }
        try { SetProcessDPIAware(); } catch { }
    }
}
'@ -ReferencedAssemblies @()
}

# 注意：本机为 150% 缩放（DPI 144），PowerShell 5.1 的 WinForms 未做 DPI 适配，
# 开启进程 DPI 感知反而会让窗口尺寸按 96/144 换算错乱；因此保持默认 unaware，
# 交由系统 DPI 虚拟化，清晰度由字号与渲染质量提示保证。

# ---------- 配色（CSS 毛玻璃：5% 白底 / 6% 白边框 / slate 柔影）----------
# 对应 .glass-card: background rgba(255,255,255,0.05); border 1px rgba(255,255,255,0.06);
#                   border-radius 36px; box-shadow 0 12px 32px rgba(15,23,42,0.18)
$script:C_BgTop  = [System.Drawing.Color]::FromArgb(46, 255, 255, 255)  # 玻璃顶 ≈9% 白叠加
$script:C_BgBot  = [System.Drawing.Color]::FromArgb(28, 255, 255, 255)  # 玻璃底 ≈6% 白叠加
$script:C_Border = [System.Drawing.Color]::FromArgb(58, 255, 255, 255)  # 1px 淡白边框 ≈0.06
$script:C_Sep    = [System.Drawing.Color]::FromArgb(50, 255, 255, 255)  # 分隔线（淡白）
$script:C_Dim    = [System.Drawing.Color]::FromArgb(66, 74, 88)      # 标签（弱化但可读）
$script:C_Shadow = [System.Drawing.Color]::FromArgb(15, 23, 42)         # 投影色 slate-900
$script:C_Cpu    = [System.Drawing.Color]::FromArgb(30, 110, 210)
$script:C_Mem    = [System.Drawing.Color]::FromArgb(150, 80, 210)
$script:C_Disk   = [System.Drawing.Color]::FromArgb(30, 150, 80)
$script:C_Gpu    = [System.Drawing.Color]::FromArgb(210, 120, 20)
$script:C_Net    = [System.Drawing.Color]::FromArgb(20, 150, 175)
$script:C_Warn   = [System.Drawing.Color]::FromArgb(255, 140, 118)
$script:C_Crit   = [System.Drawing.Color]::FromArgb(255, 84, 84)

# 整窗透明度（0-255）。190 ≈ 75% 不透明，透出后方内容，保留小字可读性。
$script:Alpha = 178
$script:Radius    = 15   # 大圆角胶囊（窄条半径上限，对应 CSS 36px）
$script:Shadow    = 0    # 无边距：玻璃填充铺满整窗，底色被盖住
$script:ShadowBot = 0

function Get-LevelColor([double]$pct, [System.Drawing.Color]$normal) {
    if ($pct -ge 90) { return $script:C_Crit }
    if ($pct -ge 75) { return $script:C_Warn }
    return $normal
}

# ---------- 布局常量（紧凑窄条，加高保证文字清晰）----------
$script:ItemW = 54
$script:BarH  = 32
$script:PadX  = 8
$script:SepW  = 1

# ---------- 窗口 ----------
$form = New-Object System.Windows.Forms.Form
$form.Text = '硬件监控'
$form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
$form.StartPosition = [System.Windows.Forms.FormStartPosition]::Manual
$form.Topmost = $true
$form.ShowInTaskbar = $false
$form.BackColor = [System.Drawing.Color]::FromArgb(210, 214, 222)  # 兜底底色，会被玻璃填充铺满盖住
$form.KeyPreview = $false

$script:Items = @(
    @{ key = 'cpu';  label = 'CPU';  color = $script:C_Cpu;  w = 60; pct = 0.0; val = '--' },
    @{ key = 'mem';  label = '内存'; color = $script:C_Mem;  w = 70; pct = 0.0; val = '--' },
    @{ key = 'disk'; label = '硬盘'; color = $script:C_Disk; w = 70; pct = 0.0; val = '--' },
    @{ key = 'gpu';  label = 'GPU';  color = $script:C_Gpu;  w = 60; pct = 0.0; val = '--' },
    @{ key = 'net';  label = '网络'; color = $script:C_Net;  w = 120; pct = 0.0; val = '--' }
)

# 玻璃主体尺寸与原点；各栏宽度不等（网络栏单位名长，单独加宽）
$sumW = ($script:Items | ForEach-Object { [int]$_.w } | Measure-Object -Sum).Sum
$bw = $script:PadX * 2 + $sumW + ($script:SepW * ($script:Items.Count - 1))
$bh = $script:BarH
$ox = 0
$oy = 0
$W = $bw
$H = $bh
$form.Size = New-Object System.Drawing.Size($W, $H)

# 位置：屏幕右上角
$wa = [System.Windows.Forms.SystemInformation]::WorkingArea
$form.Location = New-Object System.Drawing.Point(($wa.Right - $W - 12), ($wa.Top + 8))

# 圆角 Region：覆盖整窗的大圆角矩形（含阴影边距，外围投影不被裁）；不是 1x1，那是历史 bug。
function Set-RoundedRegion($frm, [int]$r) {
    $w = $frm.Width; $h = $frm.Height
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = $r * 2
    $path.AddArc(0, 0, $d, $d, 180, 90)
    $path.AddArc($w - $d, 0, $d, $d, 270, 90)
    $path.AddArc($w - $d, $h - $d, $d, $d, 0, 90)
    $path.AddArc(0, $h - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    $frm.Region = New-Object System.Drawing.Region($path)
    $path.Dispose()
}

# 整条用一个 PictureBox 自绘
$pic = New-Object System.Windows.Forms.PictureBox
$pic.Dock = [System.Windows.Forms.DockStyle]::Fill
$pic.BackColor = [System.Drawing.Color]::FromArgb(210, 214, 222)  # 兜底底色，会被玻璃填充铺满盖住
$form.Controls.Add($pic)

# ---------- 字体（标签弱化 / 数值突出，比例约 1 : 1.43）----------
$script:F_Label = New-Object System.Drawing.Font('Microsoft YaHei UI', 7.5, [System.Drawing.FontStyle]::Regular)
$script:F_Val   = New-Object System.Drawing.Font('Segoe UI', 10.5, [System.Drawing.FontStyle]::Bold)
$script:F_ValSmall = New-Object System.Drawing.Font('Segoe UI', 9.5, [System.Drawing.FontStyle]::Bold)

# ---------- 自绘 ----------
$script:SelfTest = ($args -contains '-SelfTest')
$script:SelfTestDir = Join-Path $Dir 'selftest'

function New-RoundedPath([single]$w, [single]$h, [single]$r) {
    $path = New-Object System.Drawing.Drawing2D.GraphicsPath
    $d = $r * 2
    $path.AddArc(0, 0, $d, $d, 180, 90)
    $path.AddArc($w - $d, 0, $d, $d, 270, 90)
    $path.AddArc($w - $d, $h - $d, $d, $d, 0, 90)
    $path.AddArc(0, $h - $d, $d, $d, 90, 90)
    $path.CloseFigure()
    return $path
}

function Draw-Bar {
    $w = $pic.Width
    $h = $pic.Height
    if ($w -lt 20 -or $h -lt 20) { return }

    $bmp = New-Object System.Drawing.Bitmap($w, $h)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::Half
    $g.TextRenderingHint = [System.Drawing.Text.TextRenderingHint]::AntiAliasGridFit
    # 兜底深灰铺满整窗：杜绝圆角角落透明露底（之前黑边/洋红的根源）
    $g.Clear([System.Drawing.Color]::FromArgb(210, 214, 222))

    # 文字对齐格式：同一矩形内垂直居中，标签靠左、数值靠右
    $sfNear = New-Object System.Drawing.StringFormat
    $sfNear.Alignment = [System.Drawing.StringAlignment]::Near
    $sfNear.LineAlignment = [System.Drawing.StringAlignment]::Center
    $sfFar = New-Object System.Drawing.StringFormat
    $sfFar.Alignment = [System.Drawing.StringAlignment]::Far
    $sfFar.LineAlignment = [System.Drawing.StringAlignment]::Center

    $ox = 0
    $oy = 0
    $bw = $w
    $bh = $h
    $r = [single]$script:Radius

    # 玻璃主体：5% 白竖向渐变，圆角路径铺满整窗
    $bgPath = New-RoundedPath ([single]$bw) ([single]$bh) $r
    $bgRect = New-Object System.Drawing.RectangleF([single]$ox, [single]$oy, [single]$bw, [single]$bh)
    $brBg = New-Object System.Drawing.Drawing2D.LinearGradientBrush($bgRect, $script:C_BgTop, $script:C_BgBot, [System.Drawing.Drawing2D.LinearGradientMode]::Vertical)
    $g.FillPath($brBg, $bgPath)
    $brBg.Dispose()

    $g.SetClip($bgPath)

    # 顶部玻璃高光（上沿一道淡反光）
    $hlBrush = New-Object System.Drawing.SolidBrush([System.Drawing.Color]::FromArgb(22, 255, 255, 255))
    $g.FillRectangle($hlBrush, [single]$ox, [single]$oy, [single]$bw, 1)
    $hlBrush.Dispose()
    $g.ResetClip()

    # 1px 淡白边框（rgba 255,255,255,0.06）
    $penBorder = New-Object System.Drawing.Pen($script:C_Border, 0.75)
    $g.DrawPath($penBorder, $bgPath)
    $penBorder.Dispose()

    $x = $ox + $script:PadX
    for ($i = 0; $i -lt $script:Items.Count; $i++) {
        $it = $script:Items[$i]
        $iw = [int]$it.w
        $accent = Get-LevelColor ([double]$it.pct) $it.color

        $brDim  = New-Object System.Drawing.SolidBrush($script:C_Dim)
        $brMain = New-Object System.Drawing.SolidBrush($accent)

        # 标签靠左、数值靠右：同一矩形内垂直居中；宽度不足时数值自动缩字号，避免压住标签
        $val = [string]$it.val
        $avail = $iw - 4
        $labelW = $g.MeasureString($it.label, $script:F_Label).Width
        $valFont = $script:F_Val
        $valW = $g.MeasureString($val, $valFont).Width
        if (($labelW + $valW + 8) -gt $avail) {
            $valFont = $script:F_ValSmall
            $valW = $g.MeasureString($val, $valFont).Width
        }
        $textRect = New-Object System.Drawing.RectangleF([single]($x + 2), [single]$oy, [single]$avail, [single]16)
        $g.DrawString($it.label, $script:F_Label, $brDim, $textRect, $sfNear)
        $g.DrawString($val, $valFont, $brMain, $textRect, $sfFar)

        # 迷你趋势曲线：渐变面积 + 细发光折线
        $hist = $Global:S.Hist[$it.key]
        $cy = $oy + 20
        $ch = 10
        if ($null -ne $hist -and $hist.Count -ge 2) {
            $n = $hist.Count
            $maxN = $Global:S.Max
            $cnt = [math]::Min($n, $maxN)
            # 自适应量程：按历史最大值缩放（下限 20%），让内存等小波动指标也有起伏
            $hmax = 20.0
            foreach ($hv in $hist) { if ([double]$hv -gt $hmax) { $hmax = [double]$hv } }
            $pts = New-Object System.Drawing.PointF[] $cnt
            for ($k = 0; $k -lt $cnt; $k++) {
                $v = [double]$hist[$n - $cnt + $k]
                if ($v -lt 0) { $v = 0 }
                if ($v -gt 100) { $v = 100 }
                $frac = $v / $hmax
                if ($frac -gt 1) { $frac = 1 }
                $px = $x + ($iw * ($k / [double]($cnt - 1)))
                $py = $cy + $ch - ($ch * $frac)
                $pts[$k] = New-Object System.Drawing.PointF([single]$px, [single]$py)
            }

            # 渐变面积填充（从 accent 半透明到透明）
            $fillPts = New-Object System.Drawing.PointF[] ($cnt + 2)
            [Array]::Copy($pts, $fillPts, $cnt)
            $fillPts[$cnt]     = New-Object System.Drawing.PointF([single]($x + $iw), [single]($cy + $ch))
            $fillPts[$cnt + 1] = New-Object System.Drawing.PointF([single]$x, [single]($cy + $ch))
            $rectF = New-Object System.Drawing.RectangleF([single]$x, [single]$cy, [single]$iw, [single]$ch)
            $cTop = [System.Drawing.Color]::FromArgb(70, $accent.R, $accent.G, $accent.B)
            $cBot = [System.Drawing.Color]::FromArgb(0, $accent.R, $accent.G, $accent.B)
            $brFill = New-Object System.Drawing.Drawing2D.LinearGradientBrush($rectF, $cTop, $cBot, [System.Drawing.Drawing2D.LinearGradientMode]::Vertical)
            $g.FillPolygon($brFill, $fillPts)
            $brFill.Dispose()

            # 发光：先画宽而淡的线，再画细亮线
            $glowColor = [System.Drawing.Color]::FromArgb(60, $accent.R, $accent.G, $accent.B)
            $penGlow = New-Object System.Drawing.Pen($glowColor, 2.2)
            $g.DrawLines($penGlow, $pts)
            $penGlow.Dispose()
            $penLine = New-Object System.Drawing.Pen($accent, 1.3)
            $g.DrawLines($penLine, $pts)
            $penLine.Dispose()
        } else {
            $penLine = New-Object System.Drawing.Pen($accent, 1.3)
            $g.DrawLine($penLine, [single]$x, [single]($cy + $ch), [single]($x + $iw), [single]($cy + $ch))
            $penLine.Dispose()
        }

        $brDim.Dispose()
        $brMain.Dispose()

        # 分隔线
        if ($i -lt ($script:Items.Count - 1)) {
            $brSep = New-Object System.Drawing.SolidBrush($script:C_Sep)
            $g.FillRectangle($brSep, ($x + $iw), ($oy + 7), $script:SepW, ($bh - 14))
            $brSep.Dispose()
        }

        $x += $iw + $script:SepW
    }

    $bgPath.Dispose()
    $g.Dispose()

    if ($script:SelfTest) {
        try {
            if (-not (Test-Path $script:SelfTestDir)) {
                New-Item -ItemType Directory -Path $script:SelfTestDir -Force | Out-Null
            }
            $bmp.Save((Join-Path $script:SelfTestDir 'bar.png'), [System.Drawing.Imaging.ImageFormat]::Png)
        } catch { }
    }

    $old = $pic.Image
    $pic.Image = $bmp
    if ($null -ne $old) { $old.Dispose() }
}

# ---------- 刷新 ----------
function Refresh-All {
    $cpu = Get-CpuSample
    $mem = Get-MemSample
    $dsk = Get-DiskSample
    $gpu = Get-GpuSample
    $net = Get-NetworkSample

    foreach ($it in $script:Items) {
        switch ($it.key) {
            'cpu' { $it.pct = [double]$cpu.cpu;  $it.val = "$($cpu.cpu)%" }
            'mem' { if ($null -ne $mem) { $it.pct = [double]$mem.memPct; $it.val = "$($mem.memPct)%" } }
            'disk' { $it.pct = [double]$dsk.diskAct; $it.val = "$($dsk.diskAct)%" }
            'gpu' { $it.pct = [double]$gpu.gpuPct; $it.val = "$($gpu.gpuPct)%" }
            'net' {
                $dn = [double]$net.netDownKB          # 采集口径：KB/s
                $kbps = $dn * 8.0                     # 换算成千比特/秒（Kbps）
                $it.pct = 0.0
                if ($kbps -ge 1048576.0) {
                    $it.val = "$([math]::Round($kbps / 1048576.0, 2)) Gbps"
                } elseif ($kbps -ge 1024.0) {
                    $it.val = "$([math]::Round($kbps / 1024.0, 1)) Mbps"
                } else {
                    $it.val = "$([math]::Round($kbps, 0)) Kbps"
                }
                $norm = [math]::Min(100.0, ($dn / (2 * 1024.0)) * 100.0)
                Add-Hist 'net' $norm
            }
        }
    }

    Draw-Bar
}

# ---------- 定时器 ----------
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 500
$timer.Add_Tick({ Refresh-All })

# 自检模式：按真实采集连续跑 16 帧（曲线是真实历史），渲染条 PNG 后退出，不显示窗口。
if ($script:SelfTest) {
    $timer.Stop()
    $form.Visible = $false
    for ($i = 0; $i -lt 16; $i++) {
        Refresh-All
        Start-Sleep -Milliseconds 500
    }
    Refresh-All
    $vals = ''
    foreach ($it in $script:Items) { $vals += (" {0}={1}" -f $it.label, $it.val) }
    Write-Output ("SELFTEST_DONE dir=$script:SelfTestDir" + $vals)
    $form.Close()
    return
}

# 启动即刷一次
Refresh-All
$timer.Start()

# 窗口显示后：先强制压到目标尺寸（WinForms 创建时会把无标题栏窗口兜底到 ~39px 高），
# 再应用圆角 Region + 半透明 + 鼠标穿透（必须等句柄创建，故在 Shown 里做）。
$form.Add_Shown({
    try {
        $flags = [HwWin32]::SWP_NOMOVE -bor [HwWin32]::SWP_NOZORDER -bor [HwWin32]::SWP_NOACTIVATE
        [HwWin32]::SetWindowPos($form.Handle, [IntPtr]::Zero, 0, 0, $W, $H, $flags)
    } catch { }
    try { Set-RoundedRegion $form ($script:Radius + $script:Shadow) } catch { }
    try { [HwWin32]::SetTransparentClickThrough($form.Handle, [byte]$script:Alpha) } catch { }
})

[void]$form.ShowDialog()
