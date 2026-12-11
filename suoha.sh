#!/bin/bash
# onekey suoha - Full Protocol Edition (全链路0-RTT + 1080P/4K内核优化 + 官方Sing-box主力 + 单Argo双路径 + Reality[Vision/gRPC] + AnyTLS + HY2 + TUIC + Naive + Snell双栈 + SS-IPv6 + Juicity + Brook + Mieru + Sudoku)

export PATH=$PATH:/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin

ACTION="${1:-install}"
NODE_PREFIX_INPUT="${2:-}"

GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
RED='\033[0;31m'
NC='\033[0m'

function show_progress() {
    local pct=$1
    local msg="$2"
    local width=32
    local filled=$((pct * width / 100))
    local empty=$((width - filled))
    local bar_filled=""
    local bar_empty=""

    if [ $filled -gt 0 ]; then
        bar_filled=$(printf "%${filled}s" | tr ' ' '=')
    fi
    if [ $empty -gt 0 ]; then
        bar_empty=$(printf "%${empty}s" | tr ' ' '.')
    fi

    printf "\r\033[K${CYAN}[${GREEN}${bar_filled}${NC}${bar_empty}${CYAN}] ${YELLOW}%3d%%${NC} - %s" "$pct" "$msg"
}

# 通过 os-release 识别发行版，避免依赖数组索引错误地调用系统 install 命令。
OS_ID="unknown"
OS_ID_LIKE=""
if [ -r /etc/os-release ]; then
    . /etc/os-release
    OS_ID="${ID:-unknown}"
    OS_ID_LIKE="${ID_LIKE:-}"
fi
OS_NAME="${PRETTY_NAME:-$OS_ID}"
case "$OS_ID" in
    alpine) OS_NAME="Alpine" ;;
    debian) OS_NAME="Debian" ;;
    ubuntu) OS_NAME="Ubuntu" ;;
    *)
        case "$OS_ID_LIKE" in
            *debian*) OS_NAME="Debian" ;;
            *rhel*|*fedora*|*centos*) OS_NAME="Fedora" ;;
        esac
        ;;
esac

# 针对 1080P / 4K 高码率视频流媒体与 0-RTT TCP Fast Open 进行内核级网络优化
function optimize_network_4k() {
    show_progress 2 "正在执行 TCP/UDP 1080P/4K 流媒体、BBR 与 TCP Fast Open (0-RTT) 内核优化..."

    modprobe tcp_bbr >/dev/null 2>&1
    ulimit -n 1048576 >/dev/null 2>&1

    local total_mem_mb
    total_mem_mb=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo 2>/dev/null)
    local max_buf=33554432
    local def_buf=1048576
    if [[ -n "$total_mem_mb" && "$total_mem_mb" -lt 512 ]]; then
        max_buf=8388608
        def_buf=262144
    fi

    if [ -w /etc ] && [ -w /proc/sys ]; then
        mkdir -p /etc/sysctl.d >/dev/null 2>&1
        cat > /etc/sysctl.d/99-suoha-4k.conf <<EOF
# === OneKey Suoha 1080P / 4K Video Streaming & 0-RTT Optimization ===
# 1. BBR 拥塞控制与 FQ 队列调度
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# 2. 开启 TCP Fast Open (0-RTT 服务端与客户端双向支持)
net.ipv4.tcp_fastopen = 3

# 3. TCP / UDP 读写缓冲区窗口扩容 (适配 1080P / 4K 60fps 高码率视频流)
net.core.rmem_default = ${def_buf}
net.core.wmem_default = ${def_buf}
net.core.rmem_max = ${max_buf}
net.core.wmem_max = ${max_buf}
net.ipv4.tcp_rmem = 4096 87380 ${max_buf}
net.ipv4.tcp_wmem = 4096 65536 ${max_buf}

# 4. UDP / QUIC (Hysteria2 / TUIC v5 / Juicity) 突发高码率队列防丢包
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
net.core.netdev_max_backlog = 16384
net.core.somaxconn = 8192
net.ipv4.tcp_max_syn_backlog = 8192

# 5. 视频暂停恢复防降速 (保持安全默认握手机制，不抢占监听端口段)
net.ipv4.tcp_slow_start_after_idle = 0
EOF
        sysctl -p /etc/sysctl.d/99-suoha-4k.conf >/dev/null 2>&1 || sysctl --system >/dev/null 2>&1
    fi
}

install_deps() {
    local required=(curl python3 openssl tar unzip ip ss sysctl base64 unshare mount)
    local missing=()
    local cmd
    for cmd in "${required[@]}"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing+=("$cmd")
        fi
    done
    if [ "${#missing[@]}" -eq 0 ]; then
        show_progress 12 "系统基础依赖检查完成"
        return 0
    fi

    show_progress 5 "正在检查并安装缺失依赖: ${missing[*]}..."
    case "$OS_ID" in
        debian|ubuntu)
            export DEBIAN_FRONTEND=noninteractive
            apt-get update >/dev/null 2>&1 || { echo -e "\napt-get update 失败，无法安装依赖。" >&2; return 1; }
            apt-get install -y curl python3 openssl tar unzip iproute2 procps util-linux dpkg coreutils grep sed >/dev/null 2>&1 || {
                echo -e "\napt-get 安装依赖失败。" >&2; return 1;
            }
            ;;
        centos|rhel|rocky|almalinux|fedora|ol|amzn)
            local pm="dnf"
