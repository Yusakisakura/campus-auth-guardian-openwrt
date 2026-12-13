#!/bin/bash
# 多架构 + 双格式（ipk + apk）打包脚本
# 用法：
#   bash scripts/build-all.sh              # 编译所有架构并打包（ipk + apk）
#   bash scripts/build-all.sh --no-build   # 跳过编译，用已有二进制打包
#   bash scripts/build-all.sh --ipk-only   # 仅打 .ipk（无需 root/sudo）
#   bash scripts/build-all.sh --arch aarch64_cortex-a53   # 只打一个架构
set -eu

REPO="$(cd "$(dirname "$0")/.." && pwd)"
PKG_NAME=campus-auth-guardian
PKG_RELEASE=1
DIST="$REPO/dist"

DO_BUILD=1
DO_APK=1
FILTER_ARCH=""

while [ $# -gt 0 ]; do
    case "$1" in
        --no-build) DO_BUILD=0 ;;
        --ipk-only) DO_APK=0 ;;
        --arch)     FILTER_ARCH="$2"; shift ;;
        *)          echo "未知参数: $1" >&2; exit 1 ;;
    esac
    shift
done

# ── apk 打包工具（Alpine 稳定版 apk-tools-static，内含 mkpkg）──────────
# OpenWrt 25.12+ 的 .apk 是 ADB(v3) 格式，必须用官方 mkpkg 生成，
# 手搓 tar 包会报 "v2 package format error"。
APK_ALPINE_BRANCH=v3.23
APK_TOOLS_VER=3.0.12-r0
APK_TOOLS_SHA256=fcae260cc4d023fa49bb1f525e9acfd784fdce79d1f32aaf2d794835ada02932
APK_BIN_SHA256=0d199bb331dba5e45451e41e0e261c724404ceb6f68a1dd625519b0b2f6e2ab3
APK_TOOL_DIR="$REPO/build-tools/apk-tools-static-$APK_TOOLS_VER"
APK_BIN="$APK_TOOL_DIR/sbin/apk.static"

SUDO_CMD=""
if [ "$DO_APK" = "1" ] && [ "$(id -u)" != 0 ]; then
    if command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
        SUDO_CMD="sudo"
    else
        echo "错误: 打包 .apk 需要 root 或免密 sudo 以写入 root:root 属主（否则 0600 配置文件在路由器上可能归属非 root）。" >&2
        echo "如仅需 .ipk，请加 --ipk-only；或以 root/sudo 环境运行。" >&2
        exit 1
    fi
fi

CLEANUP_DIRS=()
cleanup() {
    local d
    for d in "${CLEANUP_DIRS[@]:-}"; do
        [ -n "$d" ] && [ -e "$d" ] || continue
        if [ -n "$SUDO_CMD" ]; then
            "$SUDO_CMD" rm -rf "$d"
        else
            rm -rf "$d"
        fi
    done
}
trap cleanup EXIT

verify_apk_bin() {
    [ -x "$1" ] && printf '%s  %s\n' "$APK_BIN_SHA256" "$1" | sha256sum -c - >/dev/null 2>&1
}

ensure_apk_tool() {
    if verify_apk_bin "$APK_BIN"; then
        return 0
    fi
    if [ -e "$APK_BIN" ]; then
        echo "警告: 缓存的 $APK_BIN 校验不通过，重新下载" >&2
    fi
    echo ">>> 下载 apk-tools-static $APK_TOOLS_VER (Alpine $APK_ALPINE_BRANCH) ..."
    mkdir -p "$REPO/build-tools"
    local work
    work=$(mktemp -d "$REPO/build-tools/.apk-tool.XXXXXX")
    CLEANUP_DIRS+=("$work")
    local tmp="$work/apk-tools-static.apk"
    local url="https://dl-cdn.alpinelinux.org/alpine/$APK_ALPINE_BRANCH/main/x86_64/apk-tools-static-$APK_TOOLS_VER.apk"
    curl -fsSL -o "$tmp" "$url" || { echo "错误: 下载 apk-tools-static 失败" >&2; return 1; }
    if ! printf '%s  %s\n' "$APK_TOOLS_SHA256" "$tmp" | sha256sum -c - >/dev/null 2>&1; then
        echo "错误: apk-tools-static SHA256 校验失败，拒绝执行" >&2
        return 1
    fi
    tar xzf "$tmp" -C "$work" || { echo "错误: 解包 apk-tools-static 失败" >&2; return 1; }
    rm -f "$tmp"
    chmod +x "$work/sbin/apk.static"
    if ! verify_apk_bin "$work/sbin/apk.static"; then
        echo "错误: 解包后的 apk.static 摘要校验失败" >&2
        return 1
    fi
    if [ ! -e "$APK_TOOL_DIR" ]; then
        mv "$work" "$APK_TOOL_DIR" 2>/dev/null || true
    fi
    if ! verify_apk_bin "$APK_BIN"; then
        rm -rf "$APK_TOOL_DIR"
        mv "$work" "$APK_TOOL_DIR"
    fi
    verify_apk_bin "$APK_BIN" || { echo "错误: 安装后的 $APK_BIN 校验失败" >&2; return 1; }
}

# 版本号
PKG_VERSION=$(sed -n 's/^version = "\(.*\)"/\1/p' "$REPO/Cargo.toml" | head -1)
[ -z "$PKG_VERSION" ] && { echo "错误: 无法从 Cargo.toml 读取版本号" >&2; exit 1; }
echo ">>> 版本: $PKG_VERSION"

# 架构映射：OpenWrt架构 → Rust target
declare -A ARCH_MAP=(
    [aarch64_cortex-a53]=aarch64-unknown-linux-musl
    [aarch64_cortex-a72]=aarch64-unknown-linux-musl
    [x86_64]=x86_64-unknown-linux-musl
    [arm_cortex-a7_neon-vfpv4]=armv7-unknown-linux-musleabihf
)

if [ -n "$FILTER_ARCH" ] && [ -z "${ARCH_MAP[$FILTER_ARCH]+x}" ]; then
    echo "错误: 未知架构 '$FILTER_ARCH'。支持: ${!ARCH_MAP[*]}" >&2
    exit 1
fi

mkdir -p "$DIST"

# ── 编译（只对不同的 Rust target 各编一次）────────────
if [ "$DO_BUILD" = "1" ]; then
    declare -A BUILT_TARGETS=()
    for arch in "${!ARCH_MAP[@]}"; do
        [ -n "$FILTER_ARCH" ] && [ "$arch" != "$FILTER_ARCH" ] && continue
        rust_target="${ARCH_MAP[$arch]}"
        if [ -z "${BUILT_TARGETS[$rust_target]:-}" ]; then
            echo ">>> 编译 $rust_target ..."
            (cd "$REPO" && cargo build --release --target "$rust_target") || { echo "编译失败: $rust_target" >&2; exit 1; }
            BUILT_TARGETS[$rust_target]=1
        fi
    done
fi

# ── 打包 ─────────────────────────────────────────────
build_one() {
    local arch="$1"
    local rust_target="${ARCH_MAP[$arch]}"
    local bin="$REPO/target/$rust_target/release/$PKG_NAME"

    if [ ! -f "$bin" ]; then
        echo "  ✗ 跳过 $arch: 找不到 $bin"
        return
    fi

    echo ">>> 打包 $arch (Rust: $rust_target)"

    local stage
    stage=$(mktemp -d)
    CLEANUP_DIRS+=("$stage")
    local data="$stage/data"
    local ctrl="$stage/control"
    local inner="$stage/inner"
    mkdir -p "$data" "$ctrl" "$inner"

    # 复制文件
    mkdir -p "$data/usr/bin"
    cp "$bin" "$data/usr/bin/$PKG_NAME"
    cp -R "$REPO/openwrt/files/." "$data/"

    # 权限
    find "$data" -type d -exec chmod 0755 {} +
    find "$data" -type f -exec chmod 0644 {} +
    chmod 0755 "$data/usr/bin/$PKG_NAME"
    chmod 0755 "$data/etc/init.d/$PKG_NAME"
    chmod 0755 "$data/etc/hotplug.d/iface/90-$PKG_NAME"
    chmod 0755 "$data/usr/libexec/rpcd/$PKG_NAME"
    chmod 0600 "$data/etc/config/$PKG_NAME"

    # ── ipk（tar.gz 容器，内含 control.tar.gz + data.tar.gz）──
    local size
    size=$(du -sk "$data" | cut -f1)
    sed -e "s|@VERSION@|${PKG_VERSION}-${PKG_RELEASE}|" \
        -e "s|@ARCH@|${arch}|" \
        -e "s|@SIZE@|${size}|" \
        -e "s|@MAINTAINER@|Yusaki_Sakura|" \
        "$REPO/openwrt/control" > "$ctrl/control"
    cp "$REPO/openwrt/preinst"  "$ctrl/preinst"
    cp "$REPO/openwrt/postinst" "$ctrl/postinst"
    cp "$REPO/openwrt/prerm"    "$ctrl/prerm"
    chmod 0755 "$ctrl/preinst" "$ctrl/postinst" "$ctrl/prerm"

    printf '2.0\n' > "$inner/debian-binary"
    (cd "$ctrl" && tar --owner=0 --group=0 --numeric-owner -czf "$inner/control.tar.gz" .)
    (cd "$data" && tar --owner=0 --group=0 --numeric-owner -czf "$inner/data.tar.gz" .)

    local ipk="$DIST/${PKG_NAME}_${PKG_VERSION}-${PKG_RELEASE}_${arch}.ipk"
    (cd "$inner" && tar --owner=0 --group=0 --numeric-owner -czf "$ipk" .)
    echo "  ✓ ipk: $(ls -lh "$ipk" | awk '{print $5}') $ipk"

    # ── apk（ADB v3 格式，用官方 apk mkpkg 生成，兼容 OpenWrt 25.12+）──
    if [ "$DO_APK" = "1" ]; then
        ensure_apk_tool

        # mkpkg 会把文件属主写进包。chown 成 root 后 0600 文件普通用户读不了，
        # 因此 chown 和 mkpkg 同以 root 执行。
        [ -n "$SUDO_CMD" ] && "$SUDO_CMD" chown -R 0:0 "$data"

        local apk="$DIST/${PKG_NAME}_${PKG_VERSION}-r${PKG_RELEASE}_${arch}.apk"
        ${SUDO_CMD:+"$SUDO_CMD"} "$APK_BIN" mkpkg \
            --files "$data" \
            --output "$apk" \
            --info name:"$PKG_NAME" \
            --info version:"${PKG_VERSION}-r${PKG_RELEASE}" \
            --info arch:"$arch" \
            --info description:"校园网 ePortal 认证守护进程（含 LuCI 界面）" \
            --info url:"https://github.com/Yusakisakura/campus-auth-guardian-openwrt" \
            --info maintainer:"Yusaki_Sakura" \
            --info license:"MIT" \
            --info origin:"$PKG_NAME" \
            --info "depends:libc luci-base" \
            --script "pre-install:$REPO/openwrt/preinst" \
            --script "pre-upgrade:$REPO/openwrt/preinst" \
            --script "post-install:$REPO/openwrt/postinst" \
            --script "post-upgrade:$REPO/openwrt/postinst" \
            --script "pre-deinstall:$REPO/openwrt/prerm"
        [ -n "$SUDO_CMD" ] && "$SUDO_CMD" chown "$(id -u):$(id -g)" "$apk"
        echo "  ✓ apk: $(ls -lh "$apk" | awk '{print $5}') $apk"
    fi

    if [ -n "$SUDO_CMD" ]; then
        "$SUDO_CMD" rm -rf "$stage"
    else
        rm -rf "$stage"
    fi
    BUILT_COUNT=$((BUILT_COUNT + 1))
}

BUILT_COUNT=0
for arch in "${!ARCH_MAP[@]}"; do
    [ -n "$FILTER_ARCH" ] && [ "$arch" != "$FILTER_ARCH" ] && continue
    build_one "$arch"
done

if [ "$BUILT_COUNT" -eq 0 ]; then
    echo "错误: 本轮未生成任何安装包（检查 --arch 或先去掉 --no-build 编译）" >&2
    exit 1
fi

echo
echo "=== 完成 ==="
ls -lh "$DIST"/${PKG_NAME}_${PKG_VERSION}-* 2>/dev/null