#!/bin/sh
#
# 把打好的 ipk 传到路由器并安装。
#
# 用法:
#   scripts/install-router.sh [root@192.168.1.1] [dist/xxx.ipk]

set -eu

HOST="${1:-root@192.168.1.1}"
IPK="${2:-}"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
REMOTE_IPK="/tmp/campus-auth-guardian-install.ipk"

case "$HOST" in
	-*|*[[:space:]]*)
		echo "非法目标主机: $HOST" >&2
		exit 1
		;;
esac

if [ -z "$IPK" ]; then
	ARCHES=$(ssh -- "$HOST" "opkg print-architecture 2>/dev/null" | awk '$1=="arch" {print $3, $2}' | sort -rn | awk '{print $2}' || true)
	for arch in $ARCHES; do
		cand=$(ls -1t "$ROOT"/dist/*_"${arch}".ipk 2>/dev/null | head -n1 || true)
		if [ -n "$cand" ]; then
			IPK="$cand"
			break
		fi
	done
	if [ -z "$IPK" ]; then
		echo "dist/ 中未找到匹配路由器架构（${ARCHES:-未知}）的 .ipk，请先构建或显式传入包路径：" >&2
		echo "  scripts/install-router.sh $HOST dist/<包名>.ipk" >&2
		exit 1
	fi
fi
case "$IPK" in
	*.ipk) ;;
	*)
		echo "安装包必须为 .ipk 文件：$IPK" >&2
		exit 1
		;;
esac
if [ ! -f "$IPK" ]; then
	echo "找不到安装包：$IPK" >&2
	exit 1
fi
NAME=$(basename "$IPK")

echo ">>> 上传 $NAME 到 $HOST"
scp -- "$IPK" "$HOST:$REMOTE_IPK"

echo ">>> 安装"
# --force-reinstall：开发时反复装同一个版本号，不加这个 opkg 会直接跳过
ssh -- "$HOST" "opkg install --force-reinstall '$REMOTE_IPK' && rm -f '$REMOTE_IPK'"

echo ">>> 等待服务起来"
sleep 3

echo ">>> 服务状态"
ssh "$HOST" "/etc/init.d/campus-auth-guardian status 2>&1 || true"

echo
echo ">>> 状态"
ssh "$HOST" "/usr/bin/campus-auth-guardian status 2>&1 || true"

echo
echo ">>> IP 探测（确认认证的是 WAN 口那个地址）"
ssh "$HOST" "/usr/bin/campus-auth-guardian detect-ip 2>&1 || true"

echo
echo ">>> 配置校验"
ssh "$HOST" "/usr/bin/campus-auth-guardian validate 2>&1 || true"

cat <<'EOF'

如果「配置校验」报了学号/密码未填写，去 LuCI 填：
  服务 → 校园网认证 → 设置

看实时日志：
  ssh <路由器> 'logread -f | grep campus-auth'
EOF
