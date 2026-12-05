#!/usr/bin/env bash
# agent-desktop 适配探针（针对 WechatOnCloud 微信实例容器）
#
# 目的：判断 agent-desktop（AT-SPI 桌面自动化 CLI）能否驱动容器里的
#       官方 Linux 微信（Qt）与 WeChatAppEx（Chromium）。
#
# 默认只读：只检查环境、进程、依赖、截图能力，不改容器。
#
# 用法：
#   bash scripts/probe-agent-desktop.sh [容器名] [选项]
#
# 选项：
#   --install          临时在容器内安装 at-spi2-core + dbus（容器重建后失效）
#   --patch-startwm    临时给 /defaults/startwm.sh 注入 dbus-run-session 与
#                      QT_ACCESSIBILITY=1 / ACCESSIBILITY_ENABLED=1（备份为 .orig）
#   --revert-startwm   还原上面的临时修改
#   --restart          重启容器，让 startwm 修改生效（KasmVNC 会短暂断开，登录态在卷里不受影响）
#   --agent-bin PATH   把本机 agent-desktop 二进制（及同目录 helper）拷进容器 /tmp/ad-bin
#   -h, --help         显示帮助
#
# 典型流程（先只读看一眼，再决定是否改）：
#   bash scripts/probe-agent-desktop.sh <容器名>
#   bash scripts/probe-agent-desktop.sh <容器名> --install --patch-startwm \
#        --agent-bin ./agent-desktop --restart
#   bash scripts/probe-agent-desktop.sh <容器名>        # 再跑一次看 list-apps / snapshot
#
# 结论口径：
#   list-apps 能看到「微信」且 snapshot 有足够节点 → 语义操作可行；
#   进程在但树为空 → 只剩截图 + 坐标点击（收益有限）；
#   缺依赖/未装 agent-desktop → 未就绪。

set -uo pipefail

C=""
DO_INSTALL=0
DO_PATCH=0
DO_REVERT=0
DO_RESTART=0
AGENT_BIN=""

usage() {
  awk 'NR>1 && /^#/ { sub(/^# ?/, ""); print; next } NR>1 { exit }' "$0"
  exit 0
}

while [ $# -gt 0 ]; do
  case "$1" in
    --install)        DO_INSTALL=1; shift ;;
    --patch-startwm)  DO_PATCH=1; shift ;;
    --revert-startwm) DO_REVERT=1; shift ;;
    --restart)        DO_RESTART=1; shift ;;
    --agent-bin)      AGENT_BIN="${2:-}"; shift 2 ;;
    -h|--help)        usage ;;
    -*) echo "未知参数: $1（-h 查看帮助）" >&2; exit 2 ;;
    *)  C="$1"; shift ;;
  esac
done

bold() { printf '\033[1m%s\033[0m\n' "$*"; }
sec()  { printf '\n\033[1m== %s ==\033[0m\n' "$*"; }
ok()   { printf '  ✅ %s\n' "$*"; }
bad()  { printf '  ❌ %s\n' "$*"; }
warn() { printf '  ⚠️  %s\n' "$*"; }

# ---------- 0. 定位容器 ----------
if ! command -v docker >/dev/null 2>&1; then
  echo "找不到 docker 命令" >&2; exit 1
fi

if [ -z "$C" ]; then
  cands=$(docker ps --format '{{.Names}}' | grep -Ei 'woc|wechat' || true)
  n=$(printf '%s\n' "$cands" | sed '/^$/d' | wc -l | tr -d ' ')
  if [ "$n" = "1" ]; then
    C=$(printf '%s\n' "$cands" | sed '/^$/d')
    echo "自动选择容器: $C"
  elif [ "$n" -gt 1 ]; then
    echo "检测到多个候选容器，请指定：" >&2
    printf '%s\n' "$cands" >&2
    exit 2
  else
    echo "没有找到运行中的 woc/wechat 容器，请手动传入容器名" >&2
    exit 2
  fi
fi

if [ "$(docker inspect -f '{{.State.Running}}' "$C" 2>/dev/null)" != "true" ]; then
  echo "容器 $C 不存在或未运行" >&2; exit 2
fi

IMAGE=$(docker inspect -f '{{.Config.Image}}' "$C")
CREATED=$(docker inspect -f '{{.Created}}' "$C")
sec "0. 容器"
echo "  名称: $C"
echo "  镜像: $IMAGE"
echo "  创建: $CREATED"

# ---------- 可选：安装 / 打补丁 / 拷二进制 / 重启 ----------
if [ "$DO_INSTALL" = "1" ]; then
  sec "安装 at-spi2-core + dbus（临时，仅容器层）"
  if docker exec -u root "$C" sh -c 'DEBIAN_FRONTEND=noninteractive apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends at-spi2-core dbus'; then
    ok "安装完成"
  else
    bad "安装失败（NAS 可能无外网或 apt 源不可达）"
  fi
fi

if [ "$DO_PATCH" = "1" ]; then
  sec "临时修改 /defaults/startwm.sh"
  if ! docker exec -u abc "$C" sh -c 'command -v dbus-run-session >/dev/null 2>&1'; then
    bad "容器内没有 dbus-run-session：请先加 --install，否则打补丁后桌面会话起不来"
    exit 3
  fi
  docker exec -u root "$C" sh -c '
    f=/defaults/startwm.sh
    [ -f "$f" ] || { echo "缺少 $f"; exit 1; }
    [ -f "$f.orig" ] || cp -a "$f" "$f.orig"
    grep -q "QT_ACCESSIBILITY=1" "$f" || sed -i "1a export QT_ACCESSIBILITY=1\nexport ACCESSIBILITY_ENABLED=1" "$f"
    grep -q "dbus-run-session" "$f" || sed -i "s|^/usr/bin/openbox-session &|/usr/bin/dbus-run-session -- /usr/bin/openbox-session \&|" "$f"
    echo "--- 关键行 ---"
    grep -n "QT_ACCESSIBILITY\|ACCESSIBILITY_ENABLED\|dbus-run-session\|openbox-session" "$f"
  ' && ok "已打补丁（备份 /defaults/startwm.sh.orig）" || bad "补丁失败"
fi

if [ "$DO_REVERT" = "1" ]; then
  sec "还原 /defaults/startwm.sh"
  docker exec -u root "$C" sh -c '[ -f /defaults/startwm.sh.orig ] && cp -a /defaults/startwm.sh.orig /defaults/startwm.sh && echo reverted' \
    && ok "已还原" || warn "没有找到 .orig 备份"
fi

if [ -n "$AGENT_BIN" ]; then
  sec "注入 agent-desktop"
  if [ ! -f "$AGENT_BIN" ]; then
    bad "找不到 $AGENT_BIN"
  else
    docker exec -u root "$C" sh -c 'mkdir -p /tmp/ad-bin && chown abc:abc /tmp/ad-bin'
    docker cp "$AGENT_BIN" "$C:/tmp/ad-bin/agent-desktop"
    helper="$(dirname "$AGENT_BIN")/agent-desktop-linux-clipboard-owner"
    if [ -f "$helper" ]; then
      docker cp "$helper" "$C:/tmp/ad-bin/"
    else
      warn "未找到同目录的 agent-desktop-linux-clipboard-owner（剪贴板功能会不可用，其余不受影响）"
    fi
    docker exec -u root "$C" sh -c 'chmod 755 /tmp/ad-bin/* && ls -l /tmp/ad-bin'
    ok "已注入 /tmp/ad-bin（仅本容器，重建后失效）"
  fi
fi

if [ "$DO_RESTART" = "1" ]; then
  sec "重启容器（KasmVNC 会短暂断开）"
  docker restart "$C" >/dev/null && echo "  已重启，等待桌面会话就绪..."
  for i in $(seq 1 30); do
    if docker exec -u abc "$C" sh -c 'pgrep -x openbox >/dev/null 2>&1'; then
      echo "  openbox 已就绪（${i}s）"; break
    fi
    sleep 1
  done
fi

# ---------- 1. 会话环境 ----------
SESSION_ENV_RAW=$(docker exec -u abc "$C" sh -c '
  pid=$(pgrep -u abc -x openbox 2>/dev/null | head -n1)
  [ -n "$pid" ] || pid=$(pgrep -u abc -f openbox-session 2>/dev/null | head -n1)
  [ -n "$pid" ] || exit 0
  tr "\0" "\n" < "/proc/$pid/environ" | grep -E "^(DISPLAY|DBUS_SESSION_BUS_ADDRESS|XAUTHORITY|XDG_RUNTIME_DIR)=" || true
' 2>/dev/null || true)

EXEC_ENV=()
while IFS= read -r line; do
  [ -n "$line" ] && EXEC_ENV+=(-e "$line")
done <<< "$SESSION_ENV_RAW"
if ! printf '%s' "$SESSION_ENV_RAW" | grep -q '^DISPLAY='; then
  EXEC_ENV+=(-e "DISPLAY=:1")
fi

# 容器内执行（以 abc 身份 + 会话环境 + 可选 /tmp/ad-bin）
dexec() { docker exec -u abc ${EXEC_ENV[@]+"${EXEC_ENV[@]}"} "$C" sh -c "PATH=/tmp/ad-bin:\$PATH; $*"; }
have() { dexec "command -v $1 >/dev/null 2>&1"; }

sec "1. 桌面会话环境"
printf '%s\n' "${SESSION_ENV_RAW:-（未取到，可能 openbox 尚未启动）}" | sed 's/^/  /'
DISPLAY_VAL=$(printf '%s\n' "$SESSION_ENV_RAW" | sed -n 's/^DISPLAY=//p' | head -1)
DBUS_VAL=$(printf '%s\n' "$SESSION_ENV_RAW" | sed -n 's/^DBUS_SESSION_BUS_ADDRESS=//p' | head -1)
[ -n "$DISPLAY_VAL" ] && ok "DISPLAY=$DISPLAY_VAL" || bad "没有 DISPLAY（桌面会话未就绪）"
[ -n "$DBUS_VAL" ] && ok "D-Bus 会话总线存在" || bad "没有 DBUS_SESSION_BUS_ADDRESS（AT-SPI 无法工作）"

sec "2. 关键进程"
dexec 'ps -eo user,pid,comm,args --no-headers 2>/dev/null | grep -Ei "openbox|Xvnc|opt/wechat/wechat|WeChatAppEx" | grep -v grep | cut -c1-160 | head -20' | sed 's/^/  /'

sec "3. 依赖检查"
for b in dbus-daemon dbus-run-session xdotool ffmpeg agent-desktop; do
  if have "$b"; then
    ok "$(printf '%-18s %s' "$b" "$(dexec "command -v $b")")"
  else
    bad "$(printf '%-18s 未安装' "$b")"
  fi
done
ASPIVER=$(dexec 'dpkg -s at-spi2-core 2>/dev/null | sed -n "s/^Version: //p"')
if [ -n "$ASPIVER" ]; then
  ok "at-spi2-core $ASPIVER"
else
  bad "at-spi2-core 未安装（只有 libatspi2.0-0 客户端库）"
fi
dexec 'for p in /usr/libexec/at-spi-bus-launcher /usr/lib/at-spi2-core/at-spi-bus-launcher; do [ -x "$p" ] && echo "  ✅ $p"; done' | sed 's/^/ /'

sec "4. AT-SPI 总线"
if [ -n "$DBUS_VAL" ]; then
  if have dbus-send; then
    dexec 'dbus-send --session --print-reply --dest=org.a11y.Bus /org/a11y/bus org.a11y.Bus.GetAddress 2>&1 | head -6' | sed 's/^/  /'
  else
    warn "没有 dbus-send，跳过总线探测"
  fi
else
  warn "无会话总线，跳过（先 --install --patch-startwm --restart）"
fi

sec "5. 截图能力（Xvfb 无合成器，理论上全屏可截）"
dexec 'ffmpeg -loglevel error -f x11grab -video_size "$(xdotool getdisplaygeometry 2>/dev/null | tr " " x)" -i "$DISPLAY" -frames:v 1 -y /tmp/ad-probe.png 2>&1 && ls -l /tmp/ad-probe.png' | sed 's/^/  /'

sec "6. agent-desktop 能力"
APP=""
if have agent-desktop; then
  echo "  --- status ---"
  dexec 'agent-desktop status 2>&1 | head -30' | sed 's/^/  /'
  echo "  --- list-apps ---"
  LIST=$(dexec 'agent-desktop list-apps 2>&1 | head -200')
  printf '%s\n' "$LIST" | sed 's/^/  /'
  APP=$(printf '%s\n' "$LIST" | grep -oE '"name":"[^"]*"' | sed 's/"name":"//;s/"$//' | grep -Ei 'wechat|微信' | head -1)
  if [ -n "$APP" ]; then
    ok "在无障碍树中找到应用: $APP"
    echo "  --- snapshot --app $APP ---"
    dexec "agent-desktop snapshot --app '$APP' -i --compact 2>&1 | head -60" | sed 's/^/  /'
  else
    bad "list-apps 里没有微信（Qt 未注册无障碍树：检查 QT_ACCESSIBILITY=1 是否生效、微信是否在补丁后重启）"
  fi
else
  warn "容器内没有 agent-desktop，先 --agent-bin 注入（或构建镜像时装进去）"
fi

# ---------- 7. 结论 ----------
sec "结论"
if [ -z "$DBUS_VAL" ] || [ -z "$ASPIVER" ]; then
  echo "  未就绪：缺 D-Bus 会话或 at-spi2-core。"
  echo "  下一步：--install --patch-startwm --agent-bin <本地二进制> --restart 后再跑一次。"
elif [ -z "$APP" ]; then
  echo "  AT-SPI 已就绪，但看不到微信的无障碍树。"
  echo "  可能原因：QT_ACCESSIBILITY 未生效 / 微信在补丁前启动 / Qt 自绘控件不暴露。"
  echo "  若重启后仍为空 → 语义操作不可行，只剩「截图 + 坐标点击」（与现有 xdotool 等价）。"
else
  echo "  微信已在无障碍树中，可用 agent-desktop snapshot/click 做语义操作。"
  echo "  请根据上面 snapshot 的节点数量判断：节点多且含菜单/按钮 → 值得接入；只有窗口节点 → 收益有限。"
fi
echo
echo "  回滚：bash $0 $C --revert-startwm && docker restart $C"
