# BBRv3 VPS 内核

基于 [XanMod](https://xanmod.org) 内核 fork，集成 Google [BBRv3](https://github.com/google/bbr/tree/v3)，针对 VPS 深度优化。

## 一键安装

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/c000127/Actions-bbr-v3/main/install.sh)
```

首页分别显示当前生效的内核类型、正在运行的版本、已安装的标准版和激进版，以及当前默认拥塞算法和默认队列。
内核类型根据 `uname -r` 的版本标识判断；同名第三方内核的源码无法仅凭标识验证。
即使激进内核正在运行，只有默认拥塞算法为 `bbr` 时，新连接才会默认使用该内核的 BBR；
如果 Skyline 等程序设置了其他算法，首页会明确显示 BBR 当前未作为默认算法。
菜单 **3** 会列出全部已安装的内核版本与 XanMod 修订号，并标记正在运行的版本。
默认队列不等于现有网卡的实际队列；应用也可以为单个连接选择其他拥塞算法。
非交互终端的输出不带颜色；交互终端可以设置 `NO_COLOR=1` 关闭颜色。

## 内核配置

| 配置项 | 值 | 说明 |
|---|---|---|
| 拥塞控制 | BBR v3（内置默认）+ CUBIC + Reno | BBRv3 默认，同时内置 CUBIC/Reno 便于逐路由或 ECMP 乱序链路回退 |
| 队列 | fq（默认）+ fq_codel | BBR 最佳搭配 |
| 虚拟化/网络 | virtio_net / tun / inet_tcp_diag / cls_bpf / act_bpf 内置 | 消除 KVM 启动期模块竞态，完整支持 eBPF `struct_ops` 与 `ss -tinm` |
| 定时器 | NO_HZ_IDLE | VPS 低开销 |
| 抢占 | PREEMPT_LAZY | 平衡延迟和吞吐 |
| 时钟 | HZ=250 | VPS 最佳平衡 |
| 压缩 | ZSTD | 内核 + 模块均使用 |
| eBPF | BTF 已启用 | CO-RE 与 `struct_ops`（含 Skyline Speeder）支持 |
| 精简 | 禁用 ~30 个驱动 | 声卡、显卡、WiFi、蓝牙等 |

## 构建流程

```
XanMod GitLab → GitHub Actions → GCC 16 + ccache → VPS config → .deb → Release
```

`build.yml` 使用 `x86-64.config` 作为基础配置，再设置和验证构建选项；
`optimize-config.ps1` 是单独运行的配置优化工具，不是构建工作流的必经步骤。
`CompatibilityTest.yml` 用于测试 Google BBRv3 源码与 mainline、stable 内核的兼容性。

## 实验性激进版（v2：晚高峰零膨胀保底）

激进版是独立的 x86_64 内核：使用 `x86-64-aggressive.config`，构建时在 XanMod 自带的 BBRv3 源码上应用以下参数。
相比 v1（`CRUISE 1.2×` 会在干净国际链路上制造 +23～102ms 稳态排队膨胀），v2 保持 `STARTUP=2.77×` 与 `PROBE_BW CRUISE=1.0×` 零膨胀，只定向放宽丢包容忍与丢包后恢复速率，从而同时兼顾**晚高峰直连抗随机丢包**与**国际中转干净链路低延迟**：

| 参数 | 标准版 | 激进版 v2（零膨胀） | 作用说明 |
|---|---|---|---|
| STARTUP 发送速率增益 | 2.77× | 2.77×（保持） | 避免干净链路启动期过冲 |
| PROBE_BW 巡航增益 (CRUISE) | 1.0× | 1.0×（保持） | **消除干净链路稳态队列膨胀** |
| BBR 内部丢包阈值 (`loss_thresh`) | 2% | 25% | 抵抗 5–15% 晚高峰非拥塞随机/监管丢包 |
| 因丢包提前退出 STARTUP (`full_loss_cnt`) | 6 | 0（禁用） | 避免启动期随机丢包过早截断带宽探测 |
| 丢包降幅 (`beta`) | 30% | 15% | 触发高丢包时温和回调而非骤降 |
| 预留裕度 (`inflight_headroom`) | 15% | 10% | 减少丢包后的保守带宽浪费 |
| 丢包后带宽重探测周期 (`probe_base` / `max_rounds`) | 2s / 63r | 1s / 32r | 晚高峰微突发丢包后 2× 更快恢复满速 |
| 单包 TLP 探测降速 (`loss_probe_recovery`) | true | false | 忽略偶发尾包超时误降速 |

Linux `7.3.6-xanmod1` 隔离 `netns`（100 Mbps，单流 10s）同场对照实测：

| 场景 | 标准 BBRv3 | 旧激进 v1 (`CRUISE 1.2×`) | 新激进 v2 (`CRUISE 1.0×`) |
|---|---|---|---|
| 干净链路 50ms RTT | 92.39 Mbps · 78.0ms | 92.54 Mbps · 100.6ms (+23ms 膨胀) | **92.28 Mbps · 67.5ms · 0 重传** |
| 干净链路 150ms RTT | 85.83 Mbps · 187.7ms | 86.30 Mbps · 289.4ms (+102ms 膨胀) | **85.94 Mbps · 213.2ms · 0 重传** |
| 晚高峰 5% 数据 / 1% ACK 丢包 | 13.25 Mbps | 78.23 Mbps (56.8ms) | **75.11 Mbps (51.7ms)** |
| 晚高峰 10% 数据 / 2% ACK 丢包 | 4.59 Mbps | 42.04 Mbps | **58.62 Mbps (+12.8×)** |
| 晚高峰 15% 数据 / 3% ACK 丢包 | 2.82 Mbps | 42.25 Mbps (6388 retr) | **36.93 Mbps (5634 retr)** |
| CN2 25% 乱序 + 1% 丢包 | 32.37 Mbps | 45.83 Mbps | **60.13 Mbps (+86%)** |

25% 是 BBR 内部判断采样的阈值，**不是**保证网络可以承受的物理丢包率。ECN 和其他丢包恢复机制仍保留。

## 通用网络保底优化（`scripts/vps-net-tune.sh`）

仅装内核不等于开箱即最优：不同 VPS 存在 460MB 小内存 `8M` 缓冲 OOM、默认 `fq flow_limit 100p` 丢包、`tcp_slow_start_after_idle=1` 窗口塌缩、`udp_rmem_min=4096` 丢包、多核单队列 VirtIO 未开 RPS、以及 `systemd-networkd`/IPv6 RA 静默冲掉 `initcwnd 32` 等共性问题。

本项目内置硬件/内存自适应、冲突安全且可一键回滚的底层保底优化工具（可在 `install.sh` 菜单 **9** 调用，或直接运行）：

```bash
# 应用/更新通用网络保底优化（按 RAM 分 4 档 S/M/L/XL，自动保留 Skyline 与用户锁定的 CC）
sudo bash scripts/vps-net-tune.sh apply
# 审计当前 NIC / Qdisc / Sysctl / 路由漂移（有漂移时返回码 2）
sudo bash scripts/vps-net-tune.sh audit
# 完整回滚并恢复原系统配置
sudo bash scripts/vps-net-tune.sh rollback
```

- **NIC 层**：当 `CPU 数 > RX 队列数` 时自动启用 RPS/RFS，保护 `txqueuelen >= 1000` 并保守检查 ring buffer。
- **Qdisc 层**：多队列网卡保留 `mq` 并逐子队列配置高 BDP `fq`（按内存分级 `flow_limit 2048–8192`）；单队列网卡替换旧 `htb`/低 `flow_limit` 为纯 `fq`（绝不触碰 `clsact`）。
- **Sysctl 层**：按内存分级配置缓冲，统一启用 `tcp_slow_start_after_idle=0`、`tcp_thin_linear_timeouts=1`、`tcp_no_metrics_save=1`、`tcp_mtu_probing=1`、`tcp_ecn=2`、`tcp_fastopen=1027`、`tcp_notsent_lowat`（256K/512K）、`udp_rmem_min/udp_wmem_min=16384`；检测到 Skyline Speeder 或用户在其他 `sysctl.d` 锁定的非 BBR 算法（如 `reno`）时自动保留。
- **路由防漂移层**：对使用 nexthop 对象的 IPv6 RA 路由保留 `nhid` 原位替换（剥离 `via`/`dev`/`expires`/`hoplimit` 瞬态字段，避免产生重复默认路由），自动兼容多默认路由与 ECMP 多路径，为默认 IPv4/IPv6 路由设置 `initcwnd 32 initrwnd 32`，并通过 `xanmod-net-tune.service` + 5 分钟轻量 `xanmod-net-tune.timer` + `if-up.d` 钩子防止 DHCP/RA 刷新覆写；支持 `/etc/xanmod-bbr/routes.conf` 声明逐跳路由（如中转到落地机 `congctl bbr rto_min 50ms`）。

GitHub Actions 的“检查上游并构建两个 BBRv3 内核”每 6 小时检查一次 XanMod 上游，
新版本会固定使用同一个上游标签和提交并并行构建标准版和激进版。Release 的构建记录包含上游与项目提交、
两版共同的输入摘要、最终配置摘要和包校验值；只有构建身份及资源完整时才会跳过。共享构建输入改变、缺包或
上次构建失败时，下次检查会重新构建或补齐。手动工作流也可以选择重新构建或只生成 Actions 产物。
新产物上传并校验完成后才更新当前构建记录；旧资源和用户添加的其他资源会保留，安装器只下载记录中的完整包。
定时任务需要位于仓库默认分支，GitHub 的调度可能延迟。原有的单配置手动构建入口仍可使用。
手动运行“构建 VPS 优化的 BBRv3 内核（XanMod）”时，可在 `profile` 中选择 `standard` 或 `aggressive`。
公开仓库连续 60 天没有仓库活动时，GitHub 可能自动停用定时工作流；可在 Actions 页面重新启用。

激进版产物发布到单独的
`aggressive-x86_64-<版本>` Release。新的两版内核在版本号中包含构建标识，例如
`7.3.0-b<输入摘要>r<构建编号>a1-aggressive-xanmod1`；同一 Linux 版本的重新构建可以与旧内核并存。
安装脚本同时识别旧版不带构建标识的内核。运行一键安装脚本后：

- 菜单 **6** 安装或更新激进版，菜单 **7** 选择激进版版本，菜单 **8** 卸载激进版。
- 菜单 **1、2、4** 仍管理标准版，菜单 **3** 查看两种内核状态；升级时保留已有内核作为回退。
- 两种内核的安装都不创建 sysctl 配置或 BBR 启动服务。
- 安装后请确认 GRUB 默认项是否指向所需内核，必要时在高级选项选择激进版；重启后用 `uname -r` 确认。
- 可通过 GRUB 的高级选项选择标准版作为回退。

激进构建遇到不匹配的上游 BBRv3 源码时会停止，避免发布只应用了部分参数的内核。

旧 `dev` 分支的提交历史已合并到主线；其中基于 mainline、x86-64-v3 和 CachyOS 补丁的早期 Beta 实验
没有替换当前的 XanMod 双配置构建，可从历史提交 `81a7cf4` 查看。

成功安装、升级或卸载任一版本时，安装器会清理旧版带项目标记的 /etc/sysctl.d/99-xanmod-aggressive.profile、/etc/xanmod-bbr/aggressive.conf、辅助脚本和启动服务。
共享的 /etc/sysctl.d/99-xanmod.conf 可能包含用户设置，安装器会保留。清理时不会重新加载 sysctl。

内核已内置 BBRv3 并将 `fq` 设为默认队列，无需再套用大份 sysctl 参数表才能使用激进算法；
安装器不会强制覆盖现有队列或修改现有网卡 qdisc。其他服务或系统配置可能覆盖默认值，
请用 `sysctl net.ipv4.tcp_congestion_control net.core.default_qdisc` 检查实际状态。

### VPS 一次性启动激进版

如果 VPS 的默认 GRUB 项仍指向标准版，可以使用服务商控制台选择“高级选项”中的激进版内核。
无法交互选择时，也可以在 GRUB 支持 `grub-reboot` 的系统上选择**下一次**启动项：

```bash
sudo grep -E '^submenu |^[[:space:]]*menuentry ' /boot/grub/grub.cfg
# 从输出中找到高级选项子菜单的 ID 和激进版内核条目的 ID，然后替换下面两个占位符。
sudo grub-reboot '子菜单ID>激进版条目ID'
sudo reboot
# 重新连接后确认：
uname -r
sudo grub-editenv - list
```

`grub-reboot` 预期只影响下一次启动，但 GRUB 必须能在启动时写入环境块才能自动清除该选择；
某些 Btrfs 等文件系统或引导配置可能无法清除。如果启动后 `grub-editenv - list` 仍显示指向激进版的
`next_entry`，且希望下次回到原默认项，可运行 `sudo grub-editenv - unset next_entry` 并再次检查。
需要长期使用激进版时，请按发行版的 GRUB 文档设置默认项，并保留可用的标准内核及服务商控制台作为回退。

## 环境要求

- **架构**: x86_64
- **系统**: Debian 13 及以后版本
- **引导**: GRUB

## 升级与回退

安装脚本先下载并检查内核镜像包，安装时保留现有镜像，便于重启后回退。已由本脚本安装的镜像和对应头文件
记录在 `/var/lib/xanmod-bbr/managed-packages`；历史安装项按名称显示为来源未确认，卸载前需要用户确认。
卸载时只自动清理已记录、对应所卸载非运行镜像的头文件；运行中内核的头文件和未记录的头文件会保留。
如果卸载的是正在运行的内核，重启后再次选择对应的卸载菜单，可以确认清理本项目记录的遗留头文件。
手动安装较旧版本后，请在 GRUB 中确认选择了目标内核；默认启动项可能仍指向较新的版本。
卸载功能会删除已安装的 XanMod 内核，使用前请确认系统还有其他可启动的内核。
卸载前会列出目标镜像、是否包含当前运行内核以及配置文件的处理方式，只有输入 `y` 才会继续。
若卸载包含当前运行内核，该内核会运行到下次重启；重启前必须确认其他启动项可用。

内核包的 Debian 钩子通常会更新 GRUB；安装器在镜像安装或卸载成功后还会显式执行 `update-grub`
（非 root 运行时使用 `sudo`），并检查 `/boot/grub/grub.cfg` 中新增或移除的内核启动项。
如果更新失败、配置无法读取或启动项不符合预期，脚本会提示检查；安装时不会提供立即重启选项。
该检查只确认菜单中的镜像引用，不改变默认项设置，也不能证明默认项选择正确或内核可以启动。
更新菜单可能改变按编号选择的默认项所指向的内核。重启前请核对 GRUB 设置和菜单；重启后用 `uname -r` 确认实际运行版本。

菜单 **5** 可以临时启用 BBR。它只修改当前默认拥塞算法，重启后的算法由内核默认值和系统配置决定。
检测到 Skyline Speeder 或其他自定义算法时，脚本会保留当前设置。

## 开发与测试

在 Linux 上运行以下命令，可使用模拟的系统命令验证安装、重装、手动启用 BBR、冲突处理和卸载路径，以及兼容性工作流的报告逻辑：

```bash
bash tests/installer_test.sh
bash tests/test_vps_net_tune.sh
python3 tests/compatibility_workflow_test.py
python3 tests/test_aggressive_profile.py
python3 tests/test_build_profiles.py
python3 tests/test_pair_build.py
python3 tests/test_pair_workflow.py
python3 tests/test_build_provenance.py
python3 tests/test_release_assets.py
python3 tests/test_benchmark_summary.py
```

这些测试不会安装或卸载内核，也不会修改系统网络配置。GitHub Actions 会在相关文件发生变更时运行测试。

### 隔离丢包试验

`tests/bench-bbr-loss.sh` 使用临时网络命名空间和 veth，在独立的中间路由器设置双向 100 Mbit/s、各方向 50 ms 延迟，
并关闭网卡聚合；它覆盖单向 30%/50% 丢包，以及双向合成约 30%/50% 丢包。
测试需要 root、`ip`、`tc`、`ethtool`、`iperf3` 和 `ping`，且不能应用在生产网卡上。

要在**标准版内核**上与激进参数对照，可从与当前内核完全匹配的 XanMod 源码取出
`net/ipv4/tcp_bbr.c` 和 `net/ipv4/tcp_dctcp.h`，并安装当前内核的 headers，然后运行：

```bash
sudo bash tests/build-bbraggr-module.sh /path/to/tcp_bbr.c /path/to/tcp_dctcp.h /tmp/bbraggr-module
sudo insmod /tmp/bbraggr-module/tcp_bbr_aggr.ko
sudo bash tests/bench-bbr-loss.sh
sudo rmmod tcp_bbr_aggr
```

比较模块名为 `bbraggr`，只供单个测试连接选择，不会切换主机默认算法。测试结果包含 `iperf3` JSON、
队列统计和失败状态；短时合成测试不能替代真实网络长期观察。`BENCH_SECONDS`、`BENCH_REPEATS` 和
`BENCH_OUTPUT` 可调整测试时长、重复次数和结果目录；`BENCH_SHARED=1` 会额外测试两种算法同时共享瓶颈。
共享试验在连接开始前施加丢包，不在活跃连接中替换队列；连接失败和计数异常会单独计入失败，
同一组的任一连接失败时，两侧均不会计入共享吞吐中位数。
两个连接的建立时间仍可能不同，该结果不能单独证明稳态公平性。
运行 `python3 tests/summarize-bbr-loss.py <结果目录>` 可以汇总接收端吞吐和重传。
一次 VPS 的测试条件和结果见 [激进 BBRv3 隔离链路试验](docs/benchmarks/aggressive-bbrv3-2026-10-27.md)。

## FAQ

**Q: BBRv3 和 BBR 有什么区别？**
A: BBRv3 增加了 ECN 感知、更精确的带宽探测、更好的公平性。

**Q: 为什么不直接装 linux-xanmod？**
A: 本项目禁用了 ~30 个 VPS 不需要的驱动，调整了定时器/抢占/时钟参数。

**Q: arm64 支持吗？**
A: 仓库保留了 `arm64.config`，安装脚本也能识别 arm64 版本；但当前构建矩阵和发布标签仅配置了 x86_64，不能只取消注释就生成 arm64 发行包。

## 鸣谢

- [XanMod](https://xanmod.org) — 内核 fork
- [Google BBR](https://github.com/google/bbr) — BBRv3 算法
- [byJoey/Actions-bbr-v3](https://github.com/byJoey/Actions-bbr-v3) — 原始项目  
