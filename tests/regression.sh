#!/bin/sh
# Run from the repository root. No root, network or service manager required.
set -eu
umask 077
D=$(mktemp -d /tmp/sb-regression.XXXXXX)
trap 'rm -rf "$D"' EXIT
trap 'exit 1' HUP INT TERM
fail() {
  echo "FAIL: $*" >&2
  exit 1
}
for file in singbox-manager.sh cloudflared-manager.sh cloudflared-reset-all.sh; do
  sh -n "$file"
  [ "$(tail -n 1 "$file")" = 'main "$@"' ] || fail "entrypoint: $file"
  sed '$d' "$file" >"$D/$file"
done
(
  . "$D/singbox-manager.sh"
  defaults
  CFG_DIR=$D/sb
  LOG_DIR=$D/log
  LOG=$LOG_DIR/test.log
  CFG=$CFG_DIR/config.json
  PARAMS=$CFG_DIR/params.env
  BIN=/bin/true
  INIT=systemd
  VLESS_WS=1
  VLESS_WS_UUID=00000000-0000-4000-8000-000000000001
  service_create() { :; }
  sleep() { :; }
  running=0
  systemctl() {
    case "$1" in
      restart)
        running=1
        if grep -q '"listen_port": 20010' "$CFG"; then
          case "$scenario" in
            refused)
              running=0
              return 1
              ;;
            exited) running=0 ;;
          esac
        fi
        ;;
      stop) running=0 ;;
      is-active) if [ "$running" = 1 ]; then echo active; else echo inactive; fi ;;
      *) fail "unexpected systemctl $1" ;;
    esac
  }
  scenario=refused
  VLESS_WS_PORT=20010
  if apply_config >"$D/out"; then fail first; fi
  [ ! -e "$CFG" ] && [ ! -e "$PARAMS" ] || fail first-cleanup
  VLESS_WS_PORT=20008
  apply_config >"$D/out" || fail baseline
  cp "$CFG" "$D/cfg"
  cp "$PARAMS" "$D/env"
  VLESS_WS_PORT=20010
  for scenario in refused exited invalid backup; do
    case "$scenario" in
      invalid) BIN=/bin/false ;;
      backup) cp() { return 1; } ;;
    esac
    if apply_config >"$D/out"; then fail "$scenario returned success"; fi
    BIN=/bin/true
    unset -f cp
    cmp "$CFG" "$D/cfg" && cmp "$PARAMS" "$D/env" || fail "$scenario rollback"
    [ "$running" = 1 ] || fail "$scenario inactive"
  done
  scenario=ok
  apply_config >"$D/out" || fail commit
  grep -q '"listen_port": 20010' "$CFG" && grep -q '^VLESS_WS_PORT=20010$' "$PARAMS" || fail commit
  apply_config() { return 1; }
  links() { fail 'links after failure'; }
  uuid() { echo dummy; }
  if regen_random_current >"$D/out"; then fail regen; fi
  read_line() { c=1; }
  if disable_node >"$D/out"; then fail disable; fi
  if grep -q '节点已关闭并应用' "$D/out"; then fail message; fi
  echo 'PASS sing-box: first apply, rollback, validation, backup, success, menus'
)
for file in cloudflared-manager.sh cloudflared-reset-all.sh; do
  (
    unset CF_BIN
    . "$D/$file"
    [ "$CF_BIN" = /usr/local/bin/cloudflared ] || fail default-bin
    [ "$CLOUDFLARED_VERSION" = 2026.10.1 ] || fail version
    CF_DIR=$D/$file.cf
    CF_BIN=/bin/false
    mkdir "$CF_DIR"
    require_bin() { :; }
    case "$file" in cloudflared-manager.sh) op=login_cf ;; *) op=relogin_cloudflare ;; esac
    printf 'old' >"$CF_DIR/cert.pem"
    printf 'stale' >"$CF_DIR/cert.pem.bak.zzzzzz"
    cp() { return 1; }
    if "$op" >"$D/out"; then fail 'backup error'; fi
    [ "$(cat "$CF_DIR/cert.pem")" = old ] || fail 'backup changed original'
    unset -f cp
    if "$op" >"$D/out"; then fail 'login error'; fi
    [ "$(cat "$CF_DIR/cert.pem")" = old ] || fail restore
    rm "$CF_DIR/cert.pem"
    if "$op" >"$D/out"; then fail 'absent original'; fi
    [ ! -e "$CF_DIR/cert.pem" ] && [ -f "$CF_DIR/cert.pem.bak.zzzzzz" ] || fail stale
    echo "PASS $file: failed backup, failed login, stale backup"
  )
done
(
  . "$D/cloudflared-manager.sh"
  defaults
  CF_DIR=$D/tunnel
  mkdir "$CF_DIR"
  CF_CONFIG=$CF_DIR/config.yml
  CF_ENV=$CF_DIR/state
  CF_TUNNEL_ID=00000000-0000-4000-8000-000000000002
  CF_CREDENTIALS=$CF_DIR/mock.json
  CF_ZONE=example.org
  CF_HOSTNAME=test.example.org
  CF_ENABLED=1
  printf '{"TunnelID":"%s"}\n' "$CF_TUNNEL_ID" >"$CF_CREDENTIALS"
  save_env
  write_config "$CF_CONFIG"
  state_ready || fail 'matching config'
  for replacement in 's/20008/20010/' 's/test.example.org/other.example.org/' 's/auto/quic/'; do
    render_config | sed "$replacement" >"$CF_CONFIG"
    if state_ready; then fail "$replacement"; fi
  done
  echo 'PASS Tunnel: match, port, hostname, protocol'
)
