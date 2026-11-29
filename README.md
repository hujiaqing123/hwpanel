# Hardware Monitor Panel（Windows 硬件监控悬浮条）

一个纯 PowerShell 5.1 + GDI+ WinForms 自绘的桌面悬浮监控条，置顶、半透明毛玻璃、鼠标穿透，
实时显示 **CPU / 内存 / 磁盘 / GPU / 网络** 占用，每项带迷你趋势曲线。

## 功能

- 五项指标：CPU 占用、内存占用、磁盘活动、GPU 利用率（nvidia-smi）、网络下行速率
- 网络速率自动换算 `Kbps / Mbps / Gbps`
- 每项独立彩色迷你趋势曲线（自适应量程，小波动也可见）
- 毛玻璃半透面板、大圆角、顶部高光、淡白描边
- 鼠标穿透（不拦截点击）、不在任务栏 / Alt-Tab 显示、置顶悬浮
- 开机自启，去重防双开

## 文件说明

| 文件 | 作用 |
| --- | --- |
| `monitor.ps1` | 主面板：自绘窗口、配色布局、刷新定时器、趋势曲线 |
| `collector.ps1` | 采集层：CPU / 内存 / 磁盘 / GPU / 网络性能采样与历史缓冲 |
| `start-panel.ps1` | 启动器：隐藏窗口启动，已有实例则退出（供开机自启调用） |
| `stop-panel.ps1` | 停止脚本：结束所有运行中的面板实例 |

## 运行环境

- Windows，PowerShell 5.1（系统自带，无需额外安装）
- 执行策略为 Restricted 时，用 `-ExecutionPolicy Bypass` 启动
- GPU 利用率依赖 `nvidia-smi`（NVIDIA 显卡）；无 N 卡时该项留空

## 用法

手动启动：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\start-panel.ps1
```

停止：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File .\stop-panel.ps1
```

自检渲染（不显示窗口，把当前帧写到 `selftest\bar.png`）：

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
