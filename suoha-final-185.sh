#!/bin/bash
# Suoha multi-protocol node deployment: preserves system services/settings; uploads node URIs to central subscription service

export PATH=$PATH:/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin
umask 077

ACTION="${1:-install}"
NODE_LABEL_ARG="${2:-}"

# 允许直接使用：bash suoha.sh US-NewYork
if [[ "$ACTION" != "install" && "$ACTION" != "uninstall" ]]; then
    NODE_LABEL_ARG="$ACTION"
    ACTION="install"
fi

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

linux_os=("Debian" "Ubuntu" "CentOS" "Fedora" "Alpine")
linux_update=("apt update" "apt update" "yum makecache" "dnf makecache" "apk update")
linux_install=("apt -y install" "apt -y install" "yum -y install" "dnf -y install" "apk add -f")
n=0
OS_NAME=$(grep -i PRETTY_NAME /etc/os-release 2>/dev/null | cut -d \" -f2 | awk '{print $1}')

for i in "${linux_os[@]}"; do
    if [ "$i" == "$OS_NAME" ]; then
        break
    else
        n=$((n+1))
    fi
done

if [ $n -eq 5 ]; then
    n=0
fi

install_deps() {
    local commands=("unzip" "curl" "python3" "openssl" "tar" "ss")
    local packages=("unzip" "curl" "python3" "openssl" "tar" "iproute2")
    local need_update=0
    local idx=0
    for cmd in "${commands[@]}"; do
        if [ -z "$(type -P "$cmd")" ]; then
            need_update=1
            break
        fi
    done
    if [ "$need_update" -eq 1 ]; then
        show_progress 5 "正在刷新软件包索引（不会执行系统升级）..."
        ${linux_update[$n]} >/dev/null 2>&1 || {
            echo -e "\n${RED}软件包索引刷新失败，停止部署。${NC}"
            return 1
        }
    fi
    for idx in "${!commands[@]}"; do
        local cmd="${commands[$idx]}"
        local pkg="${packages[$idx]}"
        if [ -z "$(type -P "$cmd")" ]; then
            show_progress 7 "正在安装必要依赖：${pkg}..."
            ${linux_install[$n]} "$pkg" >/dev/null 2>&1 || {
                echo -e "\n${RED}依赖安装失败：${pkg}，停止部署。${NC}"
                return 1
            }
        fi
    done
    if [ ! -s /etc/ssl/certs/ca-certificates.crt ] && [ "$OS_NAME" = "Debian" -o "$OS_NAME" = "Ubuntu" ]; then
        ${linux_install[$n]} ca-certificates >/dev/null 2>&1 || return 1
        command -v update-ca-certificates >/dev/null 2>&1 && update-ca-certificates >/dev/null 2>&1 || true
    fi
    for cmd in "${commands[@]}"; do
        type -P "$cmd" >/dev/null 2>&1 || {
            echo -e "\n${RED}缺少必要命令：${cmd}，停止部署。${NC}"
            return 1
        }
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

# 一次读取 TCP/UDP 监听表，再从中选择整段空闲端口，避免反复启动 ss。
function find_free_port_block() {
    local min_port="$1" max_start="$2" block_size="$3"
    local listeners used_ports attempt start i candidate ok
    listeners=$(ss -H -lntu 2>/dev/null) || return 1
    used_ports=$(awk '{ addr=$5; sub(/^.*:/, "", addr); if (addr ~ /^[0-9]+$/) printf "%s ", addr }' <<< "$listeners")
    for ((attempt=1; attempt<=1000; attempt++)); do
        start=$((RANDOM % (max_start - min_port + 1) + min_port))
        ok=1
        for ((i=0; i<block_size; i++)); do
            candidate=$((start+i))
            case " $used_ports " in
                *" $candidate "*) ok=0; break ;;
            esac
        done
        if [ "$ok" -eq 1 ]; then
            echo "$start"
            return 0
        fi
    done
    return 1
}


function safe_kill_pidfile() {
    local pid_file="$1"
    if [ -f "$pid_file" ]; then
        local target_pid cmdline
        target_pid=$(tr -d ' \n\r' < "$pid_file")
        if [[ "$target_pid" =~ ^[0-9]+$ ]] && [ "$target_pid" != "$$" ] && [ "$target_pid" != "$PPID" ] && [ -r "/proc/${target_pid}/cmdline" ]; then
            cmdline=$(tr '\0' ' ' < "/proc/${target_pid}/cmdline" 2>/dev/null)
            # 只终止命令行明确属于本脚本目录的进程；订阅 HTTP 服务使用独立特征校验。
            if [[ "$cmdline" == *"/opt/suoha_quick/"* ]] || { [[ "$pid_file" == "/opt/suoha_quick/sub_http.pid" ]] && [[ "$cmdline" == *"http.server"*"--directory /var/www/suoha_sub"* ]]; }; then
                kill -TERM "$target_pid" >/dev/null 2>&1 || true
                sleep 0.2
                kill -0 "$target_pid" 2>/dev/null && kill -KILL "$target_pid" >/dev/null 2>&1 || true
            else
                echo -e "\n${YELLOW}跳过非本脚本进程 PID ${target_pid}（PID 文件：${pid_file}）${NC}"
            fi
        fi
        rm -f "$pid_file"
    fi
}


function stop_all_services() {
    # 仅按本脚本自己保存的 PID 文件停止进程；绝不使用 killall/pidof，
    # 也不停止系统级 sing-box、cloudflared、mita 等独立服务。
    safe_kill_pidfile "/opt/suoha_quick/singbox.pid"
    safe_kill_pidfile "/opt/suoha_quick/cf_main.pid"
    safe_kill_pidfile "/opt/suoha_quick/cf_vl.pid"
    safe_kill_pidfile "/opt/suoha_quick/cf_tr.pid"
    safe_kill_pidfile "/opt/suoha_quick/argo_router.pid"
    safe_kill_pidfile "/opt/suoha_quick/snell.pid"
    safe_kill_pidfile "/opt/suoha_quick/snell_v6.pid"
    safe_kill_pidfile "/opt/suoha_quick/juicity.pid"
    safe_kill_pidfile "/opt/suoha_quick/brook.pid"
    safe_kill_pidfile "/opt/suoha_quick/mita.pid"
    safe_kill_pidfile "/opt/suoha_quick/sudoku.pid"
    safe_kill_pidfile "/opt/suoha_quick/sub_http.pid"
}

function uninstall_all() {
    if [[ -L /opt/suoha_quick ]]; then
        echo -e "\n${RED}/opt/suoha_quick 是符号链接，拒绝自动删除。${NC}"
        exit 1
    fi
    if [[ -e /opt/suoha_quick && ! -f /opt/suoha_quick/.suoha-managed ]]; then
        echo -e "\n${RED}/opt/suoha_quick 缺少本脚本标记文件，拒绝删除未知目录。${NC}"
        exit 1
    fi
    show_progress 20 "正在停止本脚本启动的代理进程..."
    stop_all_services
    sleep 0.5
    if [[ -f /opt/suoha_quick/.suoha-managed ]]; then
        rm -rf -- /opt/suoha_quick
    fi
    show_progress 100 "本脚本目录清理完成！"
    echo -e "\n已清理本脚本管理的 /opt/suoha_quick。系统级 sing-box、argo、mita 及其配置均保留。"
    echo "节点备注与中心上传凭据保留在 /etc，避免重装时重复注册。"
    exit 0
}

if [ "$ACTION" == "uninstall" ]; then
    uninstall_all
fi

# 节点备注前缀：优先使用启动参数，其次读取持久化配置；首次运行时交互输入。
# 配置保存在 /etc，避免被部署流程清理 /opt/suoha_quick 时一并删除。
NODE_LABEL_FILE="/etc/suoha_node_tag"

function configure_node_label() {
    local label=""

    if [ -n "$NODE_LABEL_ARG" ]; then
        label="$NODE_LABEL_ARG"
    elif [ -f "$NODE_LABEL_FILE" ]; then
        label=$(cat "$NODE_LABEL_FILE" 2>/dev/null | tr -d '\r')
    else
        echo
        read -r -p "请输入本 VPS 的节点备注前缀（直接回车使用 Suoha_Node，例如 US-NewYork）：" label
    fi

    # 只允许安全且适合 URI 备注的字符，空格会编码为 %20。
    if [ -z "$label" ]; then
        label="Suoha_Node"
    fi
    if [[ ! "$label" =~ ^[A-Za-z0-9._\ -]+$ ]]; then
        echo -e "\n${RED}节点名称只能包含英文字母、数字、空格、点、下划线和连字符。${NC}"
        exit 1
    fi

    mkdir -p /etc >/dev/null 2>&1
    printf '%s\n' "$label" > "$NODE_LABEL_FILE" || {
        echo -e "\n${RED}无法保存节点名称配置：${NODE_LABEL_FILE}${NC}"
        exit 1
    }
    chmod 600 "$NODE_LABEL_FILE" >/dev/null 2>&1

    # URI fragment 中空格使用百分号编码；Clash 等配置仍使用原始可读名称。
    NODE_TAG_URI="${label// /%20}"
    NODE_TAG_DISPLAY="$label"
    echo -e "\n${GREEN}本机节点备注前缀：${NODE_TAG_DISPLAY}${NC}"
}

configure_node_label

function sync_nodes_to_center() {
    local helper="/opt/suoha_quick/sync_nodes.py"
    cat > "$helper" <<'PY_SYNC_HELPER'
#!/usr/bin/env python3
import getpass
import json
import os
import re
import secrets
import ssl
import sys
import tempfile
import urllib.error
import urllib.request
from pathlib import Path

BASE = "https://sub.newyork.nyc.mn"
CRED_DIR = Path("/etc/suoha-cloud-sync")
CRED_FILE = CRED_DIR / "credentials.json"
MAX_UPLOAD = 2 * 1024 * 1024
MAX_LINE = 8192


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


OPENER = urllib.request.build_opener(
    urllib.request.HTTPSHandler(context=ssl.create_default_context()),
    NoRedirect(),
)


def request(method, path, payload, headers):
    req = urllib.request.Request(BASE + path, data=payload, headers=headers, method=method)
    try:
        with OPENER.open(req, timeout=20) as response:
            return response.status, response.read()
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read()
    except urllib.error.URLError as exc:
        raise RuntimeError("网络或 TLS 连接失败：" + str(exc.reason)) from None
    except TimeoutError:
        raise RuntimeError("连接超时") from None


def save_credentials(server_id, token):
    if CRED_DIR.is_symlink():
        raise RuntimeError("凭据目录是符号链接，拒绝写入")
    CRED_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(CRED_DIR, 0o700)
    fd, temp_name = tempfile.mkstemp(prefix=".credentials-", dir=str(CRED_DIR))
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            json.dump({"server_id": server_id, "token": token}, stream)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp_name, CRED_FILE)
        os.chmod(CRED_FILE, 0o600)
    finally:
        try:
            if os.path.exists(temp_name):
                os.unlink(temp_name)
        except OSError:
            pass


def load_or_register():
    if CRED_DIR.is_symlink():
        raise RuntimeError("凭据目录是符号链接，拒绝写入")
    CRED_DIR.mkdir(parents=True, exist_ok=True, mode=0o700)
    os.chmod(CRED_DIR, 0o700)
    if CRED_FILE.exists():
        if CRED_FILE.is_symlink() or not CRED_FILE.is_file():
            raise RuntimeError("上传凭据路径不是普通文件，拒绝读取")
        os.chmod(CRED_FILE, 0o600)
        try:
            obj = json.loads(CRED_FILE.read_text(encoding="utf-8"))
            server_id, token = obj["server_id"], obj["token"]
        except Exception:
            raise RuntimeError("本地上传凭据文件损坏；为避免重复注册，未自动覆盖") from None
        if not re.fullmatch(r"[a-f0-9]{32}", str(server_id)) or not isinstance(token, str) or not token:
            raise RuntimeError("本地上传凭据格式不正确；未自动重新注册")
        return server_id, token

    if not sys.stdin.isatty():
        raise RuntimeError("首次注册需要交互式终端输入中央注册密钥")
    secret = getpass.getpass("请输入 198 中心服务器的 REGISTER_SECRET（输入不会显示）：").strip()
    if not secret:
        raise RuntimeError("未输入注册密钥")

    for _ in range(5):
        server_id = secrets.token_hex(16)
        body = json.dumps({"server_id": server_id}).encode("utf-8")
        status, response = request("POST", "/api/register", body, {
            "Content-Type": "application/json",
            "X-Register-Secret": secret,
        })
        if status == 409:
            continue
        if status not in (200, 201):
            raise RuntimeError("中心注册接口返回 HTTP " + str(status) + "；请检查注册密钥或中心服务状态")
        try:
            obj = json.loads(response.decode("utf-8"))
            token = obj["token"]
        except Exception:
            raise RuntimeError("中心注册成功响应格式异常，未保存凭据") from None
        if not isinstance(token, str) or not token:
            raise RuntimeError("中心注册响应缺少上传令牌")
        save_credentials(server_id, token)
        print("中心注册成功，独立上传凭据已保存在本机（权限 600）。")
        return server_id, token
    raise RuntimeError("连续遇到 server_id 冲突，停止注册")


def main():
    if os.geteuid() != 0:
        raise RuntimeError("请使用 root 执行节点同步")
    if len(sys.argv) != 2:
        raise RuntimeError("缺少 nodes.txt 路径")
    nodes_path = Path(sys.argv[1])
    raw = nodes_path.read_bytes()
    if not raw or len(raw) > MAX_UPLOAD:
        raise RuntimeError("nodes.txt 为空或超过 2 MiB，未上传")
    text = raw.decode("utf-8")
    lines = [line.strip() for line in text.splitlines() if line.strip()]
    if not lines:
        raise RuntimeError("没有可上传的节点 URI")
    for line in lines:
        if len(line.encode("utf-8")) > MAX_LINE or not re.match(r"^[A-Za-z][A-Za-z0-9+.-]*://", line):
            raise RuntimeError("nodes.txt 中存在格式异常的节点行，未上传")
    payload = ("\n".join(lines) + "\n").encode("utf-8")
    server_id, token = load_or_register()
    status, response = request("PUT", "/api/upload/" + server_id, payload, {
        "Content-Type": "text/plain; charset=utf-8",
        "Authorization": "Bearer " + token,
    })
    if status != 200:
        raise RuntimeError("中心上传接口返回 HTTP " + str(status) + "；本地节点文件已保留")
    try:
        obj = json.loads(response.decode("utf-8"))
        count = int(obj.get("nodes", len(lines)))
    except Exception:
        count = len(lines)
    print("节点上传成功：" + str(count) + " 条。")


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print("同步失败：" + str(exc), file=sys.stderr)
        sys.exit(1)
PY_SYNC_HELPER
    chmod 700 "$helper"
    python3 "$helper" "/opt/suoha_quick/nodes.txt"
}

function quicktunnel_all_in_one() {
    clear
    echo -e "${CYAN}==================================================================${NC}"
    echo -e "${GREEN}   Suoha 多协议节点部署（保留系统服务、内核参数与防火墙设置）${NC}"
    echo -e "${CYAN}==================================================================${NC}\n"

    show_progress 1 "检查运行目录并初始化环境..."
    if [[ -L /opt/suoha_quick ]]; then
        echo -e "\n${RED}/opt/suoha_quick 是符号链接，拒绝继续。${NC}"
        return 1
    fi
    if [[ -e /opt/suoha_quick && ! -f /opt/suoha_quick/.suoha-managed ]]; then
        echo -e "\n${RED}/opt/suoha_quick 缺少本脚本标记文件，拒绝覆盖未知目录。${NC}"
        return 1
    fi
    stop_all_services
    install_deps || return 1

    if [[ -d /opt/suoha_quick ]]; then
        rm -rf -- /opt/suoha_quick
    fi
    install -d -m 700 /opt/suoha_quick /opt/suoha_quick/cert || return 1
    : > /opt/suoha_quick/.suoha-managed
    chmod 600 /opt/suoha_quick/.suoha-managed
    cd /opt/suoha_quick || return 1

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
    sb_version=$(curl -fsS https://api.github.com/repos/SagerNet/sing-box/releases/latest | grep '"tag_name":' | sed -E 's/.*"v([^"]+)".*/\1/')
    if [ -z "$sb_version" ]; then
        sb_version="1.12.12"
    fi

    show_progress 18 "正在下载官方 Sing-box v${sb_version} 主力核心 (含 Naive)..."
    curl -fsSL "https://github.com/SagerNet/sing-box/releases/download/v${sb_version}/sing-box-${sb_version}-${arch_sb}.tar.gz" -o sb.tar.gz
    tar -xzf sb.tar.gz >/dev/null 2>&1
    mv "sing-box-${sb_version}-${arch_sb}/sing-box" /opt/suoha_quick/sing-box 2>/dev/null
    rm -rf "sing-box-${sb_version}-${arch_sb}" sb.tar.gz

    show_progress 24 "正在下载 Cloudflare Argo 隧道组件..."
    curl -fsSL "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-${arch_cf}" -o /opt/suoha_quick/cloudflared-linux

    show_progress 30 "正在下载官方 Snell v4.1.1 双栈服务端..."
    curl -fsSL "https://dl.nssurge.com/snell/snell-server-v4.1.1-${arch_snell}.zip" -o snell.zip
    if [ -s snell.zip ] && unzip -t snell.zip >/dev/null 2>&1; then
        unzip -oq snell.zip -d /opt/suoha_quick/ >/dev/null 2>&1
    fi
    rm -f snell.zip

    show_progress 35 "正在下载 Juicity 服务端..."
    curl -fsSL "https://github.com/juicity/juicity/releases/latest/download/juicity-${arch_juicity}.zip" -o juicity.zip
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
    curl -fsSL "https://github.com/txthinking/brook/releases/latest/download/brook_${arch_brook}" -o /opt/suoha_quick/brook

    # 为避免覆盖 VPS 上已有的系统级 mita.service 和 /etc/mita 配置，本脚本版本跳过 Mieru 安装与管理。
    local mita_bin=""
    local mita_systemd=0

    show_progress 47 "正在下载 Sudoku 服务端..."
    local sudoku_url
    sudoku_url=$(curl -fsS "https://api.github.com/repos/SUDOKU-ASCII/sudoku/releases/latest" | grep -oE "https://github\.com/SUDOKU-ASCII/sudoku/releases/download/[^\"]*${arch_sudoku}[^\"]*" | head -n 1)
    if [ -n "$sudoku_url" ]; then
        if [[ "$sudoku_url" == *.tar.gz ]]; then
            curl -fsSL "$sudoku_url" -o sudoku.tar.gz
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
            curl -fsSL "$sudoku_url" -o sudoku.zip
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
            curl -fsSL "$sudoku_url" -o /opt/suoha_quick/sudoku
        fi
    fi

    chmod 700 /opt/suoha_quick/sing-box /opt/suoha_quick/cloudflared-linux 2>/dev/null
    [ -f /opt/suoha_quick/snell-server ] && chmod 700 /opt/suoha_quick/snell-server
    [ -f /opt/suoha_quick/juicity-server ] && chmod 700 /opt/suoha_quick/juicity-server
    [ -f /opt/suoha_quick/brook ] && chmod 700 /opt/suoha_quick/brook
    [ -f /opt/suoha_quick/sudoku ] && chmod 700 /opt/suoha_quick/sudoku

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

    # 在监听端口表中检查整个端口段，避免与 VPS 上已有服务冲突。
    local port_argo_entry
    port_argo_entry=$(find_free_port_block 11000 20997 3) || {
        echo -e "\n${RED}无法在 11000-20999 范围内找到连续 3 个空闲端口。${NC}"
        return 1
    }
    local port_argo_vl=$((port_argo_entry+1))
    local port_argo_tr=$((port_argo_entry+2))
    local port_reality
    port_reality=$(find_free_port_block 21000 30988 12) || {
        echo -e "\n${RED}无法在 21000-30999 范围内找到连续 12 个空闲端口。${NC}"
        return 1
    }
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

    if ! /opt/suoha_quick/sing-box check -c /opt/suoha_quick/singbox.json; then
        echo -e "\n${RED}Sing-box 配置检查失败，尚未启动节点进程。${NC}"
        return 1
    fi

    show_progress 64 "正在启动 Sing-box、Snell、Juicity、Brook、Sudoku 守护进程..."
    nohup /opt/suoha_quick/sing-box run -c /opt/suoha_quick/singbox.json >/opt/suoha_quick/singbox.log 2>&1 &
    local sb_pid=$!
    echo $sb_pid > /opt/suoha_quick/singbox.pid
    sleep 1
    if ! kill -0 "$sb_pid" 2>/dev/null; then
        echo -e "\n${RED}独立 Sing-box 核心启动失败：$(tail -n 8 /opt/suoha_quick/singbox.log 2>/dev/null | tr '\n' ' ')${NC}"
        rm -f /opt/suoha_quick/singbox.pid
        return 1
    fi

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
    sleep 1
    if ! kill -0 "$(cat /opt/suoha_quick/argo_router.pid 2>/dev/null)" 2>/dev/null; then
        echo -e "\n${RED}Argo 本地路由进程启动失败。${NC}"
        stop_all_services
        return 1
    fi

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

    # Mieru (mita) 由用户现有系统服务独立管理；本脚本不安装、不启动、不改写其配置。
    local mieru_ok=0
    local mieru_status="已跳过（保留系统现有 mita.service）"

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

    # 使用用户设置的 VPS 名称作为所有协议节点备注的统一前缀。
    local node_tag="$NODE_TAG_URI"

    show_progress 74 "正在申请 Argo 隧道 (VLESS /${urlpath_vless} + Trojan /${urlpath_trojan})..."
    /opt/suoha_quick/cloudflared-linux tunnel --url "http://127.0.0.1:${port_argo_entry}" --no-autoupdate --edge-ip-version "$ips" --protocol http2 > /opt/suoha_quick/argo_main.log 2>&1 &
    echo $! > /opt/suoha_quick/cf_main.pid

    local wait_sec=0
    local argo_domain=""
    local argo_switched=0
    while [ "$wait_sec" -lt 120 ]; do
        argo_domain=$(grep -oE "https://[a-zA-Z0-9.-]+\.trycloudflare\.com" /opt/suoha_quick/argo_main.log 2>/dev/null | head -n 1 | awk -F// '{print $2}')
        if [ -n "$argo_domain" ]; then
            rm -f /opt/suoha_quick/argo_main.log
            show_progress 92 "Argo 单域名双路径隧道分配成功: ${argo_domain}"
            break
        fi
        if [ "$wait_sec" -ge 25 ] && [ "$argo_switched" -eq 0 ]; then
            safe_kill_pidfile "/opt/suoha_quick/cf_main.pid"
            rm -f /opt/suoha_quick/argo_main.log
            show_progress 75 "HTTP/2 获取超时，切换 QUIC 重试一次..."
            /opt/suoha_quick/cloudflared-linux tunnel --url "http://127.0.0.1:${port_argo_entry}" --no-autoupdate --edge-ip-version "$ips" --protocol quic > /opt/suoha_quick/argo_main.log 2>&1 &
            echo $! > /opt/suoha_quick/cf_main.pid
            argo_switched=1
        fi
        show_progress 80 "等待 Argo 分配域名 [${wait_sec}s/120s]..."
        sleep 1
        wait_sec=$((wait_sec+1))
    done
    if [ -z "$argo_domain" ]; then
        echo -e "\n${RED}Argo 在 120 秒内未能分配域名，停止本次部署。${NC}"
        stop_all_services
        return 1
    fi

    # 7. 生成全协议节点链接与 Clash / Mihomo 配置文件
    show_progress 95 "正在生成全协议 URI 链接与 Clash/Mihomo 聚合配置..."
    > /opt/suoha_quick/nodes.txt
    > /opt/suoha_quick/surge.conf

    cat > /opt/suoha_quick/clash.yaml <<EOF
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
        echo "vless://${uuid}@${d}:443?encryption=none&security=tls&sni=${argo_domain}&type=ws&host=${argo_domain}&path=%2F${urlpath_vless}%3Fed%3D2048#${pname}" >> /opt/suoha_quick/nodes.txt
        proxy_names+=("$pname")
        cat >> /opt/suoha_quick/clash.yaml <<EOF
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
        echo "trojan://${uuid}@${d}:443?security=tls&sni=${argo_domain}&type=ws&host=${argo_domain}&path=%2F${urlpath_trojan}%3Fed%3D2048#${pname}" >> /opt/suoha_quick/nodes.txt
        proxy_names+=("$pname")
        cat >> /opt/suoha_quick/clash.yaml <<EOF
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
        echo "vless://${uuid}@${direct_host}:${port_reality}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.bing.com&fp=chrome&pbk=${reality_pub}&sid=${reality_sid}&type=tcp&headerType=none&tfo=1#${pname_rel}" >> /opt/suoha_quick/nodes.txt
        proxy_names+=("$pname_rel")
        cat >> /opt/suoha_quick/clash.yaml <<EOF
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
        echo "vless://${uuid}@${direct_host}:${port_rel_grpc}?encryption=none&security=reality&sni=www.bing.com&fp=chrome&pbk=${reality_pub}&sid=${reality_sid}&type=grpc&serviceName=${grpc_service}&mode=gun&tfo=1#${pname_rel_grpc}" >> /opt/suoha_quick/nodes.txt
        proxy_names+=("$pname_rel_grpc")
        cat >> /opt/suoha_quick/clash.yaml <<EOF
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
        echo "anytls://${password_all}@${direct_host}:${port_anytls}?sni=www.bing.com&insecure=1&tfo=1#${pname_any}" >> /opt/suoha_quick/nodes.txt
        proxy_names+=("$pname_any")
        cat >> /opt/suoha_quick/clash.yaml <<EOF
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
        echo "hysteria2://${password_all}@${direct_host}:${port_hy2}?sni=www.bing.com&insecure=1#${pname_hy2}" >> /opt/suoha_quick/nodes.txt
        proxy_names+=("$pname_hy2")
        cat >> /opt/suoha_quick/clash.yaml <<EOF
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
        echo "tuic://${uuid}:${password_all}@${direct_host}:${port_tuic}?congestion_control=bbr&alpn=h3&sni=www.bing.com&udp_relay_mode=native&reduce_rtt=1&allow_insecure=1#${pname_tuic}" >> /opt/suoha_quick/nodes.txt
        proxy_names+=("$pname_tuic")
        cat >> /opt/suoha_quick/clash.yaml <<EOF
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
        echo "$uri_naive" >> /opt/suoha_quick/nodes.txt
        extra_nodes_display+="[NaiveProxy] ${uri_naive}\n"

        # (J) Juicity 直连节点
        if [ $juicity_ok -eq 1 ]; then
            local pname_juicity="${node_tag}-Juicity-Bing"
            local uri_juicity="juicity://${uuid}:${password_all}@${direct_host}:${port_juicity}?congestion_control=bbr&sni=www.bing.com&allow_insecure=1#${pname_juicity}"
            echo "$uri_juicity" >> /opt/suoha_quick/nodes.txt
            extra_nodes_display+="[Juicity]    ${uri_juicity}\n"
        fi

        # (K) Brook 直连节点
        if [ $brook_ok -eq 1 ]; then
            local pname_brook="${node_tag}-Brook"
            local uri_brook="brook://server?server=${direct_host}:${port_brook}&password=${password_all}&name=${pname_brook}"
            echo "$uri_brook" >> /opt/suoha_quick/nodes.txt
            extra_nodes_display+="[Brook]      ${uri_brook}\n"
        fi

        # (L) Mieru 直连节点 (同步写入 Clash/Mihomo YAML，使用最稳的 HANDSHAKE_STANDARD 模式)
        if [ $mieru_ok -eq 1 ]; then
            local pname_mieru="${node_tag}-Mieru"
            proxy_names+=("$pname_mieru")
            cat >> /opt/suoha_quick/clash.yaml <<EOF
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
            cat >> /opt/suoha_quick/clash.yaml <<EOF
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
        echo "$ss_v6_uri" >> /opt/suoha_quick/nodes.txt
        proxy_names+=("$pname_ss6")
        cat >> /opt/suoha_quick/clash.yaml <<EOF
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
            cat >> /opt/suoha_quick/clash.yaml <<EOF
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
            echo "$surge_v4" >> /opt/suoha_quick/surge.conf
            snell_display_lines+="${surge_v4}\n"
        fi

        if [ -n "$server_ipv6" ]; then
            local pname_snell_v6="${node_tag}-Snell-IPv6"
            proxy_names+=("$pname_snell_v6")
            cat >> /opt/suoha_quick/clash.yaml <<EOF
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
            echo "$surge_v6" >> /opt/suoha_quick/surge.conf
            snell_display_lines+="${surge_v6}\n"
        fi
    fi

    cat >> /opt/suoha_quick/clash.yaml <<EOF
proxy-groups:
  - name: PROXY
    type: select
    proxies:
EOF

    for pname in "${proxy_names[@]}"; do
        echo "      - \"${pname}\"" >> /opt/suoha_quick/clash.yaml
    done

    cat >> /opt/suoha_quick/clash.yaml <<EOF
rules:
  - MATCH,PROXY
EOF

    chmod 600 /opt/suoha_quick/nodes.txt /opt/suoha_quick/clash.yaml /opt/suoha_quick/surge.conf
    show_progress 98 "正在安全上传节点到 198 中心订阅服务..."
    local upload_status="失败（本地节点文件已保留）"
    if sync_nodes_to_center; then
        upload_status="成功"
    else
        echo -e "\n${YELLOW}中心上传失败；本机节点服务不受影响，稍后重新运行脚本可再次上传。${NC}"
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
  ├─ 当前系统网络参数（只读） : 拥塞控制=${cc_active} | 队列=${qdisc_active} | 缓冲上限=${rmem_mb}MB | TFO=${tfo_active}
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
$(cat /opt/suoha_quick/nodes.txt)

[新增协议参数明细 (Naive / Juicity / Brook / Mieru / Sudoku)]
$(echo -e "${extra_nodes_display:-未检测到可用公网 IP，跳过直连协议生成}")
[Snell 双栈专属配置 (Surge / Clash Verge / Mihomo)]
$(echo -e "${snell_display_lines:-未检测到可用公网 IP，跳过 Snell 生成}")
======================== 端口与证书说明 ========================
- Argo 本地入口端口：${port_argo_entry}（仅监听 127.0.0.1，无需公网放行）
- 直连协议端口分配区间：${port_reality}-${port_sudoku}（请按实际监听协议配置云安全组/主机防火墙）
- 本脚本不会修改 UFW、firewalld、iptables 或 ip6tables。
- 全链路 0-RTT 已启用: WS EarlyData=2048 / TUIC 0-RTT Handshake / TCP Fast Open (TFO)
- Argo 节点 443 端口可按需替换为 CF 其它 TLS 端口: 2053, 2083, 2087, 2096, 8443
- AnyTLS / Hysteria2 / TUIC / Naive / Juicity 均已自动签发 www.bing.com 证书 (客户端需开启跳过证书验证)
- VLESS Reality 共用参数 -> 伪装域名: www.bing.com | PublicKey: ${reality_pub} | ShortID: ${reality_sid}
  ├─ Reality Vision 端口: ${port_reality}
  └─ Reality gRPC   端口: ${port_rel_grpc} (ServiceName: ${grpc_service})

======================== 中心订阅同步 ========================
节点上传状态：${upload_status}
中心订阅域名：https://sub.newyork.nyc.mn/
完整订阅地址包含私密下载令牌，不在此文件或日志中显示。
本机 Clash / Mihomo 配置：/opt/suoha_quick/clash.yaml
本机 Surge 配置：/opt/suoha_quick/surge.conf

快捷卸载命令: bash $(readlink -f "$0" 2>/dev/null || echo "$0") uninstall
=====================================================================
EOF

    show_progress 100 "全部协议部署完成！"
    sleep 0.6
    clear
    cat /opt/suoha_quick/v2ray.txt
    echo -e "\n所有配置已保存至 /opt/suoha_quick/v2ray.txt，随时执行 cat /opt/suoha_quick/v2ray.txt 查看。"
}

quicktunnel_all_in_one
