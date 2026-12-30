# F7005MV3 FerroOS 手动构建

以 **Heroicus/FerroOS 上游 main 最新源码**为基础，手动触发编译适配 **中兴 ZXHN F7005MV3**
（ZX279133，512 MiB RAM，256 MiB SPI-NAND）的 FerroOS 固件，多重门禁校验后自动发布 release。

> 仅适用于 F7005MV3。不适用于 G100 / G100P / F7005MV / F7015TV3 等其它机型——
> OTA 层按分区布局硬校验（16 MiB kernel @ `0x00700000` + 233 MiB UBI @ `0x01700000`），
> 跨板镜像会被直接拒绝。

## 目录结构

```
├── .github/workflows/build.yml            # GitHub Actions：仅手动触发（Run workflow）
├── build-daily.sh                         # 主脚本：拉源码 → 补丁 → 编译 → 门禁 → 发布
├── patch/0001-f7005mv3-board-support.patch # F7005MV3 板型能力补丁（PON 光信息链路）
└── configs/ferroos-f7005mv3.defconfig      # F7005MV3 专用编译配置
```

## 快速开始（3 步）

1. 在 GitHub 上新建一个仓库（如 `你的用户名/f7005mv3-daily`），把本目录全部内容推送上去。
2. 仓库无需配置任何 Secret：workflow 使用内置 `GITHUB_TOKEN`（`permissions: contents: write`）。
3. 打开仓库的 **Actions** 页 → `F7005MV3 build (manual)` → **Run workflow** 即可触发一次编译。
   不设定时触发，完全按需构建，不消耗私有仓库的 Actions 自动时长。

## 运行逻辑

| 环节 | 行为 |
| --- | --- |
| 触发方式 | 仅手动 `workflow_dispatch`，`FORCE_BUILD=1`：点一次即真编译一次，不受间隔/增量闸门拦截 |
| 间隔闸门（脚本内置） | 若未来恢复定时触发，可用 `MIN_INTERVAL_DAYS=3` 限制每 3 天最多成功编译一次；失败不重置计时 |
| 补丁应用 | 先 `git apply --check`；上游已删除/移动的文件自动 `--exclude`；其余冲突即失败，绝不编坏固件 |
| 版本号 | 动态取自上游 `git describe --tags`（如 `FerroOS-v6.2.2-f7005mv3`），不写死 |
| 配置门禁 | 设备 `zte_f7005mv3`、PON 运行时、LAN2-4 直连 GE 驱动、USB 存储、I2C 工具等缺一即失败；Wi-Fi/FTTR/Mini-OLT 套件被拉回即失败 |
| 产物门禁 | `fwtool` 元数据含 `zte,f7005mv3`；manifest 关键包齐全；rootfs 无 setgid/770 权限项；产物无私钥泄漏 |
| 发布 | tag 为 `daily-<日期>-<commit>`，附 sysupgrade / initramfs / manifest / SHA256SUMS |
| 失败处理 | 自动发布 `failure-<run号>` release，附 `failure.log`（含上游 commit、磁盘/内存状态、日志尾部） |
| 缓存 | dl / ccache / toolchain 经 `build-cache` release asset 往复，二次构建大幅提速 |

**手动触发**：Actions → F7005MV3 build (manual) → Run workflow → Run workflow 确认。每次触发都会拉取上游 main 最新源码并编译发布。

## 产物下载与校验

Release 页下载 `F7005MV3-FerroOS-sysupgrade.bin` 后，本地校验：

```sh
sha256sum -c SHA256SUMS.txt
```

刷机前务必阅读固件配套的刷机工具说明（`f7005mv3-flash-win.ps1` / `f7005mv3-flash.sh`）：
**先 `-Stage check` 预检、再 `-Stage backup` 全片备份并把备份复制到电脑，最后才刷机**。
F7005MV3 是 SingleUbiNoRescue 拓扑（无 rescue 分区、无自动回滚），刷写中途断电会变砖。

## 本地运行（可选，不推荐）

```sh
# 已有完整依赖与源码树的构建机上
INSTALL_DEPS=0 FORCE_BUILD=1 bash build-daily.sh
```

本地模式跳过缓存与发布环节，产物输出到 `out-f7005mv3/`。

## 与上游的兼容性

- 补丁只覆盖板型能力（HAL 板型表、能力快照、OTA 布局校验、PON ONU image 定义），
  尽量少触碰上游其它代码，降低上游漂移导致的冲突概率。
- 上游大改（重命名文件、重构 zte-rs）导致补丁无法应用时，Actions 会失败并给出冲突文件清单；
  此时需要人工把补丁移植到新结构后重新推送。
