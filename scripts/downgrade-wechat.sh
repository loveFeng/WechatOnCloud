#!/bin/bash
# downgrade-wechat.sh - 将所有微信实例降级到 4.1.13.26
# 用法: sudo ./downgrade-wechat.sh
#
# 详细说明（背景、校验值、永久钉住方法）见 doc/微信版本钉住与降级.md
#
# 前提: 宿主机上已有 WeChatLinux_x86_64.deb (4.1.13.26)
#       若没有，脚本会尝试从 GitHub 归档下载

set -e

DEB_NAME="WeChatLinux_x86_64.deb"
DEB_VERSION="4.1.13.26"
DEB_SHA256="a0db8caeee8d1e6cfe0aa5ce58710270f8d74a90ff4920f53a3fc22aa0956fe9"
DEB_URL="https://github.com/Rodert/wechat-linux-versions/releases/download/v4.1.13.26/WeChatLinux_x86_64.deb"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
DEB_PATH="$SCRIPT_DIR/$DEB_NAME"

# 颜色
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log() { echo -e "${GREEN}[INFO]${NC} $*"; }
warn() { echo -e "${YELLOW}[WARN]${NC} $*"; }
err() { echo -e "${RED}[ERROR]${NC} $*"; }

# 检查 root/sudo
if [ "$(id -u)" -ne 0 ]; then
    err "请用 sudo 运行此脚本"
    exit 1
fi

# 找 docker
DOCKER="$(command -v docker || echo /usr/local/bin/docker)"
if [ ! -x "$DOCKER" ]; then
    err "找不到 docker"
    exit 1
fi

# 1. 确认 deb 文件存在
if [ ! -f "$DEB_PATH" ]; then
    warn "未找到 $DEB_PATH"
    read -p "是否从 GitHub 下载? [y/N] " ans
    case "$ans" in
        y|Y|yes)
            log "下载 $DEB_URL ..."
            curl -fL -o "$DEB_PATH" "$DEB_URL" || { err "下载失败"; exit 1; }
            ;;
        *)
            err "需要 $DEB_NAME 文件才能继续"
            exit 1
            ;;
    esac
fi

# 2. 校验 SHA256
log "校验 deb 文件..."
actual_sha=$(sha256sum "$DEB_PATH" | awk '{print $1}')
if [ "$actual_sha" != "$DEB_SHA256" ]; then
    err "SHA256 不匹配!"
    err "期望: $DEB_SHA256"
    err "实际: $actual_sha"
    exit 1
fi
log "SHA256 校验通过"

# 3. 列出所有微信实例容器
log "查找微信实例容器..."
INSTANCES=$("$DOCKER" ps --format '{{.Names}}' | grep -E '^woc-wx-' || true)
if [ -z "$INSTANCES" ]; then
    warn "未找到运行中的微信实例容器 (woc-wx-*)"
    read -p "是否查找已停止的容器? [y/N] " ans
    case "$ans" in
        y|Y|yes)
            INSTANCES=$("$DOCKER" ps -a --format '{{.Names}}' | grep -E '^woc-wx-' || true)
            ;;
    esac
fi

if [ -z "$INSTANCES" ]; then
    err "没有找到任何微信实例容器"
    exit 1
fi

log "找到以下实例:"
echo "$INSTANCES" | while read name; do
    ver=$("$DOCKER" exec "$name" cat /config/wechat/.woc-version 2>/dev/null || echo "未知")
    echo "  - $name (当前版本: $ver)"
done
echo

read -p "确认降级以上所有实例到 $DEB_VERSION? [y/N] " ans
case "$ans" in
    y|Y|yes) ;;
    *) warn "已取消"; exit 0 ;;
esac

# 4. 逐个降级
for inst in $INSTANCES; do
    log "处理实例: $inst"

    # 检查是否已是目标版本
    cur_ver=$("$DOCKER" exec "$inst" cat /config/wechat/.woc-version 2>/dev/null || echo "")
    if [ "$cur_ver" = "$DEB_VERSION" ]; then
        warn "$inst 已是 $DEB_VERSION，跳过"
        continue
    fi

    # 创建目录并复制 deb
    "$DOCKER" exec "$inst" sh -c 'rm -rf /config/.woc-dl; mkdir -p /config/.woc-dl/new; chown -R abc:abc /config/.woc-dl' 2>/dev/null || {
        err "$inst: 创建目录失败"
        continue
    }

    "$DOCKER" cp "$DEB_PATH" "$inst:/config/.woc-dl/$DEB_NAME" || {
        err "$inst: 复制 deb 失败"
        continue
    }

    # 解压安装
    "$DOCKER" exec -u abc "$inst" sh -c '
        set -e
        dpkg-deb -x /config/.woc-dl/'"$DEB_NAME"' /config/.woc-dl/new
        rm -rf /config/wechat.old
        mv /config/wechat /config/wechat.old
        mv /config/.woc-dl/new /config/wechat
        echo '"$DEB_VERSION"' > /config/wechat/.woc-version
        rm -rf /config/wechat.old /config/.woc-dl
    ' || {
        err "$inst: 安装失败"
        continue
    }

    # 验证
    new_ver=$("$DOCKER" exec "$inst" cat /config/wechat/.woc-version 2>/dev/null || echo "")
    if [ "$new_ver" = "$DEB_VERSION" ]; then
        log "$inst: 降级完成 ($DEB_VERSION)"
    else
        err "$inst: 版本验证失败 (得到 $new_ver)"
    fi
done

log "全部完成"
log "请从面板重启各微信实例以使用新版本"
