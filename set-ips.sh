#!/bin/bash
# ==============================================================================
# Интерактивный менеджер IP и DNS для Netplan (Версия 10.0)
#
# Изменения по итогам повторного аудита (v10.0):
#   1.  LF-переносы (CRLF ломал запуск). В репозиторий: .gitattributes -> "*.sh text eol=lf".
#   2.  Python-хелпер: нормализация null/не-dict узлов YAML, поддержка addresses-mapping
#       (lifetime), канонизация IPv6 (дедупликация), гарантированный version: 2,
#       не-dict корень YAML -> код 2 (а не падение с кодом 1).
#   3.  Детект renderer: якорь ^[[:space:]]*renderer: + поиск в /run и /lib/netplan.
#   4.  Trap во время netplan try: ошибки откатного apply НЕ подавляются.
#   5.  APPLIED_PENDING: при HUP/TERM во время netplan apply выполняется откатный apply.
#   6.  trap restore_dirty EXIT: аварийный выход не оставит изменённый файл.
#   7.  Валидация через ipaddress: запрет адреса сети/broadcast, 0.x, multicast,
#       link-local для статики; DNS — multicast/broadcast/0.x/link-local.
#   8.  Фильтр интерфейсов: bridge/sit/gre/erspan/ip6tnl/ip6gre/teql и др.
#   9.  get_ssh_ips: срез %zone; каноническое сравнение через ipaddress.
#   10. run_cmd: 137 = таймаут; спиннер стирает хвост (\033[K); проверка mktemp.
#   11. ensure_netplan_file возвращает ошибку; проверка flock; apt-get guard.
#   12. clear_dns: код 1 + сообщение, если нечего очищать; pre-check в меню DNS.
#   13. Удаление секции целиком: предупреждение о DNS + удаление runtime IP.
# ==============================================================================

set -uo pipefail

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; MAGENTA='\033[0;35m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $*"; }
info_stderr() { echo -e "${GREEN}[INFO]${NC} $*" >&2; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
ok()    { echo -e "${GREEN}[ OK ]${NC} $*"; }
header(){ echo -e "\n${CYAN}═══════════════════════════════════════════════════${NC}"; echo -e "${CYAN}  $*${NC}"; echo -e "${CYAN}═══════════════════════════════════════════════════${NC}\n"; }

NETPLAN_FILE="/etc/netplan/99-static-ips.yaml"
RUN_CMD_PID=""
RUN_CMD_TMP=""
DIRTY_FILE=""
DIRTY_BACKUP=""
APPLIED_PENDING_FILE=""
APPLIED_PENDING_BACKUP=""
TRY_FILE=""
TRY_BACKUP=""

mark_dirty()  { DIRTY_FILE="$1"; DIRTY_BACKUP="$2"; }
clear_dirty() { DIRTY_FILE=""; DIRTY_BACKUP=""; }
mark_applied_pending()  { APPLIED_PENDING_FILE="$1"; APPLIED_PENDING_BACKUP="$2"; }
clear_applied_pending() { APPLIED_PENDING_FILE=""; APPLIED_PENDING_BACKUP=""; }

restore_dirty() {
    if [[ -n "$DIRTY_FILE" && -n "$DIRTY_BACKUP" && -f "$DIRTY_BACKUP" ]]; then
        if install -m 600 "$DIRTY_BACKUP" "$DIRTY_FILE" 2>/dev/null; then
            warn "Изменённый файл восстановлен из бэкапа: $DIRTY_BACKUP"
            clear_dirty
        else
            error "НЕ удалось восстановить $DIRTY_FILE! Бэкап: $DIRTY_BACKUP"
        fi
    fi
}

on_signal() {
    local sig="$1" code="$2"
    echo
    warn "Прервано ($sig)."
    if [[ -n "$RUN_CMD_PID" ]]; then
        kill "$RUN_CMD_PID" 2>/dev/null || true
    fi
    [[ -n "$RUN_CMD_TMP" ]] && rm -f "$RUN_CMD_TMP" 2>/dev/null
    restore_dirty
    if [[ -n "$APPLIED_PENDING_FILE" && -f "$APPLIED_PENDING_BACKUP" ]]; then
        warn "Новый конфиг уже применялся — выполняю откатный netplan apply..."
        install -m 600 "$APPLIED_PENDING_BACKUP" "$APPLIED_PENDING_FILE" 2>/dev/null || true
        netplan apply || error "Откатный netplan apply вернул ошибку — проверьте сеть вручную!"
    fi
    exit "$code"
}

try_rollback_trap() {
    echo
    error "Прервано во время netplan try. Откатываю файл и применяю исходный конфиг..."
    if install -m 600 "$TRY_BACKUP" "$TRY_FILE"; then
        clear_dirty
        if netplan apply; then
            info "Исходный конфиг восстановлен и применён."
        else
            error "Откатный netplan apply вернул ошибку — проверьте сеть вручную!"
        fi
    else
        error "Не удалось восстановить $TRY_FILE из $TRY_BACKUP!"
    fi
    exit 130
}

set_global_traps() {
    trap 'on_signal SIGINT 130' INT
    trap 'on_signal SIGTERM 143' TERM
    trap 'on_signal SIGHUP 129' HUP
}
set_global_traps
trap 'restore_dirty' EXIT

if [[ $EUID -ne 0 ]]; then
    error "Скрипт нужно запускать от root (через sudo)."
    exit 1
fi

if ! command -v netplan &>/dev/null; then
    error "Утилита netplan не найдена. Установите: apt install netplan.io"
    exit 1
fi

if command -v flock &>/dev/null; then
    LOCK_FILE="/run/lock/set-ips.lock"
    [[ -d /run/lock ]] || LOCK_FILE="/tmp/set-ips.lock"
    exec 9>"$LOCK_FILE" || { error "Не могу открыть lock-файл $LOCK_FILE"; exit 1; }
    if ! flock -n 9; then
        error "Другая копия скрипта уже запущена (lock: $LOCK_FILE)."
        exit 1
    fi
else
    warn "flock не найден — защита от параллельного запуска недоступна."
fi

run_cmd() {
    if [[ $# -lt 3 ]]; then
        error "run_cmd: нужно описание, таймаут и команда."
        return 2
    fi
    local description="$1"
    local timeout_sec="$2"
    shift 2

    local show_output="no"
    if [[ "${1:-}" == "yes" || "${1:-}" == "no" ]]; then
        show_output="$1"
        shift
    fi

    local cmd=("$@")

    echo -ne "${CYAN}[...]${NC} $description "
    local start_ms=$(date +%s%3N 2>/dev/null || echo "$(date +%s)000")
    local spin_chars=('⠋' '⠙' '⠹' '⠸' '⠼' '⠴' '⠦' '⠧' '⠇' '⠏')
    local i=0
    local tmpfile
    if ! tmpfile=$(mktemp); then
        error "run_cmd: не удалось создать временный файл."
        return 2
    fi
    RUN_CMD_TMP="$tmpfile"

    timeout --kill-after=2 "$timeout_sec" "${cmd[@]}" > "$tmpfile" 2>&1 &
    local pid=$!
    RUN_CMD_PID="$pid"

    while kill -0 "$pid" 2>/dev/null; do
        local current_ms=$(date +%s%3N 2>/dev/null || echo "$(date +%s)000")
        local elapsed=$(( (current_ms - start_ms) / 1000 ))
        echo -ne "\r${CYAN}[${spin_chars[$i]}]${NC} $description (${elapsed}с)\033[K"
        i=$(( (i + 1) % ${#spin_chars[@]} ))
        sleep 0.1
    done

    wait "$pid"
    local exit_code=$?
    RUN_CMD_PID=""
    local end_ms=$(date +%s%3N 2>/dev/null || echo "$(date +%s)000")
    local duration_ms=$((end_ms - start_ms))
    local duration_sec=$((duration_ms / 1000))
    local duration_frac=$((duration_ms % 1000))
    local time_str
    time_str=$(printf "%d.%03d" "$duration_sec" "$duration_frac")

    if [[ $exit_code -eq 0 ]]; then
        echo -e "\r${GREEN}[✓]${NC} $description ${BLUE}(${time_str} сек)${NC}\033[K"
        if [[ "$show_output" == "yes" && -s "$tmpfile" ]]; then
            sed 's/^/  /' "$tmpfile"
        fi
    elif [[ $exit_code -eq 124 || $exit_code -eq 137 ]]; then
        echo -e "\r${RED}[⏱]${NC} $description ${RED}(таймаут ${timeout_sec}с)${NC}\033[K"
    else
        echo -e "\r${RED}[✗]${NC} $description ${BLUE}(${time_str} сек)${NC}\033[K"
        if [[ -s "$tmpfile" ]]; then
            echo -e "${RED}Детали:${NC}"
            sed 's/^/  /' "$tmpfile"
        fi
    fi
    rm -f "$tmpfile"
    RUN_CMD_TMP=""
    return $exit_code
}

check_python() {
    if ! command -v python3 &>/dev/null; then
        error "Python 3 не найден."
        exit 1
    fi
    if ! python3 -c "import yaml" 2>/dev/null; then
        if ! command -v apt-get &>/dev/null; then
            error "PyYAML не установлен, а apt-get недоступен. Установите python3-yaml вручную."
            exit 1
        fi
        warn "Модуль PyYAML не установлен. Устанавливаю..."
        export DEBIAN_FRONTEND=noninteractive
        info "Обновление списков пакетов (это может занять время)..."
        apt-get -o DPkg::Lock::Timeout=300 update -qq \
            || warn "apt update не удался — пробую установку из кэша."
        info "Установка python3-yaml..."
        apt-get -o DPkg::Lock::Timeout=300 install -y -qq python3-yaml \
            || error "apt install python3-yaml завершился с ошибкой."
        if ! python3 -c "import yaml" 2>/dev/null; then
            error "Не удалось установить PyYAML. Установите вручную: apt install python3-yaml"
            exit 1
        fi
    fi
}
check_python

PYTHON_HELPER=$(cat <<'PYEOF'
import sys, os, tempfile, ipaddress
import yaml

def err(msg, code=2):
    print(f"ERROR: {msg}", file=sys.stderr)
    sys.exit(code)

def load(path):
    if not os.path.exists(path):
        return {}
    try:
        with open(path) as f:
            cfg = yaml.safe_load(f) or {}
    except yaml.YAMLError as e:
        err(f"Ошибка парсинга YAML в {path}: {e}")
    if not isinstance(cfg, dict):
        err(f"Корень YAML в {path} не является mapping")
    return cfg

def save(path, cfg):
    directory = os.path.dirname(path) or "."
    fd, tmp = tempfile.mkstemp(dir=directory, prefix=".netplan-tmp-")
    try:
        with os.fdopen(fd, "w") as f:
            try:
                yaml.safe_dump(cfg, f, default_flow_style=False, sort_keys=False)
            except TypeError:
                f.seek(0); f.truncate()
                yaml.safe_dump(cfg, f, default_flow_style=False)
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise

def norm_addr(a):
    # Каноническая форма адреса (IPv6 сжимается / нижний регистр)
    a = str(a)
    if "/" in a:
        ip, plen = a.rsplit("/", 1)
    else:
        ip, plen = a, None
    try:
        ip = str(ipaddress.ip_address(ip))
    except ValueError:
        pass
    return f"{ip}/{plen}" if plen is not None else ip

def ro_net(cfg):
    n = cfg.get("network")
    return n if isinstance(n, dict) else {}

def ro_eth(cfg):
    e = ro_net(cfg).get("ethernets")
    return e if isinstance(e, dict) else {}

def ro_iface(cfg, iface):
    i = ro_eth(cfg).get(iface)
    return i if isinstance(i, dict) else {}

def ensure_net(cfg):
    net = cfg.get("network")
    if not isinstance(net, dict):
        net = {}
        cfg["network"] = net
    net.setdefault("version", 2)
    eth = net.get("ethernets")
    if not isinstance(eth, dict):
        eth = {}
        net["ethernets"] = eth
    return net, eth

def ensure_iface(eth, iface):
    ic = eth.get(iface)
    if not isinstance(ic, dict):
        ic = {}
        eth[iface] = ic
    return ic

def addr_items(ic):
    # Список адресов (str) из list- или mapping-формы netplan
    a = ic.get("addresses")
    if isinstance(a, dict):
        return [str(k) for k in a]
    if isinstance(a, list):
        return [str(x) for x in a]
    return []

if len(sys.argv) < 3:
    err("слишком мало аргументов")

action = sys.argv[1]
path   = sys.argv[2]
cfg    = load(path)

if action == "validate":
    net = cfg.get("network")
    if not isinstance(net, dict):
        err("отсутствует или некорректен раздел 'network'", 1)
    print("OK")
    sys.exit(0)

if action == "show_structure":
    net = ro_net(cfg)
    print(f"Renderer: {net.get('renderer', 'systemd-networkd (по умолчанию)')}")
    for iface, ifcfg in ro_eth(cfg).items():
        print(f"\nИнтерфейс: {iface}")
        if isinstance(ifcfg, dict):
            for k, v in ifcfg.items():
                print(f"  {k}: {v}")
    sys.exit(0)

if action == "get_dns":
    found = False
    for iface, ifcfg in ro_eth(cfg).items():
        if isinstance(ifcfg, dict):
            ns = ifcfg.get("nameservers")
            if isinstance(ns, dict):
                addrs = ns.get("addresses") or []
                if isinstance(addrs, list) and addrs:
                    print(f"{iface}|{','.join(str(a) for a in addrs)}")
                    found = True
    if not found:
        print("EMPTY")
    sys.exit(0)

if action == "set_dns":
    if len(sys.argv) < 6:
        err("не указаны аргументы (iface mode dns...)")
    iface = sys.argv[3]
    mode = sys.argv[4]
    dns_list = [norm_addr(d) for d in sys.argv[5:]]
    net, eth = ensure_net(cfg)
    ic = ensure_iface(eth, iface)
    ns = ic.get("nameservers")
    if not isinstance(ns, dict):
        ns = {}
        ic["nameservers"] = ns
    cur = ns.get("addresses")
    if not isinstance(cur, list):
        cur = []
    if mode == "append":
        existing = {norm_addr(x) for x in cur}
        for d in dns_list:
            if d not in existing:
                cur.append(d)
                existing.add(d)
        ns["addresses"] = cur
        print(f"DNS для {iface} дополнены: {', '.join(dns_list)}")
    else:
        ns["addresses"] = dns_list
        print(f"DNS для {iface} заменены на: {', '.join(dns_list)}")
    save(path, cfg)
    sys.exit(0)

if action == "clear_dns":
    if len(sys.argv) < 4:
        err("не указан интерфейс")
    iface = sys.argv[3]
    ic = ro_eth(cfg).get(iface)
    if isinstance(ic, dict) and "nameservers" in ic:
        net, eth = ensure_net(cfg)
        del ensure_iface(eth, iface)["nameservers"]
        save(path, cfg)
        print(f"DNS для {iface} очищен")
        sys.exit(0)
    print(f"DNS для {iface} не заданы — нечего очищать")
    sys.exit(1)

if len(sys.argv) < 4:
    err("не указан интерфейс")
iface = sys.argv[3]

if action == "check_iface":
    sys.exit(0 if iface in ro_eth(cfg) else 1)

if action == "add_iface":
    net, eth = ensure_net(cfg)
    ic = ensure_iface(eth, iface)
    dhcp_mode = sys.argv[4] if len(sys.argv) > 4 else "keep"
    if dhcp_mode == "yes":
        ic["dhcp4"] = True
        ic["dhcp6"] = True
    elif dhcp_mode == "no":
        ic["dhcp4"] = False
        ic["dhcp6"] = False
        ic.setdefault("addresses", [])
    save(path, cfg)
    print(f"Секция {iface} создана (dhcp: {dhcp_mode})")
    sys.exit(0)

if action == "add_ips":
    net, eth = ensure_net(cfg)
    ic = ensure_iface(eth, iface)
    ips = [norm_addr(x) for x in sys.argv[4:]]
    a = ic.get("addresses")
    added = 0
    if isinstance(a, dict):
        existing = {norm_addr(k) for k in a}
        for ip in ips:
            if ip not in existing:
                a[ip] = {}
                existing.add(ip)
                print(f"  + {ip}")
                added += 1
            else:
                print(f"  = {ip} (уже есть)")
    else:
        if not isinstance(a, list):
            a = []
            ic["addresses"] = a
        existing = {norm_addr(x) for x in a}
        for ip in ips:
            if ip not in existing:
                a.append(ip)
                existing.add(ip)
                print(f"  + {ip}")
                added += 1
            else:
                print(f"  = {ip} (уже есть)")
    if added == 0:
        print("Все адреса уже были в конфигурации.")
        sys.exit(0)
    save(path, cfg)
    sys.exit(0)

if action == "list_ips":
    addrs = addr_items(ro_iface(cfg, iface))
    if not addrs:
        print("EMPTY")
        sys.exit(0)
    for i, a in enumerate(addrs):
        print(f"{i+1}|{a}")
    sys.exit(0)

if action == "count_ips":
    print(len(addr_items(ro_iface(cfg, iface))))
    sys.exit(0)

if action == "remove_ip":
    if len(sys.argv) < 5:
        err("не указан IP для удаления")
    net, eth = ensure_net(cfg)
    ic = ensure_iface(eth, iface)
    target = norm_addr(sys.argv[4])
    a = ic.get("addresses")
    removed = False
    if isinstance(a, dict):
        for k in list(a):
            if norm_addr(k) == target:
                del a[k]
                removed = True
                break
        if removed and not a:
            del ic["addresses"]
    elif isinstance(a, list):
        for x in list(a):
            if norm_addr(x) == target:
                a.remove(x)
                removed = True
                break
        if removed and not a:
            del ic["addresses"]
    if not removed:
        print(f"IP {sys.argv[4]} не найден.", file=sys.stderr)
        sys.exit(1)
    save(path, cfg)
    sys.exit(0)

if action == "remove_iface":
    eth = ro_eth(cfg)
    if iface in eth:
        net, eth2 = ensure_net(cfg)
        del eth2[iface]
        save(path, cfg)
        print(f"Секция {iface} удалена из {path}")
        sys.exit(0)
    print(f"Секция {iface} не найдена", file=sys.stderr)
    sys.exit(1)

err(f"неизвестное действие {action}")
PYEOF
)

declare -A DNS_PROVIDERS=(
    ["cloudflare"]="Cloudflare (1.1.1.1, 1.0.0.1)"
    ["google"]="Google Public DNS (8.8.8.8, 8.8.4.4)"
    ["quad9"]="Quad9 (9.9.9.9, 149.112.112.112)"
    ["opendns"]="OpenDNS (208.67.222.222, 208.67.220.220)"
    ["adguard"]="AdGuard DNS (94.140.14.14, 94.140.15.15)"
)
declare -A DNS_IPV4=(
    ["cloudflare"]="1.1.1.1 1.0.0.1"
    ["google"]="8.8.8.8 8.8.4.4"
    ["quad9"]="9.9.9.9 149.112.112.112"
    ["opendns"]="208.67.222.222 208.67.220.220"
    ["adguard"]="94.140.14.14 94.140.15.15"
)
declare -A DNS_IPV6=(
    ["cloudflare"]="2606:4700:4700::1111 2606:4700:4700::1001"
    ["google"]="2001:4860:4860::8888 2001:4860:4860::8844"
    ["quad9"]="2620:fe::fe 2620:fe::9"
    ["opendns"]="2620:119:35::35 2620:119:53::53"
    ["adguard"]="2a10:50c0::ad1:ff 2a10:50c0::ad2:ff"
)

get_interfaces() {
    ip -o link show | awk -F': ' '{
        split($2, a, "@");
        name = a[1];
        if (name !~ /^(lo$|docker|veth|br-|br[0-9]|bridge|virbr|tun|tap|wg|bond|team|dummy|lxc|cni|flannel|cali|sit|gre|erspan|ip6tnl|ip6gre|teql|vti|ifb|nlmon|vxlan|genev|macvlan|macvtap|ipvlan|vrf)/) print name
    }'
}

ensure_netplan_file() {
    if [[ ! -f "$NETPLAN_FILE" ]]; then
        local renderer="networkd"
        if grep -qE '^[[:space:]]*renderer:[[:space:]]*NetworkManager' \
            /etc/netplan/*.yaml /run/netplan/*.yaml /lib/netplan/*.yaml 2>/dev/null; then
            renderer="NetworkManager"
        fi
        info_stderr "Создаю выделенный файл $NETPLAN_FILE"
        if ! ( umask 077; cat > "$NETPLAN_FILE" <<EOF
network:
  version: 2
  renderer: $renderer
  ethernets: {}
EOF
        ); then
            error "Не удалось создать $NETPLAN_FILE"
            return 1
        fi
        chmod 600 "$NETPLAN_FILE"
    fi
    printf '%s\n' "$NETPLAN_FILE"
}

create_backup() {
    local src="$1"
    local dst="$2"
    install -m 600 "$src" "$dst" || return 1
    find /etc/netplan -maxdepth 1 -name '*.bak.[0-9]*' -type f -mtime +30 -delete 2>/dev/null || true
    return 0
}

backup_name() {
    printf '%s.bak.%s.%s\n' "$1" "$(date +%Y%m%d-%H%M%S)" "$$"
}

get_active_dns() {
    local dns=""
    if command -v resolvectl &>/dev/null; then
        dns=$(resolvectl dns 2>/dev/null | awk -F': ' 'NF>1 {print $2}' | tr '\n' ' ' | xargs)
    fi
    if [[ -z "$dns" ]] && [[ -f /etc/resolv.conf ]]; then
        dns=$(grep -E '^nameserver' /etc/resolv.conf 2>/dev/null | awk '{print $2}' | tr '\n' ' ' | xargs)
    fi
    echo "$dns"
}

is_valid_ipv4() {
    local ip_addr="$1"
    [[ "$ip_addr" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] || return 1
    python3 -c '
import sys, ipaddress
try:
    a = ipaddress.IPv4Address(sys.argv[1])
except ValueError:
    sys.exit(1)
if a.is_multicast or a.is_unspecified or a.is_reserved or a.packed[0] == 0:
    sys.exit(1)
sys.exit(0)' "$ip_addr" 2>/dev/null
}

is_valid_cidr() {
    local cidr="$1"
    [[ "$cidr" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})/([1-9]|[12][0-9]|3[0-2])$ ]] || return 1
    python3 -c '
import sys, ipaddress
try:
    i = ipaddress.IPv4Interface(sys.argv[1])
except ValueError:
    sys.exit(1)
ip, net = i.ip, i.network
if ip.is_loopback or ip.is_multicast or ip.is_unspecified or ip.is_link_local or ip.is_reserved:
    sys.exit(1)
if ip.packed[0] == 0:
    sys.exit(1)
if net.prefixlen < 31 and ip in (net.network_address, net.broadcast_address):
    sys.exit(1)
sys.exit(0)' "$cidr" 2>/dev/null
}

is_valid_ipv6() {
    local ip_addr="$1"
    python3 -c '
import sys, ipaddress
try:
    a = ipaddress.IPv6Address(sys.argv[1])
except ValueError:
    sys.exit(1)
if a.is_multicast or a.is_unspecified or a.is_link_local:
    sys.exit(1)
sys.exit(0)' "$ip_addr" 2>/dev/null
}

is_valid_ipv6_cidr() {
    local cidr="$1"
    [[ "$cidr" == */* ]] || return 1
    python3 -c '
import sys, ipaddress
try:
    i = ipaddress.IPv6Interface(sys.argv[1])
except ValueError:
    sys.exit(1)
ip, net = i.ip, i.network
if net.prefixlen == 0 or ip.is_loopback or ip.is_multicast or ip.is_unspecified or ip.is_link_local:
    sys.exit(1)
if net.prefixlen < 127 and ip == net.network_address:
    sys.exit(1)
sys.exit(0)' "$cidr" 2>/dev/null
}

get_ssh_ips() {
    {
        if [[ -n "${SSH_CONNECTION:-}" ]]; then
            awk '{print $3}' <<< "$SSH_CONNECTION"
        fi
        ss -tnp 2>/dev/null \
            | awk '$1=="ESTAB" && /sshd/ {print $4}' \
            | rev | cut -d: -f2- | rev | tr -d '[]' | sed 's/%.*//' || true
    } | grep -v '^$' | sort -u || true
}

ip_in_list() {
    python3 -c '
import sys, ipaddress
def n(a):
    try:
        return str(ipaddress.ip_address(a.split("%")[0]))
    except ValueError:
        return a
target = n(sys.argv[1])
for line in sys.stdin:
    line = line.strip()
    if line and n(line) == target:
        sys.exit(0)
sys.exit(1)' "$1" 2>/dev/null
}

check_cloud_init() {
    local ci_file="/etc/netplan/50-cloud-init.yaml"
    local disable_file="/etc/cloud/cloud.cfg.d/99-disable-network-config.cfg"
    if [[ -f "$ci_file" ]] && [[ ! -f "$disable_file" ]] && command -v cloud-init &>/dev/null; then
        warn "Обнаружен netplan-файл cloud-init: $ci_file"
        warn "cloud-init может пересоздать его и конфликтовать с нашими настройками."
        local ans
        safe_read -p "Отключить управление сетью cloud-init (рекомендуется для статики)? (y/N): " ans || return 0
        if [[ "${ans,,}" == "y" ]]; then
            if printf 'network: {config: disabled}\n' > "$disable_file" 2>/dev/null; then
                info "Создан $disable_file — cloud-init больше не трогает сеть."
            else
                warn "Не удалось создать $disable_file (каталог отсутствует?)."
            fi
        else
            warn "Оставлено как есть. Возможен конфликт при пересоздании 50-cloud-init.yaml."
        fi
    fi
}

restore_file_only() {
    local backup="$1" file="$2"
    if install -m 600 "$backup" "$file"; then
        clear_dirty
        info "Файл восстановлен из бэкапа (изменения не применялись): $backup"
    else
        error "НЕ удалось восстановить $file из $backup!"
    fi
}

apply_netplan_safely() {
    local netplan_file="$1"
    local backup="$2"
    local mode="${3:-try}"
    local errfile
    if ! errfile=$(mktemp); then
        error "Не удалось создать временный файл для диагностики."
        restore_file_only "$backup" "$netplan_file"
        return 1
    fi

    if [[ "$mode" == "try" && ! -t 0 ]]; then
        warn "netplan try требует интерактивный stdin — изменения НЕ применяются."
        rm -f "$errfile"
        restore_file_only "$backup" "$netplan_file"
        return 1
    fi

    info "Проверка конфигурации (netplan generate)..."
    if ! netplan generate 2>"$errfile"; then
        error "netplan generate не прошёл. Проверьте вывод:"
        sed 's/^/  /' "$errfile"
        rm -f "$errfile"
        warn "Восстанавливаю файл из бэкапа (конфиг не применялся)..."
        restore_file_only "$backup" "$netplan_file"
        return 1
    fi
    rm -f "$errfile"

    if [[ "$mode" == "try" ]]; then
        echo
        echo -e "${YELLOW}>>> Внимание: 'netplan try' применит конфиг на 120 секунд.${NC}"
        echo -e "${YELLOW}>>> Если связь по SSH пропадёт — НЕ подтверждайте, изменения откатятся сами.${NC}"
        echo -e "${YELLOW}>>> Для подтверждения успешного применения нажмите Enter.${NC}"
        echo -e "${YELLOW}>>> Ctrl+C — отмена с откатом бэкапа.${NC}"
        echo

        TRY_FILE="$netplan_file"
        TRY_BACKUP="$backup"
        trap try_rollback_trap INT TERM HUP
        mark_applied_pending "$netplan_file" "$backup"

        if netplan try --timeout 120; then
            clear_applied_pending
            set_global_traps
            clear_dirty
            ok "Конфигурация применена и подтверждена."
            return 0
        else
            clear_applied_pending
            set_global_traps
            error "Конфиг не подтверждён или отменён. Выполняю принудительный откат..."
            if [[ -n "$backup" && -f "$backup" ]] && install -m 600 "$backup" "$netplan_file"; then
                if netplan apply; then
                    info "Восстановлен и применён бэкап: $backup"
                else
                    error "netplan apply после отката вернул ошибку — проверьте сеть вручную!"
                fi
                clear_dirty
            else
                error "Не удалось восстановить файл из $backup!"
            fi
            return 1
        fi
    else
        info "Применение настроек (netplan apply)..."
        if ! errfile=$(mktemp); then
            error "Не удалось создать временный файл для диагностики."
            restore_file_only "$backup" "$netplan_file"
            return 1
        fi
        mark_applied_pending "$netplan_file" "$backup"
        if netplan apply 2>"$errfile"; then
            clear_applied_pending
            rm -f "$errfile"
            clear_dirty
            ok "netplan apply выполнен."
            return 0
        else
            clear_applied_pending
            error "netplan apply не сработал:"
            sed 's/^/  /' "$errfile"
            rm -f "$errfile"
            warn "Восстанавливаю резервную копию и применяю её..."
            if install -m 600 "$backup" "$netplan_file"; then
                netplan apply || error "Повторный netplan apply тоже вернул ошибку — проверьте вручную!"
                clear_dirty
            else
                error "Не удалось восстановить файл из $backup!"
            fi
            return 1
        fi
    fi
}

show_initial_status() {
    header "Текущий статус сетевых интерфейсов"

    while IFS= read -r iface; do
        [[ -z "$iface" ]] && continue
        echo -e "${BLUE}🔹 Интерфейс:${NC} $iface"

        local active_ips
        active_ips=$(ip addr show dev "$iface" 2>/dev/null | awk '/inet[6]? / {print $2}' | tr '\n' ' ')
        if [[ -n "$active_ips" ]]; then
            echo -e "   ${GREEN}Активные IP:${NC} $active_ips"
        else
            echo -e "   ${YELLOW}Активные IP:${NC} (нет)"
        fi

        local py_rc=0
        python3 -c "$PYTHON_HELPER" check_iface "$NETPLAN_FILE" "$iface" 2>/dev/null || py_rc=$?

        if [[ $py_rc -eq 2 ]]; then
            echo -e "   ${RED}⚠ Ошибка YAML в $NETPLAN_FILE — проверьте файл вручную${NC}"
        elif [[ $py_rc -eq 0 ]]; then
            local netplan_ips
            netplan_ips=$(python3 -c "$PYTHON_HELPER" list_ips "$NETPLAN_FILE" "$iface" 2>/dev/null | grep -v '^EMPTY$' | cut -d'|' -f2 | tr '\n' ' ')
            if [[ -n "$netplan_ips" ]]; then
                echo -e "   ${CYAN}IP в $NETPLAN_FILE:${NC} $netplan_ips"
            fi
            local netplan_dns
            netplan_dns=$(python3 -c "$PYTHON_HELPER" get_dns "$NETPLAN_FILE" 2>/dev/null | awk -F'|' -v i="$iface" '$1==i {print $2; exit}')
            if [[ -n "$netplan_dns" ]]; then
                echo -e "   ${MAGENTA}DNS в $NETPLAN_FILE:${NC} ${netplan_dns//,/ }"
            else
                echo -e "   ${MAGENTA}DNS в $NETPLAN_FILE:${NC} (не задан)"
            fi
        else
            echo -e "   ${CYAN}IP в $NETPLAN_FILE:${NC} (не описан)"
        fi
        echo
    done < <(get_interfaces)

    local active_dns
    active_dns=$(get_active_dns)
    if [[ -n "$active_dns" ]]; then
        echo -e "${GREEN}🌐 Активные DNS в системе:${NC} $active_dns"
    else
        echo -e "${YELLOW}🌐 Активные DNS в системе:${NC} не определены"
    fi
    echo
}

safe_read() {
    if ! read -r "$@"; then
        warn "Обнаружен EOF, завершаю текущую операцию."
        return 1
    fi
    return 0
}

select_interface() {
    header "Выбор сетевого интерфейса"
    local ifaces
    mapfile -t ifaces < <(get_interfaces)

    if [[ ${#ifaces[@]} -eq 0 ]]; then
        error "Не найдено сетевых интерфейсов."
        return 1
    fi

    echo "Доступные интерфейсы:"
    local i
    for i in "${!ifaces[@]}"; do
        local iface=${ifaces[$i]}
        local ip_count
        ip_count=$(ip -4 addr show dev "$iface" 2>/dev/null | grep -c 'inet ' || true)
        echo -e "  ${GREEN}$((i+1))${NC}) $iface ($ip_count IPv4 адресов)"
    done
    echo

    while true; do
        local choice
        safe_read -p "Выберите номер интерфейса [1-${#ifaces[@]}]: " choice || return 1
        if [[ "$choice" =~ ^[0-9]{1,9}$ ]] && (( 10#$choice >= 1 && 10#$choice <= ${#ifaces[@]} )); then
            SELECTED_IFACE="${ifaces[$((10#$choice-1))]}"
            info "Выбран интерфейс: $SELECTED_IFACE"
            return 0
        else
            warn "Некорректный выбор."
        fi
    done
}

input_ips() {
    header "Ввод IP-адресов"
    echo -e "${YELLOW}Введите IP с маской: IPv4 (192.168.1.100/24) или IPv6 (2001:db8::10/64).${NC}"
    echo -e "${YELLOW}Пустая строка — завершение ввода.${NC}\n"

    local ips=()
    local counter=1
    while true; do
        local ip_addr
        safe_read -p "IP #$counter (или Enter): " ip_addr || return 1
        [[ -z "$ip_addr" ]] && break
        if is_valid_cidr "$ip_addr" || is_valid_ipv6_cidr "$ip_addr"; then
            ips+=("$ip_addr")
            info "Добавлен в список: $ip_addr"
            ((counter++))
        else
            warn "Некорректный формат. Примеры: 192.168.1.100/24, 2001:db8::10/64."
            warn "Запрещены: /0, loopback, multicast, link-local, адрес сети/broadcast, ведущие нули."
        fi
    done

    if [[ ${#ips[@]} -eq 0 ]]; then
        warn "Не введено ни одного IP."
        return 1
    fi
    INPUT_IPS=("${ips[@]}")
    return 0
}

show_netplan_config() {
    header "Конфигурация Netplan"
    echo -e "${BLUE}Выделенный файл скрипта:${NC} $NETPLAN_FILE"
    if [[ -f "$NETPLAN_FILE" ]]; then
        echo -e "${BLUE}Содержимое:${NC}"
        cat "$NETPLAN_FILE"
    else
        echo -e "${YELLOW}(файл ещё не создан)${NC}"
    fi
    echo
    echo -e "${BLUE}Все файлы в /etc/netplan/:${NC}"
    ls -1 /etc/netplan/*.yaml 2>/dev/null || echo "  (нет)"
    echo
    if [[ -f "$NETPLAN_FILE" ]]; then
        echo -e "${BLUE}Структура выделенного файла:${NC}"
        python3 -c "$PYTHON_HELPER" show_structure "$NETPLAN_FILE"
    fi
}

add_ips_to_netplan() {
    local iface=$1
    shift
    local ips=("$@")
    local netplan_file
    netplan_file=$(ensure_netplan_file) || return 1

    local backup
    backup=$(backup_name "$netplan_file")
    if ! create_backup "$netplan_file" "$backup"; then
        error "Не удалось создать бэкап — операция отменена."
        return 1
    fi
    info "Бэкап создан: $backup"
    mark_dirty "$netplan_file" "$backup"

    local py_rc=0
    python3 -c "$PYTHON_HELPER" check_iface "$netplan_file" "$iface" 2>/dev/null || py_rc=$?

    if [[ $py_rc -eq 2 ]]; then
        error "Ошибка парсинга YAML в $netplan_file."
        restore_file_only "$backup" "$netplan_file"
        return 1
    fi

    if [[ $py_rc -eq 1 ]]; then
        warn "Интерфейс '$iface' не описан в выделенном файле $netplan_file."
        echo "  Как настроить интерфейс?"
        echo -e "    ${GREEN}1${NC}) Не менять dhcp (наследовать из других файлов) — рекомендуется для доп. IP"
        echo -e "    ${GREEN}2${NC}) Статика + DHCP одновременно"
        echo -e "    ${YELLOW}3${NC}) Только статика (dhcp4: false) — ОПАСНО на DHCP-интерфейсе: может оборвать связь!"
        echo -e "    ${RED}0${NC}) Отмена"
        local dhcp_choice
        safe_read -p "Выбор [1]: " dhcp_choice || { restore_file_only "$backup" "$netplan_file"; return 1; }
        dhcp_choice=${dhcp_choice:-1}

        local iface_ok=0
        case "$dhcp_choice" in
            1) python3 -c "$PYTHON_HELPER" add_iface "$netplan_file" "$iface" keep && iface_ok=1 ;;
            2) python3 -c "$PYTHON_HELPER" add_iface "$netplan_file" "$iface" yes && iface_ok=1 ;;
            3)
                warn "Вы выбрали отключение DHCP. Убедитесь, что у интерфейса есть статический адрес!"
                python3 -c "$PYTHON_HELPER" add_iface "$netplan_file" "$iface" no && iface_ok=1
                ;;
            0|*) info "Отменено."; restore_file_only "$backup" "$netplan_file"; return 1 ;;
        esac
        if [[ $iface_ok -ne 1 ]]; then
            error "Ошибка создания секции интерфейса."
            restore_file_only "$backup" "$netplan_file"
            return 1
        fi
        info "Базовая запись для $iface создана."
    fi

    info "Изменение конфигурации:"
    if ! python3 -c "$PYTHON_HELPER" add_ips "$netplan_file" "$iface" "${ips[@]}"; then
        error "Ошибка при добавлении IP в конфигурацию."
        restore_file_only "$backup" "$netplan_file"
        return 1
    fi

    if ! python3 -c "$PYTHON_HELPER" validate "$netplan_file"; then
        error "Некорректная структура YAML!"
        restore_file_only "$backup" "$netplan_file"
        return 1
    fi
    info "✓ Структура YAML корректна (полная проверка — netplan generate перед применением)"

    echo
    echo -e "  ${GREEN}1${NC}) Безопасно: 'netplan try' с автооткатом через 120 сек (рекомендуется)"
    echo -e "  ${GREEN}2${NC}) Обычно: 'netplan apply' (без интерактивного отката)"
    echo -e "  ${GREEN}3${NC}) Не применять сейчас (только сохранить в файл)"
    local apply_choice
    safe_read -p "Выбор [1]: " apply_choice || { restore_file_only "$backup" "$netplan_file"; return 1; }
    apply_choice=${apply_choice:-1}

    local result="failed"
    case "$apply_choice" in
        1) apply_netplan_safely "$netplan_file" "$backup" try && result="applied" ;;
        2) apply_netplan_safely "$netplan_file" "$backup" apply && result="applied" ;;
        3) result="saved" ;;
        *) result="bad_choice" ;;
    esac

    case "$result" in
        applied) info "✅ Конфигурация обновлена!" ;;
        saved)
            clear_dirty
            info "💾 Изменения сохранены и применятся при перезагрузке или: sudo netplan apply"
            ;;
        bad_choice)
            clear_dirty
            warn "⚠ Некорректный выбор. Файл изменён; примените вручную: sudo netplan apply"
            ;;
        failed)  warn "⚠ Изменения не применены (произошёл откат к резервной копии)." ;;
    esac
}

remove_ip_from_netplan() {
    local iface=$1
    local netplan_file
    netplan_file=$(ensure_netplan_file) || return 1

    local list
    list=$(python3 -c "$PYTHON_HELPER" list_ips "$netplan_file" "$iface" 2>/dev/null)
    if [[ "$list" == "EMPTY" || -z "$list" ]]; then
        warn "На $iface нет дополнительных IP в $netplan_file."
        return 1
    fi

    local total
    total=$(python3 -c "$PYTHON_HELPER" count_ips "$netplan_file" "$iface" 2>/dev/null) || true
    total=${total:-0}
    [[ "$total" =~ ^[0-9]+$ ]] || total=0

    header "Удаление IP с $iface"
    echo "Доступные адреса в конфиге:"
    local addrs=()
    while IFS='|' read -r num ip_addr; do
        echo -e "  ${GREEN}$num${NC}) $ip_addr"
        addrs+=("$ip_addr")
    done <<< "$list"
    echo -e "  ${RED}0${NC}) Отмена"
    echo

    local choice
    while true; do
        safe_read -p "Выберите номер для удаления [0-${#addrs[@]}]: " choice || return 1
        [[ "$choice" == "0" ]] && { info "Отмена."; return 0; }
        if [[ "$choice" =~ ^[0-9]{1,9}$ ]] && (( 10#$choice >= 1 && 10#$choice <= ${#addrs[@]} )); then
            break
        fi
        warn "Некорректный выбор."
    done

    local ip_to_remove="${addrs[$((10#$choice-1))]}"
    local remove_whole_section="n"

    local ip_only="${ip_to_remove%/*}"
    local ssh_ips
    ssh_ips=$(get_ssh_ips)
    if [[ -n "$ssh_ips" ]] && ip_in_list "$ip_only" <<< "$ssh_ips"; then
        error "⚠ IP $ip_only используется активной SSH-сессией (возможно, вашей текущей)!"
        error "  Его удаление, скорее всего, оборвёт подключение."
        local force
        safe_read -p "Введите YES заглавными буквами для подтверждения: " force || return 1
        [[ "$force" == "YES" ]] || { info "Отменено."; return 0; }
    fi

    if (( total <= 1 )); then
        warn "Это последний IP в конфиге для $iface."
        local sec_dns
        sec_dns=$(python3 -c "$PYTHON_HELPER" get_dns "$netplan_file" 2>/dev/null | awk -F'|' -v i="$iface" '$1==i {print $2; exit}')
        if [[ -n "$sec_dns" ]]; then
            warn "В секции $iface также заданы DNS (${sec_dns//,/ }) — при удалении секции они тоже будут удалены."
        fi
        echo "Удаление последнего IP может:"
        echo "  • оставить пустую секцию (dhcp4/dhcp6 без addresses)"
        echo "  • или удалить секцию целиком (интерфейс вернётся к другим источникам конфигурации)"
        echo
        echo -e "  ${GREEN}1${NC}) Удалить только IP (секция останется)"
        echo -e "  ${GREEN}2${NC}) Удалить всю секцию интерфейса из $netplan_file"
        echo -e "  ${RED}0${NC}) Отмена"
        local section_choice
        safe_read -p "Выбор [0-2]: " section_choice || return 1
        case "$section_choice" in
            1) remove_whole_section="n" ;;
            2) remove_whole_section="y" ;;
            0|*) info "Отменено."; return 0 ;;
        esac
    fi

    warn "Вы собираетесь удалить IP: $ip_to_remove"
    local confirm
    safe_read -p "Продолжить? (y/N): " confirm || return 1
    [[ "${confirm,,}" != "y" ]] && { info "Отменено."; return 0; }

    local backup
    backup=$(backup_name "$netplan_file")
    if ! create_backup "$netplan_file" "$backup"; then
        error "Не удалось создать бэкап — операция отменена."
        return 1
    fi
    info "Бэкап создан: $backup"
    mark_dirty "$netplan_file" "$backup"

    if [[ "$remove_whole_section" == "y" ]]; then
        if ! python3 -c "$PYTHON_HELPER" remove_iface "$netplan_file" "$iface"; then
            error "Python-хелпер вернул ошибку."
            restore_file_only "$backup" "$netplan_file"
            return 1
        fi
    else
        if ! python3 -c "$PYTHON_HELPER" remove_ip "$netplan_file" "$iface" "$ip_to_remove"; then
            error "Python-хелпер вернул ошибку."
            restore_file_only "$backup" "$netplan_file"
            return 1
        fi
    fi

    if ! python3 -c "$PYTHON_HELPER" validate "$netplan_file"; then
        error "Некорректная структура YAML!"
        restore_file_only "$backup" "$netplan_file"
        return 1
    fi
    info "✓ Структура YAML корректна (полная проверка — netplan generate перед применением)"

    echo
    echo -e "  ${GREEN}1${NC}) Безопасно: 'netplan try' с автооткатом"
    echo -e "  ${GREEN}2${NC}) Обычно: 'netplan apply'"
    echo -e "  ${GREEN}3${NC}) Не применять сейчас"
    local apply_choice
    safe_read -p "Выбор [1]: " apply_choice || { restore_file_only "$backup" "$netplan_file"; return 1; }
    apply_choice=${apply_choice:-1}

    cleanup_runtime_ips() {
        if [[ "$remove_whole_section" == "y" ]]; then
            local a
            for a in "${addrs[@]}"; do
                ip addr del "$a" dev "$iface" 2>/dev/null || true
            done
        else
            ip addr del "$ip_to_remove" dev "$iface" 2>/dev/null || true
        fi
    }

    local result="failed"
    case "$apply_choice" in
        1)
            if apply_netplan_safely "$netplan_file" "$backup" try; then
                cleanup_runtime_ips
                result="applied"
            else
                result="failed"
            fi
            ;;
        2)
            if apply_netplan_safely "$netplan_file" "$backup" apply; then
                cleanup_runtime_ips
                result="applied"
            else
                result="failed"
            fi
            ;;
        3) result="saved" ;;
        *) result="bad_choice" ;;
    esac

    case "$result" in
        applied) info "✅ IP $ip_to_remove удалён!" ;;
        saved)
            clear_dirty
            info "💾 Изменения сохранены и применятся при перезагрузке или: sudo netplan apply"
            ;;
        bad_choice)
            clear_dirty
            warn "⚠ Некорректный выбор. Файл изменён; примените вручную: sudo netplan apply"
            ;;
        failed)  warn "⚠ Откат. IP остался в конфиге." ;;
    esac
}

show_dns_menu() {
    header "Управление DNS-серверами"
    echo "Выберите DNS-провайдера:"
    echo -e "  ${GREEN}1${NC}) Cloudflare    ${CYAN}(1.1.1.1, 1.0.0.1)${NC} — быстрый, приватный"
    echo -e "  ${GREEN}2${NC}) Google        ${CYAN}(8.8.8.8, 8.8.4.4)${NC} — стандартный"
    echo -e "  ${GREEN}3${NC}) Quad9         ${CYAN}(9.9.9.9, 149.112.112.112)${NC} — безопасность"
    echo -e "  ${GREEN}4${NC}) OpenDNS       ${CYAN}(208.67.222.222, 208.67.220.220)${NC} — Cisco"
    echo -e "  ${GREEN}5${NC}) AdGuard DNS   ${CYAN}(94.140.14.14, 94.140.15.15)${NC} — блокировка рекламы"
    echo -e "  ${GREEN}6${NC}) Ввести свои DNS-серверы"
    echo -e "  ${YELLOW}7${NC}) Показать текущие DNS"
    echo -e "  ${RED}8${NC}) Очистить DNS (использовать системные)"
    echo -e "  ${BLUE}9${NC}) ← Назад в главное меню"
    echo
}

input_custom_dns() {
    header "Ввод пользовательских DNS"
    echo -e "${YELLOW}Введите DNS-серверы (IPv4 и/или IPv6).${NC}"
    echo -e "${YELLOW}Пустая строка — завершение ввода.${NC}\n"

    local dns=()
    local counter=1
    while true; do
        local dns_ip
        safe_read -p "DNS #$counter (или Enter): " dns_ip || return 1
        [[ -z "$dns_ip" ]] && break

        if is_valid_ipv4 "$dns_ip" || is_valid_ipv6 "$dns_ip"; then
            dns+=("$dns_ip")
            info "Добавлен: $dns_ip"
            ((counter++))
        else
            warn "Некорректный формат IP-адреса."
        fi
    done

    if [[ ${#dns[@]} -eq 0 ]]; then
        warn "Не введено ни одного DNS."
        return 1
    fi
    CUSTOM_DNS=("${dns[@]}")
    return 0
}

apply_dns_to_netplan() {
    local iface=$1
    shift
    local dns_list=("$@")
    local netplan_file
    netplan_file=$(ensure_netplan_file) || return 1

    local existing_dns
    existing_dns=$(python3 -c "$PYTHON_HELPER" get_dns "$netplan_file" 2>/dev/null | awk -F'|' -v i="$iface" '$1==i {print $2; exit}')

    local mode="replace"
    if [[ -n "$existing_dns" ]]; then
        echo
        warn "Для интерфейса $iface уже настроены DNS в выделенном файле: ${existing_dns//,/ }"
        echo -e "  ${GREEN}1${NC}) Заменить старые DNS на новые (рекомендуется)"
        echo -e "  ${GREEN}2${NC}) Добавить новые DNS к существующим"
        echo -e "  ${RED}0${NC}) Отмена"
        local dns_choice
        safe_read -p "Ваш выбор [1]: " dns_choice || return 1
        dns_choice=${dns_choice:-1}

        case "$dns_choice" in
            1) mode="replace" ;;
            2) mode="append" ;;
            0|*) info "Отменено."; return 1 ;;
        esac
    fi

    local backup
    backup=$(backup_name "$netplan_file")
    if ! create_backup "$netplan_file" "$backup"; then
        error "Не удалось создать бэкап — операция отменена."
        return 1
    fi
    info "Бэкап создан: $backup"
    mark_dirty "$netplan_file" "$backup"

    local py_rc=0
    python3 -c "$PYTHON_HELPER" check_iface "$netplan_file" "$iface" 2>/dev/null || py_rc=$?

    if [[ $py_rc -eq 2 ]]; then
        error "Ошибка парсинга YAML в $netplan_file."
        restore_file_only "$backup" "$netplan_file"
        return 1
    fi

    if [[ $py_rc -eq 1 ]]; then
        warn "Интерфейс '$iface' не описан в выделенном файле $netplan_file."
        echo "  Для смены DNS менять режим DHCP не нужно."
        echo -e "  ${GREEN}1${NC}) Создать секцию БЕЗ dhcp-ключей (рекомендуется, безопасно)"
        echo -e "  ${YELLOW}2${NC}) Создать с dhcp4: false (только если интерфейс уже статический!)${NC}"
        echo -e "  ${RED}0${NC}) Отмена"
        local sec_choice
        safe_read -p "Выбор [1]: " sec_choice || { restore_file_only "$backup" "$netplan_file"; return 1; }
        sec_choice=${sec_choice:-1}

        local iface_ok=0
        case "$sec_choice" in
            1) python3 -c "$PYTHON_HELPER" add_iface "$netplan_file" "$iface" keep && iface_ok=1 ;;
            2)
                warn "Отключение DHCP может лишить интерфейс адреса и оборвать связь!"
                python3 -c "$PYTHON_HELPER" add_iface "$netplan_file" "$iface" no && iface_ok=1
                ;;
            0|*) info "Отменено."; restore_file_only "$backup" "$netplan_file"; return 1 ;;
        esac
        if [[ $iface_ok -ne 1 ]]; then
            error "Ошибка создания секции интерфейса."
            restore_file_only "$backup" "$netplan_file"
            return 1
        fi
    fi

    info "Применяю изменения DNS (режим: $mode)..."

    if ! python3 -c "$PYTHON_HELPER" set_dns "$netplan_file" "$iface" "$mode" "${dns_list[@]}"; then
        error "Ошибка при установке DNS."
        restore_file_only "$backup" "$netplan_file"
        return 1
    fi

    if ! python3 -c "$PYTHON_HELPER" validate "$netplan_file"; then
        error "Некорректная структура YAML!"
        restore_file_only "$backup" "$netplan_file"
        return 1
    fi
    info "✓ Структура YAML корректна (полная проверка — netplan generate перед применением)"

    echo
    echo -e "  ${GREEN}1${NC}) Безопасно: 'netplan try'"
    echo -e "  ${GREEN}2${NC}) Обычно: 'netplan apply'"
    echo -e "  ${GREEN}3${NC}) Не применять сейчас"
    local apply_choice
    safe_read -p "Выбор [1]: " apply_choice || { restore_file_only "$backup" "$netplan_file"; return 1; }
    apply_choice=${apply_choice:-1}

    local result="failed"
    case "$apply_choice" in
        1) apply_netplan_safely "$netplan_file" "$backup" try && result="applied" ;;
        2) apply_netplan_safely "$netplan_file" "$backup" apply && result="applied" ;;
        3) result="saved" ;;
        *) result="bad_choice" ;;
    esac

    case "$result" in
        applied) info "✅ Конфигурация DNS обновлена!" ;;
        saved)
            clear_dirty
            info "💾 Изменения сохранены и применятся при перезагрузке или: sudo netplan apply"
            ;;
        bad_choice)
            clear_dirty
            warn "⚠ Некорректный выбор. Файл изменён; примените вручную: sudo netplan apply"
            ;;
        failed)  warn "⚠ Изменения не применены (произошёл откат к резервной копии)." ;;
    esac
}

dns_management() {
    while true; do
        show_dns_menu
        local choice
        safe_read -p "Ваш выбор [1-9]: " choice || return 1

        case $choice in
            [1-5])
                local provider=""
                case $choice in
                    1) provider="cloudflare" ;;
                    2) provider="google" ;;
                    3) provider="quad9" ;;
                    4) provider="opendns" ;;
                    5) provider="adguard" ;;
                esac
                [[ -z "$provider" ]] && { error "Не удалось определить провайдера!"; continue; }

                select_interface || { safe_read -p "Нажмите Enter..."; continue; }

                local use_ipv6
                safe_read -p "Добавить IPv6 DNS? (y/N): " use_ipv6 || continue

                local dns_list=()
                local ip_addr
                for ip_addr in ${DNS_IPV4[$provider]}; do dns_list+=("$ip_addr"); done
                if [[ "${use_ipv6,,}" == "y" ]]; then
                    for ip_addr in ${DNS_IPV6[$provider]}; do dns_list+=("$ip_addr"); done
                fi

                echo
                info "Будут установлены DNS провайдера ${DNS_PROVIDERS[$provider]}:"
                local d
                for d in "${dns_list[@]}"; do echo "  • $d"; done
                echo
                local confirm
                safe_read -p "Применить на $SELECTED_IFACE? (y/N): " confirm || continue
                if [[ "${confirm,,}" == "y" ]]; then
                    apply_dns_to_netplan "$SELECTED_IFACE" "${dns_list[@]}"
                else
                    info "Отменено."
                fi
                ;;
            6)
                select_interface || { safe_read -p "Нажмите Enter..."; continue; }
                if input_custom_dns; then
                    echo
                    info "Будут установлены пользовательские DNS:"
                    local d
                    for d in "${CUSTOM_DNS[@]}"; do echo "  • $d"; done
                    echo
                    local confirm
                    safe_read -p "Применить на $SELECTED_IFACE? (y/N): " confirm || continue
                    if [[ "${confirm,,}" == "y" ]]; then
                        apply_dns_to_netplan "$SELECTED_IFACE" "${CUSTOM_DNS[@]}"
                    else
                        info "Отменено."
                    fi
                fi
                ;;
            7)
                header "Текущие DNS"
                echo -e "${BLUE}В выделенном файле $NETPLAN_FILE:${NC}"
                if [[ -f "$NETPLAN_FILE" ]]; then
                    local dns_info
                    dns_info=$(python3 -c "$PYTHON_HELPER" get_dns "$NETPLAN_FILE" 2>/dev/null)
                    if [[ "$dns_info" == "EMPTY" || -z "$dns_info" ]]; then
                        echo "  (не заданы)"
                    else
                        while IFS='|' read -r iface dns; do
                            echo -e "  ${GREEN}$iface${NC}: ${dns//,/ }"
                        done <<< "$dns_info"
                    fi
                else
                    echo "  (файл не создан)"
                fi
                echo
                echo -e "${BLUE}Активные в системе (из всех источников):${NC}"
                local active_dns
                active_dns=$(get_active_dns)
                if [[ -n "$active_dns" ]]; then
                    echo "  $active_dns"
                else
                    echo "  (не определены)"
                fi
                echo
                echo -e "${BLUE}Тест резолвинга:${NC}"
                if command -v nslookup &>/dev/null; then
                    run_cmd "Проверка cloudflare.com" 5 yes nslookup cloudflare.com || true
                else
                    run_cmd "Проверка cloudflare.com" 5 yes getent hosts cloudflare.com || true
                fi
                ;;
            8)
                select_interface || { safe_read -p "Нажмите Enter..."; continue; }

                local netplan_file
                netplan_file=$(ensure_netplan_file) || continue

                local cur_dns
                cur_dns=$(python3 -c "$PYTHON_HELPER" get_dns "$netplan_file" 2>/dev/null | awk -F'|' -v i="$SELECTED_IFACE" '$1==i {print $2; exit}')
                if [[ -z "$cur_dns" ]]; then
                    info "Для $SELECTED_IFACE DNS в $netplan_file не заданы — очищать нечего."
                    continue
                fi

                warn "Вы собираетесь очистить DNS в $netplan_file для $SELECTED_IFACE."
                local confirm
                safe_read -p "Продолжить? (y/N): " confirm || continue
                if [[ "${confirm,,}" == "y" ]]; then
                    local backup
                    backup=$(backup_name "$netplan_file")
                    if ! create_backup "$netplan_file" "$backup"; then
                        error "Не удалось создать бэкап — операция отменена."
                        continue
                    fi
                    info "Бэкап создан: $backup"
                    mark_dirty "$netplan_file" "$backup"

                    if ! python3 -c "$PYTHON_HELPER" clear_dns "$netplan_file" "$SELECTED_IFACE"; then
                        info "DNS не были заданы — изменений нет."
                        restore_file_only "$backup" "$netplan_file"
                        continue
                    fi

                    if ! python3 -c "$PYTHON_HELPER" validate "$netplan_file"; then
                        error "Некорректная структура YAML после очистки!"
                        restore_file_only "$backup" "$netplan_file"
                        continue
                    fi

                    echo
                    echo -e "  ${GREEN}1${NC}) Безопасно: 'netplan try'"
                    echo -e "  ${GREEN}2${NC}) Обычно: 'netplan apply'"
                    echo -e "  ${GREEN}3${NC}) Не применять сейчас"
                    local apply_choice
                    safe_read -p "Выбор [1]: " apply_choice || { restore_file_only "$backup" "$netplan_file"; continue; }
                    apply_choice=${apply_choice:-1}

                    local result="failed"
                    case "$apply_choice" in
                        1) apply_netplan_safely "$netplan_file" "$backup" try && result="applied" ;;
                        2) apply_netplan_safely "$netplan_file" "$backup" apply && result="applied" ;;
                        3) result="saved" ;;
                        *) result="bad_choice" ;;
                    esac
                    case "$result" in
                        applied) info "✅ Конфигурация обновлена!" ;;
                        saved)
                            clear_dirty
                            info "💾 Изменения сохранены и применятся при перезагрузке или: sudo netplan apply"
                            ;;
                        bad_choice)
                            clear_dirty
                            warn "⚠ Некорректный выбор. Файл изменён; примените вручную: sudo netplan apply"
                            ;;
                        failed)  warn "⚠ Изменения не применены (произошёл откат к резервной копии)." ;;
                    esac
                fi
                ;;
            9)
                info "Возврат в главное меню..."
                return 0
                ;;
            *)
                warn "Некорректный выбор. Введите число от 1 до 9."
                ;;
        esac

        echo
        if [[ "$choice" != "9" ]]; then
            safe_read -p "Нажмите Enter для продолжения..." || return 1
        fi
    done
}

main_menu() {
    show_initial_status

    while true; do
        header "Главное меню"
        echo "Выберите действие:"
        echo -e "  ${GREEN}1${NC}) Добавить IP-адреса (IPv4/IPv6)"
        echo -e "  ${GREEN}2${NC}) Удалить IP-адрес из конфига"
        echo -e "  ${GREEN}3${NC}) Показать конфигурацию Netplan"
        echo -e "  ${GREEN}4${NC}) Обновить статус интерфейсов"
        echo -e "  ${GREEN}5${NC}) Диагностика: netplan status"
        echo -e "  ${MAGENTA}6${NC}) Управление DNS-серверами"
        echo -e "  ${RED}0${NC}) Выход"
        echo
        local choice
        safe_read -p "Ваш выбор [0-6]: " choice || { info "До свидания!"; exit 0; }

        case $choice in
            1)
                select_interface || { safe_read -p "Нажмите Enter..."; continue; }
                if input_ips; then
                    echo
                    info "Будут добавлены на $SELECTED_IFACE:"
                    local ip_addr
                    for ip_addr in "${INPUT_IPS[@]}"; do echo "  - $ip_addr"; done
                    echo
                    local confirm
                    safe_read -p "Применить изменения? (y/N): " confirm || continue
                    if [[ "${confirm,,}" == "y" ]]; then
                        add_ips_to_netplan "$SELECTED_IFACE" "${INPUT_IPS[@]}"
                    else
                        info "Отменено."
                    fi
                fi
                ;;
            2)
                select_interface && remove_ip_from_netplan "$SELECTED_IFACE"
                ;;
            3) show_netplan_config ;;
            4)
                clear 2>/dev/null || printf '\033[2J\033[H'
                show_initial_status
                continue
                ;;
            5)
                header "Диагностика Netplan"
                run_cmd "netplan status" 10 yes netplan status || run_cmd "netplan get" 10 yes netplan get || true
                echo
                run_cmd "systemctl status systemd-networkd" 5 yes systemctl status systemd-networkd --no-pager -l || true
                ;;
            6)
                dns_management
                clear 2>/dev/null || printf '\033[2J\033[H'
                show_initial_status
                continue
                ;;
            0) info "До свидания!"; exit 0 ;;
            *) warn "Некорректный выбор." ;;
        esac
        echo
        safe_read -p "Нажмите Enter для продолжения..." || { info "До свидания!"; exit 0; }
        clear 2>/dev/null || printf '\033[2J\033[H'
        show_initial_status
    done
}

check_cloud_init
main_menu
