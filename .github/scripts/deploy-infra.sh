#!/usr/bin/env bash
set -euo pipefail

env_file=".env"
compose_file="docker-compose.infra.yml"
network_name="${NETWORK_NAME:-nginx-proxy-net}"
proxy_name="${NGINX_PROXY_CONTAINER:-nginx-proxy}"
acme_name="${NGINX_ACME_CONTAINER:-nginx-proxy-acme}"
gen_name="${NGINX_PROXY_GEN_CONTAINER:-nginx-proxy-gen}"
socket_proxy_name="${DOCKER_SOCKET_PROXY_CONTAINER:-nginx-socket-proxy}"
docker_cmd=(docker)

show_container_logs() {
  for name in "$@"; do
    echo "--- logs: $name ---" >&2
    "${docker_cmd[@]}" logs --tail 80 "$name" >&2 || true
  done
}

if [[ ! -f "$env_file" ]]; then
  echo "Missing $env_file." >&2
  exit 1
fi
if ! grep -Eq '^EMAIL=.+$' "$env_file"; then
  echo "EMAIL must be set in $env_file." >&2
  exit 1
fi
if [[ ! -f "$compose_file" ]]; then
  echo "Missing $compose_file." >&2
  exit 1
fi
[[ "$network_name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || { echo "Invalid NETWORK_NAME." >&2; exit 1; }
[[ "$proxy_name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || { echo "Invalid NGINX_PROXY_CONTAINER." >&2; exit 1; }
[[ "$acme_name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || { echo "Invalid NGINX_ACME_CONTAINER." >&2; exit 1; }
[[ "$gen_name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || { echo "Invalid NGINX_PROXY_GEN_CONTAINER." >&2; exit 1; }
[[ "$socket_proxy_name" =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]*$ ]] || { echo "Invalid DOCKER_SOCKET_PROXY_CONTAINER." >&2; exit 1; }

ensure_docker() {
  if ! command -v docker >/dev/null 2>&1; then
    if ! command -v sudo >/dev/null 2>&1; then
      echo "Docker is missing and sudo is unavailable to install it." >&2
      exit 1
    fi
    if ! command -v apt-get >/dev/null 2>&1; then
      echo "Automatic installation supports Debian and Ubuntu only. Install Docker Engine and the Compose v2 plugin manually on this server." >&2
      exit 1
    fi
    sudo apt-get update
    sudo apt-get install -y docker.io docker-compose-v2
  fi

  if docker info >/dev/null 2>&1; then
    docker_cmd=(docker)
  elif command -v sudo >/dev/null 2>&1 && sudo docker info >/dev/null 2>&1; then
    docker_cmd=(sudo docker)
  else
    echo "Docker is unavailable to this user. Check that the daemon is running and grant this user Docker access or allow sudo docker." >&2
    exit 1
  fi

  if ! "${docker_cmd[@]}" compose version >/dev/null 2>&1; then
    if command -v sudo >/dev/null 2>&1 && command -v apt-get >/dev/null 2>&1; then
      sudo apt-get update
      sudo apt-get install -y docker-compose-v2
    else
      echo "Docker Compose v2 is missing; install the Docker Compose plugin." >&2
      exit 1
    fi
  fi
}

ensure_docker

# Fail before changing containers when another service owns the public ports.
running_proxy="$("${docker_cmd[@]}" inspect "$proxy_name" --format '{{.State.Running}}' 2>/dev/null || true)"
if [[ "$running_proxy" != "true" ]] && command -v ss >/dev/null 2>&1; then
  occupied_ports="$(ss -H -ltn '( sport = :80 or sport = :443 )' 2>/dev/null || true)"
  if [[ -n "$occupied_ports" ]]; then
    echo "Ports 80 or 443 are already in use, and $proxy_name is not running. Stop the current listener or migrate it before deploying this proxy." >&2
    printf '%s\n' "$occupied_ports" >&2
    exit 1
  fi
fi

# Persist ACME state and make the shared app network available on first install.
mkdir -p nginx/certs nginx/vhost.d nginx/html nginx/conf.d nginx/acme
"${docker_cmd[@]}" network inspect "$network_name" >/dev/null 2>&1 || \
  "${docker_cmd[@]}" network create "$network_name"

"${docker_cmd[@]}" compose --env-file "$env_file" -f "$compose_file" config >/dev/null
"${docker_cmd[@]}" compose --env-file "$env_file" -f "$compose_file" up -d
for attempt in $(seq 1 30); do
  proxy_running="$("${docker_cmd[@]}" inspect "$proxy_name" --format '{{.State.Running}}' 2>/dev/null || true)"
  acme_running="$("${docker_cmd[@]}" inspect "$acme_name" --format '{{.State.Running}}' 2>/dev/null || true)"
  gen_running="$("${docker_cmd[@]}" inspect "$gen_name" --format '{{.State.Running}}' 2>/dev/null || true)"
  socket_proxy_running="$("${docker_cmd[@]}" inspect "$socket_proxy_name" --format '{{.State.Running}}' 2>/dev/null || true)"
  if [[ "$proxy_running" == "true" && "$acme_running" == "true" && "$gen_running" == "true" && "$socket_proxy_running" == "true" ]]; then
    break
  fi
  if [[ "$attempt" -eq 30 ]]; then
    echo "Proxy containers did not reach the running state." >&2
    "${docker_cmd[@]}" compose --env-file "$env_file" -f "$compose_file" ps >&2
    show_container_logs "$socket_proxy_name" "$proxy_name" "$gen_name" "$acme_name"
    exit 1
  fi
  sleep 2
done

if ! "${docker_cmd[@]}" exec "$proxy_name" nginx -t; then
  echo "Nginx configuration validation failed." >&2
  "${docker_cmd[@]}" logs --tail 80 "$proxy_name" >&2 || true
  exit 1
fi

container_list_status="$("${docker_cmd[@]}" exec "$acme_name" curl -sS -o /dev/null -w '%{http_code}' http://docker-socket-proxy:2375/containers/json 2>/dev/null || true)"
if [[ "$container_list_status" != "200" ]]; then
  echo "Docker socket proxy container discovery failed (expected HTTP 200, got ${container_list_status:-no response})." >&2
  show_container_logs "$socket_proxy_name" "$gen_name" "$acme_name"
  exit 1
fi

container_create_status="$("${docker_cmd[@]}" exec "$acme_name" curl -sS -o /dev/null -w '%{http_code}' -X POST http://docker-socket-proxy:2375/containers/create 2>/dev/null || true)"
if [[ "$container_create_status" != "403" ]]; then
  echo "Docker socket proxy did not deny container creation (expected HTTP 403, got ${container_create_status:-no response})." >&2
  exit 1
fi

for container_name in "$proxy_name" "$gen_name" "$acme_name"; do
  socket_mount="$("${docker_cmd[@]}" inspect "$container_name" --format '{{range .Mounts}}{{if eq .Source "/var/run/docker.sock"}}mounted{{end}}{{end}}')"
  if [[ -n "$socket_mount" ]]; then
    echo "Unexpected Docker socket mount found on $container_name." >&2
    exit 1
  fi
done

"${docker_cmd[@]}" compose --env-file "$env_file" -f "$compose_file" ps
