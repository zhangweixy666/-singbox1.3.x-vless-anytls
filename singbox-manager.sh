#!/bin/sh
set -eu
umask 077

VERSION="1.14.10"
PREFIX=/usr/local/bin
BIN="$PREFIX/sing-box"
SCRIPT="$PREFIX/singbox-manager.sh"
CFG_DIR=/etc/sing-box
CFG="$CFG_DIR/config.json"
PARAMS="$CFG_DIR/params.env"
CERT_DIR="$CFG_DIR/certs"
CERT="$CERT_DIR/fullchain.pem"
KEY="$CERT_DIR/key.pem"
REALITY_DIR="$CFG_DIR/reality"
LOG_DIR=/var/log/sing-box
LOG="$LOG_DIR/sing-box.log"
SERVICE=sing-box
SERVICE_FILE="/etc/init.d/$SERVICE"
ACME="/root/.acme.sh/acme.sh"
CF_ENV="/root/.config/singbox/cloudflare.env"
# 无 TLS 的 VLESS-WS / VMess-WS 默认只监听 127.0.0.1，仅供 Cloudflare Tunnel 回源。
# 要直接暴露公网时设 WS_LOCAL_ONLY=0（不建议：VLESS 无 TLS 明文可识别，VMess 可被回放检测）。
WS_LOCAL_ONLY=${WS_LOCAL_ONLY:-1}
# acme.sh 固定版本（升级需人工改这两个值；ACME_SHA256 为源码归档 sha256）
ACME_VER=3.1.7
ACME_SHA256=1b674f31aab8844e0ed770d4a5907a777d259f58b476c5f9334cc846832081e7
# 下载超时（秒）
DL_CONNECT_TIMEOUT=10
DL_MAX_TIME=300
# SagerNet/sing-box v1.14.10 官方 release 资产的 SHA-256
SB_SHA256_amd64_glibc=d3d8e6ae8dc5051e69266dbd07e8109e14ef9b612ae73542dfbfe10d65577e91
SB_SHA256_amd64_musl=24a403542634e41096e485a3ecf771a536a809450d31fe1794d41eba38ea4182
SB_SHA256_arm64_glibc=2a169072eb9a7e20f160ca6bc2d41f0ccb9aa5a3430bf2bc1abd8933921f5ab2
SB_SHA256_arm64_musl=a7d6e6d3a77e572735994a3dda96a48f60b454463d2b03a6fa65bf783e3726a1
SB_SHA256_armv7_glibc=3f27284bebf588d4bac7c99935fe907d25fdc4b3feb3053b7fe6e5dd0e712dce
SB_SHA256_armv7_musl=a04db1c769cb57dbde918aa4718ef251ea6bc54870f8f2bb7e8f4b467ff0f7a0

read_line() {
  if [ -t 0 ] || [ -t 1 ]; then
    if IFS= read -r "$@" </dev/tty 2>/dev/null; then
      return 0
    fi
  fi
  IFS= read -r "$@"
}

red() { printf '\033[31m%s\033[0m\n' "$1"; }
green() { printf '\033[32m%s\033[0m\n' "$1"; }
yellow() { printf '\033[33m%s\033[0m\n' "$1"; }
line() { printf '%s\n' '------------------------------------------------------------'; }

root_check() { [ "$(id -u)" = 0 ] || {
  red '请使用 root 运行'
  exit 1
}; }
os_detect() {
  if [ -f /etc/alpine-release ]; then
    OS=alpine
    PM=apk
    INIT=openrc
    MUSL=1
  elif [ -f /etc/debian_version ]; then
    OS=debian
    PM=apt
    INIT=systemd
    MUSL=0
  else
    red '仅支持 Alpine、Debian、Ubuntu'
    exit 1
  fi
  green "系统: $OS / $(uname -m)"
}
arch_detect() {
  case "$(uname -m)" in
    x86_64 | amd64) ARCH=amd64 ;;
    aarch64 | arm64) ARCH=arm64 ;;
    armv7l | armv7) ARCH=armv7 ;;
    *)
      red "不支持架构: $(uname -m)"
      exit 1
      ;;
  esac
  if [ "$MUSL" = 1 ]; then LIBC=musl; else LIBC=glibc; fi
  eval "SB_SHA256=\$SB_SHA256_${ARCH}_${LIBC}"
}
packages() {
  if [ "$PM" = apk ]; then
    apk update
    apk add --no-cache curl ca-certificates tar gzip openssl socat iproute2 procps coreutils python3
    update-ca-certificates >/dev/null 2>&1 || true
  else
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y curl ca-certificates tar gzip openssl socat iproute2 procps python3
  fi
}
# Keep downloads, backups and replacements on the same filesystem. No config generation here.
install_binary() (
  arch_detect
  url="https://github.com/SagerNet/sing-box/releases/download/v$VERSION/sing-box-$VERSION-linux-$ARCH-$LIBC.tar.gz"
  python3 - "$PREFIX" "$BIN" "$SCRIPT" "$0" "$VERSION" "$SB_SHA256" "$url" "$CFG" "$INIT" "$SERVICE" "$DL_CONNECT_TIMEOUT" "$DL_MAX_TIME" <<'PY'
# BEGIN core transaction
import fcntl, hashlib, os, shutil, signal, subprocess, sys, tarfile, tempfile, time
from pathlib import Path


def run(*args, timeout=30):
    return subprocess.run(args, check=True, timeout=timeout, stdout=subprocess.PIPE,
                          stderr=subprocess.DEVNULL, text=True).stdout.strip()


def digest(path):
    h = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            h.update(block)
    return h.hexdigest()


def fetch(work, url, expected, connect, limit):
    archive = work / 'release.tar.gz'
    run('curl', '-fsSL', '--connect-timeout', connect, '--max-time', limit,
        '-o', archive, url, timeout=int(limit) + 10)
    if digest(archive) != expected:
        raise ValueError('安装包 SHA-256 不匹配')
    target = work / 'candidate'
    with tarfile.open(archive, 'r:gz') as tar:
        member, = [f for f in tar if f.isfile() and Path(f.name).name == 'sing-box']
        with tar.extractfile(member) as source, target.open('xb') as output:
            shutil.copyfileobj(source, output, 1024 * 1024)
    archive.unlink()
    target.chmod(0o755)
    return target


def state(init, service):
    if init == 'openrc':
        if not (Path('/etc/init.d') / service).is_file():
            return False
        cmd = ['rc-service', service, 'status']
    else:
        cmd = ['systemctl', 'is-active', service]
    p = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                       text=True, timeout=15, env=dict(os.environ, LC_ALL='C'))
    if p.returncode == 0:
        return True
    if (init == 'openrc' and p.returncode == 3 and 'stopped' in p.stdout) or (
            init != 'openrc' and p.stdout.strip() in ('inactive', 'failed', 'unknown')):
        return False
    raise RuntimeError('无法确认服务状态，请先检查服务')


def running_binary(init, service, binary):
    try:
        if init == 'openrc':
            pid = int(Path('/run', service + '.pid').read_text())
        else:
            pid = int(run('systemctl', 'show', '-p', 'MainPID', '--value', service))
        if pid <= 1:
            return False
        proc = Path('/proc', str(pid))
        if (proc / 'exe').samefile(binary):
            return pid
        if init == 'openrc':
            children = proc / 'task' / str(pid) / 'children'
            if children.exists():
                ids = children.read_text().split()
            else:
                ids = []
                for status in Path('/proc').glob('[0-9]*/status'):
                    try:
                        if ('PPid:\t' + str(pid)) in status.read_text().splitlines():
                            ids.append(status.parent.name)
                    except OSError:
                        continue
            for child in ids:
                try:
                    if Path('/proc', child, 'exe').samefile(binary):
                        return int(child)
                except OSError:
                    continue
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return False


def restart(init, service, binary):
    if init == 'openrc':
        run('rc-service', service, 'restart', timeout=90)
    else:
        run('systemctl', 'restart', service, timeout=120)
    for _ in range(12):
        pid = running_binary(init, service, binary)
        if pid:
            time.sleep(2)
            if state(init, service) and pid == running_binary(init, service, binary):
                return
            break
        time.sleep(0.25)
    raise RuntimeError('未确认目标内核持续运行')


def interrupted(signum, frame):
    raise RuntimeError('收到中断信号')


def upgrade(work, prefix, binary, manager, source, version, expected, url, cfg, init, service, connect, limit):
    candidate = fetch(work, url, expected, connect, limit)
    if run(candidate, 'version').splitlines()[0] != 'sing-box version ' + version:
        raise ValueError('内核版本不符')
    stage = work / 'manager'
    shutil.copyfile(source, stage)
    stage.chmod(0o755)
    run('sh', '-n', stage)
    for path in (binary, manager):
        if path.is_symlink() or (path.exists() and not path.is_file()):
            raise ValueError('非普通文件，拒绝覆盖: ' + str(path))
    active = state(init, service)
    if active and not running_binary(init, service, binary):
        raise RuntimeError('运行进程与受管内核不一致，未替换')
    if cfg.is_file():
        try:
            run(candidate, 'check', '-c', cfg)
        except subprocess.SubprocessError:
            raise RuntimeError('新内核未通过现有配置检查，原文件不变') from None
    elif active or cfg.is_symlink() or cfg.exists():
        raise RuntimeError('配置缺失或路径异常')
    changes = [(dest, src) for dest, src in ((binary, candidate), (manager, stage))
               if not dest.exists() or not os.access(dest, os.X_OK) or digest(dest) != digest(src)]
    aliases = [prefix / n for n in ('sb', 'singbox') if not os.path.lexists(prefix / n)]
    replaced = []
    created = []
    backups = {}
    old = prefix / '.sing-box-previous'
    for dest, src in changes:
        if dest.exists():
            old.mkdir(mode=0o700, exist_ok=True)
            if old.is_symlink() or old.stat().st_uid != os.geteuid() or old.stat().st_mode & 0o022:
                raise RuntimeError('备份目录权限异常')
            saved = old / dest.name
            tmp = work / ('previous-' + dest.name)
            shutil.copy2(dest, tmp)
            if digest(tmp) != digest(dest):
                raise RuntimeError('备份校验失败')
            os.replace(tmp, saved)
            backups[dest] = saved
    if backups:
        print('上一版文件已备份:', old, flush=True)
    signals = (signal.SIGHUP, signal.SIGTERM, signal.SIGINT)
    for sig in signals:
        signal.signal(sig, interrupted)
    try:
        for dest, src in changes:
            replaced.append(dest)
            os.replace(src, dest)
        for path in aliases:
            path.symlink_to(manager)
            created.append(path)
        if binary in replaced and active:
            restart(init, service, binary)
    except BaseException as error:
        for sig in signals:
            signal.signal(sig, signal.SIG_IGN)
        failed = []
        for path in reversed(created):
            try:
                path.unlink()
            except OSError:
                failed.append(path.name)
        for dest in reversed(replaced):
            try:
                if dest in backups:
                    tmp = work / ('restore-' + dest.name)
                    os.link(backups[dest], tmp)
                    os.replace(tmp, dest)
                else:
                    dest.unlink(missing_ok=True)
            except OSError:
                failed.append(dest.name)
        if active and binary in replaced and binary.name not in failed:
            try:
                restart(init, service, binary)
            except Exception:
                failed.append('service')
        if failed:
            raise RuntimeError('回滚未完成: ' + ','.join(failed) + '，请检查 ' + str(old)) from error
        raise RuntimeError('安装未完成，已回滚: ' + str(error)) from error
    finally:
        for sig in signals:
            signal.signal(sig, signal.SIG_DFL)
    print('sing-box', version, 'SHA-256 通过；', '运行中' if active else '未启动（保持原状态）',
          '内核已更换' if binary in replaced else '内核相同，未重启')


def main(args):
    prefix, binary, manager, source, version, expected, url, cfg, *rest = args
    prefix = Path(prefix)
    with (prefix / '.sing-box-upgrade.lock').open('a') as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with tempfile.TemporaryDirectory(dir=prefix, prefix='.sing-box-new-') as work:
            upgrade(Path(work), prefix, Path(binary), Path(manager), Path(source), version,
                    expected, url, Path(cfg), *rest)


if __name__ == '__main__':
    try:
        main(sys.argv[1:])
    except Exception as exc:
        sys.exit('安装/升级失败: ' + str(exc))
# END core transaction
PY
)
ensure_binary() { [ -x "$BIN" ] || install_binary; }

uuid() {
  cat /proc/sys/kernel/random/uuid 2>/dev/null ||
    openssl rand -hex 16 | sed 's/^\(........\)\(....\)\(....\)\(....\)\(.*\)$/\1-\2-\3-\4-\5/'
}
password() { tr -dc 'A-Za-z0-9' </dev/urandom | head -c 32; }
shortid() { openssl rand -hex 8; }
path_norm() { case "$1" in /*) printf '%s' "$1" ;; *) printf '/%s' "$1" ;; esac }
fmt_host() { case "$1" in *:*) printf '[%s]' "$1" ;; *) printf '%s' "$1" ;; esac }
port_check() {
  case "$1" in '' | *[!0-9]*)
    red "端口无效: $1"
    return 1
    ;;
  esac
  [ "$1" -ge 1 ] && [ "$1" -le 65535 ] || {
    red "端口范围无效: $1"
    return 1
  }
}
# Single list of active ports, excluding the node being edited.
check_node_port() {
  port_check "$1" || return 1
  for entry in "ANYTLS:$ANYTLS:$ANYTLS_PORT" "TUIC:$TUIC:$TUIC_PORT" "HY2:$HY2:$HY2_PORT" \
    "VLESS_WS:$VLESS_WS:$VLESS_WS_PORT" "VMESS_WS:$VMESS_WS:$VMESS_WS_PORT" "REALITY:$REALITY:$REALITY_PORT"; do
    case "$entry" in "$2":* | *:0:*) continue ;; esac
    if [ "$1" -eq "${entry##*:}" ]; then
      red "端口 $1 已被占用"
      return 1
    fi
  done
  return 0
}

detect_server() {
  # 优先查询公网出口 IP，失败时回退默认路由源地址 / hostname -i，均不可用则返回失败
  # 注意：回退分支在 NAT 机器上可能拿到内网地址，调用方会提示用户确认。
  _ip=$(curl -4 -fsS --max-time 3 https://api.ipify.org 2>/dev/null)
  [ -n "$_ip" ] || _ip=$(ip -4 route get 1.1.1.1 2>/dev/null | sed -n 's/.* src \([^ ][^ ]*\).*/\1/p' | head -n1)
  [ -n "$_ip" ] || _ip=$(hostname -i 2>/dev/null | awk '{print $1}')
  case "$_ip" in '' | 127.* | ::1 | YOUR_SERVER_IP | 10.* | 192.168.* | 169.254.*) return 1 ;; esac
  printf '%s\n' "$_ip"
}

# 仅在该协议「首次启用」时补齐随机参数；已启用过的协议保留原 UUID/密码，避免只改端口就换密码。
init_protocol_randoms() {
  case "${1:-}" in
    anytls) [ -n "$ANYTLS_PASSWORD" ] || ANYTLS_PASSWORD=$(password) ;;
    tuic)
      [ -n "$TUIC_UUID" ] || TUIC_UUID=$(uuid)
      [ -n "$TUIC_PASSWORD" ] || TUIC_PASSWORD=$(password)
      ;;
    hy2) [ -n "$HY2_PASSWORD" ] || HY2_PASSWORD=$(password) ;;
    vless_ws) [ -n "$VLESS_WS_UUID" ] || VLESS_WS_UUID=$(uuid) ;;
    vmess_ws) [ -n "$VMESS_WS_UUID" ] || VMESS_WS_UUID=$(uuid) ;;
    reality)
      [ -n "$REALITY_UUID" ] || REALITY_UUID=$(uuid)
      [ -n "$REALITY_SHORT_ID" ] || REALITY_SHORT_ID=$(shortid)
      ;;
  esac
}
# apply_config 用：为所有「已启用」协议补齐缺失的随机参数（不动已有值）
ensure_randoms() {
  [ "$ANYTLS" = 1 ] && init_protocol_randoms anytls
  [ "$TUIC" = 1 ] && init_protocol_randoms tuic
  [ "$HY2" = 1 ] && init_protocol_randoms hy2
  [ "$VLESS_WS" = 1 ] && init_protocol_randoms vless_ws
  [ "$VMESS_WS" = 1 ] && init_protocol_randoms vmess_ws
  [ "$REALITY" = 1 ] && init_protocol_randoms reality
  return 0
}

defaults() {
  ANYTLS=0
  ANYTLS_PORT=18443
  ANYTLS_NAME=user
  ANYTLS_PASSWORD=
  TUIC=0
  TUIC_PORT=18444
  TUIC_UUID=
  TUIC_PASSWORD=
  HY2=0
  HY2_PORT=18445
  HY2_PASSWORD=
  VLESS_WS=0
  VLESS_WS_PORT=20008
  VLESS_WS_UUID=
  VLESS_WS_PATH=/ws
  VMESS_WS=0
  VMESS_WS_PORT=20009
  VMESS_WS_UUID=
  VMESS_WS_PATH=/vmess
  REALITY=0
  REALITY_PORT=18446
  REALITY_UUID=
  REALITY_SNI=www.apple.com
  REALITY_SHORT_ID=
  SERVER=
  DOMAIN=
  NODE=sing-box-node
  CERT_MODE=none
}
set_param() {
  case "$1" in
    ANYTLS) ANYTLS=$2 ;; ANYTLS_PORT) ANYTLS_PORT=$2 ;; ANYTLS_NAME) ANYTLS_NAME=$2 ;; ANYTLS_PASSWORD) ANYTLS_PASSWORD=$2 ;;
    TUIC) TUIC=$2 ;; TUIC_PORT) TUIC_PORT=$2 ;; TUIC_UUID) TUIC_UUID=$2 ;; TUIC_PASSWORD) TUIC_PASSWORD=$2 ;;
    HY2) HY2=$2 ;; HY2_PORT) HY2_PORT=$2 ;; HY2_PASSWORD) HY2_PASSWORD=$2 ;;
    VLESS_WS) VLESS_WS=$2 ;; VLESS_WS_PORT) VLESS_WS_PORT=$2 ;; VLESS_WS_UUID) VLESS_WS_UUID=$2 ;; VLESS_WS_PATH) VLESS_WS_PATH=$2 ;;
    VMESS_WS) VMESS_WS=$2 ;; VMESS_WS_PORT) VMESS_WS_PORT=$2 ;; VMESS_WS_UUID) VMESS_WS_UUID=$2 ;; VMESS_WS_PATH) VMESS_WS_PATH=$2 ;;
    REALITY) REALITY=$2 ;; REALITY_PORT) REALITY_PORT=$2 ;; REALITY_UUID) REALITY_UUID=$2 ;; REALITY_SNI) REALITY_SNI=$2 ;; REALITY_SHORT_ID) REALITY_SHORT_ID=$2 ;;
    SERVER) SERVER=$2 ;; DOMAIN) DOMAIN=$2 ;; NODE) NODE=$2 ;; CERT_MODE) CERT_MODE=$2 ;;
  esac
}
load() {
  defaults
  [ -f "$PARAMS" ] || return 0
  while IFS= read -r l || [ -n "$l" ]; do
    case "$l" in '' | '#'*) continue ;; esac
    k=${l%%=*}
    v=${l#*=}
    case "$k" in
      ANYTLS | ANYTLS_PORT | ANYTLS_NAME | ANYTLS_PASSWORD | TUIC | TUIC_PORT | TUIC_UUID | TUIC_PASSWORD | HY2 | HY2_PORT | HY2_PASSWORD | VLESS_WS | VLESS_WS_PORT | VLESS_WS_UUID | VLESS_WS_PATH | VMESS_WS | VMESS_WS_PORT | VMESS_WS_UUID | VMESS_WS_PATH | REALITY | REALITY_PORT | REALITY_UUID | REALITY_SNI | REALITY_SHORT_ID | SERVER | DOMAIN | NODE | CERT_MODE)
        set_param "$k" "$v"
        ;;
    esac
  done <"$PARAMS"
}

save() {
  if [ "$#" = 0 ]; then
    maint_data snapshot || return 1
    record_run save write_params "$PARAMS"
  else
    write_params "$1"
  fi
}
write_params() {
  mkdir -p "$CFG_DIR" || return 1
  tmp="${1:-$PARAMS}.tmp.$$"
  cat >"$tmp" <<EOF || return 1
ANYTLS=$ANYTLS
ANYTLS_PORT=$ANYTLS_PORT
ANYTLS_NAME=$ANYTLS_NAME
ANYTLS_PASSWORD=$ANYTLS_PASSWORD
TUIC=$TUIC
TUIC_PORT=$TUIC_PORT
TUIC_UUID=$TUIC_UUID
TUIC_PASSWORD=$TUIC_PASSWORD
HY2=$HY2
HY2_PORT=$HY2_PORT
HY2_PASSWORD=$HY2_PASSWORD
VLESS_WS=$VLESS_WS
VLESS_WS_PORT=$VLESS_WS_PORT
VLESS_WS_UUID=$VLESS_WS_UUID
VLESS_WS_PATH=$VLESS_WS_PATH
VMESS_WS=$VMESS_WS
VMESS_WS_PORT=$VMESS_WS_PORT
VMESS_WS_UUID=$VMESS_WS_UUID
VMESS_WS_PATH=$VMESS_WS_PATH
REALITY=$REALITY
REALITY_PORT=$REALITY_PORT
REALITY_UUID=$REALITY_UUID
REALITY_SNI=$REALITY_SNI
REALITY_SHORT_ID=$REALITY_SHORT_ID
SERVER=$SERVER
DOMAIN=$DOMAIN
NODE=$NODE
CERT_MODE=$CERT_MODE
EOF
  chmod 600 "$tmp" || return 1
  mv -f "$tmp" "${1:-$PARAMS}" || {
    rm -f "$tmp"
    return 1
  }
}

cert_self() {
  mkdir -p "$CERT_DIR"
  if ! openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -keyout "$KEY.tmp" -out "$CERT.tmp" -subj "/CN=${DOMAIN:-${SERVER:-sing-box}}" >/dev/null 2>&1; then
    rm -f "$KEY.tmp" "$CERT.tmp"
    red '自签证书生成失败'
    return 1
  fi
  chmod 600 "$KEY.tmp"
  chmod 644 "$CERT.tmp"
  mv -f "$KEY.tmp" "$KEY"
  mv -f "$CERT.tmp" "$CERT"
  CERT_MODE=self
  green "自签证书已生成: $CERT"
}
load_cf_token() {
  CF_Token=
  CF_Account_ID=
  CF_Zone_ID=
  [ -r "$CF_ENV" ] || return 0
  while IFS= read -r l || [ -n "$l" ]; do
    case "$l" in '' | '#'*) continue ;; esac
    case "$l" in
      CF_Token=*) CF_Token=${l#CF_Token=} ;;
      CF_Account_ID=*) CF_Account_ID=${l#CF_Account_ID=} ;;
      CF_Zone_ID=*) CF_Zone_ID=${l#CF_Zone_ID=} ;;
    esac
  done <"$CF_ENV"
}
read_secret() {
  prompt=$1
  printf '%s' "$prompt" >&2
  old_stty=$(stty -g 2>/dev/null || true)
  stty -echo 2>/dev/null || true
  IFS= read -r secret || secret=
  [ -n "$old_stty" ] && stty "$old_stty" 2>/dev/null || true
  printf '\n' >&2
  printf '%s' "$secret"
}
save_cf_token() {
  mkdir -p "$(dirname "$CF_ENV")"
  umask 077
  tmp="$CF_ENV.tmp.$$"
  {
    printf 'CF_Token=%s\n' "$CF_Token"
    [ -n "${CF_Account_ID:-}" ] && printf 'CF_Account_ID=%s\n' "$CF_Account_ID"
    [ -n "${CF_Zone_ID:-}" ] && printf 'CF_Zone_ID=%s\n' "$CF_Zone_ID"
  } >"$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$CF_ENV"
}
cert_acme() {
  if [ ! -x "$ACME" ]; then
    # 从固定 tag 的源码归档安装，并校验 SHA-256；不再 curl | sh 执行远端脚本。
    tmp_acme=$(mktemp -d)
    acme_tgz="$tmp_acme/acme.tar.gz"
    acme_url="https://github.com/acmesh-official/acme.sh/archive/refs/tags/$ACME_VER.tar.gz"
    if ! curl --fail --silent --show-error --location --proto '=https' --connect-timeout 5 --max-time 180 \
      "$acme_url" -o "$acme_tgz"; then
      rm -rf "$tmp_acme"
      red "acme.sh $ACME_VER 下载失败: $acme_url"
      return 1
    fi
    actual_acme=$(sha256sum "$acme_tgz" | awk '{print $1}')
    if [ "$actual_acme" != "$ACME_SHA256" ]; then
      rm -rf "$tmp_acme"
      red "acme.sh SHA-256 校验失败: 期望 $ACME_SHA256，实际 $actual_acme"
      return 1
    fi
    tar -xzf "$acme_tgz" -C "$tmp_acme"
    # 不传 --no-cron：由 acme.sh 安装续期任务；--no-profile 不改 root 的 shell 配置。
    if ! sh "$tmp_acme/acme.sh-$ACME_VER/acme.sh" --install --no-profile; then
      rm -rf "$tmp_acme"
      red 'acme.sh 安装失败'
      return 1
    fi
    rm -rf "$tmp_acme"
    [ -x "$ACME" ] || {
      red "acme.sh 安装后未找到: $ACME"
      return 1
    }
  fi
  # 固定版本：关闭 acme.sh 自动升级（升级需人工改 ACME_VER/ACME_SHA256 后重跑）
  if [ -f /root/.acme.sh/account.conf ]; then
    if grep -q '^AUTO_UPGRADE=' /root/.acme.sh/account.conf; then
      sed -i "s/^AUTO_UPGRADE=.*/AUTO_UPGRADE=\"0\"/" /root/.acme.sh/account.conf
    else
      printf "AUTO_UPGRADE=\"0\"\n" >>/root/.acme.sh/account.conf
    fi
  fi
  load_cf_token
  if [ -n "${CF_Token:-}" ]; then
    printf '检测到已保存 Cloudflare API Token，是否重新输入？[y/N]: '
    read_line replace_token || replace_token=n
    case "$replace_token" in
      y | Y)
        CF_Token=$(read_secret '请输入 Cloudflare API Token（不可回显）: ')
        [ -n "$CF_Token" ] || {
          red 'API Token 不能为空'
          return 1
        }
        save_cf_token
        ;;
      *) green "将使用已保存 Token: $CF_ENV" ;;
    esac
  else
    CF_Token=$(read_secret '请输入 Cloudflare API Token（不可回显）: ')
    [ -n "$CF_Token" ] || {
      red 'API Token 不能为空'
      return 1
    }
    save_cf_token
  fi
  # dns_cf 用 API Token 时需要 CF_Account_ID 或 CF_Zone_ID 之一才能定位 zone（官方 wiki）。
  printf 'Cloudflare Account ID [%s]（留空则用已保存值）: ' "${CF_Account_ID:-无}"
  read_line cf_aid || cf_aid=
  [ -n "$cf_aid" ] && CF_Account_ID=$cf_aid
  printf 'Cloudflare Zone ID [%s]（可选，单域名时填它即可）: ' "${CF_Zone_ID:-无}"
  read_line cf_zid || cf_zid=
  [ -n "$cf_zid" ] && CF_Zone_ID=$cf_zid
  if [ -z "$CF_Account_ID" ] && [ -z "$CF_Zone_ID" ]; then
    red '必须提供 CF_Account_ID 或 CF_Zone_ID 之一，否则 dns_cf 无法定位域名'
    save_cf_token
    return 1
  fi
  save_cf_token
  export CF_Token CF_Account_ID CF_Zone_ID
  "$ACME" --set-default-ca --server letsencrypt
  printf '证书域名: '
  read_line DOMAIN
  [ -n "$DOMAIN" ] || {
    red '域名不能为空'
    return 1
  }
  mkdir -p "$CERT_DIR"
  if ! "$ACME" --issue --dns dns_cf -d "$DOMAIN"; then
    red '证书签发失败，未部署任何文件'
    return 1
  fi
  if ! "$ACME" --install-cert -d "$DOMAIN" --key-file "$KEY" --fullchain-file "$CERT" --reloadcmd "$SCRIPT restart >/dev/null 2>&1 || true"; then
    red '证书部署失败'
    return 1
  fi
  chmod 600 "$KEY"
  chmod 644 "$CERT"
  CERT_MODE=acme
  DOMAIN=$DOMAIN
  save
  cron_enable
  green "证书已部署: $CERT"
}
cron_enable() {
  if [ "$INIT" = openrc ]; then
    rc-service crond start >/dev/null 2>&1 || true
    rc-update add crond default >/dev/null 2>&1 || true
  fi
}
cert_exists() { [ -s "$CERT" ] && [ -s "$KEY" ]; }
cert_info() {
  line
  if cert_exists; then
    openssl x509 -in "$CERT" -noout -subject -issuer -serial -dates 2>/dev/null || true
    printf '证书: %s\n私钥: %s\n模式: %s\n' "$CERT" "$KEY" "$CERT_MODE"
  else yellow '当前没有证书'; fi
}
cert_delete() {
  cert_info
  load
  if [ "$ANYTLS$TUIC$HY2" != 000 ]; then
    red 'AnyTLS / TUIC / Hysteria2 正在使用该证书，请先关闭这些节点再删除证书'
    return 1
  fi
  printf '确认删除证书和私钥? [y/N]: '
  read_line a || a=
  case "$a" in
    y | Y)
      rm -f "$CERT" "$KEY"
      CERT_MODE=none
      save
      green '证书已删除'
      ;;
    *) yellow '已取消' ;;
  esac
  return 0
}
require_cert() { if ! cert_exists; then
  yellow '该节点需要证书，请先申请或生成证书'
  cert_menu
  cert_exists || {
    red '未配置证书'
    return 1
  }
fi; }

reality_keys() {
  ensure_binary
  mkdir -p "$REALITY_DIR"
  if [ ! -s "$REALITY_DIR/private.key" ] || [ ! -s "$REALITY_DIR/public.key" ]; then
    out=$("$BIN" generate reality-keypair)
    printf '%s\n' "$out" | sed -n 's/^PrivateKey:[[:space:]]*//p' | head -n1 >"$REALITY_DIR/private.key"
    printf '%s\n' "$out" | sed -n 's/^PublicKey:[[:space:]]*//p' | head -n1 >"$REALITY_DIR/public.key"
    chmod 600 "$REALITY_DIR"/*
  fi
  [ -n "$REALITY_SHORT_ID" ] || REALITY_SHORT_ID=$(shortid)
}

ask_set() {
  _var="$1"
  _prompt="$2"
  _default="$3"
  printf '%s' "$_prompt"
  read_line _ans || _ans=
  if [ -n "$_ans" ]; then set_param "$_var" "$_ans"; else set_param "$_var" "$_default"; fi
}

ensure_common() {
  load
  ensure_binary || return 1
  if [ -z "$SERVER" ]; then
    if _ip=$(detect_server); then SERVER=$_ip; else SERVER=YOUR_SERVER_IP; fi
    ask_set SERVER "服务器IP/域名 [$SERVER]: " "$SERVER"
  fi
  [ -n "$NODE" ] || NODE=sing-box-node
}

# 服务是否在运行（OpenRC / systemd）
service_alive() {
  if [ "$INIT" = openrc ]; then
    rc-service sing-box status >/dev/null 2>&1
  else
    [ "$(systemctl is-active sing-box 2>/dev/null || true)" = active ]
  fi
}

# 停止服务并在全部节点关闭/删除时取消开机自启
service_disable() {
  if [ "$INIT" = openrc ]; then
    rc-service sing-box stop >/dev/null 2>&1 || return 1
    rc-update del sing-box default >/dev/null 2>&1 || return 1
  else
    systemctl disable sing-box >/dev/null 2>&1 || return 1
    systemctl stop sing-box >/dev/null 2>&1 || return 1
  fi
  return 0
}

# 保留提交前快照，直到重启和存活检查均通过。
snapshot_file() {
  if [ -f "$1" ]; then
    cp -p "$1" "$2" && cmp -s "$1" "$2"
  else
    [ ! -e "$1" ] && [ ! -L "$1" ]
  fi
}
restore_file() {
  if [ -f "$2" ]; then
    cp -p "$2" "$2.restore" && mv -f "$2.restore" "$1"
  else
    rm -f "$1"
  fi
}
maint_paths() {
  store=$CFG_DIR/.manager-history
  active=$CFG
  state=$PARAMS
}
check_local() {
  [ -x "$BIN" ] || {
    red '缺少 sing-box'
    return 1
  }
  "$BIN" version || return 1
  "$BIN" check -c "$CFG" >/dev/null 2>&1 || {
    red '配置校验失败'
    return 1
  }
  service_alive || {
    red 'sing-box 未运行'
    return 1
  }
  green '配置有效，服务运行中'
}
restore_version() {
  txn=$(mktemp -d "$CFG_DIR/.apply.XXXXXX") || return 1
  if ! maint_data stage "$1" "$txn" || ! mv "$txn/config" "$txn/new.json" || ! mv "$txn/state" "$txn/new.env" || ! "$BIN" check -c "$txn/new.json"; then
    rm -rf "$txn"
    red '快照配置无效'
    return 1
  fi
  commit_config || return 1
  load
}
# BEGIN shared maintenance (sync: python3 tools/sync.py)
# The two release scripts must remain self-contained.
maint_data() {
  maint_paths
  python3 - "$store" "$active" "$state" "$@" <<'PY'
import datetime, hashlib, json, re, shutil, sys, tempfile
from pathlib import Path
root, active, state = map(Path, sys.argv[1:4])
op, *args = sys.argv[4:]
pattern = re.compile(r'[0-9]{8}T[0-9]{12}Z')
def stamp():
    return datetime.datetime.now(datetime.timezone.utc).strftime('%Y%m%dT%H%M%S%fZ')
def digest(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()
def pair(d):
    return [digest(d / k) for k in ('config', 'state')]
def history():
    if not root.exists(): return []
    return sorted((p for p in root.iterdir() if pattern.fullmatch(p.name) and not p.is_symlink() and p.is_dir()), reverse=True)
def checked(key):
    if not pattern.fullmatch(key): raise ValueError
    d = root / key
    if d.is_symlink() or any((d / k).is_symlink() for k in ('config','state','sha256')): raise ValueError
    if pair(d) != json.loads((d / 'sha256').read_text()): raise ValueError
    return d
def fields(p):
    if not p.is_file(): return {}
    data = {}
    for line in p.read_text().splitlines():
        k, eq, v = line.partition('=')
        if eq and re.fullmatch('[A-Z][A-Z0-9_]{0,48}',k): data[k]=v
    return data
def preview(config, params):
    a,b=fields(state), fields(params)
    changed=sorted(k for k in a.keys() | b.keys() if a.get(k)!=b.get(k))
    print('参数变化（仅字段名）: '+(', '.join(changed) or '无'))
    print('配置内容: '+('不变' if active.is_file() and digest(active)==digest(config) else '新增或改变'))
def run():
    if root.is_symlink(): raise ValueError
    if op in ('snapshot','event'):
        root.mkdir(parents=True, exist_ok=True, mode=0o700)
        root.chmod(0o700)
    if op=='snapshot':
        if not active.is_file() or not state.is_file(): return
        h=history(); hashes=[digest(active),digest(state)]
        if h:
            try:
                if pair(checked(h[0].name))==hashes: return
            except (ValueError,OSError): pass
        tmp=Path(tempfile.mkdtemp(dir=root))
        try:
            for src,name in ((active,'config'),(state,'state')):
                shutil.copyfile(src,tmp/name); (tmp/name).chmod(0o600)
            if pair(tmp)!=hashes: raise ValueError
            (tmp/'sha256').write_text(json.dumps(hashes))
            tmp.rename(root/stamp())
        finally:
            if tmp.exists(): shutil.rmtree(tmp)
        for d in history()[10:]: shutil.rmtree(d)
    elif op=='history':
        h=history()
        for d in h: print(d.name)
        if not h: print('暂无历史快照')
    elif op=='preview':
        d=checked(args[0]); preview(d/'config',d/'state')
    elif op=='changes': preview(*map(Path,args))
    elif op=='stage':
        d=checked(args[0]); out=Path(args[1])
        for k in ('config','state'): shutil.copyfile(d/k,out/k)
        if pair(out)!=pair(d): raise ValueError
    elif op=='event':
        if args[0] not in ('apply','restore','configure','backup','disable','login','reset','restart','save','delete','start','stop') or args[1] not in ('ok','failed'): raise ValueError
        p=root/'operations.log'
        if p.is_symlink(): raise ValueError
        if p.exists() and p.stat().st_size>131072: p.replace(root/'operations.log.1')
        with p.open('a') as f: f.write(stamp()+' '+' '.join(args)+'\n')
    elif op=='audit':
        p=root/'operations.log'
        if p.is_symlink(): raise ValueError
        print(''.join(p.read_text().splitlines(True)[-50:]) if p.exists() else '暂无操作日志')
    else: raise ValueError
try: run()
except (OSError,ValueError,IndexError,TypeError):
    sys.exit('维护操作失败：请检查快照 ID、完整性和目录权限')
PY
}
record_result() {
  if [ "$2" = 0 ]; then result=ok; else result=failed; fi
  maint_data event "$1" "$result" || yellow '操作日志写入失败'
  return "$2"
}
record_run() {
  if run_action "$@"; then record_result "$1" 0; else record_result "$1" "$?"; fi
}
run_action() {
  shift
  "$@"
}
manual_backup() {
  maint_paths
  [ -s "$active" ] && [ -s "$state" ] || {
    red '配置或参数缺失'
    return 1
  }
  maint_data snapshot && maint_data history
}
maintenance() {
  case "$1" in
    history | audit) maint_data "$1" ;;
    backup) record_run backup manual_backup ;;
    preview) maint_data preview "${2:-}" ;;
    restore)
      maint_data preview "${2:-}" || return 1
      [ "${3:-}" = --yes ] || {
        yellow '确认恢复请在 ID 后加 --yes'
        return 2
      }
      record_run restore restore_version "$2"
      ;;
    doctor)
      missing=0
      for dep in python3 cmp mktemp; do
        if command -v "$dep" >/dev/null 2>&1; then printf 'OK %s\n' "$dep"; else
          red "缺少 $dep"
          missing=1
        fi
      done
      maint_paths
      for target in "$active" "$state"; do
        if [ -s "$target" ]; then printf 'OK %s\n' "$target"; else
          red "缺少 $target"
          missing=1
        fi
      done
      check_local || missing=1
      return "$missing"
      ;;
    *) return 2 ;;
  esac
}
maintenance_menu() {
  printf '%s\n' '1) 自检 2) 创建快照 3) 历史 4) 预览 5) 恢复 6) 操作日志 0) 返回'
  option=
  sid=
  answer=
  read_line option || return 1
  case "$option" in
    1) maintenance doctor ;; 2) maintenance backup ;; 3) maintenance history ;; 6) maintenance audit ;;
    4 | 5)
      maintenance history || return 1
      printf '快照 ID: '
      read_line sid || return 1
      maintenance preview "$sid" || return 1
      [ "$option" = 5 ] || return 0
      printf '输入 RESTORE 确认恢复: '
      read_line answer || return 1
      [ "$answer" = RESTORE ] || return 1
      maintenance restore "$sid" --yes
      ;;
    *) return 0 ;;
  esac
}
# END shared maintenance

apply_config() { record_run apply prepare_config; }
prepare_config() {
  ensure_randoms || return 1
  mkdir -p "$CFG_DIR" || return 1
  txn=$(mktemp -d "$CFG_DIR/.apply.XXXXXX") || return 1
  if ! generate_config "$txn/new.json" || ! save "$txn/new.env"; then
    rm -rf "$txn"
    red '准备新配置失败'
    return 1
  fi
  commit_config
}
commit_config() {
  if ! maint_data changes "$txn/new.json" "$txn/new.env" || ! maint_data snapshot; then
    rm -rf "$txn"
    red '无法创建历史快照，已取消'
    return 1
  fi
  if ! snapshot_file "$CFG" "$txn/old.json" || ! snapshot_file "$PARAMS" "$txn/old.env"; then
    red '备份失败，未替换配置'
    rm -rf "$txn"
    return 1
  fi
  was_running=0
  if service_alive; then was_running=1; fi
  if ! service_create; then
    red '服务注册失败，未替换配置'
    rm -rf "$txn"
    return 1
  fi
  attempted=0
  if mv -f "$txn/new.json" "$CFG" && mv -f "$txn/new.env" "$PARAMS"; then
    attempted=1
    if service_restart; then
      rm -rf "$txn"
      green '配置已应用'
      return 0
    fi
  fi
  recover_config
}
recover_config() {
  failed=0
  restore_file "$CFG" "$txn/old.json" || failed=1
  restore_file "$PARAMS" "$txn/old.env" || failed=1
  if [ "$attempted" = 1 ] && [ "$failed" = 0 ]; then
    if [ "$was_running" = 1 ]; then
      service_restart || failed=1
    elif [ "$INIT" = openrc ]; then
      rc-service sing-box stop >/dev/null 2>&1 || failed=1
    else
      systemctl stop sing-box || failed=1
    fi
  fi
  if [ "$failed" = 0 ]; then
    rm -rf "$txn"
    red '应用失败，已恢复原配置和参数'
  else
    red "应用失败，恢复未完成，请检查服务；备份保留在 $txn"
  fi
  return 1
}

status_nodes() {
  load
  line
  printf '当前节点状态:\n'
  printf '服务器: %s | 域名/SNI: %s | 节点名: %s\n' "${SERVER:-未设置}" "${DOMAIN:-未设置}" "$NODE"
  if [ "$ANYTLS" = 1 ]; then printf 'AnyTLS        : 开启  端口 %s\n' "$ANYTLS_PORT"; else printf 'AnyTLS        : 关闭\n'; fi
  if [ "$TUIC" = 1 ]; then printf 'TUIC          : 开启  端口 %s\n' "$TUIC_PORT"; else printf 'TUIC          : 关闭\n'; fi
  if [ "$HY2" = 1 ]; then printf 'Hysteria2     : 开启  端口 %s\n' "$HY2_PORT"; else printf 'Hysteria2     : 关闭\n'; fi
  if [ "$VLESS_WS" = 1 ]; then printf 'VLESS+WS      : 开启  端口 %s  path %s\n' "$VLESS_WS_PORT" "$VLESS_WS_PATH"; else printf 'VLESS+WS      : 关闭\n'; fi
  if [ "$VMESS_WS" = 1 ]; then printf 'VMess+WS      : 开启  端口 %s  path %s\n' "$VMESS_WS_PORT" "$VMESS_WS_PATH"; else printf 'VMess+WS      : 关闭\n'; fi
  if [ "$REALITY" = 1 ]; then printf 'VLESS+Reality : 开启  端口 %s  sni %s\n' "$REALITY_PORT" "$REALITY_SNI"; else printf 'VLESS+Reality : 关闭\n'; fi
}

set_common() {
  load
  [ -n "$SERVER" ] || SERVER=$(detect_server 2>/dev/null || true)
  [ -n "$SERVER" ] || SERVER=YOUR_SERVER_IP
  ask_set SERVER "服务器IP/域名 [$SERVER]: " "$SERVER"
  ask_set NODE "节点名称 [$NODE]: " "$NODE"
  ask_set DOMAIN "证书域名/SNI [$DOMAIN]: " "$DOMAIN"
  save || return 1
  green '公共参数已保存'
}

begin_node() {
  ensure_common || return 1
  case "$1" in anytls | tuic | hy2) require_cert || return 1 ;; esac
  init_protocol_randoms "$1"
}
finish_node() {
  set_param "$1" 1
  apply_config || return 1
  show_one_link "$2"
}
cfg_anytls() {
  begin_node anytls || return 1
  ask_set ANYTLS_PORT "AnyTLS端口 [$ANYTLS_PORT]: " "$ANYTLS_PORT"
  check_node_port "$ANYTLS_PORT" ANYTLS || return 1
  ask_set ANYTLS_NAME "AnyTLS用户名 [$ANYTLS_NAME]: " "$ANYTLS_NAME"
  ask_set ANYTLS_PASSWORD "AnyTLS密码（留空保留当前值） [$ANYTLS_PASSWORD]: " "$ANYTLS_PASSWORD"
  finish_node ANYTLS anytls
}
cfg_tuic() {
  begin_node tuic || return 1
  ask_set TUIC_PORT "TUIC端口 [$TUIC_PORT]: " "$TUIC_PORT"
  check_node_port "$TUIC_PORT" TUIC || return 1
  ask_set TUIC_UUID "TUIC UUID（留空保留当前值） [$TUIC_UUID]: " "$TUIC_UUID"
  ask_set TUIC_PASSWORD "TUIC密码（留空保留当前值） [$TUIC_PASSWORD]: " "$TUIC_PASSWORD"
  finish_node TUIC tuic
}
cfg_hy2() {
  begin_node hy2 || return 1
  ask_set HY2_PORT "Hysteria2端口 [$HY2_PORT]: " "$HY2_PORT"
  check_node_port "$HY2_PORT" HY2 || return 1
  ask_set HY2_PASSWORD "Hysteria2密码（留空保留当前值） [$HY2_PASSWORD]: " "$HY2_PASSWORD"
  finish_node HY2 hy2
}
cfg_vless_ws() {
  begin_node vless_ws || return 1
  ask_set VLESS_WS_PORT "VLESS WS端口 [$VLESS_WS_PORT]: " "$VLESS_WS_PORT"
  check_node_port "$VLESS_WS_PORT" VLESS_WS || return 1
  ask_set VLESS_WS_UUID "VLESS WS UUID（留空保留当前值） [$VLESS_WS_UUID]: " "$VLESS_WS_UUID"
  ask_set VLESS_WS_PATH "WS路径 [$VLESS_WS_PATH]: " "$VLESS_WS_PATH"
  VLESS_WS_PATH=$(path_norm "$VLESS_WS_PATH")
  finish_node VLESS_WS vless_ws
}
cfg_vmess_ws() {
  begin_node vmess_ws || return 1
  ask_set VMESS_WS_PORT "VMess WS端口 [$VMESS_WS_PORT]: " "$VMESS_WS_PORT"
  check_node_port "$VMESS_WS_PORT" VMESS_WS || return 1
  ask_set VMESS_WS_UUID "VMess WS UUID（留空保留当前值） [$VMESS_WS_UUID]: " "$VMESS_WS_UUID"
  ask_set VMESS_WS_PATH "VMess WS路径 [$VMESS_WS_PATH]: " "$VMESS_WS_PATH"
  VMESS_WS_PATH=$(path_norm "$VMESS_WS_PATH")
  finish_node VMESS_WS vmess_ws
}
cfg_reality() {
  begin_node reality || return 1
  ask_set REALITY_PORT "Reality端口 [$REALITY_PORT]: " "$REALITY_PORT"
  check_node_port "$REALITY_PORT" REALITY || return 1
  ask_set REALITY_UUID "Reality UUID（留空保留当前值） [$REALITY_UUID]: " "$REALITY_UUID"
  ask_set REALITY_SNI "Reality SNI [$REALITY_SNI]: " "$REALITY_SNI"
  reality_keys || return 1
  finish_node REALITY reality
}

regen_random_current() {
  load
  [ "$ANYTLS" = 1 ] && ANYTLS_PASSWORD=$(password)
  [ "$TUIC" = 1 ] && TUIC_UUID=$(uuid) && TUIC_PASSWORD=$(password)
  [ "$HY2" = 1 ] && HY2_PASSWORD=$(password)
  [ "$VLESS_WS" = 1 ] && VLESS_WS_UUID=$(uuid)
  [ "$VMESS_WS" = 1 ] && VMESS_WS_UUID=$(uuid)
  if [ "$REALITY" = 1 ]; then
    REALITY_UUID=$(uuid)
    REALITY_SHORT_ID=$(shortid)
  fi
  if [ "$REALITY" = 1 ]; then reality_keys || return 1; fi
  apply_config || return 1
  green '已为当前启用协议重置随机参数'
  yellow '注意：客户端旧链接已失效，请使用下面新生成的链接'
  links
}

disable_node() { record_run disable do_disable_node; }
do_disable_node() {
  load
  status_nodes
  printf '关闭哪个节点?\n1) AnyTLS\n2) TUIC\n3) Hysteria2\n4) VLESS+WS\n5) VMess+WS\n6) VLESS+Reality\n0) 返回\n选择: '
  c=
  read_line c || return
  case "$c" in
    1) ANYTLS=0 ;;
    2) TUIC=0 ;;
    3) HY2=0 ;;
    4) VLESS_WS=0 ;;
    5) VMESS_WS=0 ;;
    6) REALITY=0 ;;
    0) return ;;
    *)
      yellow '无效选项'
      return
      ;;
  esac
  if [ "$ANYTLS$TUIC$HY2$VLESS_WS$VMESS_WS$REALITY" = 000000 ]; then
    maint_data snapshot || return 1
    service_disable || {
      red '停止服务或取消自启失败'
      return 1
    }
    write_params "$PARAMS" || return 1
    rm -f "$CFG" || return 1
    green '全部节点已关闭'
    return
  fi
  apply_config || return 1
  green '节点已关闭并应用'
}

generate_config() {
  TMP=$1
  mkdir -p "$CFG_DIR" "$LOG_DIR" || return 1
  [ "$ANYTLS$TUIC$HY2$VLESS_WS$VMESS_WS$REALITY" != 000000 ] || {
    red '没有启用节点'
    return 1
  }
  ws_listen=127.0.0.1
  [ "$WS_LOCAL_ONLY" = 0 ] && ws_listen=::
  LOG="$LOG" CERT="$CERT" KEY="$KEY" REALITY_DIR="$REALITY_DIR" WS_LISTEN="$ws_listen" \
    ANYTLS="$ANYTLS" ANYTLS_PORT="$ANYTLS_PORT" ANYTLS_NAME="$ANYTLS_NAME" ANYTLS_PASSWORD="$ANYTLS_PASSWORD" \
    TUIC="$TUIC" TUIC_PORT="$TUIC_PORT" TUIC_UUID="$TUIC_UUID" TUIC_PASSWORD="$TUIC_PASSWORD" \
    HY2="$HY2" HY2_PORT="$HY2_PORT" HY2_PASSWORD="$HY2_PASSWORD" \
    VLESS_WS="$VLESS_WS" VLESS_WS_PORT="$VLESS_WS_PORT" VLESS_WS_UUID="$VLESS_WS_UUID" VLESS_WS_PATH="$VLESS_WS_PATH" \
    VMESS_WS="$VMESS_WS" VMESS_WS_PORT="$VMESS_WS_PORT" VMESS_WS_UUID="$VMESS_WS_UUID" VMESS_WS_PATH="$VMESS_WS_PATH" \
    REALITY="$REALITY" REALITY_PORT="$REALITY_PORT" REALITY_UUID="$REALITY_UUID" REALITY_SNI="$REALITY_SNI" REALITY_SHORT_ID="$REALITY_SHORT_ID" \
    python3 - "$TMP" <<'PY' || return 1
import json, os, pathlib, sys
out = pathlib.Path(sys.argv[1])
def env(name):
    return os.environ.get(name, '')
def enabled(name):
    return env(name) == '1'
def port(name):
    return int(env(name))
config = {
    'log': {'level': 'info', 'timestamp': True, 'output': env('LOG')},
    'inbounds': [],
    'outbounds': [{'type': 'direct', 'tag': 'direct'}],
    'route': {'final': 'direct'},
}
if enabled('VLESS_WS'):
    config['inbounds'].append({
        'type': 'vless', 'tag': 'ws-in', 'listen': env('WS_LISTEN'), 'listen_port': port('VLESS_WS_PORT'),
        'users': [{'uuid': env('VLESS_WS_UUID')}],
        'transport': {'type': 'ws', 'path': env('VLESS_WS_PATH'), 'early_data_header_name': 'Sec-WebSocket-Protocol'},
    })
if enabled('VMESS_WS'):
    config['inbounds'].append({
        'type': 'vmess', 'tag': 'vmess-in', 'listen': env('WS_LISTEN'), 'listen_port': port('VMESS_WS_PORT'),
        'users': [{'name': 'user', 'uuid': env('VMESS_WS_UUID'), 'alterId': 0}],
        'transport': {'type': 'ws', 'path': env('VMESS_WS_PATH'), 'early_data_header_name': 'Sec-WebSocket-Protocol'},
    })
if enabled('REALITY'):
    private_key = pathlib.Path(env('REALITY_DIR')) / 'private.key'
    config['inbounds'].append({
        'type': 'vless', 'tag': 'reality-in', 'listen': '::', 'listen_port': port('REALITY_PORT'),
        'users': [{'uuid': env('REALITY_UUID'), 'flow': 'xtls-rprx-vision'}],
        'tls': {'enabled': True, 'server_name': env('REALITY_SNI'), 'reality': {'enabled': True, 'handshake': {'server': env('REALITY_SNI'), 'server_port': 443}, 'private_key': private_key.read_text().strip(), 'short_id': [env('REALITY_SHORT_ID')]}},
    })
if enabled('ANYTLS'):
    config['inbounds'].append({
        'type': 'anytls', 'tag': 'anytls-in', 'listen': '::', 'listen_port': port('ANYTLS_PORT'),
        'users': [{'name': env('ANYTLS_NAME'), 'password': env('ANYTLS_PASSWORD')}],
        'tls': {'enabled': True, 'certificate_path': env('CERT'), 'key_path': env('KEY')},
    })
if enabled('HY2'):
    config['inbounds'].append({
        'type': 'hysteria2', 'tag': 'hy2-in', 'listen': '::', 'listen_port': port('HY2_PORT'),
        'obfs': {'type': 'salamander', 'password': env('HY2_PASSWORD')},
        'users': [{'name': 'user', 'password': env('HY2_PASSWORD')}],
        'tls': {'enabled': True, 'alpn': ['h3'], 'certificate_path': env('CERT'), 'key_path': env('KEY')},
    })
if enabled('TUIC'):
    config['inbounds'].append({
        'type': 'tuic', 'tag': 'tuic-in', 'listen': '::', 'listen_port': port('TUIC_PORT'),
        'users': [{'name': 'user', 'uuid': env('TUIC_UUID'), 'password': env('TUIC_PASSWORD')}],
        'congestion_control': 'bbr', 'auth_timeout': '3s', 'zero_rtt_handshake': False, 'heartbeat': '10s',
        'tls': {'enabled': True, 'alpn': ['h3'], 'certificate_path': env('CERT'), 'key_path': env('KEY')},
    })
out.write_text(json.dumps(config, ensure_ascii=True, indent=2) + '\n')
PY
  if ! "$BIN" check -c "$TMP"; then
    rm -f "$TMP"
    red '配置校验失败，未应用（原配置保持不变）'
    return 1
  fi
  chmod 600 "$TMP" || return 1
}

service_create() {
  if [ "$INIT" = openrc ]; then
    mkdir -p "$LOG_DIR" || return 1
    chmod 755 "$LOG_DIR" || return 1
    cat >"$SERVICE_FILE" <<EOF || return 1
#!/sbin/openrc-run
name="sing-box"
description="sing-box server"
supervisor=supervise-daemon
command="$BIN"
command_args="run -c $CFG"
command_background="yes"
pidfile="/run/sing-box.pid"
output_log="$LOG"
error_log="$LOG"
respawn_delay=5
respawn_max=0
start_pre(){ $BIN check -c $CFG; }
depend(){ need net; after firewall; }
EOF
    chmod 755 "$SERVICE_FILE" || return 1
    rc-update add sing-box default >/dev/null 2>&1 || return 1
  else
    cat >/etc/systemd/system/sing-box.service <<EOF || return 1
[Unit]
Description=sing-box
After=network-online.target
[Service]
ExecStart=$BIN run -c $CFG
ExecStartPre=$BIN check -c $CFG
Restart=always
[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload || return 1
    systemctl enable sing-box >/dev/null 2>&1 || return 1
  fi
}
service_restart() { record_run restart do_service_restart; }
do_service_restart() {
  [ -f "$CFG" ] || {
    red '配置不存在'
    return 1
  }
  if [ "$INIT" = openrc ]; then
    rc-service sing-box restart || {
      red 'OpenRC 重启失败'
      return 1
    }
  else
    systemctl restart sing-box || {
      red 'systemd 重启失败'
      return 1
    }
  fi
  sleep 1
  service_alive || {
    red "服务未运行，请检查 $LOG"
    return 1
  }
  green 'sing-box 已重启并通过存活检查'
}

# 统一的链接生成：$1 为协议名，向 stdout 打印该协议的分享链接（未启用则不输出）
make_link() {
  case "$1" in
    anytls) printf 'anytls://%s:%s@%s:%s/?sni=%s#%s-anytls\n' "$ANYTLS_NAME" "$ANYTLS_PASSWORD" "$(fmt_host "$host")" "$ANYTLS_PORT" "$DOMAIN" "$NODE" ;;
    tuic) printf 'tuic://%s:%s@%s:%s?alpn=h3&congestion_control=bbr&congestion_controller=bbr&sni=%s&udp_relay_mode=native&version=5#%s-tuic\n' "$TUIC_UUID" "$TUIC_PASSWORD" "$(fmt_host "$host")" "$TUIC_PORT" "$DOMAIN" "$NODE" ;;
    hy2) printf 'hysteria2://%s@%s:%s/?obfs=salamander&obfs-password=%s&sni=%s#%s-hy2\n' "$HY2_PASSWORD" "$(fmt_host "$host")" "$HY2_PORT" "$HY2_PASSWORD" "$DOMAIN" "$NODE" ;;
    vless_ws) printf 'vless://%s@%s:%s?encryption=none&security=none&type=ws&path=%s#%s-vless-ws\n' "$VLESS_WS_UUID" "$(fmt_host "$host")" "$VLESS_WS_PORT" "$(printf '%s' "$VLESS_WS_PATH" | sed 's#/#%2F#g')" "$NODE" ;;
    vmess_ws) vmess_link ;;
    reality) [ -s "$REALITY_DIR/public.key" ] && printf 'vless://%s@%s:%s?encryption=none&security=reality&sni=%s&fp=chrome&pbk=%s&sid=%s&type=tcp&flow=xtls-rprx-vision#%s-reality\n' "$REALITY_UUID" "$(fmt_host "$host")" "$REALITY_PORT" "$REALITY_SNI" "$(cat "$REALITY_DIR/public.key")" "$REALITY_SHORT_ID" "$NODE" ;;
  esac
  return 0
}

# VMess 分享链接（v2rayN 格式）：base64(JSON {v,ps,add,port,id,aid,net,type,host,path,tls})
vmess_link() {
  json=$(printf '{"v":"2","ps":"%s-vmess-ws","add":"%s","port":"%s","id":"%s","aid":"0","net":"ws","type":"none","host":"","path":"%s","tls":""}' \
    "$NODE" "$host" "$VMESS_WS_PORT" "$VMESS_WS_UUID" "$VMESS_WS_PATH")
  printf 'vmess://%s\n' "$(printf '%s' "$json" | base64 | tr -d '\n')"
}

manual_one() {
  host=${SERVER:-YOUR_SERVER_IP}
  case "$1" in
    anytls)
      [ "$ANYTLS" = 1 ] || return 0
      printf 'AnyTLS 手填参数\n地址: %s\n端口: %s\n密码: %s\nSNI: %s\n' "$host" "$ANYTLS_PORT" "$ANYTLS_PASSWORD" "$DOMAIN"
      ;;
    tuic)
      [ "$TUIC" = 1 ] || return 0
      printf 'TUIC 手填参数\n地址: %s\n端口: %s\nUUID: %s\n密码: %s\nSNI: %s\nALPN: h3\ncongestion_control: bbr\ncongestion_controller: bbr\nudp_relay_mode: native\nversion: 5\n' "$(fmt_host "$host")" "$TUIC_PORT" "$TUIC_UUID" "$TUIC_PASSWORD" "$DOMAIN"
      ;;
    hy2)
      [ "$HY2" = 1 ] || return 0
      printf 'Hysteria2 手填参数\n地址: %s\n端口: %s\n密码: %s\nobfs: salamander\nobfs-password: %s\nsni: %s\n' "$(fmt_host "$host")" "$HY2_PORT" "$HY2_PASSWORD" "$HY2_PASSWORD" "$DOMAIN"
      ;;
    vless_ws)
      [ "$VLESS_WS" = 1 ] || return 0
      printf 'VLESS+WS 手填参数\n地址: %s\n端口: %s\nUUID: %s\n传输: ws\n路径: %s\nTLS: false\n' "$host" "$VLESS_WS_PORT" "$VLESS_WS_UUID" "$VLESS_WS_PATH"
      ;;
    vmess_ws)
      [ "$VMESS_WS" = 1 ] || return 0
      printf 'VMess+WS 手填参数\n地址: %s\n端口: %s\nUUID: %s\nalterId: 0\n传输: ws\n路径: %s\nTLS: false\n' "$host" "$VMESS_WS_PORT" "$VMESS_WS_UUID" "$VMESS_WS_PATH"
      ;;
    reality)
      [ "$REALITY" = 1 ] || return 0
      printf 'Reality 手填参数\n地址: %s\n端口: %s\nUUID: %s\nSNI: %s\nPublicKey: %s\nShortID: %s\nFlow: xtls-rprx-vision\n' "$host" "$REALITY_PORT" "$REALITY_UUID" "$REALITY_SNI" "$(cat "$REALITY_DIR/public.key")" "$REALITY_SHORT_ID"
      ;;
  esac
  return 0
}
show_one_link() {
  load
  host=${SERVER:-YOUR_SERVER_IP}
  printf '\n节点链接:\n'
  case "$1" in
    anytls) [ "$ANYTLS" = 1 ] || return 0 ;;
    tuic) [ "$TUIC" = 1 ] || return 0 ;;
    hy2) [ "$HY2" = 1 ] || return 0 ;;
    vless_ws) [ "$VLESS_WS" = 1 ] || return 0 ;;
    vmess_ws) [ "$VMESS_WS" = 1 ] || return 0 ;;
    reality) [ "$REALITY" = 1 ] || return 0 ;;
    *) return 1 ;;
  esac
  make_link "$1"
  manual_one "$1"
}
links() {
  load
  host=${SERVER:-YOUR_SERVER_IP}
  printf '\n已启用节点链接:\n'
  [ "$ANYTLS" = 1 ] && make_link anytls
  [ "$TUIC" = 1 ] && make_link tuic
  [ "$HY2" = 1 ] && make_link hy2
  [ "$VLESS_WS" = 1 ] && make_link vless_ws
  [ "$VMESS_WS" = 1 ] && make_link vmess_ws
  [ "$REALITY" = 1 ] && make_link reality
  if [ "$ANYTLS$TUIC$HY2$VLESS_WS$VMESS_WS$REALITY" = 000000 ]; then yellow '当前没有启用任何节点'; fi
  printf '\n手填参数:\n'
  [ "$ANYTLS" = 1 ] && manual_one anytls
  [ "$TUIC" = 1 ] && manual_one tuic
  [ "$HY2" = 1 ] && manual_one hy2
  [ "$VLESS_WS" = 1 ] && manual_one vless_ws
  [ "$VMESS_WS" = 1 ] && manual_one vmess_ws
  [ "$REALITY" = 1 ] && manual_one reality
  return 0
}

node_menu() {
  while :; do
    status_nodes
    line
    printf '节点管理（单独配置）\n'
    printf '1) 设置服务器/节点名/域名\n'
    printf '2) 配置 AnyTLS\n'
    printf '3) 配置 TUIC\n'
    printf '4) 配置 Hysteria2\n'
    printf '5) 配置 VLESS+WS（无TLS）\n'
    printf '6) 配置 VMess+WS（无TLS）\n'
    printf '7) 配置 VLESS+Reality\n'
    printf '8) 关闭指定节点\n'
    printf '9) 查看节点链接\n'
    printf '10) 应用现有参数并重启\n'
    printf '11) 重置当前节点随机参数\n'
    printf '0) 返回\n'
    printf '选择: '
    c=
    read_line c || return
    case "$c" in
      1) set_common || true ;;
      2) cfg_anytls || true ;;
      3) cfg_tuic || true ;;
      4) cfg_hy2 || true ;;
      5) cfg_vless_ws || true ;;
      6) cfg_vmess_ws || true ;;
      7) cfg_reality || true ;;
      8) disable_node || true ;;
      9) links || true ;;
      10)
        load
        if apply_config; then links || true; fi
        ;;
      11) regen_random_current || true ;;
      0) return ;;
      *) yellow '无效选项' ;;
    esac
  done
}
cert_menu() { while :; do
  line
  printf '证书管理\n1) 查看证书\n2) 自签证书\n3) 申请Cloudflare ACME证书\n4) 续期ACME证书\n5) 删除证书\n0) 返回\n选择: '
  read_line c || return
  case "$c" in
    1) cert_info || true ;;
    2) if cert_self; then save || red '参数保存失败'; fi ;;
    3) cert_acme || true ;;
    4) [ -x "$ACME" ] && "$ACME" --cron --home /root/.acme.sh || yellow '尚未安装 acme.sh 或续期失败' ;;
    5) cert_delete || true ;;
    0) return ;;
  esac
done }
menu() { while :; do
  line
  printf 'sing-box %s 一体化管理器 · 2.1.0\n' "$VERSION"
  printf '1) 安装/更新依赖和sing-box\n2) 节点管理（单独配置）\n3) 证书管理\n4) 查看节点链接\n5) 重启服务\n6) 查看日志\n7) 维护：历史、预览、恢复、自检、操作日志\n0) 退出\n选择: '
  read_line c || exit
  case "$c" in
    1) packages && install_binary || red '安装/更新未完成' ;;
    2) node_menu || true ;;
    3) cert_menu || true ;;
    4) links || true ;;
    5)
      load
      service_restart || true
      ;;
    7) maintenance_menu || true ;;
    6) tail -n 100 "$LOG" 2>/dev/null || true ;;
    0) exit 0 ;;
    *) yellow '无效选项' ;;
  esac
done }
main() {
  root_check
  os_detect
  load
  case "${1:-}" in
    history | backup | preview | restore | doctor | audit) maintenance "$@" ;;
    upgrade | update) install_binary ;;
    install)
      packages
      install_binary || return 1
      if [ "$INIT" = openrc ]; then
        [ -f "$SERVICE_FILE" ] || service_create
      else
        [ -f /etc/systemd/system/sing-box.service ] || service_create
      fi
      ;;
    nodes | node) node_menu ;;
    anytls) cfg_anytls ;;
    tuic) cfg_tuic ;;
    hy2) cfg_hy2 ;;
    vless-ws | vless_ws) cfg_vless_ws ;;
    vmess-ws | vmess_ws | vmess) cfg_vmess_ws ;;
    reality) cfg_reality ;;
    cert) cert_menu ;;
    links) links ;;
    restart) service_restart ;;
    logs) tail -n 100 "$LOG" 2>/dev/null || true ;;
    status) status_nodes ;;
    apply)
      load
      apply_config
      ;;
    regen | regen-random) regen_random_current ;;
    menu | '') menu || true ;;
    *)
      red "未知命令: $1"
      return 2
      ;;
  esac
}
main "$@"
