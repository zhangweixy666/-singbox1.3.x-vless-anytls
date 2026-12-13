#!/bin/sh
# Offline, use only test doubles and throwaway files.
set -eu
umask 077
D=$(mktemp -d /tmp/manager-test.XXXXXX)
trap 'rm -rf "$D"' EXIT
trap 'exit 1' HUP INT TERM
fail() {
  echo "FAIL $*" >&2
  exit 1
}
for f in singbox-manager.sh cloudflared-manager.sh; do
  [ "$(tail -n1 "$f")" = 'main "$@"' ] || fail entry
  sed '$d' "$f" >"$D/$f"
done
(
  . "$D/singbox-manager.sh"
  defaults
  CFG_DIR=$D/sb
  LOG_DIR=$D/log
  LOG=$LOG_DIR/test.log
  CFG=$CFG_DIR/config.json
  PARAMS=$CFG_DIR/params.env
  INIT=systemd
  BIN=/bin/true
  VLESS_WS=1
  VLESS_WS_UUID=never-print-this
  service_create() { :; }
  sleep() { :; }
  systemctl() {
    case "$1" in
      is-active) echo active ;;
      restart) if [ "$reject" = 1 ] && grep -q '"listen_port": 20008' "$CFG"; then return 1; fi ;;
      *) fail systemctl ;;
    esac
  }
  reject=0
  if check_node_port 20008 TUIC >/dev/null; then fail duplicate; fi
  check_node_port 20008 VLESS_WS
  apply_config >"$D/out"
  maintenance backup >>"$D/out"
  first=$(maintenance history)
  VLESS_WS_PORT=20999
  VLESS_WS_UUID=also-private
  apply_config >>"$D/out"
  maintenance preview "$first" >>"$D/out"
  grep -q 'VLESS_WS_PORT' "$D/out" || fail fields
  if maintenance restore "$first" >>"$D/out"; then fail confirm; fi
  if maintenance preview '../bad' >/dev/null 2>&1; then fail path; fi
  cp "$CFG" "$D/before"
  cp "$PARAMS" "$D/params"
  reject=1
  if maintenance restore "$first" --yes >>"$D/out"; then fail rejected; fi
  cmp "$D/before" "$CFG"
  cmp "$D/params" "$PARAMS"
  reject=0
  maintenance restore "$first" --yes >>"$D/out"
  grep -q '^VLESS_WS_PORT=20008$' "$PARAMS"
  grep -q '"listen_port": 20008' "$CFG"
  maintenance doctor >>"$D/out"
  maintenance audit >>"$D/out"
  grep -q 'restore failed' "$D/out"
  grep -q 'restore ok' "$D/out"
  if grep -Eq 'never-print-this|also-private' "$D/out"; then fail redaction; fi
  maint_paths
  printf 'tampered' >>"$store/$first/state"
  if maintenance restore "$first" --yes >/dev/null 2>&1; then fail checksum; fi
  i=0
  while [ "$i" -lt 12 ]; do
    printf 'NODE=case%s\n' "$i" >>"$PARAMS"
    maint_data snapshot
    i=$((i + 1))
  done
  [ "$(maintenance history | wc -l)" -eq 10 ] || fail retention
  echo 'PASS sing-box: ports, snapshots, restore, failed restore, integrity, preview, audit, doctor, retention'
)
(
  . "$D/cloudflared-manager.sh"
  defaults
  CF_DIR=$D/cf
  mkdir "$CF_DIR"
  CF_CONFIG=$CF_DIR/config.yml
  CF_ENV=$CF_DIR/state
  CF_BIN=/bin/true
  require_bin() { :; }
  find_tunnel_process() { :; }
  CF_TUNNEL_ID=00000000-0000-4000-8000-000000000002
  CF_CREDENTIALS=$CF_DIR/test.json
  printf '{"TunnelID":"%s"}\n' "$CF_TUNNEL_ID" >"$CF_CREDENTIALS"
  CF_ZONE=example.org
  CF_HOSTNAME=test.example.org
  CF_ENABLED=1
  commit_ingress >"$D/out"
  maintenance backup >>"$D/out"
  first=$(maintenance history)
  CF_SERVICE_PORT=20777
  CF_PROTOCOL=http2
  commit_ingress >>"$D/out"
  state_ready
  maintenance preview "$first" >>"$D/out"
  grep -q 'CF_SERVICE_PORT' "$D/out"
  mv "$CF_CREDENTIALS" "$D/hidden"
  if maintenance restore "$first" --yes >>"$D/out"; then fail missing; fi
  grep -q ':20777' "$CF_CONFIG"
  mv "$D/hidden" "$CF_CREDENTIALS"
  maintenance restore "$first" --yes >>"$D/out"
  state_ready
  [ "$CF_SERVICE_PORT" = 20008 ] && [ "$CF_PROTOCOL" = auto ] || fail values
  maintenance doctor >>"$D/out"
  maintenance audit >>"$D/out"
  grep -q 'restore ok' "$D/out"
  grep -q 'restore failed' "$D/out"
  if grep -q 'test.example.org' "$D/out"; then fail 'unexpected value'; fi
  echo 'PASS Tunnel: changes, missing credentials, restore, consistency, audit, doctor'
)
