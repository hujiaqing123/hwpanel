# Hardware Monitor Panel（Windows 硬件监控悬浮条）

一个纯 PowerShell 5.1 + GDI+ WinForms 自绘的桌面悬浮监控条，置顶、半透明毛玻璃、鼠标穿透，
实时显示 **CPU / 内存 / 磁盘 / GPU / 网络** 占用，每项带迷你趋势曲线。

![预览](preview.png)

## 数据口径（与任务管理器 / 资源监视器同源）

采集层不再自己估算，而是直接用 PDH（`PdhAddEnglishCounterW`）挂任务管理器和资源监视器
底层使用的同一批性能计数器，数值可直接对照：

| 指标 | 计数器 | 说明 |
| --- | --- | --- |
| CPU | `\Processor Information(_Total)\% Processor Utility` | 任务管理器显示的就是这一支；不是 `100 - % Processor Time` |
| 内存 | `\Memory\Available MBytes` | 使用中 = 物理总量 - 可用，对应任务管理器“使用中” |
| 磁盘 | `\PhysicalDisk(_Total)\% Idle Time` | 活动时间 = 100 - 空闲，对应任务管理器“活动时间” |
| GPU | `\GPU Engine(*)\Utilization Percentage` | 按“适配器 + 引擎类型”求和后取最大值，即任务管理器的 GPU 算法 |
| 网络 | `\Network Interface(*)\Bytes Received/sec` | 取最忙的一张物理网卡，排除 Teredo / vEthernet 等虚拟网卡 |

> 旧版用 `100 - % Processor Time`、`% Disk Time`、nvidia-smi 的 SM 利用率，实测会与任务管理器
> 差出几个到十几百分点；现在改为同源计数器后可以直接对齐。

采样成本：一次 PDH `Collect` 实测约 5~11 ms，500 ms 一帧真正跟得上任务管理器；
旧版每次刷新 5 次 WMI 查询固定约 1.5 s，画面会滞后 1~2 秒。

## 功能

- 五项指标：CPU 占用、内存占用、磁盘活动率、GPU 利用率、网络下行速率
- 网络速率自动换算 `Kbps / Mbps / Gbps`
- 每项独立彩色迷你趋势曲线（自适应量程，小波动也可见）
- 毛玻璃半透面板、大圆角、顶部高光、淡白描边
- 鼠标穿透（不拦截点击）、不在任务栏 / Alt-Tab 显示、置顶悬浮
- 开机自启，去重防双开

## 文件说明

| 文件 | 作用 |
| --- | --- |
| `monitor.ps1` | 主面板：自绘窗口、配色布局、刷新定时器、趋势曲线 |
| `collector.ps1` | 采集层：PDH 计数器采样、GPU 引擎聚合、历史缓冲，WMI 兜底 |
| `start-panel.ps1` | 启动器：隐藏窗口启动，已有实例则退出（供开机自启调用） |
| `stop-panel.ps1` | 停止脚本：结束所有运行中的面板实例 |

## 运行环境

- Windows 10 / 11，PowerShell 5.1（系统自带，无需额外安装）
- 执行策略为 Restricted 时，用 `-ExecutionPolicy Bypass` 启动
- GPU 利用率走 `GPU Engine` 性能计数器，核显 / 独显都可用；
  `nvidia-smi` 只用于补充显卡名称、温度、功耗和显存总量，没有 N 卡也不影响 GPU 利用率

## 用法

手动启动：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\start-panel.ps1
```

停止：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\stop-panel.ps1
```

自检渲染（不显示窗口，按真实采集跑 16 帧后把当前帧写到 `selftest\bar.png`）：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\monitor.ps1 -SelfTest
```

## 开机自启

`start-panel.ps1` 对应注册表项（`HKCU`，无需管理员）：

```
HKCU\Software\Microsoft\Windows\CurrentVersion\Run
  HardwareMonitorPanel = powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File <start-panel.ps1 完整路径>
```

## 说明与局限

- 面板为 GDI+ 分层窗口自绘，半透明靠整窗统一 alpha；无法读取窗口后方像素，
  因此不支持真实背景高斯模糊 / 饱和度增强 / 边缘折射。
- 面板底色与文字色为固定方案，不能随壁纸明暗自动反色。
- 脚本需保存为 **UTF-8 带 BOM**，否则 5.1 按 GBK 解码中文注释会乱码并报假语法错误。
- 目前网络只显示下行；任务管理器的“发送”暂未单独占栏。
