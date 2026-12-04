#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

log() {
  printf '[halon] %s\n' "$*"
}

warn() {
  printf '[halon][WARN] %s\n' "$*" >&2
}

die() {
  printf '[halon][ERROR] %s\n' "$*" >&2
  exit 1
}

# 1. Load .env (create from .env.example on first run). Explicit process env wins.
if [[ ! -f .env && -f .env.example ]]; then
  cp .env.example .env
  log "已从 .env.example 生成 .env（如需使用 AI 排查，请在 .env 中填入 OPENAI_API_KEY 后重新执行 SKIP_BUILD=1 make minikube-up）。"
fi

load_dotenv() {
  local file="$1"
  [[ -f "$file" ]] || return 0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    # Trim leading whitespace
    line="${line#"${line%%[![:space:]]*}"}"
    [[ -z "$line" || "$line" == \#* ]] && continue
    if [[ "$line" == export[[:space:]]* ]]; then
      line="${line#export}"
      line="${line#"${line%%[![:space:]]*}"}"
    fi
    [[ "$line" == *=* ]] || continue
    local key="${line%%=*}"
    local val="${line#*=}"
    # Trim whitespace around key
    key="${key%"${key##*[![:space:]]}"}"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    # Preserve explicit environment variables passed by caller
    if [[ -n "${!key+x}" ]]; then
      continue
    fi
    # Trim leading/trailing whitespace on value before quote stripping
    val="${val#"${val%%[![:space:]]*}"}"
    val="${val%"${val##*[![:space:]]}"}"
    if [[ ${#val} -ge 2 ]]; then
      if [[ "${val:0:1}" == '"' && "${val: -1}" == '"' ]]; then
        val="${val:1:${#val}-2}"
      elif [[ "${val:0:1}" == "'" && "${val: -1}" == "'" ]]; then
        val="${val:1:${#val}-2}"
      fi
    fi
    export "$key=$val"
  done < "$file"
}

load_dotenv ".env"

MINIKUBE_DRIVER="${MINIKUBE_DRIVER:-docker}"
MINIKUBE_CPUS="${MINIKUBE_CPUS:-4}"
MINIKUBE_MEMORY="${MINIKUBE_MEMORY:-4096}"

HALON_ADMIN_USER="${HALON_ADMIN_USER:-admin}"
HALON_ADMIN_PASSWORD="${HALON_ADMIN_PASSWORD:-HalonAdmin123!}"

OPENAI_BASE_URL="${OPENAI_BASE_URL:-https://api.deepseek.com}"
OPENAI_MODEL="${OPENAI_MODEL:-deepseek-chat}"

POSTGRES_USER="${POSTGRES_USER:-halon}"
POSTGRES_PASSWORD="${POSTGRES_PASSWORD:-halon-local-password}"
ADMIN_TOKEN="${ADMIN_TOKEN:-halon-local-admin-token}"
INGEST_TOKEN="${INGEST_TOKEN:-halon-local-ingest-token}"

SKIP_BUILD="${SKIP_BUILD:-0}"
WITH_DEMO="${WITH_DEMO:-1}"
WITH_OBSERVABILITY="${WITH_OBSERVABILITY:-1}"
WITH_WEB="${WITH_WEB:-1}"

# Validate bootstrap admin credentials before touching the cluster
if ! [[ "$HALON_ADMIN_USER" =~ ^[a-z0-9._-]{3,64}$ ]]; then
  die "HALON_ADMIN_USER 必须为 3..64 位小写字母、数字、点、短横线或下划线（当前: $HALON_ADMIN_USER）"
fi
if [[ ${#HALON_ADMIN_PASSWORD} -lt 12 || ${#HALON_ADMIN_PASSWORD} -gt 128 ]]; then
  die "HALON_ADMIN_PASSWORD 长度必须在 12..128 之间"
fi
if [[ "$HALON_ADMIN_PASSWORD" == "$HALON_ADMIN_USER" ]]; then
  die "HALON_ADMIN_PASSWORD 不能与 HALON_ADMIN_USER 相同"
fi

# 2. Preflight checks
for cmd in minikube kubectl go; do
  command -v "$cmd" >/dev/null 2>&1 || die "缺少依赖命令: $cmd"
done

if command -v jq >/dev/null 2>&1; then
  JSON_TOOL="jq"
elif command -v python3 >/dev/null 2>&1; then
  JSON_TOOL="python3"
else
  die "需要 jq 或 python3 用于解析 JSON"
fi

if [[ "$MINIKUBE_DRIVER" == "docker" ]]; then
  command -v docker >/dev/null 2>&1 || die "缺少依赖命令: docker"
  if ! docker info >/dev/null 2>&1; then
    die "Docker daemon 未运行，请先启动 Docker Desktop（或 Docker 服务）后重试。"
  fi
fi

# 3. Start or reuse Minikube
HOST_STATUS="$(minikube status --format='{{.Host}}' 2>/dev/null || true)"
if [[ "$HOST_STATUS" != "Running" ]]; then
  log "启动 Minikube 集群（driver=$MINIKUBE_DRIVER, cpus=$MINIKUBE_CPUS, memory=${MINIKUBE_MEMORY}Mi）..."
  minikube start --driver="$MINIKUBE_DRIVER" --cpus="$MINIKUBE_CPUS" --memory="$MINIKUBE_MEMORY"
else
  log "检测到 Minikube 已在运行，直接复用当前集群。"
fi
kubectl config use-context minikube >/dev/null

# 4. Build and load images
if [[ "$SKIP_BUILD" != "1" ]]; then
  log "构建 gateway 与 agent 镜像..."
  make docker-build
  IMAGES=("halon/gateway:dev" "halon/agent:dev")

  if [[ "$WITH_DEMO" == "1" ]]; then
    log "构建演示服务镜像 (user-service / order-service)..."
    make docker-build-demo
    IMAGES+=("halon/user-service-demo:dev" "halon/order-service-demo:dev")
  fi

  if [[ "$WITH_WEB" == "1" ]]; then
    log "构建 Web 控制台镜像..."
    make docker-build-web
    IMAGES+=("halon/web:dev")
  fi

  log "载入镜像到 Minikube..."
  minikube image load "${IMAGES[@]}"
else
  log "SKIP_BUILD=1，跳过镜像构建与载入。"
fi

# Helpers for idempotent Secret / ConfigMap & JSON handling
b64decode() {
  if base64 --help 2>&1 | grep -q -- '--decode'; then
    base64 --decode
  else
    base64 -D
  fi
}

get_secret_key() {
  local key="$1"
  local encoded
  encoded="$(kubectl get secret halon-secrets -o "jsonpath={.data.${key}}" 2>/dev/null || true)"
  if [[ -n "$encoded" ]]; then
    printf '%s' "$encoded" | b64decode
  fi
}

get_cm_key() {
  local key="$1"
  kubectl get configmap halon-auth -o "jsonpath={.data.${key}}" 2>/dev/null || true
}

json_get() {
  local json="$1"
  local field="$2"
  if [[ "$JSON_TOOL" == "jq" ]]; then
    printf '%s' "$json" | jq -r --arg k "$field" '.[$k]'
  else
    printf '%s' "$json" | python3 -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$field"
  fi
}

sha256_str() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 | awk '{print $1}'
  else
    sha256sum | awk '{print $1}'
  fi
}

# 5. Create/update halon-auth ConfigMap & halon-secrets Secret idempotently
EXISTING_PRIV_KEY="$(get_secret_key 'jwt-private-key')"
EXISTING_PUB_KEYS="$(get_cm_key 'jwt-public-keys')"

REUSED_KEYS=0
if [[ -n "$EXISTING_PRIV_KEY" && -n "$EXISTING_PUB_KEYS" ]]; then
  JWT_PRIVATE_KEY="$EXISTING_PRIV_KEY"
  JWT_PUBLIC_KEYS="$EXISTING_PUB_KEYS"
  REUSED_KEYS=1
  log "复用已有 Ed25519 JWT 密钥对（保持现有登录会话有效）。"
else
  log "生成新的 Ed25519 JWT 密钥对..."
  KEYGEN_JSON="$(go run ./cmd/halonctl keygen)"
  JWT_PRIVATE_KEY="$(json_get "$KEYGEN_JSON" "private_key")"
  JWT_PUBLIC_KEYS="$(json_get "$KEYGEN_JSON" "public_keys_env")"
fi

EXISTING_AGENT_TOKEN="$(get_secret_key 'agent-gateway-token')"
if [[ "$REUSED_KEYS" == "1" && -n "$EXISTING_AGENT_TOKEN" ]]; then
  AGENT_GATEWAY_TOKEN="$EXISTING_AGENT_TOKEN"
else
  log "签发 Agent 只读网关 JWT..."
  AGENT_GATEWAY_TOKEN="$(go run ./cmd/halonctl token issue \
    --private-key "$JWT_PRIVATE_KEY" \
    --sub halon-agent \
    --type agent \
    --role readonly \
    --aud halon-gateway-admin \
    --ttl 8760h | tr -d '[:space:]')"
fi

PLACEHOLDER_API_KEY="sk-replace-me-in-dotenv"
USING_PLACEHOLDER_KEY=0
if [[ -n "${OPENAI_API_KEY:-}" ]]; then
  EFFECTIVE_OPENAI_API_KEY="$OPENAI_API_KEY"
else
  EXISTING_OPENAI_KEY="$(get_secret_key 'openai-api-key')"
  if [[ -n "$EXISTING_OPENAI_KEY" && "$EXISTING_OPENAI_KEY" != "$PLACEHOLDER_API_KEY" ]]; then
    EFFECTIVE_OPENAI_API_KEY="$EXISTING_OPENAI_KEY"
    log "保留集群中已配置的 OPENAI_API_KEY。"
  else
    EFFECTIVE_OPENAI_API_KEY="$PLACEHOLDER_API_KEY"
    USING_PLACEHOLDER_KEY=1
  fi
fi

DATABASE_DSN="postgres://${POSTGRES_USER}:${POSTGRES_PASSWORD}@postgres:5432/halon?sslmode=disable"

kubectl create configmap halon-auth \
  --from-literal="jwt-public-keys=${JWT_PUBLIC_KEYS}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

kubectl create secret generic halon-secrets \
  --from-literal="postgres-user=${POSTGRES_USER}" \
  --from-literal="postgres-password=${POSTGRES_PASSWORD}" \
  --from-literal="database-dsn=${DATABASE_DSN}" \
  --from-literal="admin-token=${ADMIN_TOKEN}" \
  --from-literal="ingest-token=${INGEST_TOKEN}" \
  --from-literal="openai-api-key=${EFFECTIVE_OPENAI_API_KEY}" \
  --from-literal="jwt-private-key=${JWT_PRIVATE_KEY}" \
  --from-literal="agent-gateway-token=${AGENT_GATEWAY_TOKEN}" \
  --from-literal="bootstrap-admin-user=${HALON_ADMIN_USER}" \
  --from-literal="bootstrap-admin-password=${HALON_ADMIN_PASSWORD}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

CONFIG_HASH="$(printf '%s\n' \
  "$POSTGRES_USER" "$POSTGRES_PASSWORD" "$DATABASE_DSN" \
  "$ADMIN_TOKEN" "$INGEST_TOKEN" "$EFFECTIVE_OPENAI_API_KEY" \
  "$JWT_PRIVATE_KEY" "$JWT_PUBLIC_KEYS" "$AGENT_GATEWAY_TOKEN" \
  "$HALON_ADMIN_USER" "$HALON_ADMIN_PASSWORD" \
  "$OPENAI_BASE_URL" "$OPENAI_MODEL" "$WITH_OBSERVABILITY" | sha256_str)"

# 6. Deploy manifests in dependency order
log "部署 PostgreSQL..."
kubectl apply -f deploy/kubernetes/postgres.yaml
kubectl rollout status statefulset/postgres --timeout=180s

log "部署核心组件 (Redis / Gateway / Agent)..."
make deploy

if [[ "$WITH_DEMO" == "1" ]]; then
  log "部署演示后端 (user-service / order-service)..."
  kubectl apply -f examples/user-service/deploy.yaml
  kubectl apply -f examples/order-service/deploy.yaml
fi

if [[ "$WITH_OBSERVABILITY" == "1" ]]; then
  log "部署观测栈 (OTel Collector / Tempo / Prometheus / Alertmanager)..."
  make deploy-observability
fi

if [[ "$WITH_WEB" == "1" ]]; then
  log "部署 Web 管理控制台..."
  make deploy-web
fi

# 7. Configure gateway & agent for JWT local login + observability wiring
log "配置网关与 Agent（AUTH_MODE=jwt、本地账号登录、观测联动）..."

build_gateway_patch() {
  if [[ "$JSON_TOOL" == "jq" ]]; then
    jq -n --arg hash "$CONFIG_HASH" --arg obs "$WITH_OBSERVABILITY" '
      def baseEnv: [
        {"name":"AUTH_MODE","value":"jwt"},
        {"name":"AUTH_LOGIN_ENABLED","value":"true"},
        {"name":"AUTH_JWT_PUBLIC_KEYS","valueFrom":{"configMapKeyRef":{"name":"halon-auth","key":"jwt-public-keys"}}},
        {"name":"AUTH_JWT_PRIVATE_KEY","valueFrom":{"secretKeyRef":{"name":"halon-secrets","key":"jwt-private-key"}}},
        {"name":"AUTH_BOOTSTRAP_ADMIN_USER","valueFrom":{"secretKeyRef":{"name":"halon-secrets","key":"bootstrap-admin-user"}}},
        {"name":"AUTH_BOOTSTRAP_ADMIN_PASSWORD","valueFrom":{"secretKeyRef":{"name":"halon-secrets","key":"bootstrap-admin-password"}}}
      ];
      def obsEnv: if $obs == "1" then [
        {"name":"OTEL_ENABLED","value":"true"},
        {"name":"OTEL_EXPORTER_OTLP_ENDPOINT","value":"otel-collector.observability.svc.cluster.local:4317"},
        {"name":"TEMPO_URL","value":"http://tempo.observability.svc.cluster.local:3200"}
      ] else [] end;
      {
        "spec": {
          "template": {
            "metadata": {
              "annotations": {"halon.dev/config-hash": $hash}
            },
            "spec": {
              "containers": [{
                "name": "gateway",
                "env": (baseEnv + obsEnv)
              }]
            }
          }
        }
      }'
  else
    python3 -c '
import json, sys
h, obs = sys.argv[1], sys.argv[2]
env = [
  {"name":"AUTH_MODE","value":"jwt"},
  {"name":"AUTH_LOGIN_ENABLED","value":"true"},
  {"name":"AUTH_JWT_PUBLIC_KEYS","valueFrom":{"configMapKeyRef":{"name":"halon-auth","key":"jwt-public-keys"}}},
  {"name":"AUTH_JWT_PRIVATE_KEY","valueFrom":{"secretKeyRef":{"name":"halon-secrets","key":"jwt-private-key"}}},
  {"name":"AUTH_BOOTSTRAP_ADMIN_USER","valueFrom":{"secretKeyRef":{"name":"halon-secrets","key":"bootstrap-admin-user"}}},
  {"name":"AUTH_BOOTSTRAP_ADMIN_PASSWORD","valueFrom":{"secretKeyRef":{"name":"halon-secrets","key":"bootstrap-admin-password"}}},
]
if obs == "1":
  env += [
    {"name":"OTEL_ENABLED","value":"true"},
    {"name":"OTEL_EXPORTER_OTLP_ENDPOINT","value":"otel-collector.observability.svc.cluster.local:4317"},
    {"name":"TEMPO_URL","value":"http://tempo.observability.svc.cluster.local:3200"},
  ]
print(json.dumps({"spec":{"template":{"metadata":{"annotations":{"halon.dev/config-hash":h}},"spec":{"containers":[{"name":"gateway","env":env}]}}}}))
' "$CONFIG_HASH" "$WITH_OBSERVABILITY"
  fi
}

build_agent_patch() {
  if [[ "$JSON_TOOL" == "jq" ]]; then
    jq -n \
      --arg hash "$CONFIG_HASH" \
      --arg obs "$WITH_OBSERVABILITY" \
      --arg base "$OPENAI_BASE_URL" \
      --arg model "$OPENAI_MODEL" '
      def baseEnv: [
        {"name":"AUTH_MODE","value":"jwt"},
        {"name":"AUTH_JWT_PUBLIC_KEYS","valueFrom":{"configMapKeyRef":{"name":"halon-auth","key":"jwt-public-keys"}}},
        {"name":"GATEWAY_ADMIN_TOKEN","valueFrom":{"secretKeyRef":{"name":"halon-secrets","key":"agent-gateway-token"}}},
        {"name":"OPENAI_BASE_URL","value":$base},
        {"name":"OPENAI_MODEL","value":$model}
      ];
      def obsEnv: if $obs == "1" then [
        {"name":"PROMETHEUS_URL","value":"http://prometheus.observability.svc.cluster.local:9090"}
      ] else [] end;
      {
        "spec": {
          "template": {
            "metadata": {
              "annotations": {"halon.dev/config-hash": $hash}
            },
            "spec": {
              "containers": [{
                "name": "agent",
                "env": (baseEnv + obsEnv)
              }]
            }
          }
        }
      }'
  else
    python3 -c '
import json, sys
h, obs, base, model = sys.argv[1:5]
env = [
  {"name":"AUTH_MODE","value":"jwt"},
  {"name":"AUTH_JWT_PUBLIC_KEYS","valueFrom":{"configMapKeyRef":{"name":"halon-auth","key":"jwt-public-keys"}}},
  {"name":"GATEWAY_ADMIN_TOKEN","valueFrom":{"secretKeyRef":{"name":"halon-secrets","key":"agent-gateway-token"}}},
  {"name":"OPENAI_BASE_URL","value":base},
  {"name":"OPENAI_MODEL","value":model},
]
if obs == "1":
  env.append({"name":"PROMETHEUS_URL","value":"http://prometheus.observability.svc.cluster.local:9090"})
print(json.dumps({"spec":{"template":{"metadata":{"annotations":{"halon.dev/config-hash":h}},"spec":{"containers":[{"name":"agent","env":env}]}}}}))
' "$CONFIG_HASH" "$WITH_OBSERVABILITY" "$OPENAI_BASE_URL" "$OPENAI_MODEL"
  fi
}

kubectl patch deployment gateway --type strategic -p "$(build_gateway_patch)" >/dev/null
kubectl patch deployment agent --type strategic -p "$(build_agent_patch)" >/dev/null

# 8. Wait for all rollouts
log "等待全部工作负载就绪..."
kubectl rollout status deployment/redis deployment/gateway deployment/agent --timeout=180s

if [[ "$WITH_DEMO" == "1" ]]; then
  kubectl rollout status deployment/user-service deployment/order-service --timeout=180s
fi

if [[ "$WITH_OBSERVABILITY" == "1" ]]; then
  kubectl -n observability rollout status \
    deployment/otel-collector deployment/tempo deployment/prometheus deployment/alertmanager \
    --timeout=180s
fi

if [[ "$WITH_WEB" == "1" ]]; then
  kubectl rollout status deployment/halon-web --timeout=180s
fi

printf '\n=== 核心集群状态 (default) ===\n'
make status

if [[ "$WITH_OBSERVABILITY" == "1" ]]; then
  printf '\n=== 观测栈状态 (observability) ===\n'
  kubectl -n observability get pods,services
fi

cat <<EOF

=== 启动完成 ===
1. 登录 Web 控制台 (AUTH_MODE=jwt + AUTH_LOGIN_ENABLED=true):
   - 用户名: ${HALON_ADMIN_USER}
   - 初始密码: ${HALON_ADMIN_PASSWORD}
   (首次登录会要求修改一次初始密码，后续请使用修改后的新密码登录；也可在「用户与权限」页继续创建新用户)

2. 常用端口转发命令 (按需在新终端执行):
   kubectl port-forward service/halon-web 18090:8080                          # Web 控制台: http://127.0.0.1:18090
   kubectl port-forward service/gateway   18080:8080                          # 网关业务入口: http://127.0.0.1:18080
   kubectl port-forward service/gateway-admin 19090:9090                      # 网关管理/Metrics: http://127.0.0.1:19090
   kubectl port-forward service/agent     18081:8081                          # Agent API: http://127.0.0.1:18081
   kubectl -n observability port-forward service/prometheus   19091:9090      # Prometheus: http://127.0.0.1:19091
   kubectl -n observability port-forward service/alertmanager 19093:9093      # Alertmanager: http://127.0.0.1:19093
EOF

if [[ "$USING_PLACEHOLDER_KEY" == "1" ]]; then
  cat <<EOF

[提示] 当前未配置真实的 OPENAI_API_KEY，Agent 已使用占位符启动（其余组件及 Web 控制台可正常使用，但触发 AI 故障排查时 LLM 调用会报错）。
       请编辑仓库根目录下的 .env 文件填入 OPENAI_API_KEY，然后执行:
       SKIP_BUILD=1 make minikube-up
EOF
fi
