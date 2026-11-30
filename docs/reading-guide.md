# Halon 源码阅读指南

> 面向首次阅读 Halon 源码的开发者与贡献者。本文从系统全貌出发，按调用链与专题组织阅读路径，帮助你高效建立对整个项目的理解。

---

## 1. 系统全貌

**一句话定位**：Halon 是一个具备故障自排查能力的云原生 Kubernetes 网关。网关负责流量代理、限流、日志采集与异常检测；当上游出现超时（504）、连接失败（502）、熔断跳闸（503）或异常突增时，网关经归一化后将事件推送给 Agent；Agent 驱动大模型调用诊断与处置工具，生成中文 Markdown 故障报告并落库。

```mermaid
flowchart LR
    C[Client] --> GW["Gateway :8080<br/>黑名单 → 限流 → 反向代理"]
    GW --> UP[上游服务]
    GW -- "异步批量" --> PG[(PostgreSQL)]
    GW -- "异常归一化 → webhook" --> AG["Agent :8081"]
    AG --> LOOP["编排队列 → LLM 工具循环"]
    LOOP -- "查日志 / 存报告" --> PG
    LOOP -- "只读查询" --> PROM[Prometheus]
    LOOP -- "只读 / 变更" --> K8S[K8s API]
    LOOP -- "状态查询 / 封禁" --> ADM["Gateway Admin :9090"]
```

### 三个核心设计原则

1. **统一事件契约 `incident.Event`**（[internal/incident/event.go](../internal/incident/event.go)）：网关与 Agent 之间仅通过该结构体通信，网关自身与具体业务服务解耦。
2. **数据面与控制面的状态边界**：网关作为无状态可扩展数据面，通过 Redis 共享黑名单、限流与跨副本异常归并状态（熔断与并发舱壁按单副本维护）；Agent 作为单实例控制面运行，通过 PostgreSQL 完成事件去重与报告持久化，并在进程内通过资源锁和冷却窗口协调并发排查。
3. **工具操作分级**：Agent 工具按 `readonly < operator < full` 三级管控，默认启用 `readonly`，在注册与执行两个阶段分别执行权限校验。

### 代码规模与阶段划分

仓库包含约 1.4 万行 Go 产品代码（63 个源码文件）与约 5,300 行 React 前端代码（30 个源码文件），可按三个阶段循序渐进：

| 阶段 | 目标 | 参考耗时 |
| --- | --- | --- |
| **第一阶段：核心主线** | 跑通端到端链路，掌握网关代理与 Agent 排查主干 | 8~10 小时 |
| **第二阶段：后端专题** | 深入异常归并、存储查询、鉴权体系与管理观测接口 | 约 10 小时 |
| **第三阶段：前端与部署** | 熟悉 Web 管理控制台与 Kubernetes 部署清单 | 6~8 小时 |

---

## 2. 第一阶段：核心主线

### 2.1 环境准备与端到端体验

先通读根目录 [AGENTS.md](../AGENTS.md) 中的架构速览与「当前已知边界」，随后在本地运行最小闭环（需准备 PostgreSQL、Redis、OpenAI 兼容 API Key，以及用于 K8s 工具的 kubeconfig）：

```bash
# 1) 启动演示上游（:8090，支持 ?delay=<ms> / ?status=<code> 故障注入）
make run-demo

# 2) 启动网关
DATABASE_DSN=postgres://... REDIS_URL=redis://localhost:6379/0 ADMIN_TOKEN=<≥12位> \
ROUTES=/api/v1/users/=http://localhost:8090 UPSTREAM_TIMEOUT=3s \
AGENT_WEBHOOK_URL=http://localhost:8081/api/v1/incidents AGENT_WEBHOOK_TOKEN=<≥12位> \
GATEWAY_HTTP_ADDR=:8080 make run-gateway

# 3) 启动 Agent（INGEST_TOKEN 与网关的 AGENT_WEBHOOK_TOKEN 一致）
DATABASE_DSN=postgres://... INGEST_TOKEN=<同上> \
OPENAI_API_KEY=... OPENAI_MODEL=... \
GATEWAY_ADMIN_URL=http://localhost:9090 GATEWAY_ADMIN_TOKEN=<网关 ADMIN_TOKEN> \
make run-agent
```

依次执行以下请求，观察流量日志与故障报告的完整流转：

| 场景 | 命令 | 观察点 |
| --- | --- | --- |
| 正常转发 | `curl localhost:8080/api/v1/users/1` | `base_logs` 表写入流量记录 |
| 错误抓包 | `curl 'localhost:8080/api/v1/users/1?status=500'` | `error_body` 表记录请求与响应正文 |
| 超时排查 | `curl 'localhost:8080/api/v1/users/1?delay=5000'` | 网关返回 504 并触发 Agent；通过 `curl -H "Authorization: Bearer $INGEST_TOKEN" localhost:8081/api/v1/incidents` 查看生成的报告 |

完整环境变量与配置说明见 [modules/gateway.md](modules/gateway.md) 和 [modules/agent.md](modules/agent.md)。

### 2.2 网关转发主路

关注核心问题：**请求进入网关后如何路由、经过哪些中间件、上游故障如何分类处理？**

1. [cmd/gateway/main.go](../cmd/gateway/main.go)：`run()` 中的依赖装配与优雅退出流程。
2. [internal/gateway/server.go](../internal/gateway/server.go)：`NewHTTPHandler` 定义的请求处理链（黑名单 → 限流 → 日志 → `ProxyHandler`）。
3. [internal/gateway/rules.go](../internal/gateway/rules.go)、[internal/gateway/ratelimit.go](../internal/gateway/ratelimit.go)：黑名单与限流后端的核心接口定义。
4. [internal/gateway/proxy.go](../internal/gateway/proxy.go)：`ParseRoutes`（最长前缀匹配）、`ProxyHandler` 与 `upstreamErrorHandler`（504/503/429/413/502 错误分类及异常标记）。
5. [internal/gateway/resilience.go](../internal/gateway/resilience.go)：`NewResilienceSet` 基于 failsafe-go 为每条路由组合重试、熔断与并发舱壁。

### 2.3 流量日志与异常上报

关注核心问题：**请求完成后，流量日志如何批量落库，异常事件如何异步送达 Agent？**

- **流量日志链路**：[internal/gateway/accesslog.go](../internal/gateway/accesslog.go)（`AccessLog` 非阻塞入队）→ [internal/trafficlog/writer.go](../internal/trafficlog/writer.go)（`BatchWriter` 攒批刷新）→ [internal/trafficlog/postgres.go](../internal/trafficlog/postgres.go)（`CreateBatch` 批量落库）。
- **异常上报链路**：[internal/gateway/incidents.go](../internal/gateway/incidents.go)（`IncidentSink.Emit` 非阻塞入队）→ [internal/gateway/notify.go](../internal/gateway/notify.go)（`IncidentNotifier.Run` 归一化调度与 `send` webhook 投递），结合 [internal/incident/event.go](../internal/incident/event.go) 理解事件结构。

### 2.4 Agent 编排与 LLM 循环

关注核心问题：**Agent 接收事件后如何去重、排队调度、驱动大模型排查并落库？**

1. [cmd/agent/main.go](../cmd/agent/main.go)：组件装配、工具注册与启动期任务恢复入口。
2. [internal/agent/server.go](../internal/agent/server.go)：`ingestIncident` 的鉴权、内存快速去重与事件提交，以及报告和会话查询接口。
3. [internal/agent/orchestrator.go](../internal/agent/orchestrator.go)、[internal/agent/session.go](../internal/agent/session.go)：`Submit`（同 `(event_type, scope_key)` 活跃 Session 防重与数据库 `Claim`）、`investigate` 执行流与 `RecoverUnfinished` 重启恢复。
4. [internal/agent/loop.go](../internal/agent/loop.go)：`RunWithProgress` 实现的 tool-calling 循环、步数回调与工具输出两级截断。
5. [internal/agent/profiles.go](../internal/agent/profiles.go)、[internal/agent/registry.go](../internal/agent/registry.go)：按事件类型匹配排查画像，以及 `Registry` 的工具级别过滤与执行调度。

### 2.5 Agent 工具层与安全护栏

关注核心问题：**大模型可以调用哪些工具，变更类操作如何控制安全边界与并发冲突？**

阅读 [internal/agent/tools/](../internal/agent/tools/) 下的四个核心文件（重点关注工具定义、参数约束与权限校验，配套说明见 [modules/agent-tools.md](modules/agent-tools.md)）：

- [observability.go](../internal/agent/tools/observability.go)：流量日志库查询与 PromQL 指标查询（只读）。
- [gateway.go](../internal/agent/tools/gateway.go)：网关 `/admin/state/*` 运行态查询与 IP 封禁。
- [kubernetes.go](../internal/agent/tools/kubernetes.go)：Pod/事件/Deployment 查询及变更工具的命名空间白名单、副本上限校验。
- [cooldown.go](../internal/agent/tools/cooldown.go)：进程内 `MemoryCooldownStore` 变更冷却与 `ResourceLocker` 按资源键串行锁。

---

## 3. 第二阶段：后端专题

完成核心主线后，可按以下专题深入细节。每个模块配有对应的 `*_test.go`，结合单元测试能够快速把握边界行为：

| 专题 | 核心文件 | 参考文档与测试要点 |
| --- | --- | --- |
| **异常归并与 Redis 后端** | [incident_coalescer.go](../internal/gateway/incident_coalescer.go)、[rules_redis.go](../internal/gateway/rules_redis.go)、[ratelimit_redis.go](../internal/gateway/ratelimit_redis.go) | 配套 `*_test.go`（基于 miniredis），覆盖即开/阈值晋升、冷却退避与并发计数 |
| **PostgreSQL 存储与迁移** | [internal/incident/store.go](../internal/incident/store.go)、[internal/trafficlog/query.go](../internal/trafficlog/query.go)、各模块 `migrations/` | 配套 [modules/incident.md](modules/incident.md)、[modules/trafficlog.md](modules/trafficlog.md)；单测基于 `sqlmock` |
| **RBAC、JWT 与本地认证** | [internal/authz/](../internal/authz/)、[cmd/halonctl/main.go](../cmd/halonctl/main.go)、[internal/identity/](../internal/identity/) | 配套 [modules/auth.md](modules/auth.md)，涵盖角色权限矩阵、Ed25519 JWT 签发校验与可选本地登录 |
| **管理接口与可观测性** | [state_handlers.go](../internal/gateway/state_handlers.go)、[observability_handlers.go](../internal/gateway/observability_handlers.go)、[trace_handlers.go](../internal/gateway/trace_handlers.go)、[tempo.go](../internal/gateway/tempo.go)、[metrics.go](../internal/gateway/metrics.go)、[tracing.go](../internal/gateway/tracing.go) | 配套 [modules/gateway.md](modules/gateway.md)；可访问 `localhost:9090/metrics` 对照指标定义 |
| **核心测试套** | [server_test.go](../internal/gateway/server_test.go)、[resilience_test.go](../internal/gateway/resilience_test.go)、[loop_test.go](../internal/agent/loop_test.go)、[orchestrator_test.go](../internal/agent/orchestrator_test.go) | 使用 `httptest` 上游与 `modelFunc` 桩验证端到端契约，执行 `make test` 运行全套竞态检测 |

---

## 4. 第三阶段：前端、部署与设计背景

- **Web 管理控制台**：[web/src/](../web/src/)，配套 [modules/web.md](modules/web.md)。
- **镜像构建与 Kubernetes 部署**：[deploy/kubernetes/](../deploy/kubernetes/)、[Makefile](../Makefile)，配套 [deployment.md](deployment.md)。
- **设计方案与演进历史**：[proposals/](proposals/) 记录了弹性观测、多副本共享状态与超时风暴抑制等关键取舍；了解模块演化脉络可使用 `git log -p -- <目标目录>`。

---

## 5. 按场景快速定位

| 场景 | 对应文件 |
| --- | --- |
| 路由前缀匹配、上游超时/重试与错误码分类 | [internal/gateway/proxy.go](../internal/gateway/proxy.go)、[resilience.go](../internal/gateway/resilience.go) |
| 异常事件的采样、归并窗口、阈值晋升与冷却 | [internal/gateway/incidents.go](../internal/gateway/incidents.go)、[notify.go](../internal/gateway/notify.go)、[incident_coalescer.go](../internal/gateway/incident_coalescer.go) |
| 流量日志落库及错误请求/响应正文捕获 | [internal/gateway/accesslog.go](../internal/gateway/accesslog.go)、[internal/trafficlog/writer.go](../internal/trafficlog/writer.go) |
| 环境变量解析、默认值与启动校验 | [internal/gateway/config.go](../internal/gateway/config.go)、[internal/agent/config.go](../internal/agent/config.go) |
| Agent 事件去重、并发 Session 管控与重启恢复 | [internal/agent/server.go](../internal/agent/server.go)、[orchestrator.go](../internal/agent/orchestrator.go)、[internal/incident/store.go](../internal/incident/store.go) |
| LLM 提示词组装、排查画像、步数上限与输出截断 | [internal/agent/loop.go](../internal/agent/loop.go)、[profiles.go](../internal/agent/profiles.go) |
| Agent 工具权限校验、命名空间白名单、冷却与资源锁 | [internal/agent/registry.go](../internal/agent/registry.go)、[tools/kubernetes.go](../internal/agent/tools/kubernetes.go)、[tools/cooldown.go](../internal/agent/tools/cooldown.go) |
| 角色权限矩阵与 JWT 认证中间件 | [internal/authz/role.go](../internal/authz/role.go)、[middleware.go](../internal/authz/middleware.go) |

---

## 6. 已知设计边界与待改进点

- **不可信内容进入模型上下文**：请求/响应体与 Pod 日志会原样送入 LLM，`operator` 及以上级别需关注提示注入风险；当前通过默认 `readonly`、命名空间白名单、副本上限、资源串行锁与冷却窗口控制影响面。
- **`k8s_scale_deployment` 支持 `replicas=0`**。
- **流量日志表尚未内置保留期或自动分区清理机制**。

---

## 7. 贡献代码前检查清单

- [ ] 阅读 [AGENTS.md](../AGENTS.md) 中的「当前已知边界」，确保改动符合既有架构约束。
- [ ] 同步更新受影响的模块文档，并与代码保持在同一提交中（见 [docs/README.md](README.md)）。
- [ ] 通过 `git log -p -- <目标目录>` 了解目标模块的近期变更上下文。
- [ ] 遵守项目代码约定（配置统一走 `LoadConfig()`、错误结构一致、异步队列有界、SQL 参数化、权限复用 `internal/authz`）。
- [ ] 提交前执行 `make test` 与 `make lint` 并确保全部通过。
