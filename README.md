# F7005MV3 FerroOS 自动构建（每 3 天）

> **免责声明**：本仓库固件、补丁与脚本仅供本人自己研究、学习与测试使用，不提供任何明示或默示担保。
> 固件可能存在不可预知的 Bug，包括但不限于功能异常、系统不稳定、数据丢失或设备变砖。
> 其他任何人刷入、使用或再分发本固件，均须自行评估风险并承担全部后果，作者不承担任何责任。

以 **Heroicus/FerroOS 上游 main 最新源码**为基础，每 3 天自动编译适配 **中兴 ZXHN F7005MV3**
（ZX279133，512 MiB RAM，256 MiB SPI-NAND）的 FerroOS 固件，多重门禁校验后自动发布 release。

> 仅适用于 F7005MV3。不适用于 G100 / G100P / F7005MV / F7015TV3 等其它机型——
> OTA 层按分区布局硬校验（16 MiB kernel @ `0x00700000` + 233 MiB UBI @ `0x01700000`），
> 跨板镜像会被直接拒绝。

## 目录结构

```
├── .github/workflows/build.yml            # GitHub Actions：每天触发，闸门限 3 天一次
├── build-daily.sh                         # 主脚本：拉源码 → 补丁 → 编译 → 门禁 → 发布
├── patch/0001-f7005mv3-board-support.patch # F7005MV3 板型能力 + 自签 OTA 公钥补丁
├── configs/ferroos-f7005mv3.defconfig      # F7005MV3 专用编译配置
├── push-to-github.sh                       # 一键推送到自己的 GitHub 仓库
└── LICENSE                                 # GPL-2.0-only 开源协议
```

## 快速开始（3 步）

1. 在 GitHub 上新建一个仓库（如 `你的用户名/f7005mv3-daily`），把本目录全部内容推送上去。
2. **配置一个 Actions Secret**：`OTA_SIGNING_KEY` = 自签 usign 私钥全文（见下方「Web 页一键在线升级」）。
   发布 release 使用内置 `GITHUB_TOKEN`（`permissions: contents: write`），无需额外 token。
3. 打开仓库的 **Actions** 页确认已启用。此后每天 UTC 21:30（北京时间次日 05:30）触发，
   由脚本内的间隔闸门保证**实际编译每 3 天最多一次**，失败不重置计时、次日自动重试。

## 运行逻辑

| 环节 | 行为 |
| --- | --- |
| 间隔闸门 | 距上次**成功**构建未满 3 天 → 跳过（不克隆源码、不消耗编译时长）；失败不重置计时，次日自动重试 |
| 增量检查 | 上游 main commit 与补丁指纹均无变化 → 跳过本次（不消耗编译时长） |
| 补丁应用 | 先 `git apply --check`；上游已删除/移动的文件自动 `--exclude`；其余冲突即失败，绝不编坏固件 |
| 版本号 | 固件 OTA 版本 `<上游 major.minor>.<线上第三段+1>`、序号 `线上 release_sequence + 1`（从 `main` 分支 `ota/latest.json` 读取）、build_id 为上游 commit；前两段跟随上游 tag 自动进段（如 `v6.3.1` → `6.3.x`），每次构建严格高于线上版本，避免同号撞车 |
| 配置门禁 | 设备 `zte_f7005mv3`、PON 运行时、LAN2-4 直连 GE 驱动、USB 存储、I2C 工具等缺一即失败；Wi-Fi/FTTR/Mini-OLT 套件被拉回即失败 |
| 产物门禁 | `fwtool` 元数据含 `zte,f7005mv3`；manifest 关键包齐全；rootfs 无 setgid/770 权限项；产物无私钥泄漏 |
| OTA 签名 | 用 `OTA_SIGNING_KEY` 签发 `ota/latest.json` + `.sig`，并用固件内置公钥反验签；未配 Secret 时跳过发布并告警 |
| 发布 | tag 为 `daily-<日期>-<commit>-r<run号>`（带运行号避免同日重跑撞 tag），附 sysupgrade / initramfs / manifest / SHA256SUMS；签名清单提交到 `main` |
| 失败处理 | 自动发布 `failure-<run号>` release，附 `failure.log`（含上游 commit、磁盘/内存状态、日志尾部） |
| 缓存 | dl / ccache / toolchain 经 `build-cache` release asset 往复，二次构建大幅提速 |

**手动触发**：Actions → F7005MV3 build (every 3 days) → Run workflow，可勾选 force（突破 3 天间隔与增量闸门强制编译）。

## 固件 Web 页一键在线升级

补丁把自签公钥编入 `/rom/usr/share/zte-ota/keys/release-current.pub`，
并将 `/etc/config/zte_ota` 指向本仓库 `main` 分支的 `ota/latest.json`（`mirror_mode=custom`）。
每次成功构建后，CI 自动签发清单并指向当次 release 的 `F7005MV3-FerroOS-sysupgrade.bin`，
光猫在 **系统设置 → 固件升级 → 检查更新** 即可看到新版本并一键下载刷写。

必须满足三个条件：

1. **仓库公开**——光猫需匿名访问 `ota/latest.json`、`.sig` 和 release bin，私有仓库匿名请求返回 404。
2. **配置 `OTA_SIGNING_KEY` Secret**——内容为交付的 `ota-release.sec` 全文，私钥绝不可提交到仓库。
3. **先手动刷一次带自签公钥的新固件**——当前设备仍内置官方 OTA 公钥，验签自签清单会失败。

自签意味着设备只信任你这把私钥签发的更新，请妥善保管私钥。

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

## 开源协议

本仓库代码与补丁采用 **GNU General Public License v2.0 only（GPL-2.0-only）**，
与上游 [Heroicus/FerroOS](https://github.com/Heroicus/FerroOS) 保持一致，全文见 [LICENSE](LICENSE)。

按 GPL-2.0 第 11、12 条，本软件按「现状」提供，不提供任何明示或默示担保；
文首的「免责声明」是风险与无担保提示，不构成对 GPL-2.0 所授予权利的额外限制。
固件涉及底层闪存写入，刷机前请务必完成全片备份并自行评估风险。
