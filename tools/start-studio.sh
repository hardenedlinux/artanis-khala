#!/bin/sh
set -eu

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$root"

host=${KHALA_STUDIO_HOST:-0.0.0.0}
port=${KHALA_STUDIO_PORT:-3000}
model=${KHALA_STUDIO_MODEL:-Huihui:Qwen3.6-35B-A3B-abliterated-ggml-model-Q5_K}
image_model=${KHALA_STUDIO_IMAGE_MODEL:-MOSS-Image-SFT}
log_file=${KHALA_STUDIO_LOG:-$root/log/khala-studio.log}
pid_file=$root/var/khala-studio.pid
managed_config=$root/var/khala-studio.conf
foreground=0
restart=0

usage() {
  cat <<EOF
Usage: $0 [-h HOST] [-p PORT] [--foreground] [--restart]

Environment:
  SONICBOOM              SonicBoom checkout (default: ../SonicBoom)
  KHALA_CONFIG           Use an existing config instead of the generated one
  KHALA_MODELS_ROOT      Model root for both LLM and image models
  KHALA_STUDIO_HOST      Listen address (default: 0.0.0.0)
  KHALA_STUDIO_PORT      Listen port (default: 3000)
  KHALA_STUDIO_MODEL     Fallback LLM model id
  KHALA_STUDIO_IMAGE_MODEL  Fallback image model id
  KHALA_STUDIO_LOG       Log file (default: log/khala-studio.log)
EOF
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--host)
      if [ "$#" -lt 2 ]; then
        echo "$1 requires a host argument" >&2
        exit 2
      fi
      host=$2
      shift 2
      ;;
    -p|--port)
      if [ "$#" -lt 2 ]; then
        echo "$1 requires a port argument" >&2
        exit 2
      fi
      port=$2
      shift 2
      ;;
    --foreground|-f) foreground=1; shift ;;
    --restart) restart=1; shift ;;
    --help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

case "$port" in
  ''|*[!0-9]*)
    echo "Port must be a number: $port" >&2
    exit 2
    ;;
esac

if [ -z "${SONICBOOM:-}" ]; then
  for candidate in "$root/../SonicBoom" "$HOME/Project/SonicBoom"; do
    if [ -d "$candidate/bindings/guile/scheme/sonicboom" ]; then
      SONICBOOM=$candidate
      break
    fi
  done
fi
if [ -z "${SONICBOOM:-}" ]; then
  echo "SonicBoom checkout not found; set SONICBOOM=/path/to/SonicBoom" >&2
  exit 1
fi
export SONICBOOM

env_script=${KHALA_ENV:-$root/../khala-private/host-scripts/khala-env.sh}
if [ ! -f "$env_script" ]; then
  env_script=$HOME/Project/khala-private/host-scripts/khala-env.sh
fi
if [ ! -f "$env_script" ]; then
  echo "khala-env.sh not found; set KHALA_ENV=/path/to/khala-env.sh" >&2
  exit 1
fi
. "$env_script"

if ! command -v art >/dev/null 2>&1; then
  echo "art is not on PATH after loading $env_script" >&2
  exit 1
fi

if [ -n "${KHALA_CONFIG:-}" ]; then
  config=$KHALA_CONFIG
else
  config=$managed_config
  models_root=${KHALA_MODELS_ROOT:-}
  if [ -z "$models_root" ]; then
    if [ -d /tmp/khala-studio-models/llm ] && [ -d /tmp/khala-studio-models/checkpoints ]; then
      models_root=/tmp/khala-studio-models
    else
      models_root=$root/models
    fi
  fi
  mkdir -p "$root/var"
  cat >"$config" <<EOF
port = $port
models_root = $models_root
input_dir = input
output_dir = output
temp_dir = temp
user_dir = var/user/default
engine = sonicboom
enhance_model =
persist_history = no
persist_queue = no
history_db = var/history.sqlite3
studio_db = var/studio.sqlite3
studio_secrets_file = var/studio-secrets.json
studio_assets_dir = var/studio-assets
studio_asset_max_bytes = 4194304
studio_model = $model
studio_image_model = $image_model
extra_model_paths =
mirror = auto
download_threads = 4
download_chunk_mib = 64
mirror_probe_bytes = 4194304
mirror_probe_timeout = 8
mirror_cache_minutes = 30
EOF
fi
export KHALA_CONFIG=$config

if [ -f "$pid_file" ]; then
  old_pid=$(cat "$pid_file" 2>/dev/null || true)
  if [ -n "$old_pid" ] && kill -0 "$old_pid" 2>/dev/null; then
    if [ "$restart" -eq 1 ]; then
      kill "$old_pid" 2>/dev/null || true
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        kill -0 "$old_pid" 2>/dev/null || break
        sleep 0.2
      done
    else
      echo "Studio is already running (PID $old_pid)."
      echo "Open http://127.0.0.1:$port/studio"
      echo "Use --restart to restart it."
      exit 0
    fi
  fi
  rm -f "$pid_file"
fi

if command -v ss >/dev/null 2>&1 && ss -ltn "sport = :$port" 2>/dev/null | grep -q ":$port"; then
  echo "Port $port is already in use. Stop that process or set KHALA_STUDIO_PORT." >&2
  exit 1
fi

if [ ! -f "$root/studio-ui/dist/studio-ui.js" ]; then
  echo "Studio UI is not built; running studio-ui/scripts/build.sh"
  "$root/studio-ui/scripts/build.sh"
fi

export GUILE_AUTO_COMPILE=${GUILE_AUTO_COMPILE:-0}
mkdir -p "$(dirname "$log_file")"

if [ "$foreground" -eq 1 ]; then
  exec art work -h "$host" -p "$port"
fi

nohup art work -h "$host" -p "$port" >>"$log_file" 2>&1 &
pid=$!
echo "$pid" >"$pid_file"

ready=0
attempt=0
while [ "$attempt" -lt 100 ]; do
  if curl --noproxy '*' -fsS --max-time 1 \
      "http://127.0.0.1:$port/studio/api/v1/capabilities" >/dev/null 2>&1; then
    ready=1
    break
  fi
  if ! kill -0 "$pid" 2>/dev/null; then
    break
  fi
  sleep 0.1
  attempt=$((attempt + 1))
done

if [ "$ready" -ne 1 ]; then
  echo "Studio failed to start. Recent log:" >&2
  tail -40 "$log_file" >&2 || true
  kill "$pid" 2>/dev/null || true
  rm -f "$pid_file"
  exit 1
fi

echo "Khala Studio started."
echo "  URL:    http://127.0.0.1:$port/studio"
echo "  Listen: $host:$port"
echo "  PID:    $pid"
echo "  Log:    $log_file"
echo "  Config: $config"
