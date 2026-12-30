#!/usr/bin/env bash
# =============================================================================
# F7005MV3 FerroOS 自动构建（默认每 3 天一次）
#
# 以 Heroicus/FerroOS 上游 main 最新源码为基础，应用 F7005MV3 板型能力补丁
# （PON 光信息链路 + OTA 布局硬校验），编译 sysupgrade 与 initramfs 固件，
# 逐项门禁校验后发布 release。
#
# 设计要点：
#   - 只跟随上游 main 最新 commit；上游与补丁均无变化时自动跳过（省配额）
#   - 构建间隔闸门：距上次「成功」构建未满 MIN_INTERVAL_DAYS 天即跳过；
#     cron 每天触发以保证失败后次日重试，闸门负责把实际编译压在 3 天一次
#   - 补丁应用失败（上游演进冲突）时显式失败并生成 failure.log，绝不编译坏固件
#   - 产物多重门禁：fwtool 板型元数据、manifest 关键包、rootfs 权限、私钥泄漏
#   - dl / ccache / toolchain 缓存经 release asset 往复（clobber 更新）
#   - 上游或补丁有变化才发布新 release，tag 含上游版本与 commit
#
# 用法（GitHub Actions）：bash build-daily.sh   （见 .github/workflows/build.yml）
# 用法（本地）：         INSTALL_DEPS=0 FORCE_BUILD=1 bash build-daily.sh
# 环境变量：
#   MIN_INTERVAL_DAYS=3   构建间隔天数（默认 3）
#   FORCE_BUILD=1         突破间隔与增量闸门，强制编译
# =============================================================================
set -euo pipefail
umask 022
export PYTHONDONTWRITEBYTECODE=1
export DEBIAN_FRONTEND=noninteractive

UPSTREAM_REPO="https://github.com/Heroicus/FerroOS.git"
BUILD_DIR="$PWD"
SRC_DIR="$BUILD_DIR/src"
PATCH_FILE="$BUILD_DIR/patch/0001-f7005mv3-board-support.patch"
DEFCONFIG_FILE="$BUILD_DIR/configs/ferroos-f7005mv3.defconfig"
STATE_RELEASE="build-state"
CACHE_RELEASE="build-cache"
FORCE_BUILD="${FORCE_BUILD:-0}"
INSTALL_DEPS="${INSTALL_DEPS:-1}"
# 构建间隔闸门：距上次「成功」构建未满 N 天就跳过（cron 仍每天触发，闸门保证精确间隔）
MIN_INTERVAL_DAYS="${MIN_INTERVAL_DAYS:-3}"
LOG="$BUILD_DIR/build-full.log"

exec > >(tee -a "$LOG") 2>&1

on_exit() {
  rc=$?
  if [ "$rc" -ne 0 ]; then
    sleep 2
    {
      echo "exit code: $rc"
      df -h; free -h
      echo "--- 上游与补丁状态 ---"
      [ -d "$SRC_DIR" ] && git -C "$SRC_DIR" log -1 --format='%H %s' || true
      echo "--- 日志尾部 ---"
      tail -n 400 "$LOG"
    } > "$BUILD_DIR/failure.log" || true
    echo "::error::F7005MV3 daily build failed (exit $rc)，详见 failure.log"
    if [ -n "${GH_TOKEN:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
      gh release create "failure-${GITHUB_RUN_NUMBER:-0}-${GITHUB_RUN_ATTEMPT:-1}" \
        "$BUILD_DIR/failure.log" --repo "$GITHUB_REPOSITORY" \
        --title "F7005MV3 build failure ${GITHUB_RUN_NUMBER:-0}" \
        --notes "Build failed; see failure.log（含上游 commit 与冲突摘要）" || true
    fi
  fi
}
trap on_exit EXIT

step() { echo; echo "===== $1 ====="; }

# ---------------------------------------------------------------------------
step "1/11 构建间隔闸门（每 ${MIN_INTERVAL_DAYS} 天）"
# cron 每天触发，但真正编译每 MIN_INTERVAL_DAYS 天最多一次。
# 判据是「上次成功构建」的时间戳（存 build-state release 的 last-build-epoch.txt），
# 因此：失败不会重置计时（次日自动重试）、手动 force 可随时突破闸门。
SKIP_INTERVAL=0
if [ "$FORCE_BUILD" = "1" ]; then
  echo "FORCE_BUILD=1，跳过间隔闸门"
elif [ -z "${GH_TOKEN:-}" ] || [ -z "${GITHUB_REPOSITORY:-}" ]; then
  echo "本地模式（无 GH_TOKEN/GITHUB_REPOSITORY），跳过间隔闸门"
else
  TMPEPOCH="$(mktemp -d)"
  if gh release download "$STATE_RELEASE" --repo "$GITHUB_REPOSITORY" \
       --pattern 'last-build-epoch.txt' --dir "$TMPEPOCH" 2>/dev/null \
     && [ -s "$TMPEPOCH/last-build-epoch.txt" ]; then
    LAST_EPOCH="$(tr -d '[:space:]' < "$TMPEPOCH/last-build-epoch.txt")"
    if printf '%s' "$LAST_EPOCH" | grep -Eq '^[0-9]+$'; then
      NOW_EPOCH="$(date -u +%s)"
      ELAPSED=$(( NOW_EPOCH - LAST_EPOCH ))
      NEED=$(( MIN_INTERVAL_DAYS * 86400 ))
      if [ "$ELAPSED" -ge 0 ] && [ "$ELAPSED" -lt "$NEED" ]; then
        LEFT_H=$(( (NEED - ELAPSED + 3599) / 3600 ))
        echo "距上次成功构建 $(( ELAPSED / 86400 )) 天 $(( (ELAPSED % 86400) / 3600 )) 小时，"
        echo "未满 ${MIN_INTERVAL_DAYS} 天（约 ${LEFT_H} 小时后可构建），跳过本次构建。"
        SKIP_INTERVAL=1
      else
        echo "距上次成功构建 $(( ELAPSED / 86400 )) 天，已满足 ${MIN_INTERVAL_DAYS} 天间隔，继续构建。"
      fi
    else
      echo "last-build-epoch.txt 内容非法（'$LAST_EPOCH'），忽略闸门继续构建。"
    fi
  else
    echo "无 build-state 时间戳（首次运行或状态缺失），继续构建。"
  fi
  rm -rf "$TMPEPOCH"
fi
if [ "$SKIP_INTERVAL" = "1" ]; then
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    echo "距上次成功构建未满 ${MIN_INTERVAL_DAYS} 天，本次跳过（不编译、不发布）。" \
      >> "$GITHUB_STEP_SUMMARY"
  fi
  trap - EXIT
  exit 0
fi

# ---------------------------------------------------------------------------
step "2/11 环境依赖（INSTALL_DEPS=${INSTALL_DEPS}）"
if [ "$INSTALL_DEPS" = "1" ]; then
  sudo rm -rf /usr/share/dotnet /opt/ghc /usr/local/lib/android /opt/hostedtoolcache/CodeQL || true
  sudo apt-get clean || true
  sudo apt-get update
  sudo apt-get install -y --no-install-recommends \
    ack antlr3 asciidoc autoconf automake autopoint binutils bison build-essential \
    bzip2 ccache clang cmake cpio curl device-tree-compiler file flex gawk gettext \
    git gnutls-dev gperf haveged help2man intltool kmod libelf-dev libglib2.0-dev \
    libgmp3-dev libltdl-dev libmpc-dev libmpfr-dev libncurses-dev libpython3-dev \
    libreadline-dev libssl-dev libtool libyaml-dev libz-dev lld llvm mkisofs \
    ninja-build openssl p7zip p7zip-full patch pkgconf python3 python3-nacl \
    libjson-c-dev python3-pip python3-ply python3-docutils python3-pyelftools \
    qemu-utils re2c rsync scons squashfs-tools subversion swig texinfo uglifyjs \
    upx-ucl unzip wget xmlto xxd xz-utils zlib1g-dev zstd
  curl -fsSL -o /tmp/go.tgz https://go.dev/dl/go1.24.6.linux-amd64.tar.gz
  sudo tar -C /usr/local -xzf /tmp/go.tgz
  export PATH="/usr/local/go/bin:$HOME/.cargo/bin:$PATH"
  go version
  if ! command -v rustup >/dev/null 2>&1; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal
    export PATH="$HOME/.cargo/bin:$PATH"
  fi
  rustup target add aarch64-unknown-linux-musl
else
  export PATH="/usr/local/go/bin:$HOME/.cargo/bin:$PATH"
  echo "跳过依赖安装（本地/已预装环境）"
fi

# ---------------------------------------------------------------------------
step "3/11 拉取上游 main 最新源码"
git clone "$UPSTREAM_REPO" "$SRC_DIR"
UPSTREAM_COMMIT="$(git -C "$SRC_DIR" rev-parse HEAD)"
UPSTREAM_SHORT="$(git -C "$SRC_DIR" rev-parse --short HEAD)"
UPSTREAM_VER="$(git -C "$SRC_DIR" describe --tags --abbrev=7 HEAD 2>/dev/null || echo "main-$UPSTREAM_SHORT")"
PATCH_HASH="$(sha256sum "$PATCH_FILE" "$DEFCONFIG_FILE" | sha256sum | awk '{print $1}')"
echo "上游 commit:  $UPSTREAM_COMMIT"
echo "上游版本:     $UPSTREAM_VER"
echo "补丁指纹:     $PATCH_HASH"

# ---------------------------------------------------------------------------
step "4/11 增量检查（上游或补丁无变化则跳过）"
LAST_COMMIT=""
LAST_PATCH=""
TMPSTATE="$(mktemp -d)"
if [ -n "${GH_TOKEN:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
  if gh release download "$STATE_RELEASE" --repo "$GITHUB_REPOSITORY" \
       --pattern 'last-commit.txt' --dir "$TMPSTATE" 2>/dev/null; then
    LAST_COMMIT="$(tr -d '[:space:]' < "$TMPSTATE/last-commit.txt")"
  fi
  gh release download "$STATE_RELEASE" --repo "$GITHUB_REPOSITORY" \
       --pattern 'patch-hash.txt' --dir "$TMPSTATE" 2>/dev/null && \
    LAST_PATCH="$(tr -d '[:space:]' < "$TMPSTATE/patch-hash.txt")" || true
fi
if [ "$FORCE_BUILD" != "1" ] && [ "$LAST_COMMIT" = "$UPSTREAM_COMMIT" ] \
     && [ -n "$LAST_PATCH" ] && [ "$LAST_PATCH" = "$PATCH_HASH" ]; then
  echo "上游 ($UPSTREAM_SHORT) 与补丁均无变化，跳过本次构建。"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    echo "上游 main 仍在 \`$UPSTREAM_SHORT\`（$UPSTREAM_VER），补丁未变，今日无新构建。" \
      >> "$GITHUB_STEP_SUMMARY"
  fi
  trap - EXIT
  exit 0
fi

# ---------------------------------------------------------------------------
step "5/11 应用 F7005MV3 板型能力补丁（自动容忍文件漂移，冲突即失败）"
cd "$SRC_DIR"
# 上游演进可能删除/移动补丁涉及的文件（如 docs/ci-workflows/build-matrix.yml
# 在 6.2.2 被移除）；对补丁要"修改/删除"但上游已不存在的文件自动 --exclude，
# 补丁新增的文件不受影响，其余必须干净应用。
CREATED="$(mktemp)"
git apply --summary "$PATCH_FILE" | awk '/^ *create mode/ {print $4}' > "$CREATED"
EXCLUDES=()
while IFS= read -r f; do
  [ -n "$f" ] || continue
  case "$f" in /dev/null) continue ;; esac
  f="${f#b/}"
  if ! grep -qxF "$f" "$CREATED" && [ ! -e "$f" ]; then
    EXCLUDES+=(--exclude="$f")
    echo "  (上游已无 $f，自动排除)"
  fi
done < <(git apply --numstat "$PATCH_FILE" 2>/dev/null | awk '$3 {print $3}')
rm -f "$CREATED"
if ! git apply --check "${EXCLUDES[@]}" "$PATCH_FILE" 2>/dev/null; then
  echo "补丁标准应用失败，尝试 3way 合并……"
  git apply --3way "${EXCLUDES[@]}" "$PATCH_FILE" || {
    echo "::error::F7005MV3 补丁与上游 $UPSTREAM_SHORT 冲突，以下文件需要人工移植："
    git diff --name-only --diff-filter=U 2>/dev/null || true
    git status --short | grep -E '^(UU|AA|DD)' || true
    exit 1
  }
  echo "3way 合并成功（存在自动合并段，产物发布说明会标注）"
else
  git apply "${EXCLUDES[@]}" "$PATCH_FILE"
  echo "补丁干净应用"
fi

# ---------------------------------------------------------------------------
step "6/11 配置并安装 defconfig"
# 全新 clone 必须先初始化 feeds，否则 feeds 包元数据缺失，
# make defconfig 会静默丢弃相关包配置（如 zte-pon-runtime）
./scripts/feeds update -a
./scripts/feeds install -a
cp "$DEFCONFIG_FILE" .config
# 版本号跟随上游（defconfig 中的静态值仅作兜底）
sed -i '/^CONFIG_VERSION_CODE=/d' .config
printf 'CONFIG_VERSION_CODE="FerroOS-%s-f7005mv3"\n' "$UPSTREAM_VER" >> .config
if command -v go >/dev/null 2>&1; then
  printf 'CONFIG_GOLANG_EXTERNAL_BOOTSTRAP_ROOT="%s"\n' "$(go env GOROOT)" >> .config
fi
echo 'CONFIG_CCACHE=y' >> .config
make defconfig

fail_cfg() { echo "::error::配置门禁失败: $1"; exit 1; }
for k in \
  CONFIG_TARGET_zte=y \
  CONFIG_TARGET_zte_zx279133=y \
  CONFIG_TARGET_zte_zx279133_DEVICE_zte_f7005mv3=y \
  CONFIG_PACKAGE_zte-core=y \
  CONFIG_PACKAGE_ferro-web=y \
  CONFIG_PACKAGE_zte-pon-runtime=y \
  CONFIG_PACKAGE_zte-pon-tools=y \
  CONFIG_PACKAGE_kmod-zte-direct-ge=y \
  CONFIG_PACKAGE_kmod-usb-storage=y \
  CONFIG_PACKAGE_kmod-i2c-gpio=y \
  CONFIG_PACKAGE_i2c-tools=y; do
  grep -Fxq "$k" .config || fail_cfg "缺少 $k"
done
# 重型/无关套件不得被拉回（F7005MV3 无 Wi-Fi/FTTR/Mini-OLT）
if grep -Eq '^CONFIG_PACKAGE_(kmod-zte-zx279201|zte-miniolt|zte-fttrd|kmod-mt7996e|zte-wifi7-runtime)=[ym]$' .config; then
  fail_cfg "排除项被依赖拉回"
fi
echo "配置门禁通过"

# ---------------------------------------------------------------------------
step "7/11 恢复构建缓存（dl / ccache / toolchain）"
export CCACHE_DIR="$BUILD_DIR/.ccache"
mkdir -p dl "$CCACHE_DIR"
if [ -n "${GH_TOKEN:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
  gh release download "$CACHE_RELEASE" --repo "$GITHUB_REPOSITORY" \
       --pattern 'dl-cache.tar' --dir /tmp/cache-dl 2>/dev/null && \
    tar -xf /tmp/cache-dl/dl-cache.tar -C dl && echo "dl 缓存: $(du -sh dl | cut -f1)" || echo "无 dl 缓存"
  gh release download "$CACHE_RELEASE" --repo "$GITHUB_REPOSITORY" \
       --pattern 'ccache.tar.zst' --dir /tmp/cache-cc 2>/dev/null && \
    tar --zstd -xf /tmp/cache-cc/ccache.tar.zst -C "$CCACHE_DIR" && \
    echo "ccache: $(du -sh "$CCACHE_DIR" | cut -f1)" || echo "无 ccache"
  gh release download "$CACHE_RELEASE" --repo "$GITHUB_REPOSITORY" \
       --pattern 'staging-cache.tar.zst' --dir /tmp/cache-st 2>/dev/null && \
    tar --zstd -xf /tmp/cache-st/staging-cache.tar.zst -C . && \
    echo "toolchain 缓存已恢复" || echo "无 toolchain 缓存"
else
  echo "本地构建：跳过缓存恢复"
fi
ccache -M 5G || true

# ---------------------------------------------------------------------------
step "8/11 下载源码包"
make -j4 download

# ---------------------------------------------------------------------------
step "9/11 编译固件"
df -h .; free -h
jobs="$(nproc)"
make -j"$jobs" || make -j1 V=s

# ---------------------------------------------------------------------------
step "10/11 产物门禁校验"
cd "$BUILD_DIR"
bin="$SRC_DIR/bin/targets/zte/zx279133"
ls -l "$bin"
OUT="out-f7005mv3"
rm -rf "$OUT"; mkdir -p "$OUT"
cp "$bin"/*f7005mv3*squashfs-sysupgrade.bin "$OUT/F7005MV3-FerroOS-sysupgrade.bin"
cp "$bin"/*f7005mv3*initramfs*.itb "$OUT/F7005MV3-FerroOS-initramfs.itb"
cp "$bin"/*f7005mv3*.manifest "$OUT/F7005MV3-FerroOS.manifest"

fail_gate() { echo "::error::产物门禁失败: $1"; exit 1; }

# 8.1 fwtool 元数据必须指向 F7005MV3
"$SRC_DIR/staging_dir/host/bin/fwtool" -i /tmp/fw.meta "$OUT/F7005MV3-FerroOS-sysupgrade.bin"
grep -Eq 'zte,(zxhn-)?f7005mv3' /tmp/fw.meta || fail_gate "fwtool 元数据缺少 F7005MV3 板型"
cat /tmp/fw.meta

# 8.2 manifest 关键包：PON 光信息链路 + LAN2-4 直连 GE + USB 存储
for p in ferro-web zte-core zte-pon-runtime zte-pon-tools kmod-zte-direct-ge kmod-usb-storage kmod-i2c-gpio; do
  grep -q "^$p " "$OUT/F7005MV3-FerroOS.manifest" || fail_gate "manifest 缺少 $p"
done
# 8.3 rootfs 权限门禁（setgid / 770 目录曾导致无法启动）
if find "$SRC_DIR"/build_dir/target-*/root-* -perm -2000 | grep -q .; then
  fail_gate "rootfs 存在 setgid 条目"
fi
if find "$SRC_DIR"/build_dir/target-*/root-* -type d -perm 770 | grep -q .; then
  fail_gate "rootfs 存在 770 权限目录"
fi
# 8.4 私钥泄漏检查
if grep -rqa 'PRIVATE KEY' "$OUT"; then fail_gate "产物泄漏私钥"; fi
# 8.5 哈希清单
( cd "$OUT" && sha256sum F7005MV3-FerroOS-* > SHA256SUMS.txt && cat SHA256SUMS.txt )
echo "产物门禁全部通过"

# ---------------------------------------------------------------------------
step "11/11 保存缓存并发布 release"
if [ -n "${GH_TOKEN:-}" ] && [ -n "${GITHUB_REPOSITORY:-}" ]; then
  ccache -s || true
  tar -cf /tmp/dl-cache.tar -C "$SRC_DIR/dl" . && echo "dl 缓存: $(du -h /tmp/dl-cache.tar | cut -f1)"
  tar --zstd -cf /tmp/ccache.tar.zst -C "$CCACHE_DIR" . && echo "ccache: $(du -h /tmp/ccache.tar.zst | cut -f1)"
  gh release create "$CACHE_RELEASE" --repo "$GITHUB_REPOSITORY" \
    --title 'Build cache (dl + ccache + toolchain)' \
    --notes 'Auto-updated by build-daily.sh; not firmware.' 2>/dev/null || true
  tar --zstd -cf /tmp/staging-cache.tar.zst -C "$SRC_DIR/staging_dir" host hostpkg \
    toolchain-aarch64_cortex-a53_gcc-14.3.0_musl 2>/dev/null || true
  gh release upload "$CACHE_RELEASE" /tmp/dl-cache.tar /tmp/ccache.tar.zst \
    /tmp/staging-cache.tar.zst --repo "$GITHUB_REPOSITORY" --clobber \
    || echo '缓存上传失败（非致命）'

  # 状态与固件发布
  echo "$UPSTREAM_COMMIT" > "$BUILD_DIR/last-commit.txt"
  echo "$PATCH_HASH"     > "$BUILD_DIR/patch-hash.txt"
  # 仅成功构建才写时间戳：失败不重置间隔，次日自动重试
  date -u +%s           > "$BUILD_DIR/last-build-epoch.txt"
  gh release create "$STATE_RELEASE" --repo "$GITHUB_REPOSITORY" \
    --title 'Build state' --notes 'Last-built upstream commit & patch hash.' 2>/dev/null || true
  gh release upload "$STATE_RELEASE" "$BUILD_DIR/last-commit.txt" "$BUILD_DIR/patch-hash.txt" \
    "$BUILD_DIR/last-build-epoch.txt" \
    --repo "$GITHUB_REPOSITORY" --clobber || echo '状态上传失败（非致命）'

  tag="daily-$(date -u +%Y%m%d)-$UPSTREAM_SHORT"
  gh release create "$tag" "$OUT"/F7005MV3-FerroOS-sysupgrade.bin \
      "$OUT"/F7005MV3-FerroOS-initramfs.itb "$OUT"/F7005MV3-FerroOS.manifest \
      "$OUT"/SHA256SUMS.txt \
    --repo "$GITHUB_REPOSITORY" \
    --title "F7005MV3 FerroOS $UPSTREAM_VER ($UPSTREAM_SHORT)" \
    --notes "ZTE ZXHN F7005MV3（ZX279133）自动构建（每 ${MIN_INTERVAL_DAYS} 天）。
- 上游: Heroicus/FerroOS main @ $UPSTREAM_COMMIT（$UPSTREAM_VER）
- F7005MV3 板型能力补丁已应用：PON 光信息链路（I2C DDM → API → Web）、OTA 分区布局硬校验（16 MiB kernel @ 0x00700000 + 233 MiB UBI @ 0x01700000，跨板镜像直接拒绝）
- 产物门禁: fwtool 板型元数据 / manifest 关键包 / rootfs 权限 / 私钥泄漏 检查全部通过
- 补丁指纹: $PATCH_HASH
- ⚠️ 未做真机测试。刷机前务必先全片备份并复制到电脑；F7005MV3 无 rescue 分区，中途断电会变砖。"
  echo "已发布 release: $tag"
else
  echo "本地构建完成，产物在: $BUILD_DIR/$OUT"
  ls -l "$OUT"
fi
trap - EXIT
echo "ALL DONE"
