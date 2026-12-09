#!/bin/bash
# Suoha0 isolated deployment: preserves legacy Suoha and system services; uploads node URIs to central subscription service
# Safety revision: isolated install path, fail-safe cleanup, global-IP validation, explicit sync/uninstall

export PATH=$PATH:/usr/local/bin:/usr/bin:/bin:/usr/local/sbin:/usr/sbin:/sbin
umask 077

ACTION="${1:-install}"
NODE_LABEL_ARG="${2:-}"
UNINSTALL_PURGE=0
if [[ "$ACTION" == "uninstall" && "${2:-}" == "--purge-local" ]]; then
    UNINSTALL_PURGE=1
fi

# 允许直接使用：bash suoha.sh US-NewYork
if [[ "$ACTION" == "update" ]]; then
    ACTION="sync"
fi
if [[ "$ACTION" != "install" && "$ACTION" != "uninstall" && "$ACTION" != "sync" && "$ACTION" != "help" ]]; then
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
if [[ "$OS_NAME" != "Debian" && "$OS_NAME" != "Ubuntu" ]]; then
    echo "当前系统识别为 ${OS_NAME:-未知}；本脚本仅针对 Debian/Ubuntu 做过审查，停止执行。"
    exit 1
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

function is_global_ip() {
    local candidate="$1"
    [[ -n "$candidate" ]] || return 1
    python3 - "$candidate" <<'PY_IP_CHECK'
import ipaddress, sys
try:
    address = ipaddress.ip_address(sys.argv[1])
    raise SystemExit(0 if address.is_global else 1)
except ValueError:
    raise SystemExit(1)
PY_IP_CHECK
}

function get_server_ip() {
    local candidate=""
    candidate=$(curl -fsS4 --connect-timeout 5 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null | awk -F= '$1=="ip" {print $2; exit}')
    is_global_ip "$candidate" && { echo "$candidate"; return 0; }
    candidate=$(curl -fsS4 --connect-timeout 5 https://ipv4.icanhazip.com 2>/dev/null | tr -d '\n\r ')
    is_global_ip "$candidate" && { echo "$candidate"; return 0; }
    candidate=$(curl -fsS4 --connect-timeout 5 https://api.ip.sb/ip 2>/dev/null | tr -d '\n\r ')
    is_global_ip "$candidate" && { echo "$candidate"; return 0; }
    candidate=$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([^ ]*\).*/\1/p' | head -n 1)
    is_global_ip "$candidate" && { echo "$candidate"; return 0; }
    echo ""
}

function get_server_ipv6() {
    local candidate=""
    candidate=$(curl -fsS6 --connect-timeout 5 https://api64.ipify.org 2>/dev/null | tr -d '\n\r ')
    is_global_ip "$candidate" && { echo "$candidate"; return 0; }
    candidate=$(curl -fsS6 --connect-timeout 5 https://ipv6.icanhazip.com 2>/dev/null | tr -d '\n\r ')
    is_global_ip "$candidate" && { echo "$candidate"; return 0; }
    candidate=$(ip -6 addr show scope global 2>/dev/null | awk '/inet6/ {sub("/.*", "", $2); print $2; exit}')
    is_global_ip "$candidate" && { echo "$candidate"; return 0; }
    echo ""
}

function tar_paths_safe() {
    tar -tzf "$1" | awk '/^\// || /(^|\/)\.\.(\/|$)/ { bad=1 } END { exit bad ? 1 : 0 }'
}

function zip_paths_safe() {
    unzip -Z1 "$1" | awk '/^\// || /(^|\/)\.\.(\/|$)/ { bad=1 } END { exit bad ? 1 : 0 }'
}

function download_github_release_asset() {
    local repo="$1" asset_name="$2" output="$3"
    local metadata asset_info asset_url asset_digest release_tag
    metadata=$(curl -fsSL --retry 3 --connect-timeout 10 \
        -H 'Accept: application/vnd.github+json' \
        -H 'X-GitHub-Api-Version: 2026-03-10' \
        "https://api.github.com/repos/${repo}/releases/latest") || return 1
    asset_info=$(printf '%s' "$metadata" | python3 -c '
import json, re, sys
wanted = sys.argv[1]
obj = json.load(sys.stdin)
for asset in obj.get("assets", []):
    if asset.get("name") == wanted:
        digest = asset.get("digest") or ""
        url = asset.get("browser_download_url") or ""
        if not re.fullmatch(r"sha256:[0-9a-fA-F]{64}", digest):
            raise SystemExit("GitHub asset has no valid SHA-256 digest")
        if not url.startswith("https://github.com/"):
            raise SystemExit("Unexpected GitHub asset URL")
        print(obj.get("tag_name", "") + "\t" + url + "\t" + digest.split(":", 1)[1].lower())
        raise SystemExit(0)
raise SystemExit("Required release asset not found: " + wanted)
' "$asset_name") || return 1
    IFS=$'\t' read -r release_tag asset_url asset_digest <<< "$asset_info"
    [[ -n "$release_tag" && -n "$asset_url" && "$asset_digest" =~ ^[a-f0-9]{64}$ ]] || return 1
    curl -fL --retry 3 --connect-timeout 10 "$asset_url" -o "$output" || return 1
    printf '%s  %s\n' "$asset_digest" "$output" | sha256sum -c - >/dev/null 2>&1 || {
        rm -f -- "$output"
        echo -e "\n${RED}组件 SHA-256 校验失败：${repo}/${asset_name}${NC}"
        return 1
    }
    GITHUB_RELEASE_TAG="$release_tag"
    return 0
}

function proc_owns_listener() {
    local proto="$1" port="$2" target_pid="$3" family="${4:-any}"
    python3 - "$proto" "$port" "$target_pid" "$family" <<'PY_SOCKET_CHECK'
import os, sys
proto, port_text, pid_text, family = sys.argv[1:5]
try:
    port = int(port_text)
    pid = int(pid_text)
except ValueError:
    raise SystemExit(1)
if pid <= 1 or family not in ("any", "4", "6"):
    raise SystemExit(1)
files = []
if proto in ("tcp", "any"):
    files += (["tcp"] if family == "4" else ["tcp6"] if family == "6" else ["tcp", "tcp6"])
if proto in ("udp", "any"):
    files += (["udp"] if family == "4" else ["udp6"] if family == "6" else ["udp", "udp6"])
inodes = set()
for filename in files:
    try:
        with open("/proc/net/" + filename, "r", encoding="ascii") as f:
            next(f, None)
            for line in f:
                fields = line.split()
                if len(fields) < 10:
                    continue
                local = fields[1]
                state = fields[3]
                try:
                    local_port = int(local.rsplit(":", 1)[1], 16)
                except (ValueError, IndexError):
                    continue
                if local_port != port:
                    continue
                if filename.startswith("tcp") and state != "0A":
                    continue
                inode = fields[9]
                if inode.isdigit() and inode != "0":
                    inodes.add(inode)
    except OSError:
        continue
if not inodes:
    raise SystemExit(1)
fd_dir = f"/proc/{pid}/fd"
try:
    fds = os.listdir(fd_dir)
except OSError:
    raise SystemExit(1)
for fd in fds:
    try:
        target = os.readlink(os.path.join(fd_dir, fd))
    except OSError:
        continue
    if target.startswith("socket:[") and target.endswith("]") and target[8:-1] in inodes:
        raise SystemExit(0)
raise SystemExit(1)
PY_SOCKET_CHECK
}

function port_is_listening() {
    local proto="$1" port="$2" target_pid="$3" output
    [[ "$target_pid" =~ ^[0-9]+$ ]] || return 1
    case "$proto" in
        tcp) output=$(ss -H -p -lnt 2>/dev/null) || return 1 ;;
        udp) output=$(ss -H -p -lnu 2>/dev/null) || return 1 ;;
        any) output=$(ss -H -p -lntu 2>/dev/null) || return 1 ;;
        *) return 1 ;;
    esac
    awk -v p="$port" -v pid="$target_pid" '{ addr = (($1 == "tcp" || $1 == "udp") ? $5 : $4); sub(/^.*:/, "", addr); if (addr == p && index($0, "pid=" pid ",") > 0) found=1 } END { exit(found ? 0 : 1) }' <<< "$output" && return 0
    proc_owns_listener "$proto" "$port" "$target_pid" any
}

function port_is_listening_family() {
    local proto="$1" port="$2" family="$3" target_pid="$4" output
    [[ "$target_pid" =~ ^[0-9]+$ ]] || return 1
    case "$proto:$family" in
        tcp:4) output=$(ss -H -4 -p -lnt 2>/dev/null) || return 1 ;;
        tcp:6) output=$(ss -H -6 -p -lnt 2>/dev/null) || return 1 ;;
        udp:4) output=$(ss -H -4 -p -lnu 2>/dev/null) || return 1 ;;
        udp:6) output=$(ss -H -6 -p -lnu 2>/dev/null) || return 1 ;;
        any:4) output=$(ss -H -4 -p -lntu 2>/dev/null) || return 1 ;;
        any:6) output=$(ss -H -6 -p -lntu 2>/dev/null) || return 1 ;;
        *) return 1 ;;
    esac
    awk -v p="$port" -v pid="$target_pid" '{ addr = (($1 == "tcp" || $1 == "udp") ? $5 : $4); sub(/^.*:/, "", addr); if (addr == p && index($0, "pid=" pid ",") > 0) found=1 } END { exit(found ? 0 : 1) }' <<< "$output" && return 0
    proc_owns_listener "$proto" "$port" "$target_pid" "$family"
}

function wait_for_listener() {
    local proto="$1" port="$2" attempts="${3:-30}" target_pid="$4" i
    for ((i=0; i<attempts; i++)); do
        port_is_listening "$proto" "$port" "$target_pid" && return 0
        sleep 0.2
    done
    return 1
}

# 一次读取 TCP/UDP 监听表，再从中选择整段空闲端口，避免反复启动 ss。
function find_free_port_block() {
    local min_port="$1" max_start="$2" block_size="$3"
    local listeners used_ports attempt start i candidate ok
    listeners=$(ss -H -lntu 2>/dev/null) || return 1
    used_ports=$(awk '{ addr=$(NF-1); sub(/^.*:/, "", addr); if (addr ~ /^[0-9]+$/) printf "%s ", addr }' <<< "$listeners")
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


function pidfile_process_matches() {
    local pid_file="$1" target_pid="$2" cmdline=""
    [[ -r "/proc/${target_pid}/cmdline" ]] || return 1
    cmdline=$(tr '\0' ' ' < "/proc/${target_pid}/cmdline" 2>/dev/null) || return 1
    case "${pid_file##*/}" in
        singbox.pid)   [[ "$cmdline" == *"/opt/suoha0/sing-box run -c /opt/suoha0/singbox.json"* ]] ;;
        cf_main.pid|cf_vl.pid|cf_tr.pid) [[ "$cmdline" == *"/opt/suoha0/cloudflared-linux tunnel"* ]] ;;
        argo_router.pid) [[ "$cmdline" == *"/opt/suoha0/argo_router.py"* ]] ;;
        snell.pid|snell_v6.pid) [[ "$cmdline" == *"/opt/suoha0/snell-server"* ]] ;;
        juicity.pid) [[ "$cmdline" == *"/opt/suoha0/juicity-server"* ]] ;;
        brook.pid) [[ "$cmdline" == *"/opt/suoha0/brook server"* ]] ;;
        sudoku.pid) [[ "$cmdline" == *"/opt/suoha0/sudoku"* ]] ;;
        *) return 1 ;;
    esac
}

function pid_is_running() {
    local pid="$1" state=""
    [[ -d "/proc/${pid}" ]] || return 1
    state=$(sed 's/^.*) //' "/proc/${pid}/stat" 2>/dev/null | awk '{print $1}')
    [[ -n "$state" && "$state" != "Z" && "$state" != "X" ]]
}

function safe_kill_pidfile() {
    local pid_file="$1" target_pid=""
    if [[ -L "$pid_file" ]]; then
        echo -e "\n${RED}PID 文件是符号链接，拒绝处理：${pid_file}${NC}"
        return 1
    fi
    [[ -e "$pid_file" ]] || return 0
    if [[ ! -f "$pid_file" ]]; then
        echo -e "\n${RED}PID 路径不是普通文件，拒绝处理：${pid_file}${NC}"
        return 1
    fi
    target_pid=$(tr -d ' \n\r' < "$pid_file" 2>/dev/null)
    if [[ ! "$target_pid" =~ ^[0-9]+$ ]] || (( target_pid <= 1 )) || [[ "$target_pid" == "$$" || "$target_pid" == "$PPID" ]]; then
        echo -e "\n${YELLOW}PID 文件内容异常，拒绝处理：${pid_file}${NC}"
        return 1
    fi
    # 进程已退出或成为僵尸时，只清除本脚本目录中的过期 PID 文件。
    if ! pid_is_running "$target_pid"; then
        rm -f -- "$pid_file"
        return 0
    fi
    if ! pidfile_process_matches "$pid_file" "$target_pid"; then
        echo -e "\n${RED}PID ${target_pid} 与 ${pid_file##*/} 对应的本脚本进程特征不符；拒绝发送信号并中止清理。${NC}"
        return 1
    fi

    kill -TERM "$target_pid" >/dev/null 2>&1 || true
    local waited=0
    while (( waited < 50 )); do
        if ! pid_is_running "$target_pid"; then
            rm -f -- "$pid_file"
            return 0
        fi
        # PID 仍存在时，每次都重新验证命令行；不对复用后的 PID 发送信号。
        if ! pidfile_process_matches "$pid_file" "$target_pid"; then
            echo -e "\n${RED}PID ${target_pid} 的进程身份发生变化，停止后续处理。${NC}"
            return 1
        fi
        sleep 0.1
        waited=$((waited+1))
    done
    echo -e "\n${RED}PID ${target_pid} 在 5 秒内未退出；为避免误杀，不发送 SIGKILL，也不删除安装目录。${NC}"
    return 1
}

function validate_pidfile_before_stop() {
    local pid_file="$1" target_pid=""
    [[ -e "$pid_file" ]] || return 0
    if [[ -L "$pid_file" || ! -f "$pid_file" ]]; then
        echo -e "\n${RED}PID 文件路径不是普通文件，拒绝停止任何进程：${pid_file}${NC}"
        return 1
    fi
    target_pid=$(tr -d ' \n\r' < "$pid_file" 2>/dev/null)
    if [[ ! "$target_pid" =~ ^[0-9]+$ ]] || (( target_pid <= 1 )) || [[ "$target_pid" == "$$" || "$target_pid" == "$PPID" ]]; then
        echo -e "\n${RED}PID 文件内容异常，拒绝停止任何进程：${pid_file}${NC}"
        return 1
    fi
    if pid_is_running "$target_pid" && ! pidfile_process_matches "$pid_file" "$target_pid"; then
        echo -e "\n${RED}PID ${target_pid} 与 ${pid_file##*/} 对应的进程特征不符；在停止任何进程前中止。${NC}"
        return 1
    fi
    return 0
}

function validate_all_pidfiles_before_stop() {
    local pid_file
    local pid_files=(
        /opt/suoha0/singbox.pid /opt/suoha0/cf_main.pid /opt/suoha0/cf_vl.pid
        /opt/suoha0/cf_tr.pid /opt/suoha0/argo_router.pid /opt/suoha0/snell.pid
        /opt/suoha0/snell_v6.pid /opt/suoha0/juicity.pid /opt/suoha0/brook.pid
        /opt/suoha0/sudoku.pid
    )
    for pid_file in "${pid_files[@]}"; do
        validate_pidfile_before_stop "$pid_file" || return 1
    done
    return 0
}

function stop_all_services() {
    # 先核验所有 PID 文件；全部通过后才发送 TERM，避免部分停止。
    validate_all_pidfiles_before_stop || return 1
    local failed=0
    safe_kill_pidfile "/opt/suoha0/singbox.pid" || failed=1
    safe_kill_pidfile "/opt/suoha0/cf_main.pid" || failed=1
    safe_kill_pidfile "/opt/suoha0/cf_vl.pid" || failed=1
    safe_kill_pidfile "/opt/suoha0/cf_tr.pid" || failed=1
    safe_kill_pidfile "/opt/suoha0/argo_router.pid" || failed=1
    safe_kill_pidfile "/opt/suoha0/snell.pid" || failed=1
    safe_kill_pidfile "/opt/suoha0/snell_v6.pid" || failed=1
    safe_kill_pidfile "/opt/suoha0/juicity.pid" || failed=1
    safe_kill_pidfile "/opt/suoha0/brook.pid" || failed=1
    safe_kill_pidfile "/opt/suoha0/sudoku.pid" || failed=1
    return "$failed"
}

function verify_no_suoha_processes() {
    local proc pid cmdline
    for proc in /proc/[0-9]*/cmdline; do
        [[ -r "$proc" ]] || continue
        pid="${proc#/proc/}"
        pid="${pid%/cmdline}"
        [[ "$pid" == "$$" || "$pid" == "$PPID" ]] && continue
        cmdline=$(tr '\0' ' ' < "$proc" 2>/dev/null) || continue
        if [[ "$cmdline" == *"/opt/suoha0/"* ]]; then
            echo -e "\n${RED}发现仍引用 Suoha 安装路径的进程 PID ${pid}：${cmdline}${NC}"
            echo -e "${YELLOW}为避免留下孤儿进程或误删运行文件，停止操作。${NC}"
            return 1
        fi
    done
    return 0
}

function uninstall_all() {
    local install_dir="/opt/suoha0"
    local marker="${install_dir}/.suoha-managed"
    if [[ -L "$install_dir" ]]; then
        echo -e "\n${RED}${install_dir} 是符号链接，拒绝自动删除。${NC}"
        exit 1
    fi
    if [[ -e "$install_dir" ]]; then
        if [[ ! -d "$install_dir" || -L "$marker" || ! -f "$marker" || "$(cat "$marker" 2>/dev/null)" != "suoha-managed-v1" ]]; then
            echo -e "\n${RED}${install_dir} 缺少有效的本脚本所有权标记，拒绝删除未知目录。${NC}"
            exit 1
        fi
    fi

    if [[ "$UNINSTALL_PURGE" -eq 1 ]]; then
        echo -e "\n${YELLOW}注意：清除本机注册凭据不会删除 198 中心服务器上已上传的节点记录。${NC}"
        echo "这会删除本机节点备注和上传凭据；若以后重装，将需要重新注册，中心端旧记录仍需管理员单独清理。"
        local confirm=""
        read -r -p "确认继续请输入 PURGE：" confirm
        [[ "$confirm" == "PURGE" ]] || { echo "已取消卸载。"; exit 1; }
    else
        local confirm=""
        read -r -p "将停止并删除本脚本管理的代理程序与配置，保留中心注册凭据。输入 YES 继续：" confirm
        [[ "$confirm" == "YES" ]] || { echo "已取消卸载。"; exit 1; }
    fi

    show_progress 20 "正在停止本脚本启动的代理进程..."
    if ! stop_all_services || ! verify_no_suoha_processes; then
        echo -e "\n${RED}至少一个进程未能安全确认退出；已中止卸载，安装目录保留。请检查 PID 文件和进程。${NC}"
        exit 1
    fi

    if [[ -d "$install_dir" ]]; then
        # 删除前再次确认目录和标记仍是普通文件，避免路径被替换。
        if [[ -L "$install_dir" || -L "$marker" || "$(cat "$marker" 2>/dev/null)" != "suoha-managed-v1" ]]; then
            echo -e "\n${RED}卸载前所有权标记发生变化，拒绝删除。${NC}"
            exit 1
        fi
        rm -rf --one-file-system -- "$install_dir" || {
            echo -e "\n${RED}删除 ${install_dir} 失败；未清理其他配置。${NC}"
            exit 1
        }
    fi

    if [[ "$UNINSTALL_PURGE" -eq 1 ]]; then
        if [[ -f /etc/suoha_node_tag && ! -L /etc/suoha_node_tag ]]; then
            rm -f -- /etc/suoha_node_tag
        fi
        if [[ -d /etc/suoha-cloud-sync && ! -L /etc/suoha-cloud-sync ]]; then
            if [[ -f /etc/suoha-cloud-sync/credentials.json && ! -L /etc/suoha-cloud-sync/credentials.json ]]; then
                rm -f -- /etc/suoha-cloud-sync/credentials.json
            fi
            rmdir --ignore-fail-on-non-empty /etc/suoha-cloud-sync 2>/dev/null || true
        fi
    fi

    show_progress 100 "卸载完成！"
    echo -e "\n已删除本脚本管理的 ${install_dir} 和其中的程序、配置、节点文件及日志。"
    echo "系统级 sing-box.service、argo.service、mita.service 及 /etc/s-box、/etc/mita 均保留；旧目录 /opt/suoha_quick 也不会被本脚本删除。"
    echo "系统依赖包不会自动卸载，因为可能被其他服务使用；本脚本未安装 systemd 服务或防火墙规则，也不会清理旧版目录。"
    if [[ "$UNINSTALL_PURGE" -eq 1 ]]; then
        echo "本机节点备注与中心上传凭据已按要求清理；198 中心端的节点记录不会由本脚本删除。"
    else
        echo "本机节点备注与中心上传凭据已保留，便于以后重装并继续更新原中心节点记录。中心端现有节点记录仍会保留，直到重装上传覆盖或中心管理员删除。"
    fi
    exit 0
}

if [ "$ACTION" == "uninstall" ]; then
    if [[ "$EUID" -ne 0 ]]; then
        echo "卸载需要 root 权限，请使用 sudo 或 root 用户执行。"
        exit 1
    fi
    uninstall_all
fi

if [[ "$EUID" -ne 0 ]]; then
    echo "安装需要 root 权限，请使用 sudo 或 root 用户执行。"
    exit 1
fi

# 节点备注前缀：优先使用启动参数，其次读取持久化配置；首次运行时交互输入。
# 配置保存在 /etc，避免被部署流程清理 /opt/suoha0 时一并删除。
NODE_LABEL_FILE="/etc/suoha_node_tag"

function configure_node_label() {
    local label="" tmp_label=""
    if [[ -L "$NODE_LABEL_FILE" || ( -e "$NODE_LABEL_FILE" && ! -f "$NODE_LABEL_FILE" ) ]]; then
        echo -e "\n${RED}${NODE_LABEL_FILE} 不是普通文件或为符号链接，拒绝写入。${NC}"
        return 1
    fi
    if [[ -n "$NODE_LABEL_ARG" ]]; then
        label="$NODE_LABEL_ARG"
    elif [[ -f "$NODE_LABEL_FILE" ]]; then
        label=$(cat "$NODE_LABEL_FILE" 2>/dev/null | tr -d '\r')
    else
        echo
        read -r -p "请输入本 VPS 的节点备注前缀（直接回车使用 Suoha_Node，例如 US-NewYork）: " label
    fi
    [[ -n "$label" ]] || label="Suoha_Node"
    if [[ ! "$label" =~ ^[A-Za-z0-9._\ -]+$ ]] || (( ${#label} > 48 )); then
        echo -e "\n${RED}节点名称只能包含英文字母、数字、空格、点、下划线和连字符，且不超过 48 个字符。${NC}"
        return 1
    fi
    tmp_label=$(mktemp /etc/.suoha_node_tag.XXXXXX) || return 1
    if ! printf '%s\n' "$label" > "$tmp_label" || ! chmod 600 "$tmp_label" || ! mv -f -- "$tmp_label" "$NODE_LABEL_FILE"; then
        rm -f -- "$tmp_label"
        echo -e "\n${RED}无法安全保存节点名称配置。${NC}"
        return 1
    fi
    NODE_TAG_URI="${label// /%20}"
    NODE_TAG_DISPLAY="$label"
    echo -e "\n${GREEN}本机节点备注前缀：${NODE_TAG_DISPLAY}${NC}"
}

function sync_nodes_to_center() {
    local helper="/opt/suoha0/sync_nodes.py"
    if [[ ! -d /opt/suoha0 || -L /opt/suoha0 || -L /opt/suoha0/nodes.txt || ! -f /opt/suoha0/nodes.txt ]]; then
        echo "nodes.txt 不存在、不是普通文件或安装目录异常，拒绝上传。"
        return 1
    fi
    if [[ -L "$helper" || ( -e "$helper" && ! -f "$helper" ) ]]; then
        echo "同步程序路径不是普通文件，拒绝覆盖。"
        return 1
    fi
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
    python3 "$helper" "/opt/suoha0/nodes.txt"
}

if [[ "$ACTION" == "help" ]]; then
    cat <<'HELP_TEXT'
用法：
  bash suoha0.sh [install] [节点备注]
  bash suoha0.sh sync             # 只重新上传本机 nodes.txt，不重启节点
  bash suoha0.sh update           # sync 的别名，不更新二进制程序
  bash suoha0.sh uninstall        # 卸载本脚本管理的 /opt/suoha0，保留本机中心凭据
  bash suoha0.sh uninstall --purge-local  # 额外清除本机节点备注和中心上传凭据
HELP_TEXT
    exit 0
fi

if [[ "$ACTION" == "sync" ]]; then
    if [[ "$EUID" -ne 0 ]]; then
        echo "同步需要 root 权限。"
        exit 1
    fi
    if [[ ! -d /opt/suoha0 || -L /opt/suoha0 || ! -f /opt/suoha0/.suoha-managed || -L /opt/suoha0/.suoha-managed || "$(cat /opt/suoha0/.suoha-managed 2>/dev/null)" != "suoha-managed-v1" ]]; then
        echo "未找到有效的 Suoha0 安装目录，拒绝同步。"
        exit 1
    fi
    sb_pid= cf_pid= argo_router_pid=
    sb_pid=$(cat /opt/suoha0/singbox.pid 2>/dev/null)
    cf_pid=$(cat /opt/suoha0/cf_main.pid 2>/dev/null)
    argo_router_pid=$(cat /opt/suoha0/argo_router.pid 2>/dev/null)
    if ! pid_is_running "$sb_pid" || ! pidfile_process_matches /opt/suoha0/singbox.pid "$sb_pid" || \
       ! pid_is_running "$cf_pid" || ! pidfile_process_matches /opt/suoha0/cf_main.pid "$cf_pid" || \
       ! pid_is_running "$argo_router_pid" || ! pidfile_process_matches /opt/suoha0/argo_router.pid "$argo_router_pid"; then
        echo "核心节点进程未运行或 PID 身份不匹配，拒绝上传旧节点列表。请检查服务或重新安装。"
        exit 1
    fi
    sync_nodes_to_center
    exit $?
fi

INSTALL_IN_PROGRESS=0
SERVICES_READY=0
INSTALL_COMPLETE=0

function cleanup_failed_install() {
    local original_status=$?
    trap - EXIT INT TERM
    if [[ "$INSTALL_IN_PROGRESS" -eq 1 && "$SERVICES_READY" -eq 0 ]]; then
        echo -e "\n${YELLOW}检测到安装未完成，正在尝试清理本脚本刚启动的进程...${NC}"
        if stop_all_services && verify_no_suoha_processes; then
            if [[ -d /opt/suoha0 && ! -L /opt/suoha0 && -f /opt/suoha0/.suoha-managed && ! -L /opt/suoha0/.suoha-managed && "$(cat /opt/suoha0/.suoha-managed 2>/dev/null)" == "suoha-managed-v1" ]]; then
                rm -rf --one-file-system -- /opt/suoha0 || echo "警告：安装目录清理失败，已保留目录供检查。"
            fi
        else
            echo "警告：无法安全确认所有新进程已退出；保留 /opt/suoha0，未强制删除。"
        fi
    fi
    exit "$original_status"
}

trap cleanup_failed_install EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

function quicktunnel_all_in_one() {
    if [[ -t 1 ]]; then clear || true; fi
    echo -e "${CYAN}==================================================================${NC}"
    echo -e "${GREEN}   Suoha0 多协议节点部署（独立目录，不触碰旧 Suoha 与系统服务）${NC}"
    echo -e "${CYAN}==================================================================${NC}\n"

    show_progress 1 "执行安装前检查..."
    if [[ -L /opt/suoha0 ]]; then
        echo -e "\n${RED}/opt/suoha0 是符号链接，拒绝继续。${NC}"
        return 1
    fi
    if [[ -e /opt/suoha0 ]]; then
        echo -e "\n${RED}/opt/suoha0 已存在。为避免覆盖运行中的节点，本版本不会自动更新或删除它。${NC}"
        echo "如需重新部署，请先执行本脚本 uninstall；若只需重新上传订阅，执行本脚本 sync。"
        return 1
    fi
    if ! verify_no_suoha_processes; then
        echo -e "\n${RED}发现仍引用 /opt/suoha0 的进程，拒绝覆盖或启动。${NC}"
        return 1
    fi
    install_deps || return 1
    configure_node_label || return 1

    install -d -m 700 /opt/suoha0 /opt/suoha0/cert || return 1
    printf 'suoha-managed-v1\n' > /opt/suoha0/.suoha-managed || return 1
    chmod 600 /opt/suoha0/.suoha-managed || return 1
    INSTALL_IN_PROGRESS=1
    cd /opt/suoha0 || return 1

    # 1. 架构识别与核心下载
    local arch_sb=""
    local arch_cf=""
    local arch_snell=""
    local arch_juicity=""
    local arch_brook=""
    local arch_sudoku=""

    case "$(uname -m)" in
        x86_64 | x64 | amd64 )
            arch_sb="linux-amd64"
            arch_cf="linux-amd64"
            arch_snell="linux-amd64"
            arch_juicity="linux-x86_64"
            arch_brook="linux_amd64"
            arch_sudoku="linux-amd64"
            ;;
        i386 | i686 )
            arch_sb="linux-386"
            arch_cf="linux-386"
            arch_snell="linux-i386"
            arch_juicity="linux-x86_32"
            arch_brook="linux_386"
            arch_sudoku="linux-386"
            ;;
        armv8 | arm64 | aarch64 )
            arch_sb="linux-arm64"
            arch_cf="linux-arm64"
            arch_snell="linux-aarch64"
            arch_juicity="linux-arm64"
            arch_brook="linux_arm64"
            arch_sudoku="linux-arm64"
            ;;
        armv7l )
            arch_sb="linux-armv7"
            arch_cf="linux-arm"
            arch_snell="linux-armv7l"
            arch_juicity="linux-armv7"
            arch_brook="linux_arm7"
            arch_sudoku="linux-armv7"
            ;;
        * )
            echo -e "\n${RED}当前架构 $(uname -m) 暂不支持！${NC}"
            exit 1
            ;;
    esac

    show_progress 14 "正在获取官方 Sing-box 稳定版核心及 SHA-256..."
    local sb_version=""
    local sb_metadata sb_asset_info sb_asset_name sb_asset_url sb_asset_digest
    sb_metadata=$(curl -fsSL --retry 3 --connect-timeout 10 -H 'Accept: application/vnd.github+json' \
        -H 'X-GitHub-Api-Version: 2026-03-10' \
        "https://api.github.com/repos/SagerNet/sing-box/releases/latest") || {
        echo -e "\n${RED}无法读取 Sing-box 官方发布信息，停止部署。${NC}"; return 1;
    }
    sb_asset_info=$(printf '%s' "$sb_metadata" | python3 -c '
import json, re, sys
arch=sys.argv[1]
obj=json.load(sys.stdin)
for a in obj.get("assets", []):
    name=a.get("name", "")
    if name.startswith("sing-box-") and name.endswith("-"+arch+".tar.gz"):
        digest=a.get("digest") or ""
        url=a.get("browser_download_url") or ""
        tag=obj.get("tag_name", "")
        if not re.fullmatch(r"sha256:[0-9a-fA-F]{64}", digest) or not url.startswith("https://github.com/"):
            raise SystemExit("Sing-box asset digest or URL missing")
        print(tag+"\t"+name+"\t"+url+"\t"+digest.split(":",1)[1].lower())
        raise SystemExit(0)
raise SystemExit("Matching Sing-box tar.gz asset not found")
' "$arch_sb") || {
        echo -e "\n${RED}未找到带官方 SHA-256 的 Sing-box 对应架构安装包，停止部署。${NC}"; return 1;
    }
    IFS=$'\t' read -r GITHUB_RELEASE_TAG sb_asset_name sb_asset_url sb_asset_digest <<< "$sb_asset_info"
    sb_version="${GITHUB_RELEASE_TAG#v}"
    if [[ ! "$sb_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ || ! "$sb_asset_digest" =~ ^[a-f0-9]{64}$ ]]; then
        echo -e "\n${RED}Sing-box 版本号或 SHA-256 信息异常，停止部署。${NC}"
        return 1
    fi
    show_progress 18 "正在下载官方 Sing-box v${sb_version} 主力核心..."
    curl -fL --retry 3 --connect-timeout 10 "$sb_asset_url" -o sb.tar.gz || {
        echo -e "\n${RED}Sing-box 下载失败，停止部署。${NC}"; return 1;
    }
    if ! printf '%s  %s\n' "$sb_asset_digest" sb.tar.gz | sha256sum -c - >/dev/null 2>&1; then
        rm -f -- sb.tar.gz
        echo -e "\n${RED}Sing-box SHA-256 校验失败，停止部署。${NC}"; return 1;
    fi
    if [[ ! -s sb.tar.gz ]] || ! tar -tzf sb.tar.gz >/dev/null 2>&1 || ! tar_paths_safe sb.tar.gz; then
        echo -e "\n${RED}Sing-box 压缩包无效或包含不安全路径，停止部署。${NC}"
        return 1
    fi
    mkdir -p -m 700 /opt/suoha0/tmp_singbox || return 1
    if ! tar -xzf sb.tar.gz -C /opt/suoha0/tmp_singbox --no-same-owner --no-same-permissions >/dev/null 2>&1; then
        echo -e "\n${RED}Sing-box 解压失败，停止部署。${NC}"
        return 1
    fi
    local sb_binary
    sb_binary=$(find /opt/suoha0/tmp_singbox -type f -name sing-box -print -quit)
    if [[ -z "$sb_binary" ]]; then
        echo -e "\n${RED}Sing-box 安装包中未找到核心二进制，停止部署。${NC}"
        return 1
    fi
    mv "$sb_binary" /opt/suoha0/sing-box || return 1
    rm -rf -- /opt/suoha0/tmp_singbox sb.tar.gz

    show_progress 24 "正在下载 Cloudflare Argo 隧道组件..."
    if ! download_github_release_asset "cloudflare/cloudflared" "cloudflared-${arch_cf}" /opt/suoha0/cloudflared-linux; then
        echo -e "\n${RED}Cloudflared 下载或官方 SHA-256 校验失败，停止部署。${NC}"
        return 1
    fi

    show_progress 30 "正在下载官方 Snell v4.1.1 双栈服务端..."
    if curl -fL --retry 2 --connect-timeout 10 "https://dl.nssurge.com/snell/snell-server-v4.1.1-${arch_snell}.zip" -o snell.zip && [ -s snell.zip ] && unzip -t snell.zip >/dev/null 2>&1 && zip_paths_safe snell.zip; then
        mkdir -p -m 700 /opt/suoha0/tmp_snell
        if unzip -oq snell.zip -d /opt/suoha0/tmp_snell >/dev/null 2>&1; then
            local snell_binary
            snell_binary=$(find /opt/suoha0/tmp_snell -type f -name snell-server -print -quit)
            [[ -n "$snell_binary" ]] && mv "$snell_binary" /opt/suoha0/snell-server
        fi
        rm -rf -- /opt/suoha0/tmp_snell
    else
        echo -e "\n${YELLOW}Snell 下载或 ZIP 完整性校验失败，将跳过 Snell。${NC}"
    fi
    rm -f snell.zip

    show_progress 35 "正在下载 Juicity 服务端..."
    if download_github_release_asset "juicity/juicity" "juicity-${arch_juicity}.zip" juicity.zip && [ -s juicity.zip ] && unzip -t juicity.zip >/dev/null 2>&1 && zip_paths_safe juicity.zip; then
        mkdir -p /opt/suoha0/tmp_juicity
        if unzip -oq juicity.zip -d /opt/suoha0/tmp_juicity >/dev/null 2>&1; then
            local jbin
            jbin=$(find /opt/suoha0/tmp_juicity -type f -name "juicity-server" | head -n 1)
            [ -n "$jbin" ] && mv "$jbin" /opt/suoha0/juicity-server
        fi
        rm -rf -- /opt/suoha0/tmp_juicity
    else
        echo -e "\n${YELLOW}Juicity 下载或压缩包校验失败，将跳过 Juicity。${NC}"
    fi
    rm -f juicity.zip

    show_progress 40 "正在下载 Brook 服务端..."
    if ! download_github_release_asset "txthinking/brook" "brook_${arch_brook}" /opt/suoha0/brook || [[ ! -s /opt/suoha0/brook ]]; then
        rm -f /opt/suoha0/brook
        echo -e "\n${YELLOW}Brook 下载失败，将跳过 Brook。${NC}"
    fi

    # 为避免覆盖 VPS 上已有的系统级 mita.service 和 /etc/mita 配置，本脚本版本跳过 Mieru 安装与管理。
    local mita_bin=""
    local mita_systemd=0

    show_progress 47 "正在下载 Sudoku 服务端（校验官方 SHA-256）..."
    if download_github_release_asset "SUDOKU-ASCII/sudoku" "sudoku-${arch_sudoku}.tar.gz" sudoku.tar.gz && \
        [ -s sudoku.tar.gz ] && tar -tzf sudoku.tar.gz >/dev/null 2>&1 && tar_paths_safe sudoku.tar.gz; then
        mkdir -p -m 700 /opt/suoha0/tmp_sudoku
        if tar -xzf sudoku.tar.gz -C /opt/suoha0/tmp_sudoku --no-same-owner --no-same-permissions >/dev/null 2>&1; then
            local sudoku_bin
            sudoku_bin=$(find /opt/suoha0/tmp_sudoku -type f -name sudoku -print -quit)
            if [[ -n "$sudoku_bin" ]]; then
                mv "$sudoku_bin" /opt/suoha0/sudoku
                chmod 700 /opt/suoha0/sudoku
                /opt/suoha0/sudoku -version >/dev/null 2>&1 || /opt/suoha0/sudoku --version >/dev/null 2>&1 || true
            fi
        fi
        rm -rf -- /opt/suoha0/tmp_sudoku
    else
        echo -e "\\n${YELLOW}Sudoku 官方安装包或 SHA-256 校验不可用，将跳过 Sudoku。${NC}"
    fi
    rm -f -- sudoku.tar.gz

    chmod 700 /opt/suoha0/sing-box /opt/suoha0/cloudflared-linux 2>/dev/null || return 1
    /opt/suoha0/sing-box version >/dev/null 2>&1 || { echo -e "\n${RED}Sing-box 二进制无法运行或架构不匹配。${NC}"; return 1; }
    /opt/suoha0/cloudflared-linux --version >/dev/null 2>&1 || { echo -e "\n${RED}Cloudflared 二进制无法运行或架构不匹配。${NC}"; return 1; }
    [ -f /opt/suoha0/snell-server ] && chmod 700 /opt/suoha0/snell-server
    [ -f /opt/suoha0/juicity-server ] && chmod 700 /opt/suoha0/juicity-server
    [ -f /opt/suoha0/brook ] && chmod 700 /opt/suoha0/brook
    [ -f /opt/suoha0/sudoku ] && chmod 700 /opt/suoha0/sudoku

    if [ ! -s /opt/suoha0/sing-box ] || [ ! -x /opt/suoha0/sing-box ] || [ ! -s /opt/suoha0/cloudflared-linux ] || [ ! -x /opt/suoha0/cloudflared-linux ]; then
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
    openssl ecparam -genkey -name prime256v1 -out /opt/suoha0/cert/bing.key >/dev/null 2>&1 || { echo -e "\n${RED}TLS 私钥生成失败。${NC}"; return 1; }
    openssl req -new -x509 -days 3650 -key /opt/suoha0/cert/bing.key \
        -out /opt/suoha0/cert/bing.crt \
        -subj "/C=US/ST=Washington/L=Redmond/O=Microsoft Corporation/CN=www.bing.com" \
        -addext "subjectAltName=DNS:www.bing.com,DNS:bing.com" >/dev/null 2>&1 || { echo -e "\n${RED}TLS 证书生成失败。${NC}"; return 1; }
    chmod 600 /opt/suoha0/cert/bing.key /opt/suoha0/cert/bing.crt

    local reality_keys
    reality_keys=$(/opt/suoha0/sing-box generate reality-keypair)
    local reality_priv
    reality_priv=$(echo "$reality_keys" | awk '/PrivateKey:/ {print $2}')
    local reality_pub
    reality_pub=$(echo "$reality_keys" | awk '/PublicKey:/ {print $2}')
    local reality_sid
    reality_sid=$(openssl rand -hex 8)
    if [[ -z "$reality_priv" || -z "$reality_pub" || ! "$reality_sid" =~ ^[a-f0-9]{16}$ ]]; then
        echo -e "\n${RED}Reality 密钥生成失败，停止部署。${NC}"
        return 1
    fi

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
    show_progress 58 "正在写入官方 Sing-box 多协议配置 (含 Naive)..."
    cat > /opt/suoha0/singbox.json <<EOF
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
        "certificate_path": "/opt/suoha0/cert/bing.crt",
        "key_path": "/opt/suoha0/cert/bing.key"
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
        "certificate_path": "/opt/suoha0/cert/bing.crt",
        "key_path": "/opt/suoha0/cert/bing.key"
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
        "certificate_path": "/opt/suoha0/cert/bing.crt",
        "key_path": "/opt/suoha0/cert/bing.key"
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
        "certificate_path": "/opt/suoha0/cert/bing.crt",
        "key_path": "/opt/suoha0/cert/bing.key"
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

    if ! /opt/suoha0/sing-box check -c /opt/suoha0/singbox.json; then
        echo -e "\n${RED}Sing-box 配置检查失败，尚未启动节点进程。${NC}"
        return 1
    fi

    show_progress 64 "正在启动 Sing-box、Snell、Juicity、Brook、Sudoku 守护进程..."
    nohup /opt/suoha0/sing-box run -c /opt/suoha0/singbox.json >/opt/suoha0/singbox.log 2>&1 &
    local sb_pid=$!
    echo $sb_pid > /opt/suoha0/singbox.pid
    sleep 1
    if ! pid_is_running "$sb_pid" || ! pidfile_process_matches "/opt/suoha0/singbox.pid" "$sb_pid"; then
        echo -e "\n${RED}独立 Sing-box 核心启动失败：$(tail -n 8 /opt/suoha0/singbox.log 2>/dev/null | tr '\n' ' ')${NC}"
        rm -f /opt/suoha0/singbox.pid
        return 1
    fi
    local sb_listener_fail=0
    for p in "$port_argo_vl" "$port_argo_tr" "$port_reality" "$port_rel_grpc" "$port_anytls" "$port_naive"; do
        wait_for_listener tcp "$p" 25 "$sb_pid" || sb_listener_fail=1
    done
    for p in "$port_hy2" "$port_tuic"; do
        wait_for_listener udp "$p" 25 "$sb_pid" || sb_listener_fail=1
    done
    wait_for_listener tcp "$port_ss_v6" 25 "$sb_pid" || sb_listener_fail=1
    wait_for_listener udp "$port_ss_v6" 25 "$sb_pid" || sb_listener_fail=1
    if [[ "$sb_listener_fail" -ne 0 ]]; then
        echo -e "\n${RED}Sing-box 进程存在，但至少一个预期 TCP/UDP 端口没有监听；停止本次部署。${NC}"
        stop_all_services
        return 1
    fi

    # 轻量本地 WebSocket 路径分流守护进程 (支持带 ?ed=2048 的 0-RTT WebSocket 请求路径匹配)
    cat > /opt/suoha0/argo_router.py <<EOF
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
    nohup python3 /opt/suoha0/argo_router.py >/dev/null 2>&1 &
    echo $! > /opt/suoha0/argo_router.pid
    sleep 1
    local argo_router_pid
    argo_router_pid=$(cat /opt/suoha0/argo_router.pid 2>/dev/null)
    if ! pid_is_running "$argo_router_pid" || ! pidfile_process_matches "/opt/suoha0/argo_router.pid" "$argo_router_pid" || ! wait_for_listener tcp "$port_argo_entry" 25 "$argo_router_pid"; then
        echo -e "\n${RED}Argo 本地路由进程未能成功监听入口端口。${NC}"
        stop_all_services
        return 1
    fi

    # 启动 Snell 双栈监听
    local snell_psk
    snell_psk=$(openssl rand -base64 24 | tr -dc 'a-zA-Z0-9' | head -c 24)
    if [[ ${#snell_psk} -lt 16 ]]; then
        echo -e "\n${RED}Snell 密钥生成失败，跳过 Snell。${NC}"
        snell_psk=""
    fi
    local snell_installed=0
    local snell_ipv4_ok=0
    local snell_ipv6_ok=0
    local snell_status="未安装"

    if [ -x /opt/suoha0/snell-server ] && [[ -n "$snell_psk" ]]; then
        cat > /opt/suoha0/snell.conf <<EOF
[snell-server]
listen = ::0:${port_snell}
psk = ${snell_psk}
ipv6 = true
obfs = off
EOF
        nohup /opt/suoha0/snell-server -c /opt/suoha0/snell.conf >/opt/suoha0/snell.log 2>&1 &
        local snell_pid=$!
        echo $snell_pid > /opt/suoha0/snell.pid
        sleep 0.4
        if ! pid_is_running "$snell_pid" || ! wait_for_listener tcp "$port_snell" 10 "$snell_pid"; then
            if ! safe_kill_pidfile "/opt/suoha0/snell.pid"; then
                echo -e "\n${RED}Snell 初始监听失败且无法安全停止；中止部署。${NC}"
                stop_all_services
                return 1
            fi
            sed -i "s|::0|0.0.0.0|g" /opt/suoha0/snell.conf
            nohup /opt/suoha0/snell-server -c /opt/suoha0/snell.conf >/opt/suoha0/snell.log 2>&1 &
            snell_pid=$!
            echo $snell_pid > /opt/suoha0/snell.pid
            sleep 0.4
        fi
        if pid_is_running "$snell_pid" && pidfile_process_matches "/opt/suoha0/snell.pid" "$snell_pid" && wait_for_listener tcp "$port_snell" 10 "$snell_pid"; then
            snell_installed=1
            if port_is_listening_family tcp "$port_snell" 4 "$snell_pid"; then snell_ipv4_ok=1; fi
            if port_is_listening_family tcp "$port_snell" 6 "$snell_pid"; then
                snell_ipv6_ok=1
                if [[ "$(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null)" == "0" ]]; then snell_ipv4_ok=1; fi
            fi
            local listen_info
            listen_info=$(ss -tlpn 2>/dev/null | grep "pid=${snell_pid}" | awk '{print $4}' | tr '\n' ' ')
            snell_status="运行正常 (PID:${snell_pid} | 监听:${listen_info:-${port_snell}} | IPv4:${snell_ipv4_ok} IPv6:${snell_ipv6_ok})"
        else
            if ! safe_kill_pidfile "/opt/suoha0/snell.pid"; then
                echo -e "\n${RED}Snell 启动失败且无法安全确认进程已退出；停止部署以避免遗留进程。${NC}"
                stop_all_services
                return 1
            fi
            snell_status="启动失败或端口未监听"
        fi
    fi

    # 启动 Juicity 服务端
    local juicity_ok=0
    local juicity_status="未安装"
    if [ -x /opt/suoha0/juicity-server ]; then
        cat > /opt/suoha0/juicity.json <<EOF
{
  "listen": ":${port_juicity}",
  "users": {
    "${uuid}": "${password_all}"
  },
  "certificate": "/opt/suoha0/cert/bing.crt",
  "private_key": "/opt/suoha0/cert/bing.key",
  "congestion_control": "bbr",
  "log_level": "error"
}
EOF
        nohup /opt/suoha0/juicity-server run -c /opt/suoha0/juicity.json >/opt/suoha0/juicity.log 2>&1 &
        local juicity_pid=$!
        echo $juicity_pid > /opt/suoha0/juicity.pid
        sleep 0.4
        if pid_is_running "$juicity_pid" && pidfile_process_matches "/opt/suoha0/juicity.pid" "$juicity_pid" && wait_for_listener udp "$port_juicity" 10 "$juicity_pid"; then
            juicity_ok=1
            juicity_status="运行正常 (PID:${juicity_pid} | 端口:${port_juicity})"
        else
            if ! safe_kill_pidfile "/opt/suoha0/juicity.pid"; then
                echo -e "\n${RED}Juicity 启动失败且无法安全确认进程已退出；停止部署以避免遗留进程。${NC}"
                stop_all_services
                return 1
            fi
            juicity_status="启动失败或 UDP 端口未监听: $(cat /opt/suoha0/juicity.log 2>/dev/null | tr '\n' ' ')"
        fi
    fi

    # 启动 Brook 服务端
    local brook_ok=0
    local brook_status="未安装"
    if [ -x /opt/suoha0/brook ]; then
        nohup /opt/suoha0/brook server -l ":${port_brook}" -p "${password_all}" >/opt/suoha0/brook.log 2>&1 &
        local brook_pid=$!
        echo $brook_pid > /opt/suoha0/brook.pid
        sleep 0.4
        if pid_is_running "$brook_pid" && pidfile_process_matches "/opt/suoha0/brook.pid" "$brook_pid" && wait_for_listener any "$port_brook" 10 "$brook_pid"; then
            brook_ok=1
            brook_status="运行正常 (PID:${brook_pid} | 端口:${port_brook})"
        else
            if ! safe_kill_pidfile "/opt/suoha0/brook.pid"; then
                echo -e "\n${RED}Brook 启动失败且无法安全确认进程已退出；停止部署以避免遗留进程。${NC}"
                stop_all_services
                return 1
            fi
            brook_status="启动失败或端口未监听: $(cat /opt/suoha0/brook.log 2>/dev/null | tr '\n' ' ')"
        fi
    fi

    # Mieru (mita) 由用户现有系统服务独立管理；本脚本不安装、不启动、不改写其配置。
    local mieru_ok=0
    local mieru_status="已跳过（保留系统现有 mita.service）"

    # 启动 Sudoku 服务端（v0.5.2+ 使用 ED25519 密钥对，客户端私钥不再使用通用密码代替）
    local sudoku_ok=0
    local sudoku_status="未安装"
    local sudoku_client_key=""
    local sudoku_server_key=""
    if [ -x /opt/suoha0/sudoku ]; then
        local sudoku_keygen_output
        sudoku_keygen_output=$(/opt/suoha0/sudoku -keygen 2>&1) || sudoku_keygen_output=""
        sudoku_client_key=$(printf '%s\n' "$sudoku_keygen_output" | awk -F': *' '/Available Private Key:/ {print $2; exit}' | tr 'A-F' 'a-f')
        sudoku_server_key=$(printf '%s\n' "$sudoku_keygen_output" | awk -F': *' '/Master Public Key:/ {print $2; exit}' | tr 'A-F' 'a-f')
        if [[ "$sudoku_client_key" =~ ^([a-f0-9]{64}|[a-f0-9]{128})$ && "$sudoku_server_key" =~ ^[a-f0-9]{64}$ ]]; then
            cat > /opt/suoha0/sudoku.json <<EOF
{
  "mode": "server",
  "transport": "tcp",
  "local_port": ${port_sudoku},
  "fallback_address": "127.0.0.1:80",
  "key": "${sudoku_server_key}",
  "aead": "chacha20-poly1305",
  "suspicious_action": "silent",
  "padding_min": 5,
  "padding_max": 15,
  "custom_table": "",
  "custom_tables": [],
  "ascii": "prefer_entropy",
  "enable_pure_downlink": true,
  "multiplex": "off",
  "httpmask": {
    "disable": true,
    "mode": "auto",
    "tls": false,
    "host": "",
    "path_root": ""
  },
  "reverse": {"listen": ""}
}
EOF
            chmod 600 /opt/suoha0/sudoku.json
            nohup /opt/suoha0/sudoku -c /opt/suoha0/sudoku.json >/opt/suoha0/sudoku.log 2>&1 &
            local sudoku_pid=$!
            echo $sudoku_pid > /opt/suoha0/sudoku.pid
            sleep 0.5
            if pid_is_running "$sudoku_pid" && pidfile_process_matches "/opt/suoha0/sudoku.pid" "$sudoku_pid" && wait_for_listener tcp "$port_sudoku" 10 "$sudoku_pid"; then
                sudoku_ok=1
                sudoku_status="运行正常 (PID:${sudoku_pid} | TCP:${port_sudoku} | ED25519 密钥对)"
            else
                if ! safe_kill_pidfile "/opt/suoha0/sudoku.pid"; then
                    echo -e "\n${RED}Sudoku 启动失败且无法安全确认进程已退出；停止部署以避免遗留进程。${NC}"
                    stop_all_services
                    return 1
                fi
                sudoku_status="启动失败或 TCP 端口未监听: $(cat /opt/suoha0/sudoku.log 2>/dev/null | tr '\n' ' ')"
                sudoku_client_key=""
            fi
        else
            sudoku_status="密钥对生成失败，已跳过 Sudoku"
            sudoku_client_key=""
        fi
    fi

    local sb_status="运行正常 (PID:${sb_pid})"
    if ! pid_is_running "$sb_pid" || ! pidfile_process_matches "/opt/suoha0/singbox.pid" "$sb_pid"; then
        echo -e "\n${RED}Sing-box 在节点生成前退出，停止部署。${NC}"
        stop_all_services
        return 1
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
    /opt/suoha0/cloudflared-linux tunnel --url "http://127.0.0.1:${port_argo_entry}" --no-autoupdate --edge-ip-version "$ips" --protocol http2 > /opt/suoha0/argo_main.log 2>&1 &
    echo $! > /opt/suoha0/cf_main.pid

    local wait_sec=0
    local argo_domain=""
    local argo_switched=0
    while [ "$wait_sec" -lt 120 ]; do
        argo_domain=$(grep -oE "https://[a-zA-Z0-9.-]+\.trycloudflare\.com" /opt/suoha0/argo_main.log 2>/dev/null | head -n 1 | awk -F// '{print $2}')
        if [ -n "$argo_domain" ]; then
            rm -f /opt/suoha0/argo_main.log
            show_progress 92 "Argo 单域名双路径隧道分配成功: ${argo_domain}"
            break
        fi
        if [ "$wait_sec" -ge 25 ] && [ "$argo_switched" -eq 0 ]; then
            if ! safe_kill_pidfile "/opt/suoha0/cf_main.pid"; then
                echo -e "\n${RED}无法安全停止 HTTP/2 Cloudflared 进程，拒绝启动第二个隧道进程。${NC}"
                stop_all_services
                return 1
            fi
            rm -f /opt/suoha0/argo_main.log
            show_progress 75 "HTTP/2 获取超时，切换 QUIC 重试一次..."
            /opt/suoha0/cloudflared-linux tunnel --url "http://127.0.0.1:${port_argo_entry}" --no-autoupdate --edge-ip-version "$ips" --protocol quic > /opt/suoha0/argo_main.log 2>&1 &
            echo $! > /opt/suoha0/cf_main.pid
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
    local cf_pid
    cf_pid=$(cat /opt/suoha0/cf_main.pid 2>/dev/null)
    if ! pid_is_running "$cf_pid" || ! pidfile_process_matches "/opt/suoha0/cf_main.pid" "$cf_pid"; then
        echo -e "\n${RED}Argo 已输出域名，但 Cloudflared 进程未保持运行，停止部署。${NC}"
        stop_all_services
        return 1
    fi

    # Argo router and all mandatory Sing-box listeners must still belong to this deployment.
    if ! pid_is_running "$cf_pid" || ! pidfile_process_matches "/opt/suoha0/cf_main.pid" "$cf_pid"; then
        echo -e "\n${RED}生成节点前 Cloudflared 隧道进程已退出，停止部署。${NC}"
        stop_all_services
        return 1
    fi
    if ! pid_is_running "$argo_router_pid" || ! pidfile_process_matches "/opt/suoha0/argo_router.pid" "$argo_router_pid" || ! port_is_listening tcp "$port_argo_entry" "$argo_router_pid"; then
        echo -e "\n${RED}生成节点前 Argo 本地路由已退出或监听归属异常，停止部署。${NC}"
        stop_all_services
        return 1
    fi
    if ! pid_is_running "$sb_pid" || ! pidfile_process_matches "/opt/suoha0/singbox.pid" "$sb_pid"; then
        echo -e "\n${RED}生成节点前 Sing-box 已退出，停止部署。${NC}"
        stop_all_services
        return 1
    fi
    for p in "$port_argo_vl" "$port_argo_tr" "$port_reality" "$port_rel_grpc" "$port_anytls" "$port_naive"; do
        if ! port_is_listening tcp "$p" "$sb_pid"; then
            echo -e "\n${RED}Sing-box TCP 端口 ${p} 不再由本进程监听，停止部署。${NC}"
            stop_all_services
            return 1
        fi
    done
    for p in "$port_hy2" "$port_tuic" "$port_ss_v6"; do
        if ! port_is_listening udp "$p" "$sb_pid"; then
            echo -e "\n${RED}Sing-box UDP 端口 ${p} 不再由本进程监听，停止部署。${NC}"
            stop_all_services
            return 1
        fi
    done
    if ! port_is_listening tcp "$port_ss_v6" "$sb_pid"; then
        echo -e "\n${RED}Sing-box Shadowsocks TCP 端口 ${port_ss_v6} 不再由本进程监听，停止部署。${NC}"
        stop_all_services
        return 1
    fi

    local sb_ipv4_tcp_ok=0 sb_ipv6_tcp_ok=0 sb_ipv4_udp_ok=0 sb_ipv6_udp_ok=0
    local bindv6only="1"
    bindv6only=$(cat /proc/sys/net/ipv6/bindv6only 2>/dev/null || echo "1")
    port_is_listening_family tcp "$port_reality" 4 "$sb_pid" && sb_ipv4_tcp_ok=1
    port_is_listening_family tcp "$port_reality" 6 "$sb_pid" && sb_ipv6_tcp_ok=1
    port_is_listening_family udp "$port_hy2" 4 "$sb_pid" && sb_ipv4_udp_ok=1
    port_is_listening_family udp "$port_hy2" 6 "$sb_pid" && sb_ipv6_udp_ok=1
    if [[ "$bindv6only" == "0" ]]; then
        [[ "$sb_ipv6_tcp_ok" -eq 1 ]] && sb_ipv4_tcp_ok=1
        [[ "$sb_ipv6_udp_ok" -eq 1 ]] && sb_ipv4_udp_ok=1
    fi

    local direct_host=""
    local direct_yaml_host=""
    local direct_family=0
    local direct_udp_ok=0
    if [[ -n "$server_ip" && "$sb_ipv4_tcp_ok" -eq 1 ]]; then
        direct_host="$server_ip"
        direct_yaml_host="$server_ip"
        direct_family=4
        direct_udp_ok=$sb_ipv4_udp_ok
    elif [[ -n "$server_ipv6" && "$sb_ipv6_tcp_ok" -eq 1 ]]; then
        direct_host="[${server_ipv6}]"
        direct_yaml_host="$server_ipv6"
        direct_family=6
        direct_udp_ok=$sb_ipv6_udp_ok
    fi

    if [[ "$snell_installed" -eq 1 ]] && { ! pid_is_running "$snell_pid" || ! port_is_listening tcp "$port_snell" "$snell_pid"; }; then
        if ! safe_kill_pidfile "/opt/suoha0/snell.pid"; then stop_all_services; return 1; fi
        snell_installed=0; snell_ipv4_ok=0; snell_ipv6_ok=0; snell_status="启动后退出，已跳过"
    fi
    if [[ "$juicity_ok" -eq 1 ]] && { ! pid_is_running "$juicity_pid" || ! port_is_listening udp "$port_juicity" "$juicity_pid" || [[ "$direct_family" -eq 4 ]] && ! port_is_listening_family udp "$port_juicity" 4 "$juicity_pid" || [[ "$direct_family" -eq 6 ]] && ! port_is_listening_family udp "$port_juicity" 6 "$juicity_pid"; }; then
        if ! safe_kill_pidfile "/opt/suoha0/juicity.pid"; then stop_all_services; return 1; fi
        juicity_ok=0; juicity_status="启动后退出，已跳过"
    fi
    if [[ "$brook_ok" -eq 1 ]] && { ! pid_is_running "$brook_pid" || ! port_is_listening any "$port_brook" "$brook_pid" || [[ "$direct_family" -eq 4 ]] && ! port_is_listening_family any "$port_brook" 4 "$brook_pid" || [[ "$direct_family" -eq 6 ]] && ! port_is_listening_family any "$port_brook" 6 "$brook_pid"; }; then
        if ! safe_kill_pidfile "/opt/suoha0/brook.pid"; then stop_all_services; return 1; fi
        brook_ok=0; brook_status="启动后退出，已跳过"
    fi
    if [[ "$sudoku_ok" -eq 1 ]] && { ! pid_is_running "$sudoku_pid" || ! port_is_listening tcp "$port_sudoku" "$sudoku_pid" || [[ "$direct_family" -eq 4 ]] && ! port_is_listening_family tcp "$port_sudoku" 4 "$sudoku_pid" || [[ "$direct_family" -eq 6 ]] && ! port_is_listening_family tcp "$port_sudoku" 6 "$sudoku_pid"; }; then
        if ! safe_kill_pidfile "/opt/suoha0/sudoku.pid"; then stop_all_services; return 1; fi
        sudoku_ok=0; sudoku_status="启动后退出，已跳过"
    fi

    # 7. 生成全协议节点链接与 Clash / Mihomo 配置文件
    show_progress 95 "正在生成全协议 URI 链接与 Clash/Mihomo 聚合配置..."
    > /opt/suoha0/nodes.txt
    > /opt/suoha0/surge.conf

    cat > /opt/suoha0/clash.yaml <<EOF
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
        echo "vless://${uuid}@${d}:443?encryption=none&security=tls&sni=${argo_domain}&type=ws&host=${argo_domain}&path=%2F${urlpath_vless}%3Fed%3D2048#${pname}" >> /opt/suoha0/nodes.txt
        proxy_names+=("$pname")
        cat >> /opt/suoha0/clash.yaml <<EOF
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
        echo "trojan://${uuid}@${d}:443?security=tls&sni=${argo_domain}&type=ws&host=${argo_domain}&path=%2F${urlpath_trojan}%3Fed%3D2048#${pname}" >> /opt/suoha0/nodes.txt
        proxy_names+=("$pname")
        cat >> /opt/suoha0/clash.yaml <<EOF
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

    # 直连地址已在生成节点前完成公网地址与 socket family 核验。

    local extra_nodes_display=""

    if [ -n "$direct_host" ]; then
        # (C1) VLESS Reality Vision 直连节点
        local pname_rel="${node_tag}-VLESS-Reality-Vision"
        echo "vless://${uuid}@${direct_host}:${port_reality}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=www.bing.com&fp=chrome&pbk=${reality_pub}&sid=${reality_sid}&type=tcp&headerType=none&tfo=1#${pname_rel}" >> /opt/suoha0/nodes.txt
        proxy_names+=("$pname_rel")
        cat >> /opt/suoha0/clash.yaml <<EOF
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
        echo "vless://${uuid}@${direct_host}:${port_rel_grpc}?encryption=none&security=reality&sni=www.bing.com&fp=chrome&pbk=${reality_pub}&sid=${reality_sid}&type=grpc&serviceName=${grpc_service}&mode=gun&tfo=1#${pname_rel_grpc}" >> /opt/suoha0/nodes.txt
        proxy_names+=("$pname_rel_grpc")
        cat >> /opt/suoha0/clash.yaml <<EOF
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
        echo "anytls://${password_all}@${direct_host}:${port_anytls}?sni=www.bing.com&insecure=1&tfo=1#${pname_any}" >> /opt/suoha0/nodes.txt
        proxy_names+=("$pname_any")
        cat >> /opt/suoha0/clash.yaml <<EOF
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

        if [[ "$direct_udp_ok" -eq 1 ]]; then
        # (E) Hysteria2 直连节点
        local pname_hy2="${node_tag}-Hysteria2-Bing"
        echo "hysteria2://${password_all}@${direct_host}:${port_hy2}?sni=www.bing.com&insecure=1#${pname_hy2}" >> /opt/suoha0/nodes.txt
        proxy_names+=("$pname_hy2")
        cat >> /opt/suoha0/clash.yaml <<EOF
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

        fi

        if [[ "$direct_udp_ok" -eq 1 ]]; then
        # (F) TUIC v5 直连节点
        local pname_tuic="${node_tag}-TUICv5-Bing"
        echo "tuic://${uuid}:${password_all}@${direct_host}:${port_tuic}?congestion_control=bbr&alpn=h3&sni=www.bing.com&udp_relay_mode=native&reduce_rtt=1&allow_insecure=1#${pname_tuic}" >> /opt/suoha0/nodes.txt
        proxy_names+=("$pname_tuic")
        cat >> /opt/suoha0/clash.yaml <<EOF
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

        fi

        # (I) NaiveProxy 直连节点 (由 Sing-box 原生提供)
        local pname_naive="${node_tag}-Naive-Bing"
        local uri_naive="naive+https://${naive_user}:${password_all}@${direct_host}:${port_naive}?padding=1&sni=www.bing.com&insecure=1#${pname_naive}"
        echo "$uri_naive" >> /opt/suoha0/nodes.txt
        extra_nodes_display+="[NaiveProxy] ${uri_naive}\n"

        # (J) Juicity 直连节点
        if [ $juicity_ok -eq 1 ]; then
            local pname_juicity="${node_tag}-Juicity-Bing"
            local uri_juicity="juicity://${uuid}:${password_all}@${direct_host}:${port_juicity}?congestion_control=bbr&sni=www.bing.com&allow_insecure=1#${pname_juicity}"
            echo "$uri_juicity" >> /opt/suoha0/nodes.txt
            extra_nodes_display+="[Juicity]    ${uri_juicity}\n"
        fi

        # (K) Brook 直连节点
        if [ $brook_ok -eq 1 ]; then
            local pname_brook="${node_tag}-Brook"
            local uri_brook="brook://server?server=${direct_host}:${port_brook}&password=${password_all}&name=${pname_brook}"
            echo "$uri_brook" >> /opt/suoha0/nodes.txt
            extra_nodes_display+="[Brook]      ${uri_brook}\n"
        fi

        # (L) Mieru 直连节点 (同步写入 Clash/Mihomo YAML，使用最稳的 HANDSHAKE_STANDARD 模式)
        if [ $mieru_ok -eq 1 ]; then
            local pname_mieru="${node_tag}-Mieru"
            proxy_names+=("$pname_mieru")
            cat >> /opt/suoha0/clash.yaml <<EOF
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
            cat >> /opt/suoha0/clash.yaml <<EOF
  - name: "${pname_sudoku}"
    type: sudoku
    server: ${direct_yaml_host}
    port: ${port_sudoku}
    key: "${sudoku_client_key}"
    aead-method: chacha20-poly1305
    padding-min: 5
    padding-max: 15
    table-type: prefer_entropy
    httpmask:
      disable: true
    enable-pure-downlink: true
EOF
            extra_nodes_display+="[Sudoku]     server=${direct_yaml_host} | port=${port_sudoku} | key=${sudoku_client_key} | aead=chacha20-poly1305\n"
        fi
    fi

    # (G) 原生 Shadowsocks IPv6 直连节点
    local ss_v6_uri=""
    if [[ -n "$server_ipv6" && "$sb_ipv6_tcp_ok" -eq 1 && "$sb_ipv6_udp_ok" -eq 1 ]]; then
        local ss_user_info="${ss_method}:${ss_password}"
        local ss_base64=""
        if [ "$OS_NAME" == "Alpine" ]; then
            ss_base64=$(echo -n "$ss_user_info" | base64 | tr -d '\n')
        else
            ss_base64=$(echo -n "$ss_user_info" | base64 -w 0)
        fi
        local pname_ss6="${node_tag}-SS-IPv6"
        ss_v6_uri="ss://${ss_base64}@[${server_ipv6}]:${port_ss_v6}?tfo=1#${pname_ss6}"
        echo "$ss_v6_uri" >> /opt/suoha0/nodes.txt
        proxy_names+=("$pname_ss6")
        cat >> /opt/suoha0/clash.yaml <<EOF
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
        if [ -n "$server_ip" ] && [ "$snell_ipv4_ok" -eq 1 ]; then
            local pname_snell_v4="${node_tag}-Snell-IPv4"
            proxy_names+=("$pname_snell_v4")
            cat >> /opt/suoha0/clash.yaml <<EOF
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
            echo "$surge_v4" >> /opt/suoha0/surge.conf
            snell_display_lines+="${surge_v4}\n"
        fi

        if [ -n "$server_ipv6" ] && [ "$snell_ipv6_ok" -eq 1 ]; then
            local pname_snell_v6="${node_tag}-Snell-IPv6"
            proxy_names+=("$pname_snell_v6")
            cat >> /opt/suoha0/clash.yaml <<EOF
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
            echo "$surge_v6" >> /opt/suoha0/surge.conf
            snell_display_lines+="${surge_v6}\n"
        fi
    fi

    cat >> /opt/suoha0/clash.yaml <<EOF
proxy-groups:
  - name: PROXY
    type: select
    proxies:
EOF

    for pname in "${proxy_names[@]}"; do
        echo "      - \"${pname}\"" >> /opt/suoha0/clash.yaml
    done

    cat >> /opt/suoha0/clash.yaml <<EOF
rules:
  - MATCH,PROXY
EOF

    chmod 600 /opt/suoha0/nodes.txt /opt/suoha0/clash.yaml /opt/suoha0/surge.conf || return 1
    if [[ ! -s /opt/suoha0/nodes.txt ]] || ! awk 'NF { count++; if ($0 !~ /^[A-Za-z][A-Za-z0-9+.-]*:\/\//) bad=1 } END { if (count == 0 || bad) exit 1; exit 0 }' /opt/suoha0/nodes.txt; then
        echo -e "\n${RED}生成的 nodes.txt 为空或存在非 URI 行，拒绝上传。${NC}"
        return 1
    fi
    SERVICES_READY=1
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

    cat > /opt/suoha0/v2ray.txt <<EOF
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
$(cat /opt/suoha0/nodes.txt)

[新增协议参数明细 (Naive / Juicity / Brook / Mieru / Sudoku)]
$(echo -e "${extra_nodes_display:-未检测到可用公网 IP，跳过直连协议生成}")
[Snell 双栈专属配置 (Surge / Clash Verge / Mihomo)]
$(echo -e "${snell_display_lines:-未检测到可用公网 IP，跳过 Snell 生成}")
======================== 端口与证书说明 ========================
- Argo 本地入口端口：${port_argo_entry}（仅监听 127.0.0.1，无需公网放行）
- 直连协议端口分配区间：${port_reality}-${port_sudoku}（请按实际监听协议配置云安全组/主机防火墙）
- 本脚本不会修改 UFW、firewalld、iptables 或 ip6tables。
- WS EarlyData=2048、TUIC 0-RTT 已配置；TCP Fast Open 取决于当前内核设置，本脚本不修改 sysctl。TUIC 0-RTT 存在重放风险。
- Argo 节点 443 端口可按需替换为 CF 其它 TLS 端口: 2053, 2083, 2087, 2096, 8443
- AnyTLS / Hysteria2 / TUIC / Naive / Juicity 使用本机自签名证书 (客户端需开启跳过证书验证)
- VLESS Reality 共用参数 -> 伪装域名: www.bing.com | PublicKey: ${reality_pub} | ShortID: ${reality_sid}
  ├─ Reality Vision 端口: ${port_reality}
  └─ Reality gRPC   端口: ${port_rel_grpc} (ServiceName: ${grpc_service})

======================== 中心订阅同步 ========================
节点上传状态：${upload_status}
中心订阅域名：https://sub.newyork.nyc.mn/
完整订阅地址包含私密下载令牌，不在此文件或日志中显示。
本机 Clash / Mihomo 配置：/opt/suoha0/clash.yaml
本机 Surge 配置：/opt/suoha0/surge.conf

快捷卸载命令: bash -c "$(wget -qO- https://raw.githubusercontent.com/sampan79/newsuoha.sh/refs/heads/main/suoha.sh)" suoha0 uninstall
=====================================================================
EOF

    show_progress 100 "全部协议部署完成！"
    sleep 0.6
    if [[ -t 1 ]]; then clear || true; fi
    cat /opt/suoha0/v2ray.txt
    echo -e "\n所有配置已保存至 /opt/suoha0/v2ray.txt，随时执行 cat /opt/suoha0/v2ray.txt 查看。"
    INSTALL_COMPLETE=1
    INSTALL_IN_PROGRESS=0
}

quicktunnel_all_in_one
