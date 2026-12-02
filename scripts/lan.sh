#!/usr/bin/env sh
# Makes LoveService reachable from phones on the same Wi-Fi (Linux, macOS, Git Bash).
# Usage: sh scripts/lan.sh [--start] [--no-firewall]
set -eu

repo=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo"

start=0
firewall=1
for arg in "$@"; do
  case "$arg" in
    --start) start=1 ;;
    --no-firewall) firewall=0 ;;
    -h|--help)
      echo "Usage: sh scripts/lan.sh [--start] [--no-firewall]"
      exit 0
      ;;
  esac
done

API_PORT="${API_PORT:-8080}"
POSTGRES_PORT="${POSTGRES_PORT:-5432}"
REDIS_PORT="${REDIS_PORT:-6379}"
KAFKA_PORT="${KAFKA_PORT:-29092}"
KAFKA_UI_PORT="${KAFKA_UI_PORT:-8081}"
MINIO_PORT="${MINIO_PORT:-9000}"
MINIO_CONSOLE_PORT="${MINIO_CONSOLE_PORT:-9001}"

detect_ip() {
  ip=""
  if command -v ip >/dev/null 2>&1; then
    ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{for (i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}' || true)
  fi
  if [ -z "$ip" ] && command -v ipconfig >/dev/null 2>&1; then
    ip=$(ipconfig getifaddr en0 2>/dev/null || true)
    [ -n "$ip" ] || ip=$(ipconfig getifaddr en1 2>/dev/null || true)
  fi
  if [ -z "$ip" ] && command -v hostname >/dev/null 2>&1; then
    ip=$(hostname -I 2>/dev/null | awk '{print $1}' || true)
  fi
  printf '%s' "$ip"
}

set_env() {
  key=$1
  value=$2
  tmp=$(mktemp)
  awk -v k="$key" -v v="$value" '
    BEGIN { done = 0 }
    index($0, k "=") == 1 { if (!done) { print k "=" v; done = 1 }; next }
    { print }
    END { if (!done) print k "=" v }
  ' "$env_path" > "$tmp"
  mv "$tmp" "$env_path"
}

# Rewrite localhost media URLs stored by earlier runs so existing photos load
# from phones after switching to the LAN address.
repair_stored_media() {
  api_base=$1
  minio_base=$2
  docker compose ps -q postgres >/dev/null 2>&1 || return 0
  docker compose exec -T postgres psql -U love -d love -v ON_ERROR_STOP=1 >/dev/null 2>&1 <<SQL || true
UPDATE photos SET url = regexp_replace(url, '^https?://[^/]+/love-media/', '${minio_base}/love-media/')
WHERE url ~ '^https?://[^/]+/love-media/';
UPDATE photos SET url = regexp_replace(url, '^https?://[^/]+/media/', '${api_base}/media/')
WHERE url ~ '^https?://[^/]+/media/';
UPDATE messages SET media_url = regexp_replace(media_url, '^https?://[^/]+/love-media/', '${minio_base}/love-media/')
WHERE media_url ~ '^https?://[^/]+/love-media/';
UPDATE messages SET media_url = regexp_replace(media_url, '^https?://[^/]+/media/', '${api_base}/media/')
WHERE media_url ~ '^https?://[^/]+/media/';
UPDATE face_verifications SET selfie_url = regexp_replace(selfie_url, '^https?://[^/]+/love-media/', '${minio_base}/love-media/')
WHERE selfie_url ~ '^https?://[^/]+/love-media/';
UPDATE face_verifications SET selfie_url = regexp_replace(selfie_url, '^https?://[^/]+/media/', '${api_base}/media/')
WHERE selfie_url ~ '^https?://[^/]+/media/';
SQL
  echo "Updated stored media URLs to $api_base and $minio_base"
}

lan_ip=$(detect_ip)
case "$lan_ip" in
  ""|127.*|169.254.*)
    echo "Could not detect a LAN IPv4 address. Connect to Wi-Fi or Ethernet and try again." >&2
    exit 1
    ;;
esac

public_base="http://${lan_ip}:${API_PORT}"
media_base="${public_base}/media"
s3_public="http://${lan_ip}:${MINIO_PORT}/love-media"

env_path="$repo/.env"
if [ ! -f "$env_path" ] && [ -f "$repo/.env.example" ]; then
  cp "$repo/.env.example" "$env_path"
fi
[ -f "$env_path" ] || : > "$env_path"

set_env HTTP_ADDR ":$API_PORT"
set_env API_PORT "$API_PORT"
set_env POSTGRES_PORT "$POSTGRES_PORT"
set_env REDIS_PORT "$REDIS_PORT"
set_env KAFKA_PORT "$KAFKA_PORT"
set_env KAFKA_UI_PORT "$KAFKA_UI_PORT"
set_env MINIO_PORT "$MINIO_PORT"
set_env MINIO_CONSOLE_PORT "$MINIO_CONSOLE_PORT"
set_env PUBLIC_BASE_URL "$public_base"
set_env MEDIA_BASE_URL "$media_base"
set_env S3_PUBLIC_URL "$s3_public"
set_env CORS_ORIGINS "*"

echo ""
echo "LAN address: $lan_ip"
echo "Wrote $env_path"
echo "  PUBLIC_BASE_URL=$public_base"
echo "  MEDIA_BASE_URL=$media_base"
echo "  S3_PUBLIC_URL=$s3_public"

if [ "$firewall" -eq 1 ]; then
  if command -v ufw >/dev/null 2>&1; then
    for port in "$API_PORT" "$KAFKA_UI_PORT" "$MINIO_PORT" "$MINIO_CONSOLE_PORT"; do
      if [ "$(id -u)" -eq 0 ]; then
        ufw allow "$port/tcp" >/dev/null 2>&1 || true
      elif command -v sudo >/dev/null 2>&1; then
        sudo -n ufw allow "$port/tcp" >/dev/null 2>&1 || true
      fi
      echo "Firewall: allowed TCP $port (ufw, when permitted)"
    done
  elif command -v firewall-cmd >/dev/null 2>&1; then
    for port in "$API_PORT" "$KAFKA_UI_PORT" "$MINIO_PORT" "$MINIO_CONSOLE_PORT"; do
      if [ "$(id -u)" -eq 0 ]; then
        firewall-cmd --add-port="$port/tcp" >/dev/null 2>&1 || true
      fi
      echo "Firewall: allowed TCP $port (firewalld, when permitted)"
    done
  else
    echo "Firewall: no ufw/firewalld found. Allow TCP $API_PORT, $KAFKA_UI_PORT, $MINIO_PORT, $MINIO_CONSOLE_PORT manually if needed."
  fi
fi

echo ""
echo "On your phone (same Wi-Fi) open:"
echo "  $public_base/docs"

if [ "$start" -eq 1 ]; then
  echo ""
  echo "Starting Docker stack..."
  docker compose up -d --build
  i=0
  ready=0
  while [ "$i" -lt 60 ]; do
    if curl -fsS "http://127.0.0.1:${API_PORT}/ready" >/dev/null 2>&1; then
      ready=1
      break
    fi
    i=$((i + 1))
    sleep 2
  done
  if [ "$ready" -eq 1 ]; then
    echo "API is ready: $public_base"
    repair_stored_media "$public_base" "http://${lan_ip}:${MINIO_PORT}"
  else
    echo "API did not become ready in time. Check: docker compose logs api" >&2
    exit 1
  fi
fi
