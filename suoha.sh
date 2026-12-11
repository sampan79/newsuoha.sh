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
            command -v dnf >/dev/null 2>&1 || pm="yum"
            "$pm" -y install curl python3 openssl tar unzip iproute procps-ng util-linux coreutils grep sed >/dev/null 2>&1 || {
                echo -e "\n${pm} 安装依赖失败。" >&2; return 1;
            }
            ;;
        alpine)
            apk update >/dev/null 2>&1 || { echo -e "\napk update 失败，无法安装依赖。" >&2; return 1; }
            apk add --no-cache curl python3 openssl tar unzip iproute2 procps util-linux coreutils grep sed dpkg >/dev/null 2>&1 || {
                echo -e "\napk 安装依赖失败。" >&2; return 1;
            }
            ;;
        *)
            echo -e "\n暂不支持自动安装依赖的系统: ${OS_ID}。请先安装: ${missing[*]}" >&2
            return 1
            ;;
    esac

    for cmd in "${required[@]}"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            echo -e "\n依赖安装后仍缺少命令: $cmd" >&2
            return 1
        fi
    done
    show_progress 12 "系统基础依赖检查完成"
}

function get_server_ip() {
    local ip=""
    ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{print $7; exit}')
    if [[ -z "$ip" || "$ip" =~ ^(10\.|192\.168\.|172\.(1[6-9]|2[0-9]|3[0-1])\.) ]]; then
        ip=$(curl -s4 --connect-timeout 3 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | awk -F= '/ip/{print $2}')
    fi
    if [ -z "$ip" ]; then
        ip=$(curl -s4 --connect-timeout 3 https://ipv4.icanhazip.com 2>/dev/null | tr -d '\n\r ')
    fi
    if [ -z "$ip" ]; then
        ip=$(curl -s4 --connect-timeout 3 https://api.ip.sb/ip 2>/dev/null | tr -d '\n\r ')
    fi
    echo "$ip"
}

function get_server_ipv6() {
    local ip6=""
    ip6=$(curl -s6 --connect-timeout 3 https://api64.ipify.org 2>/dev/null | tr -d '\n\r ')
    if [ -z "$ip6" ]; then
        ip6=$(curl -s6 --connect-timeout 3 https://ipv6.icanhazip.com 2>/dev/null | tr -d '\n\r ')
    fi
    if [ -z "$ip6" ]; then
        ip6=$(ip -6 addr show scope global 2>/dev/null | grep inet6 | awk '{print $2}' | cut -d/ -f1 | head -n 1 | tr -d '\n\r ')
    fi
    echo "$ip6"
}

function record_firewall_rule() {
    local backend="$1" proto="$2" port="$3"
    local state_dir="/var/lib/suoha_quick"
    local record_file="${state_dir}/firewall_rules.list"
    mkdir -p "$state_dir" || return 1
    local entry="${backend}|${proto}|${port}"
    grep -Fxq "$entry" "$record_file" 2>/dev/null || printf '%s\n' "$entry" >> "$record_file"
}

function open_firewall_port() {
    local port="$1"
    local proto
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        for proto in tcp udp; do
            if ! ufw status 2>/dev/null | grep -Fq "${port}/${proto}"; then
                if ufw allow "${port}/${proto}" >/dev/null 2>&1; then
                    record_firewall_rule ufw "$proto" "$port"
                fi
            fi
        done
    fi
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        for proto in tcp udp; do
            if ! firewall-cmd --zone=public --query-port="${port}/${proto}" >/dev/null 2>&1; then
                if firewall-cmd --zone=public --add-port="${port}/${proto}" >/dev/null 2>&1; then
                    record_firewall_rule firewalld "$proto" "$port"
                fi
            fi
        done
    fi
    if command -v iptables >/dev/null 2>&1; then
        for proto in tcp udp; do
            if ! iptables -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null; then
                if iptables -I INPUT -p "$proto" --dport "$port" -j ACCEPT >/dev/null 2>&1; then
                    record_firewall_rule iptables "$proto" "$port"
                fi
            fi
        done
    fi
    if command -v ip6tables >/dev/null 2>&1; then
        for proto in tcp udp; do
            if ! ip6tables -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null; then
                if ip6tables -I INPUT -p "$proto" --dport "$port" -j ACCEPT >/dev/null 2>&1; then
                    record_firewall_rule ip6tables "$proto" "$port"
                fi
            fi
        done
    fi
}

function get_or_create_sub_port() {
    local port_file="/etc/suoha_sub_port"
    local port=""
    if [ -f "$port_file" ]; then
        port=$(cat "$port_file" | tr -d '\n\r ')
    fi
    if [[ -z "$port" || ! "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        port=$((RANDOM%10000+25000))
        printf '%s\n' "$port" > "$port_file"
    fi
    open_firewall_port "$port"
    echo "$port"
}

function safe_kill_pidfile() {
    local pid_file="$1"
    [ -f "$pid_file" ] || return 0
    local target_pid
    target_pid=$(tr -d ' \n\r' < "$pid_file")
    if [[ ! "$target_pid" =~ ^[0-9]+$ ]] || [ "$target_pid" -le 1 ]; then
        echo "拒绝处理无效 PID 文件: $pid_file" >&2
        return 1
    fi
    if [ ! -d "/proc/$target_pid" ]; then
        rm -f "$pid_file"
        return 0
    fi
    local proc_state
    proc_state=$(awk '{print $3}' "/proc/$target_pid/stat" 2>/dev/null || true)
    if [ "$proc_state" = "Z" ]; then
        rm -f "$pid_file"
        return 0
    fi

    local cmdline
    cmdline=$(tr '\0' ' ' < "/proc/$target_pid/cmdline" 2>/dev/null || true)
    local base
    base=$(basename "$pid_file")
    local owned=0
    case "$base" in
        singbox.pid)      [[ "$cmdline" == *"/opt/suoha_quick/sing-box run -c /opt/suoha_quick/singbox.json"* ]] && owned=1 ;;
        cf_main.pid|cf_vl.pid|cf_tr.pid) [[ "$cmdline" == *"/opt/suoha_quick/cloudflared-linux tunnel"* ]] && owned=1 ;;
        argo_router.pid)  [[ "$cmdline" == *"/opt/suoha_quick/argo_router.py"* ]] && owned=1 ;;
        snell.pid|snell_v6.pid) [[ "$cmdline" == *"/opt/suoha_quick/snell-server"* ]] && owned=1 ;;
        juicity.pid)      [[ "$cmdline" == *"/opt/suoha_quick/juicity-server"* ]] && owned=1 ;;
        brook.pid)        [[ "$cmdline" == *"/opt/suoha_quick/brook"* ]] && owned=1 ;;
        mita.pid)         [[ "$cmdline" == *"/opt/suoha_quick/mita run"* || "$cmdline" == *"/opt/suoha_quick/run_mita_isolated.sh"* || "$cmdline" == *"/opt/suoha_quick/isolated/"* ]] && owned=1 ;;
        sudoku.pid)       [[ "$cmdline" == *"/opt/suoha_quick/sudoku"* ]] && owned=1 ;;
        sub_http.pid)     [[ "$cmdline" == *"/opt/suoha_quick/sub_http.py"* || "$cmdline" == *"--directory /var/www/suoha_sub"* ]] && owned=1 ;;
        *) echo "未知 PID 文件类型，拒绝停止: $pid_file" >&2; return 1 ;;
    esac

    if [ "$owned" -ne 1 ]; then
        echo "PID $target_pid 与本脚本进程身份不匹配，拒绝停止；文件: $pid_file" >&2
        return 1
    fi

    kill -TERM "$target_pid" >/dev/null 2>&1 || true
    local n=0
    while [ -d "/proc/$target_pid" ] && [ "$n" -lt 5 ]; do
        proc_state=$(awk '{print $3}' "/proc/$target_pid/stat" 2>/dev/null || true)
        [ "$proc_state" = "Z" ] && break
        sleep 0.2
        n=$((n+1))
    done
    proc_state=$(awk '{print $3}' "/proc/$target_pid/stat" 2>/dev/null || true)
    if [ -d "/proc/$target_pid" ] && [ "$proc_state" != "Z" ]; then
        echo "PID $target_pid 收到 TERM 后仍存在；为避免误杀，不发送 KILL。" >&2
        return 1
    fi
    rm -f "$pid_file"
    return 0
}

function start_sub_server() {
    local web_dir="$1"
    local port="$2"
    local sub_name="$3"
    local nodes_name="$4"
    local clash_name="$5"
    local surge_name="$6"

    cat > /opt/suoha_quick/sub_http.py <<'PYHTTP'
from http.server import ThreadingHTTPServer, SimpleHTTPRequestHandler
from urllib.parse import urlsplit
import os
import socket

ROOT = "/var/www/suoha_sub"
ALLOWED = {x for x in os.environ.get("SUOHA_ALLOWED_FILES", "").split(",") if x}
PORT = int(os.environ["SUOHA_PORT"])

class Handler(SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=ROOT, **kwargs)
    def _allow_requested_file(self):
        name = urlsplit(self.path).path.lstrip("/")
        if not name or name not in ALLOWED or "/" in name or "\\" in name:
            self.send_error(404)
            return False
        self.path = "/" + name
        return True
    def do_GET(self):
        if self._allow_requested_file():
            return super().do_GET()
    def do_HEAD(self):
        if self._allow_requested_file():
            return super().do_HEAD()
    def list_directory(self, path):
        self.send_error(404)
        return None
    def log_message(self, fmt, *args):
        pass

class DualStackHTTPServer(ThreadingHTTPServer):
    address_family = socket.AF_INET6
    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()

try:
    httpd = DualStackHTTPServer(("::", PORT), Handler)
except OSError:
    # IPv6 不可用时退回 IPv4，避免服务因绑定 :: 失败而退出。
    httpd = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
httpd.serve_forever()
PYHTTP
    safe_kill_pidfile "/opt/suoha_quick/sub_http.pid" || return 1
    SUOHA_PORT="$port" SUOHA_ALLOWED_FILES="$sub_name,$nodes_name,$clash_name,$surge_name" \
        nohup python3 /opt/suoha_quick/sub_http.py >/dev/null 2>&1 &
    echo $! > /opt/suoha_quick/sub_http.pid
    sleep 0.5
    if ! kill -0 "$(cat /opt/suoha_quick/sub_http.pid)" 2>/dev/null; then
        echo "订阅 HTTP 服务启动失败，请检查端口 $port 是否被占用。" >&2
        return 1
    fi
}

function sync_to_static_web() {
    local src_dir="$1"
    local nodes_name="$2"
    local sub_name="$3"
    local clash_name="$4"
    local surge_name="$5"
    local static_dir="/var/www/suoha_sub"
    local manifest="/var/lib/suoha_quick/sub_files.list"
    mkdir -p "$static_dir" || return 1
    # 仅清理上次由本脚本登记的文件，不触碰目录中的其他网站文件。
    if [ -f "$manifest" ]; then
        while IFS= read -r old_name; do
            case "$old_name" in
                nodes+????????.txt|sub+????????.txt|clash+????????.yaml|surge+????????.conf|nodes.txt|sub.txt|clash.yaml|surge.conf)
                    rm -f -- "$static_dir/$old_name" ;;
            esac
        done < "$manifest"
    fi
    cp -f "${src_dir}/${nodes_name}" "${static_dir}/${nodes_name}" || return 1
    cp -f "${src_dir}/${sub_name}" "${static_dir}/${sub_name}" || return 1
    cp -f "${src_dir}/${clash_name}" "${static_dir}/${clash_name}" || return 1
    cp -f "${src_dir}/${surge_name}" "${static_dir}/${surge_name}" || return 1
    chmod 600 "${static_dir}/${nodes_name}" "${static_dir}/${sub_name}" "${static_dir}/${clash_name}" "${static_dir}/${surge_name}" || return 1
    mkdir -p "$(dirname "$manifest")" || return 1
    printf '%s\n' "$nodes_name" "$sub_name" "$clash_name" "$surge_name" > "$manifest"
}

function stop_all_services() {
    local failed=0
    local pid_file
    for pid_file in \
        /opt/suoha_quick/singbox.pid \
        /opt/suoha_quick/cf_main.pid \
        /opt/suoha_quick/cf_vl.pid \
        /opt/suoha_quick/cf_tr.pid \
        /opt/suoha_quick/argo_router.pid \
        /opt/suoha_quick/snell.pid \
        /opt/suoha_quick/snell_v6.pid \
        /opt/suoha_quick/juicity.pid \
        /opt/suoha_quick/brook.pid \
        /opt/suoha_quick/mita.pid \
        /opt/suoha_quick/sudoku.pid \
        /opt/suoha_quick/sub_http.pid; do
        safe_kill_pidfile "$pid_file" || failed=1
    done
    [ "$failed" -eq 0 ]
}

function remove_recorded_firewall_rules() {
    local record_file="/var/lib/suoha_quick/firewall_rules.list"
    [ -f "$record_file" ] || return 0
    local backend proto port
    while IFS='|' read -r backend proto port; do
        [[ "$proto" =~ ^(tcp|udp)$ && "$port" =~ ^[0-9]{1,5}$ ]] || continue
        case "$backend" in
            ufw)
                command -v ufw >/dev/null 2>&1 && ufw --force delete allow "${port}/${proto}" >/dev/null 2>&1 || true
                ;;
            firewalld)
                command -v firewall-cmd >/dev/null 2>&1 && firewall-cmd --zone=public --remove-port="${port}/${proto}" >/dev/null 2>&1 || true
                ;;
            iptables)
                command -v iptables >/dev/null 2>&1 && iptables -D INPUT -p "$proto" --dport "$port" -j ACCEPT >/dev/null 2>&1 || true
                ;;
            ip6tables)
                command -v ip6tables >/dev/null 2>&1 && ip6tables -D INPUT -p "$proto" --dport "$port" -j ACCEPT >/dev/null 2>&1 || true
                ;;
        esac
    done < "$record_file"
}

function uninstall_all() {
    show_progress 20 "仅停止并清理本脚本创建的进程..."
    if ! stop_all_services; then
        echo -e "\n检测到无法确认归属的进程，已中止卸载；未删除程序目录。"
        exit 1
    fi
    show_progress 55 "正在撤销本脚本新增的防火墙规则..."
    remove_recorded_firewall_rules
    show_progress 60 "正在清理本脚本生成的订阅文件..."
    local manifest="/var/lib/suoha_quick/sub_files.list"
    if [ -f "$manifest" ]; then
        while IFS= read -r managed_name; do
            case "$managed_name" in
                nodes+????????.txt|sub+????????.txt|clash+????????.yaml|surge+????????.conf|nodes.txt|sub.txt|clash.yaml|surge.conf)
                    rm -f -- "/var/www/suoha_sub/$managed_name" ;;
            esac
        done < "$manifest"
    fi
    rmdir /var/www/suoha_sub 2>/dev/null || true
    rm -rf /var/lib/suoha_quick
    show_progress 90 "正在删除本脚本专属目录与配置..."
    rm -rf /opt/suoha_quick /etc/suoha_sub_port /etc/sysctl.d/99-suoha-4k.conf
    sysctl --system >/dev/null 2>&1
    show_progress 100 "卸载清理完成！"
    echo -e "\n本脚本管理的服务和文件已清理；系统原有 sing-box、argo、mita 及 /etc/s-box、/etc/mita 未被操作。"
    exit 0
}

function quicktunnel_all_in_one() {
    clear
    echo -e "${CYAN}==================================================================${NC}"
    echo -e "${GREEN}   一键全协议梭哈部署启动中 (14协议全栈 + 0-RTT + 4K内核调优)${NC}"
    echo -e "${CYAN}==================================================================${NC}\n"

    show_progress 1 "初始化运行环境并彻底清空旧进程与历史文件..."
    if ! stop_all_services; then
        echo -e "\n检测到无法确认归属的旧进程，已中止安装；不会强行停止它。"
        exit 1
    fi
    mkdir -p /var/lib/suoha_quick || { echo -e "\n无法创建本脚本状态目录。" >&2; exit 1; }
    optimize_network_4k
    install_deps

    rm -rf /opt/suoha_quick
    mkdir -p /opt/suoha_quick/cert >/dev/null 2>&1
    cd /opt/suoha_quick || exit 1

    # 1. 架构识别与核心下载
    local arch_sb=""
    local arch_cf=""
    local arch_snell=""
    local arch_juicity=""
    local arch_brook=""
    local arch_mita=""
    local arch_sudoku=""

    case "$(uname -m)" in
        x86_64 | x64 | amd64 )
            arch_sb="linux-amd64"
            arch_cf="linux-amd64"
            arch_snell="linux-amd64"
            arch_juicity="linux-x86_64"
            arch_brook="linux_amd64"
            arch_mita="amd64"
            arch_sudoku="linux-amd64"
            ;;
        i386 | i686 )
            arch_sb="linux-386"
            arch_cf="linux-386"
            arch_snell="linux-i386"
            arch_juicity="linux-x86_32"
            arch_brook="linux_386"
            arch_mita="386"
            arch_sudoku="linux-386"
            ;;
        armv8 | arm64 | aarch64 )
            arch_sb="linux-arm64"
            arch_cf="linux-arm64"
            arch_snell="linux-aarch64"
            arch_juicity="linux-arm64"
            arch_brook="linux_arm64"
            arch_mita="arm64"
            arch_sudoku="linux-arm64"
            ;;
        armv7l )
            arch_sb="linux-armv7"
            arch_cf="linux-arm"
            arch_snell="linux-armv7l"
            arch_juicity="linux-armv7"
            arch_brook="linux_arm7"
            arch_mita="arm"
            arch_sudoku="linux-armv7"
            ;;
        * )
            echo -e "\n${RED}当前架构 $(uname -m) 暂不支持！${NC}"
            exit 1
            ;;
    esac

    show_progress 14 "正在获取官方 Sing-box 稳定版核心..."
    local sb_version
    sb_version=$(curl -s https://api.github.com/repos/SagerNet/sing-box/releases/latest | grep '"tag_name":' | sed -E 's/.*"v([^"]+)".*/\1/')
    if [ -z "$sb_version" ]; then
        sb_version="1.12.12"
    fi

    show_progress 18 "正在下载官方 Sing-box v${sb_version} 主力核心 (含 Naive)..."
    curl -sL "https://github.com/SagerNet/sing-box/releases/download/v${sb_version}/sing-box-${sb_version}-${arch_sb}.tar.gz" -o sb.tar.gz
    tar -xzf sb.tar.gz >/dev/null 2>&1
    mv "sing-box-${sb_version}-${arch_sb}/sing-box" /opt/suoha_quick/sing-box 2>/dev/null
    rm -rf "sing-box-${sb_version}-${arch_sb}" sb.tar.gz

    show_progress 24 "正在下载 Cloudflare Argo 隧道组件..."
    curl -sL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-${arch_cf}" -o /opt/suoha_quick/cloudflared-linux

    show_progress 30 "正在下载官方 Snell v4.1.1 双栈服务端..."
    curl -sL "https://dl.nssurge.com/snell/snell-server-v4.1.1-${arch_snell}.zip" -o snell.zip
    if [ -s snell.zip ] && unzip -t snell.zip >/dev/null 2>&1; then
        unzip -oq snell.zip -d /opt/suoha_quick/ >/dev/null 2>&1
    fi
    rm -f snell.zip

    show_progress 35 "正在下载 Juicity 服务端..."
    curl -sL "https://github.com/juicity/juicity/releases/latest/download/juicity-${arch_juicity}.zip" -o juicity.zip
    if [ -s juicity.zip ] && unzip -t juicity.zip >/dev/null 2>&1; then
        mkdir -p /opt/suoha_quick/tmp_juicity
        unzip -oq juicity.zip -d /opt/suoha_quick/tmp_juicity >/dev/null 2>&1
        local jbin
        jbin=$(find /opt/suoha_quick/tmp_juicity -type f -name "juicity-server" | head -n 1)
        [ -n "$jbin" ] && mv "$jbin" /opt/suoha_quick/juicity-server
        rm -rf /opt/suoha_quick/tmp_juicity
    fi
    rm -f juicity.zip

    show_progress 40 "正在下载 Brook 服务端..."
    curl -sL "https://github.com/txthinking/brook/releases/latest/download/brook_${arch_brook}" -o /opt/suoha_quick/brook

    show_progress 44 "正在下载并独立解包 Mieru (mita)，不安装系统服务..."
    local mita_bin=""
    local mita_deb_url=""
    if command -v dpkg-deb >/dev/null 2>&1; then
        mita_deb_url=$(curl -fsSL "https://api.github.com/repos/enfein/mieru/releases/latest" \
            | grep -oE 'https://github\.com/enfein/mieru/releases/download/[^" ]*mita_[^" ]*_'"${arch_mita}"'\.deb' \
            | head -n 1)
    fi
    if [ -n "$mita_deb_url" ]; then
        mkdir -p /opt/suoha_quick/tmp_mita/extract
        if curl -fsSL "$mita_deb_url" -o /opt/suoha_quick/tmp_mita/mita.deb \
           && dpkg-deb -x /opt/suoha_quick/tmp_mita/mita.deb /opt/suoha_quick/tmp_mita/extract >/dev/null 2>&1; then
            local mbin
            mbin=$(find /opt/suoha_quick/tmp_mita/extract -type f -name "mita" 2>/dev/null | head -n 1)
            if [ -n "$mbin" ]; then
                cp -f "$mbin" /opt/suoha_quick/mita
                chmod 700 /opt/suoha_quick/mita
                mita_bin="/opt/suoha_quick/mita"
            fi
        fi
        rm -rf /opt/suoha_quick/tmp_mita
    fi

    show_progress 47 "正在下载 Sudoku 服务端..."
    local sudoku_url
    sudoku_url=$(curl -s "https://api.github.com/repos/SUDOKU-ASCII/sudoku/releases/latest" | grep -oE "https://github\.com/SUDOKU-ASCII/sudoku/releases/download/[^\"]*${arch_sudoku}[^\"]*" | head -n 1)
    if [ -n "$sudoku_url" ]; then
        if [[ "$sudoku_url" == *.tar.gz ]]; then
            curl -sL "$sudoku_url" -o sudoku.tar.gz
            if [ -s sudoku.tar.gz ] && tar -tzf sudoku.tar.gz >/dev/null 2>&1; then
                mkdir -p /opt/suoha_quick/tmp_sudoku
                tar -xzf sudoku.tar.gz -C /opt/suoha_quick/tmp_sudoku >/dev/null 2>&1
                local sbin
                sbin=$(find /opt/suoha_quick/tmp_sudoku -type f -name "*sudoku*" | head -n 1)
                [ -n "$sbin" ] && mv "$sbin" /opt/suoha_quick/sudoku
                rm -rf /opt/suoha_quick/tmp_sudoku
            fi
            rm -f sudoku.tar.gz
        elif [[ "$sudoku_url" == *.zip ]]; then
            curl -sL "$sudoku_url" -o sudoku.zip
            if [ -s sudoku.zip ] && unzip -t sudoku.zip >/dev/null 2>&1; then
                mkdir -p /opt/suoha_quick/tmp_sudoku
                unzip -oq sudoku.zip -d /opt/suoha_quick/tmp_sudoku >/dev/null 2>&1
                local sbin
                sbin=$(find /opt/suoha_quick/tmp_sudoku -type f -name "*sudoku*" | head -n 1)
                [ -n "$sbin" ] && mv "$sbin" /opt/suoha_quick/sudoku
                rm -rf /opt/suoha_quick/tmp_sudoku
            fi
            rm -f sudoku.zip
        else
            curl -sL "$sudoku_url" -o /opt/suoha_quick/sudoku
        fi
    fi

    chmod +x /opt/suoha_quick/sing-box /opt/suoha_quick/cloudflared-linux 2>/dev/null
    [ -f /opt/suoha_quick/snell-server ] && chmod +x /opt/suoha_quick/snell-server
    [ -f /opt/suoha_quick/juicity-server ] && chmod +x /opt/suoha_quick/juicity-server
    [ -f /opt/suoha_quick/brook ] && chmod +x /opt/suoha_quick/brook
    [ -f /opt/suoha_quick/sudoku ] && chmod +x /opt/suoha_quick/sudoku

    if [ ! -x /opt/suoha_quick/sing-box ] || [ ! -x /opt/suoha_quick/cloudflared-linux ]; then
        echo -e "\n${RED}核心文件下载失败，请检查服务器网络连接（GitHub 访问是否正常）！${NC}"
        exit 1
    fi

    # 2. 探测服务器公网 IPv4 与 IPv6
    show_progress 49 "正在探测服务器双栈公网 IP..."
    local server_ip
    server_ip=$(get_server_ip)
    local server_ipv6
    server_ipv6=$(get_server_ipv6)

    # 3. 生成自签名 www.bing.com 证书与 Reality 密钥
    show_progress 52 "正在自签 www.bing.com TLS 证书与 Reality X25519 密钥..."
    openssl ecparam -genkey -name prime256v1 -out /opt/suoha_quick/cert/bing.key >/dev/null 2>&1
    openssl req -new -x509 -days 3650 -key /opt/suoha_quick/cert/bing.key \
        -out /opt/suoha_quick/cert/bing.crt \
        -subj "/C=US/ST=Washington/L=Redmond/O=Microsoft Corporation/CN=www.bing.com" \
        -addext "subjectAltName=DNS:www.bing.com,DNS:bing.com" >/dev/null 2>&1

    local reality_keys
    reality_keys=$(/opt/suoha_quick/sing-box generate reality-keypair)
    local reality_priv
    reality_priv=$(echo "$reality_keys" | awk '/PrivateKey:/ {print $2}')
    local reality_pub
    reality_pub=$(echo "$reality_keys" | awk '/PublicKey:/ {print $2}')
    local reality_sid
    reality_sid=$(openssl rand -hex 8)

    # 4. 分配随机端口与凭证
    local uuid
    uuid=$(cat /proc/sys/kernel/random/uuid)
    local short_id
    short_id=$(echo "$uuid" | awk -F- '{print $1}')
    local urlpath_vless="vl-${short_id}"
    local urlpath_trojan="tr-${short_id}"
    local grpc_service="gr-${short_id}"
    local password_all
    password_all=$(openssl rand -hex 12)
    local naive_user="user_${short_id}"
    local mieru_user="mieru_${short_id}"
    local ss_method="aes-128-gcm"
    local ss_password
    ss_password=$(openssl rand -hex 12)

    local port_argo_entry=$((RANDOM%10000+11000))
    local port_argo_vl=$((port_argo_entry+1))
    local port_argo_tr=$((port_argo_entry+2))
    local port_reality=$((RANDOM%10000+21000))
    local port_anytls=$((port_reality+1))
    local port_hy2=$((port_reality+2))
    local port_tuic=$((port_reality+3))
    local port_snell=$((port_reality+4))
    local port_ss_v6=$((port_reality+5))
    local port_rel_grpc=$((port_reality+6))
    local port_naive=$((port_reality+7))
    local port_juicity=$((port_reality+8))
    local port_brook=$((port_reality+9))
    local port_mieru=$((port_reality+10))
    local port_sudoku=$((port_reality+11))

    open_firewall_port "$port_reality"
    open_firewall_port "$port_rel_grpc"
    open_firewall_port "$port_anytls"
    open_firewall_port "$port_hy2"
    open_firewall_port "$port_tuic"
    open_firewall_port "$port_snell"
    open_firewall_port "$port_ss_v6"
    open_firewall_port "$port_naive"
    open_firewall_port "$port_juicity"
    open_firewall_port "$port_brook"
    open_firewall_port "$port_mieru"
    open_firewall_port "$port_sudoku"

    # 5. 生成官方 Sing-box 主力全协议配置文件 (新增 naive 入站，开启 WS 0-RTT & TUIC 0-RTT & TFO)
    show_progress 58 "正在写入官方 Sing-box 全协议配置 (含 Naive 与全链路 0-RTT)..."
    cat > /opt/suoha_quick/singbox.json <<EOF
{
  "log": {
    "level": "error",
    "timestamp": true
  },
  "inbounds": [
    {
      "type": "vless",
      "tag": "argo-vless-in",
      "listen": "127.0.0.1",
      "listen_port": ${port_argo_vl},
      "users": [
        {
          "uuid": "${uuid}"
        }
      ],
      "transport": {
        "type": "ws",
        "path": "/${urlpath_vless}",
        "max_early_data": 2048,
        "early_data_header_name": "Sec-WebSocket-Protocol"
      }
    },
    {
      "type": "trojan",
      "tag": "argo-trojan-in",
      "listen": "127.0.0.1",
      "listen_port": ${port_argo_tr},
      "users": [
        {
          "password": "${uuid}"
        }
      ],
      "transport": {
        "type": "ws",
        "path": "/${urlpath_trojan}",
        "max_early_data": 2048,
        "early_data_header_name": "Sec-WebSocket-Protocol"
      }
    },
    {
      "type": "vless",
      "tag": "vless-reality-in",
      "listen": "::",
      "listen_port": ${port_reality},
      "tcp_fast_open": true,
      "users": [
        {
          "uuid": "${uuid}",
          "flow": "xtls-rprx-vision"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "www.bing.com",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "www.bing.com",
            "server_port": 443
          },
          "private_key": "${reality_priv}",
          "short_id": [
            "${reality_sid}"
          ]
        }
      }
    },
    {
      "type": "vless",
      "tag": "vless-reality-grpc-in",
      "listen": "::",
      "listen_port": ${port_rel_grpc},
      "tcp_fast_open": true,
      "users": [
        {
          "uuid": "${uuid}"
        }
      ],
      "transport": {
        "type": "grpc",
        "service_name": "${grpc_service}"
      },
      "tls": {
        "enabled": true,
        "server_name": "www.bing.com",
        "reality": {
          "enabled": true,
          "handshake": {
            "server": "www.bing.com",
            "server_port": 443
          },
          "private_key": "${reality_priv}",
          "short_id": [
            "${reality_sid}"
          ]
        }
      }
    },
    {
      "type": "anytls",
      "tag": "anytls-in",
      "listen": "::",
      "listen_port": ${port_anytls},
      "tcp_fast_open": true,
      "users": [
        {
          "password": "${password_all}"
        }
      ],
      "padding_scheme": [
        "stop=8",
        "0=30-30",
        "1=100-400",
        "2=400-500,c,500-1000,c,500-1000,c,500-1000,c,500-1000",
        "3=9-9,500-1000",
        "4=500-1000",
        "5=500-1000",
        "6=500-1000",
        "7=500-1000"
      ],
      "tls": {
        "enabled": true,
        "server_name": "www.bing.com",
        "certificate_path": "/opt/suoha_quick/cert/bing.crt",
        "key_path": "/opt/suoha_quick/cert/bing.key"
      }
    },
    {
      "type": "naive",
      "tag": "naive-in",
      "listen": "::",
      "listen_port": ${port_naive},
      "tcp_fast_open": true,
      "users": [
        {
          "username": "${naive_user}",
          "password": "${password_all}"
        }
      ],
      "tls": {
        "enabled": true,
        "server_name": "www.bing.com",
        "certificate_path": "/opt/suoha_quick/cert/bing.crt",
        "key_path": "/opt/suoha_quick/cert/bing.key"
      }
    },
    {
      "type": "hysteria2",
      "tag": "hy2-in",
      "listen": "::",
      "listen_port": ${port_hy2},
      "users": [
        {
          "password": "${password_all}"
        }
      ],
      "tls": {
        "enabled": true,
        "alpn": [
          "h3"
        ],
        "certificate_path": "/opt/suoha_quick/cert/bing.crt",
        "key_path": "/opt/suoha_quick/cert/bing.key"
      }
    },
    {
      "type": "tuic",
      "tag": "tuic-in",
      "listen": "::",
      "listen_port": ${port_tuic},
      "users": [
        {
          "uuid": "${uuid}",
          "password": "${password_all}"
        }
      ],
      "congestion_control": "bbr",
      "zero_rtt_handshake": true,
      "tls": {
        "enabled": true,
        "alpn": [
          "h3"
        ],
        "certificate_path": "/opt/suoha_quick/cert/bing.crt",
        "key_path": "/opt/suoha_quick/cert/bing.key"
      }
    },
    {
      "type": "shadowsocks",
      "tag": "ss-ipv6-in",
      "listen": "::",
      "listen_port": ${port_ss_v6},
      "tcp_fast_open": true,
      "method": "${ss_method}",
      "password": "${ss_password}"
    }
  ],
  "outbounds": [
    {
      "type": "direct",
      "tag": "direct"
    }
  ]
}
EOF

    show_progress 64 "正在启动 Sing-box、Snell、Juicity、Brook、Mieru、Sudoku 守护进程..."
    nohup /opt/suoha_quick/sing-box run -c /opt/suoha_quick/singbox.json >/opt/suoha_quick/singbox.log 2>&1 &
    local sb_pid=$!
    echo $sb_pid > /opt/suoha_quick/singbox.pid

    # 轻量本地 WebSocket 路径分流守护进程 (支持带 ?ed=2048 的 0-RTT WebSocket 请求路径匹配)
    cat > /opt/suoha_quick/argo_router.py <<EOF
import asyncio

async def relay(reader, writer):
    try:
        while True:
            chunk = await reader.read(32768)
            if not chunk:
                break
            writer.write(chunk)
            await writer.drain()
    except Exception:
        pass
    finally:
        try:
            writer.close()
        except Exception:
            pass

async def handle_client(client_reader, client_writer):
    try:
        head = await asyncio.wait_for(client_reader.readuntil(b"\r\n\r\n"), timeout=10.0)
        first_line = head.split(b"\r\n", 1)[0]
        target_port = ${port_argo_vl}
        if b"/${urlpath_trojan}" in first_line:
            target_port = ${port_argo_tr}
        upstream_reader, upstream_writer = await asyncio.open_connection("127.0.0.1", target_port)
        upstream_writer.write(head)
        await upstream_writer.drain()
        await asyncio.gather(
            relay(client_reader, upstream_writer),
            relay(upstream_reader, client_writer)
        )
    except Exception:
        try:
            client_writer.close()
        except Exception:
            pass

async def main():
    server = await asyncio.start_server(handle_client, "127.0.0.1", ${port_argo_entry})
    async with server:
        await server.serve_forever()

if __name__ == "__main__":
    asyncio.run(main())
EOF
    nohup python3 /opt/suoha_quick/argo_router.py >/dev/null 2>&1 &
    echo $! > /opt/suoha_quick/argo_router.pid

    # 启动 Snell 双栈监听
    local snell_psk
    snell_psk=$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 24)
    local snell_installed=0
    local snell_status="未安装"

    if [ -x /opt/suoha_quick/snell-server ]; then
        cat > /opt/suoha_quick/snell.conf <<EOF
[snell-server]
listen = ::0:${port_snell}
psk = ${snell_psk}
ipv6 = true
obfs = off
EOF
        nohup /opt/suoha_quick/snell-server -c /opt/suoha_quick/snell.conf >/opt/suoha_quick/snell.log 2>&1 &
        local snell_pid=$!
        echo $snell_pid > /opt/suoha_quick/snell.pid
        sleep 0.4
        if ! kill -0 "$snell_pid" 2>/dev/null; then
            sed -i "s|::0|0.0.0.0|g" /opt/suoha_quick/snell.conf
            nohup /opt/suoha_quick/snell-server -c /opt/suoha_quick/snell.conf >/opt/suoha_quick/snell.log 2>&1 &
            snell_pid=$!
            echo $snell_pid > /opt/suoha_quick/snell.pid
            sleep 0.4
        fi
        if kill -0 "$snell_pid" 2>/dev/null; then
            snell_installed=1
            local listen_info
            listen_info=$(ss -tlpn 2>/dev/null | grep "pid=${snell_pid}" | awk '{print $4}' | tr '\n' ' ')
            snell_status="运行正常 (PID:${snell_pid} | 监听:${listen_info:-::0:${port_snell}})"
        fi
    fi

    # 启动 Juicity 服务端
    local juicity_ok=0
    local juicity_status="未安装"
    if [ -x /opt/suoha_quick/juicity-server ]; then
        cat > /opt/suoha_quick/juicity.json <<EOF
{
  "listen": ":${port_juicity}",
  "users": {
    "${uuid}": "${password_all}"
  },
  "certificate": "/opt/suoha_quick/cert/bing.crt",
  "private_key": "/opt/suoha_quick/cert/bing.key",
  "congestion_control": "bbr",
  "log_level": "error"
}
EOF
        nohup /opt/suoha_quick/juicity-server run -c /opt/suoha_quick/juicity.json >/opt/suoha_quick/juicity.log 2>&1 &
        local juicity_pid=$!
        echo $juicity_pid > /opt/suoha_quick/juicity.pid
        sleep 0.4
        if kill -0 "$juicity_pid" 2>/dev/null; then
            juicity_ok=1
            juicity_status="运行正常 (PID:${juicity_pid} | 端口:${port_juicity})"
        else
            juicity_status="启动失败: $(cat /opt/suoha_quick/juicity.log 2>/dev/null | tr '\n' ' ')"
        fi
    fi

    # 启动 Brook 服务端
    local brook_ok=0
    local brook_status="未安装"
    if [ -x /opt/suoha_quick/brook ]; then
        nohup /opt/suoha_quick/brook server -l ":${port_brook}" -p "${password_all}" >/opt/suoha_quick/brook.log 2>&1 &
        local brook_pid=$!
        echo $brook_pid > /opt/suoha_quick/brook.pid
        sleep 0.4
        if kill -0 "$brook_pid" 2>/dev/null; then
            brook_ok=1
            brook_status="运行正常 (PID:${brook_pid} | 端口:${port_brook})"
        else
            brook_status="启动失败: $(cat /opt/suoha_quick/brook.log 2>/dev/null | tr '\n' ' ')"
        fi
    fi

    # 启动独立 Mieru 实例：私有二进制、配置、UDS 和进程，不接触系统 mita。
    local mieru_ok=0
    local mieru_status="未安装"
    local mita_uds="/opt/suoha_quick/run/mita.sock"
    if [ -n "$mita_bin" ] && [ -x "$mita_bin" ]; then
        mkdir -p /opt/suoha_quick/run
        cat > /opt/suoha_quick/mieru.json <<EOF
{
  "portBindings": [
    {
      "port": ${port_mieru},
      "protocol": "TCP"
    }
  ],
  "users": [
    {
      "name": "${mieru_user}",
      "password": "${password_all}"
    }
  ],
  "loggingLevel": "ERROR",
  "mtu": 1400
}
EOF
        # Mieru 还会把服务端指标写入 /var/lib/mita；用私有 mount namespace
        # 将其状态目录隔离，避免与系统现有 mita 共用 /etc、/var/lib、/var/cache。
        mkdir -p /opt/suoha_quick/isolated/etc-mita \
                 /opt/suoha_quick/isolated/var-lib-mita \
                 /opt/suoha_quick/isolated/var-cache-mita
        cat > /opt/suoha_quick/run_mita_isolated.sh <<'MITALAUNCH'
#!/bin/bash
set -e
[ -d /var/lib/mita ] || { echo "系统 /var/lib/mita 不存在，拒绝启动第二个 Mieru 实例" >&2; exit 1; }
exec unshare --mount --propagation private bash -c '
set -e
mount --bind /opt/suoha_quick/isolated/var-lib-mita /var/lib/mita
if [ -d /etc/mita ]; then mount --bind /opt/suoha_quick/isolated/etc-mita /etc/mita; fi
if [ -d /var/cache/mita ]; then mount --bind /opt/suoha_quick/isolated/var-cache-mita /var/cache/mita; fi
exec env MITA_UDS_PATH=/opt/suoha_quick/run/mita.sock MITA_CONFIG_JSON_FILE=/opt/suoha_quick/mieru.json /opt/suoha_quick/mita run
'
MITALAUNCH
        chmod 700 /opt/suoha_quick/run_mita_isolated.sh
        local mita_pid=""
        if ! command -v unshare >/dev/null 2>&1 || ! command -v mount >/dev/null 2>&1; then
            mieru_status="未启动：系统缺少 unshare/mount，不能安全隔离现有 Mieru"
        else
            nohup /bin/bash /opt/suoha_quick/run_mita_isolated.sh >/opt/suoha_quick/mita.log 2>&1 &
            mita_pid=$!
        fi
        if [ -n "${mita_pid:-}" ] && kill -0 "$mita_pid" 2>/dev/null; then
            echo "$mita_pid" > /opt/suoha_quick/mita.pid
            local m_wait=0
            while [ ! -S "$mita_uds" ] && [ "$m_wait" -lt 10 ]; do
                sleep 0.5
                m_wait=$((m_wait+1))
            done
            if [ -S "$mita_uds" ]; then
                env MITA_UDS_PATH="$mita_uds" "$mita_bin" replace config /opt/suoha_quick/mieru.json >/opt/suoha_quick/mita_apply.log 2>&1 \
                    && env MITA_UDS_PATH="$mita_uds" "$mita_bin" start >/opt/suoha_quick/mita_start.log 2>&1
                sleep 0.8
                if ss -tlpn 2>/dev/null | grep -q ":${port_mieru}"; then
                    mieru_ok=1
                    mieru_status="独立实例运行正常 (私有进程/配置/Socket/数据目录)"
                else
                    mieru_status="启动失败: $(cat /opt/suoha_quick/mita_start.log /opt/suoha_quick/mita_apply.log /opt/suoha_quick/mita.log 2>/dev/null | tr '\n' ' ')"
                fi
            else
                mieru_status="私有 UDS 未就绪: $(cat /opt/suoha_quick/mita.log 2>/dev/null | tr '\n' ' ')"
            fi
        elif [ "$mieru_status" == "未安装" ]; then
            mieru_status="独立 Mieru 进程未启动: $(cat /opt/suoha_quick/mita.log 2>/dev/null | tr '\n' ' ')"
        fi
    fi

    # 启动 Sudoku 服务端
    local sudoku_ok=0
    local sudoku_status="未安装"
    if [ -x /opt/suoha_quick/sudoku ]; then
        cat > /opt/suoha_quick/sudoku.json <<EOF
{
  "mode": "server",
  "local_port": ${port_sudoku},
  "key": "${password_all}",
  "aead": "aes-128-gcm",
  "padding_min": 10,
  "padding_max": 30
}
EOF
        nohup /opt/suoha_quick/sudoku -c /opt/suoha_quick/sudoku.json >/opt/suoha_quick/sudoku.log 2>&1 &
        local sudoku_pid=$!
        echo $sudoku_pid > /opt/suoha_quick/sudoku.pid
        sleep 0.4
        if kill -0 "$sudoku_pid" 2>/dev/null; then
            sudoku_ok=1
            sudoku_status="运行正常 (PID:${sudoku_pid} | 端口:${port_sudoku})"
        else
            sudoku_status="启动失败: $(cat /opt/suoha_quick/sudoku.log 2>/dev/null | tr '\n' ' ')"
        fi
    fi

    local sb_status="运行正常 (PID:${sb_pid})"
    if ! kill -0 "$sb_pid" 2>/dev/null; then
        sb_status="异常: $(cat /opt/suoha_quick/singbox.log 2>/dev/null | tr '\n' ' ')"
    fi

    # 6. 拉起单个 Cloudflare Argo 隧道 (双协议共用同一 Argo 域名)
    show_progress 70 "正在获取机房归属并建立单 Argo 双路径隧道..."
    local ips=4
    if [ -z "$server_ip" ] && [ -n "$server_ipv6" ]; then
        ips=6
    fi

    local isp
    isp=$(curl -${ips} -s --connect-timeout 3 https://speed.cloudflare.com/meta 2>/dev/null | awk -F\" '{print $26"-"$18"-"$30}' | sed -e 's/ /_/g')
    local node_tag
    local isp_tag
    isp_tag=$(printf '%s' "$isp" | tr -cd 'A-Za-z0-9._, -' | sed -e 's/_/%20/g' -e 's/ /%20/g' -e 's/,/%2C/g')
    local safe_prefix
    safe_prefix=$(printf '%s' "$NODE_PREFIX_INPUT" | tr -cd 'A-Za-z0-9._-')
    if [ -n "$safe_prefix" ]; then
        if [[ -z "$isp_tag" || "$isp_tag" == "--" || "$isp_tag" == "-" ]]; then
            node_tag="${safe_prefix}"
        else
            node_tag="${safe_prefix}-${isp_tag}"
        fi
    else
        node_tag="$isp_tag"
    fi
    if [[ -z "$node_tag" || "$node_tag" == "--" || "$node_tag" == "-" ]]; then
        node_tag="Suoha_Node"
    fi

    show_progress 74 "正在申请 Argo 隧道 (VLESS /${urlpath_vless} + Trojan /${urlpath_trojan})..."
    /opt/suoha_quick/cloudflared-linux tunnel --url "http://127.0.0.1:${port_argo_entry}" --no-autoupdate --edge-ip-version "$ips" --protocol http2 > /opt/suoha_quick/argo_main.log 2>&1 &
    echo $! > /opt/suoha_quick/cf_main.pid

    local wait_sec=0
    local argo_domain=""
    while true; do
        wait_sec=$((wait_sec+1))
        argo_domain=$(grep -oE "https://[a-zA-Z0-9.-]+\.trycloudflare\.com" /opt/suoha_quick/argo_main.log 2>/dev/null | head -n 1 | awk -F// '{print $2}')

        if [ -n "$argo_domain" ]; then
            rm -f /opt/suoha_quick/argo_main.log
            show_progress 92 "Argo 单域名双路径隧道分配成功: ${argo_domain}"
            break
        fi

        local dynamic_pct=$((74 + wait_sec))
        if [ $dynamic_pct -gt 91 ]; then
            dynamic_pct=91
        fi
        show_progress $dynamic_pct "等待 Argo 分配双协议共用域名 [${wait_sec}s]..."

        if [ $wait_sec -ge 25 ]; then
            wait_sec=0
            safe_kill_pidfile "/opt/suoha_quick/cf_main.pid"
            rm -f /opt/suoha_quick/argo_main.log
            show_progress 75 "Argo 获取超时，正在自动切换 QUIC 重连建立隧道..."
            /opt/suoha_quick/cloudflared-linux tunnel --url "http://127.0.0.1:${port_argo_entry}" --no-autoupdate --edge-ip-version "$ips" --protocol quic > /opt/suoha_quick/argo_main.log 2>&1 &
            echo $! > /opt/suoha_quick/cf_main.pid
            sleep 2
        else
            sleep 1
        fi
    done

    # 7. 生成全协议节点链接与 Clash / Mihomo 配置文件
    show_progress 95 "正在生成全协议 0-RTT URI 链接与 Clash/Mihomo 聚合配置..."
    local file_suffix
    file_suffix=$(python3 -c 'import secrets,string; print("".join(secrets.choice(string.ascii_letters + string.digits) for _ in range(8)))')
    local nodes_file="nodes+${file_suffix}.txt"
    local sub_file="sub+${file_suffix}.txt"
    local clash_file="clash+${file_suffix}.yaml"
    local surge_file="surge+${file_suffix}.conf"
    > "/opt/suoha_quick/${nodes_file}"
    > "/opt/suoha_quick/${surge_file}"

    cat > "/opt/suoha_quick/${clash_file}" <<EOF
port: 7890
socks-port: 7891
allow-lan: false
mode: rule
log-level: info
ipv6: true
proxies:
EOF

    local proxy_names=()
    local opt_domains=("cf.090227.xyz" "cloudflare.182682.xyz")
    local opt_labels=("优选cf.090227" "优选182682")

    local argo_domains=("$argo_domain" "${opt_domains[@]}")
    local argo_labels=("默认Argo" "${opt_labels[@]}")

    # (A) VLESS Argo 节点组
    for idx in "${!argo_domains[@]}"; do
        local d="${argo_domains[$idx]}"
        local l="${argo_labels[$idx]}"
        local pname="${node_tag}-VLESS-${l}-443"
        echo "vless://${uuid}@${d}:443?encryption=none&security=tls&sni=${argo_domain}&type=ws&host=${argo_domain}&path=%2F${urlpath_vless}%3Fed%3D2048#${pname}" >> "/opt/suoha_quick/${nodes_file}"
        proxy_names+=("$pname")
        cat >> "/opt/suoha_quick/${clash_file}" <<EOF
  - name: "${pname}"
    type: vless
    server: ${d}
    port: 443
    uuid: ${uuid}
    cipher: auto
    tls: true
    udp: true
    tfo: true
    servername: ${argo_domain}
    network: ws
    ws-opts:
      path: /${urlpath_vless}
      max-early-data: 2048
      early-data-header-name: Sec-WebSocket-Protocol
      headers:
        Host: ${argo_domain}
EOF
    done

    # (B) Trojan Argo 节点组
    for idx in "${!argo_domains[@]}"; do
        local d="${argo_domains[$idx]}"
        local l="${argo_labels[$idx]}"
        local pname="${node_tag}-Trojan-${l}-443"
        echo "trojan://${uuid}@${d}:443?security=tls&sni=${argo_domain}&type=ws&host=${argo_domain}&path=%2F${urlpath_trojan}%3Fed%3D2048#${pname}" >> "/opt/suoha_quick/${nodes_file}"
        proxy_names+=("$pname")
        cat >> "/opt/suoha_quick/${clash_file}" <<EOF
  - name: "${pname}"
    type: trojan
    server: ${d}
    port: 443
    password: ${uuid}
    udp: true
    tfo: true
    sni: ${argo_domain}
    network: ws
    ws-opts:
      path: /${urlpath_trojan}
      max-early-data: 2048
      early-data-header-name: Sec-WebSocket-Protocol
      headers:
        Host: ${argo_domain}
EOF
    done

    # 确定直连连接地址
    local direct_host=""
    local direct_yaml_host=""
    if [ -n "$server_ip" ]; then
        direct_host="$server_ip"
        direct_yaml_host="$server_ip"
    elif [ -n "$server_ipv6" ]; then
        direct_host="[${server_ipv6}]"
        direct_yaml_host="$server_ipv6"
    fi

    local extra_nodes_display=""

    if [ -n "$direct_host" ]; then
        # (C1) VLESS Reality Vision 直连节点
        local pname_rel="${node_tag}-VLESS-Reality-Vision"
        echo "vless://${uuid}@${direct_host}:${port_reality}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.bing.com&fp=chrome&pbk=${reality_pub}&sid=${reality_sid}&type=tcp&headerType=none&tfo=1#${pname_rel}" >> "/opt/suoha_quick/${nodes_file}"
        proxy_names+=("$pname_rel")
        cat >> "/opt/suoha_quick/${clash_file}" <<EOF
  - name: "${pname_rel}"
    type: vless
    server: ${direct_yaml_host}
    port: ${port_reality}
    uuid: ${uuid}
    network: tcp
    tls: true
    udp: true
    tfo: true
    flow: xtls-rprx-vision
    servername: www.bing.com
    reality-opts:
      public-key: ${reality_pub}
      short-id: "${reality_sid}"
    client-fingerprint: chrome
EOF

        # (C2) VLESS Reality gRPC 直连节点
        local pname_rel_grpc="${node_tag}-VLESS-Reality-gRPC"
        echo "vless://${uuid}@${direct_host}:${port_rel_grpc}?encryption=none&security=reality&sni=www.bing.com&fp=chrome&pbk=${reality_pub}&sid=${reality_sid}&type=grpc&serviceName=${grpc_service}&mode=gun&tfo=1#${pname_rel_grpc}" >> "/opt/suoha_quick/${nodes_file}"
        proxy_names+=("$pname_rel_grpc")
        cat >> "/opt/suoha_quick/${clash_file}" <<EOF
  - name: "${pname_rel_grpc}"
    type: vless
    server: ${direct_yaml_host}
    port: ${port_rel_grpc}
    uuid: ${uuid}
    network: grpc
    tls: true
    udp: true
    tfo: true
    servername: www.bing.com
    grpc-opts:
      grpc-service-name: ${grpc_service}
    reality-opts:
      public-key: ${reality_pub}
      short-id: "${reality_sid}"
    client-fingerprint: chrome
EOF

        # (D) AnyTLS 直连节点
        local pname_any="${node_tag}-AnyTLS-Bing"
        echo "anytls://${password_all}@${direct_host}:${port_anytls}?sni=www.bing.com&insecure=1&tfo=1#${pname_any}" >> "/opt/suoha_quick/${nodes_file}"
        proxy_names+=("$pname_any")
        cat >> "/opt/suoha_quick/${clash_file}" <<EOF
  - name: "${pname_any}"
    type: anytls
    server: ${direct_yaml_host}
    port: ${port_anytls}
    password: "${password_all}"
    client-fingerprint: chrome
    udp: true
    tfo: true
    sni: www.bing.com
    skip-cert-verify: true
EOF

        # (E) Hysteria2 直连节点
        local pname_hy2="${node_tag}-Hysteria2-Bing"
        echo "hysteria2://${password_all}@${direct_host}:${port_hy2}?sni=www.bing.com&insecure=1#${pname_hy2}" >> "/opt/suoha_quick/${nodes_file}"
        proxy_names+=("$pname_hy2")
        cat >> "/opt/suoha_quick/${clash_file}" <<EOF
  - name: "${pname_hy2}"
    type: hysteria2
    server: ${direct_yaml_host}
    port: ${port_hy2}
    password: "${password_all}"
    sni: www.bing.com
    skip-cert-verify: true
    alpn:
      - h3
EOF

        # (F) TUIC v5 直连节点
        local pname_tuic="${node_tag}-TUICv5-Bing"
        echo "tuic://${uuid}:${password_all}@${direct_host}:${port_tuic}?congestion_control=bbr&alpn=h3&sni=www.bing.com&udp_relay_mode=native&reduce_rtt=1&allow_insecure=1#${pname_tuic}" >> "/opt/suoha_quick/${nodes_file}"
        proxy_names+=("$pname_tuic")
        cat >> "/opt/suoha_quick/${clash_file}" <<EOF
  - name: "${pname_tuic}"
    type: tuic
    server: ${direct_yaml_host}
    port: ${port_tuic}
    uuid: ${uuid}
    password: "${password_all}"
    alpn:
      - h3
    disable-sni: false
    reduce-rtt: true
    udp-relay-mode: native
    congestion-controller: bbr
    sni: www.bing.com
    skip-cert-verify: true
EOF

        # (I) NaiveProxy 直连节点 (由 Sing-box 原生提供)
        local pname_naive="${node_tag}-Naive-Bing"
        local uri_naive="naive+https://${naive_user}:${password_all}@${direct_host}:${port_naive}?padding=1&sni=www.bing.com&insecure=1#${pname_naive}"
        echo "$uri_naive" >> "/opt/suoha_quick/${nodes_file}"
        extra_nodes_display+="[NaiveProxy] ${uri_naive}\n"

        # (J) Juicity 直连节点
        if [ $juicity_ok -eq 1 ]; then
            local pname_juicity="${node_tag}-Juicity-Bing"
            local uri_juicity="juicity://${uuid}:${password_all}@${direct_host}:${port_juicity}?congestion_control=bbr&sni=www.bing.com&allow_insecure=1#${pname_juicity}"
            echo "$uri_juicity" >> "/opt/suoha_quick/${nodes_file}"
            extra_nodes_display+="[Juicity]    ${uri_juicity}\n"
        fi

        # (K) Brook 直连节点
        if [ $brook_ok -eq 1 ]; then
            local pname_brook="${node_tag}-Brook"
            local uri_brook="brook://server?server=${direct_host}:${port_brook}&password=${password_all}&name=${pname_brook}"
            echo "$uri_brook" >> "/opt/suoha_quick/${nodes_file}"
            extra_nodes_display+="[Brook]      ${uri_brook}\n"
        fi

        # (L) Mieru 直连节点 (同步写入 Clash/Mihomo YAML，使用最稳的 HANDSHAKE_STANDARD 模式)
        if [ $mieru_ok -eq 1 ]; then
            local pname_mieru="${node_tag}-Mieru"
            proxy_names+=("$pname_mieru")
            cat >> "/opt/suoha_quick/${clash_file}" <<EOF
  - name: "${pname_mieru}"
    type: mieru
    server: ${direct_yaml_host}
    port: ${port_mieru}
    transport: TCP
    username: "${mieru_user}"
    password: "${password_all}"
    multiplexing: MULTIPLEXING_LOW
    handshake-mode: HANDSHAKE_STANDARD
EOF
            extra_nodes_display+="[Mieru]      server=${direct_yaml_host} | port=${port_mieru} | user=${mieru_user} | pass=${password_all} | transport=TCP\n"
        fi

        # (M) Sudoku 直连节点 (同步写入 Clash/Mihomo YAML 原生支持)
        if [ $sudoku_ok -eq 1 ]; then
            local pname_sudoku="${node_tag}-Sudoku"
            proxy_names+=("$pname_sudoku")
            cat >> "/opt/suoha_quick/${clash_file}" <<EOF
  - name: "${pname_sudoku}"
    type: sudoku
    server: ${direct_yaml_host}
    port: ${port_sudoku}
    key: "${password_all}"
    aead-method: aes-128-gcm
    padding-min: 10
    padding-max: 30
EOF
            extra_nodes_display+="[Sudoku]     server=${direct_yaml_host} | port=${port_sudoku} | key=${password_all} | aead=aes-128-gcm\n"
        fi
    fi

    # (G) 原生 Shadowsocks IPv6 直连节点
    local ss_v6_uri=""
    if [ -n "$server_ipv6" ]; then
        local ss_user_info="${ss_method}:${ss_password}"
        local ss_base64=""
        if [ "$OS_NAME" == "Alpine" ]; then
            ss_base64=$(echo -n "$ss_user_info" | base64 | tr -d '\n')
        else
            ss_base64=$(echo -n "$ss_user_info" | base64 -w 0)
        fi
        local pname_ss6="${node_tag}-SS-IPv6"
        ss_v6_uri="ss://${ss_base64}@[${server_ipv6}]:${port_ss_v6}?tfo=1#${pname_ss6}"
        echo "$ss_v6_uri" >> "/opt/suoha_quick/${nodes_file}"
        proxy_names+=("$pname_ss6")
        cat >> "/opt/suoha_quick/${clash_file}" <<EOF
  - name: "${pname_ss6}"
    type: ss
    server: "${server_ipv6}"
    port: ${port_ss_v6}
    cipher: ${ss_method}
    password: "${ss_password}"
    udp: true
    tfo: true
EOF
    fi

    # (H) Snell 双栈节点
    local snell_display_lines=""
    if [ $snell_installed -eq 1 ]; then
        if [ -n "$server_ip" ]; then
            local pname_snell_v4="${node_tag}-Snell-IPv4"
            proxy_names+=("$pname_snell_v4")
            cat >> "/opt/suoha_quick/${clash_file}" <<EOF
  - name: "${pname_snell_v4}"
    type: snell
    server: ${server_ip}
    port: ${port_snell}
    psk: "${snell_psk}"
    version: 4
    udp: true
    tfo: true
EOF
            local surge_v4="${pname_snell_v4} = snell, ${server_ip}, ${port_snell}, psk=${snell_psk}, version=4, reuse=true, tfo=true"
            echo "$surge_v4" >> "/opt/suoha_quick/${surge_file}"
            snell_display_lines+="${surge_v4}\n"
        fi

        if [ -n "$server_ipv6" ]; then
            local pname_snell_v6="${node_tag}-Snell-IPv6"
            proxy_names+=("$pname_snell_v6")
            cat >> "/opt/suoha_quick/${clash_file}" <<EOF
  - name: "${pname_snell_v6}"
    type: snell
    ip-version: ipv6
    server: "${server_ipv6}"
    port: ${port_snell}
    psk: "${snell_psk}"
    version: 4
    udp: true
    tfo: true
EOF
            local surge_v6="${pname_snell_v6} = snell, ${server_ipv6}, ${port_snell}, psk=${snell_psk}, version=4, reuse=true, tfo=true"
            echo "$surge_v6" >> "/opt/suoha_quick/${surge_file}"
            snell_display_lines+="${surge_v6}\n"
        fi
    fi

    cat >> "/opt/suoha_quick/${clash_file}" <<EOF
proxy-groups:
  - name: PROXY
    type: select
    proxies:
EOF

    for pname in "${proxy_names[@]}"; do
        echo "      - \"${pname}\"" >> "/opt/suoha_quick/${clash_file}"
    done

    cat >> "/opt/suoha_quick/${clash_file}" <<EOF
rules:
  - MATCH,PROXY
EOF

    show_progress 98 "正在编码 Base64 订阅并拉起本地 HTTP 订阅服务..."
    if [ "$OS_NAME" == "Alpine" ]; then
        base64 "/opt/suoha_quick/${nodes_file}" | tr -d '\n' > "/opt/suoha_quick/${sub_file}"
    else
        base64 -w 0 "/opt/suoha_quick/${nodes_file}" > "/opt/suoha_quick/${sub_file}"
    fi

    local sub_host=""
    if [ -n "$server_ip" ]; then
        sub_host="$server_ip"
    elif [ -n "$server_ipv6" ]; then
        sub_host="[${server_ipv6}]"
    else
        sub_host=""
    fi

    local sub_port
    sub_port=$(get_or_create_sub_port)
    sync_to_static_web "/opt/suoha_quick" "$nodes_file" "$sub_file" "$clash_file" "$surge_file" || {
        echo -e "\n订阅文件复制失败，停止后续启动。"
        exit 1
    }
    start_sub_server "/var/www/suoha_sub" "$sub_port" "$sub_file" "$nodes_file" "$clash_file" "$surge_file" || {
        echo -e "\n订阅 HTTP 服务启动失败，请检查端口占用。"
        exit 1
    }

    local sub_online_url=""
    local clash_online_url=""
    if [ -n "$sub_host" ]; then
        sub_online_url="http://${sub_host}:${sub_port}/${sub_file}"
        clash_online_url="http://${sub_host}:${sub_port}/${clash_file}"
    fi

    local cc_active
    cc_active=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "default")
    local qdisc_active
    qdisc_active=$(sysctl -n net.core.default_qdisc 2>/dev/null || echo "default")
    local tfo_active
    tfo_active=$(sysctl -n net.ipv4.tcp_fastopen 2>/dev/null || echo "0")
    local rmem_mb
    rmem_mb=$(awk '{printf "%.0f", $1/1048576}' /proc/sys/net/core/rmem_max 2>/dev/null || echo "32")

    cat > /opt/suoha_quick/v2ray.txt <<EOF
======================== 一键全协议梭哈节点列表 ========================
[核心运行状态]:
  ├─ 1080P/4K 内核网络调优 : 拥塞控制=${cc_active} | 队列=${qdisc_active} | 缓冲上限=${rmem_mb}MB | TFO=${tfo_active}
  ├─ 官方 Sing-box 主力进程 : ${sb_status} (含 Naive / WS EarlyData 2048 / TUIC 0-RTT)
  ├─ Snell 双栈守护进程    : ${snell_status}
  ├─ Juicity 守护进程      : ${juicity_status}
  ├─ Brook 守护进程        : ${brook_status}
  ├─ Mieru (mita) 守护进程 : ${mieru_status}
  └─ Sudoku 守护进程       : ${sudoku_status}

[单 Argo 共用域名]: ${argo_domain}
  ├─ VLESS  WebSocket 路径: /${urlpath_vless}?ed=2048 (0-RTT)
  └─ Trojan WebSocket 路径: /${urlpath_trojan}?ed=2048 (0-RTT)

[URI 通用节点链接 (Argo / Reality / AnyTLS / HY2 / TUIC / Naive / Juicity / Brook / SS-IPv6)]
$(cat "/opt/suoha_quick/${nodes_file}")

[新增协议参数明细 (Naive / Juicity / Brook / Mieru / Sudoku)]
$(echo -e "${extra_nodes_display:-未检测到可用公网 IP，跳过直连协议生成}")
[Snell 双栈专属配置 (Surge / Clash Verge / Mihomo)]
$(echo -e "${snell_display_lines:-未检测到可用公网 IP，跳过 Snell 生成}")
======================== 端口与证书说明 ========================
- 注意：订阅链接使用 HTTP 明文传输，包含代理节点凭证；请勿在不可信网络公开分享，建议后续通过 HTTPS 反向代理保护。
- 全链路 0-RTT 已启用: WS EarlyData=2048 / TUIC 0-RTT Handshake / TCP Fast Open (TFO)
- Argo 节点 443 端口可按需替换为 CF 其它 TLS 端口: 2053, 2083, 2087, 2096, 8443
- AnyTLS / Hysteria2 / TUIC / Naive / Juicity 均已自动签发 www.bing.com 证书 (客户端需开启跳过证书验证)
- VLESS Reality 共用参数 -> 伪装域名: www.bing.com | PublicKey: ${reality_pub} | ShortID: ${reality_sid}
  ├─ Reality Vision 端口: ${port_reality}
  └─ Reality gRPC   端口: ${port_rel_grpc} (ServiceName: ${grpc_service})

======================== 客户端订阅及导入链接 ========================
本机固定订阅服务端口: ${sub_port} (已保存)
随机文件标识: +${file_suffix}
节点文件: ${nodes_file}
Clash 配置文件: ${clash_file}
Surge 配置文件: ${surge_file}

$([ -n "$sub_online_url" ] && printf '%s\n' "1. 通用在线订阅链接 (v2rayN / NekoBox / Shadowrocket / Karing):" "$sub_online_url" "" "2. v2rayN / NekoBox 一键导入链接:" "sub://${sub_online_url}" "" "3. Clash Verge Rev / Mihomo 一键导入配置:" "clash://install-config?url=${clash_online_url}" "" "4. Clash / Mihomo 在线 YAML 直链:" "$clash_online_url" || printf '%s\n' "未检测到可用公网 IP，HTTP 订阅服务已启动，但无法生成公网订阅地址。")

快捷卸载命令: bash $(readlink -f "$0" 2>/dev/null || echo "$0") uninstall
=====================================================================
EOF

    show_progress 100 "全部协议部署完成！"
    sleep 0.6
    clear
    cat /opt/suoha_quick/v2ray.txt
    echo -e "\n所有配置已保存至 /opt/suoha_quick/v2ray.txt，随时执行 cat /opt/suoha_quick/v2ray.txt 查看。"
}

usage() {
    echo "用法: bash suoha.sh install [节点备注前缀] | uninstall | --help"
    echo "示例: bash suoha.sh install MG-LD"
}

case "$ACTION" in
    help|--help|-h)
        usage
        exit 0
        ;;
    install)
        if [ "$#" -gt 2 ]; then
            usage >&2
            exit 2
        fi
        if [ "$(id -u)" -ne 0 ]; then
            echo "请使用 root 用户运行安装。" >&2
            exit 1
        fi
        quicktunnel_all_in_one
        ;;
    uninstall)
        if [ "$#" -ne 1 ]; then
            usage >&2
            exit 2
        fi
        if [ "$(id -u)" -ne 0 ]; then
            echo "请使用 root 用户运行卸载。" >&2
            exit 1
        fi
        uninstall_all
        ;;
    *)
        usage >&2
        exit 2
        ;;
esac
