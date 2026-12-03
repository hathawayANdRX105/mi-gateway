# mi-gateway

独立 LLM 中继数据面。无数据库、无管理面：目录经控制面 HTTP 拉取，用量经同一通道回传。

- 包名：`mi_gateway`
- 二进制：`mi-gateway`
- 最低 Zig：0.17.1
- HTTP 传输：由 `mi-http` 提供，本仓不复制实现

## 构建与测试

```sh
zig build
zig build test
zig build run -- check
zig build run -- routes
```

## 运行

```sh
GATEWAY_LISTEN=127.0.0.1:8080 \
GATEWAY_CONTROL_URL=http://127.0.0.1:3000 \
GATEWAY_CONTROL_TOKEN=replace-with-a-shared-secret \
./zig-out/bin/mi-gateway serve
```

控制契约：

- `GET /api/gateway/catalog`
- `POST /api/gateway/usage`

两端使用非空共享 `GATEWAY_CONTROL_TOKEN`，请求头为 `X-Gateway-Control-Token`。
数据面读取 `GATEWAY_CONTROL_URL` 与 `GATEWAY_CONTROL_TOKEN`；`GATEWAY_RELOAD_SECS`
控制目录重载周期，`0` 表示禁用。

## 路由范围

```text
GET  /healthz
ANY  /v1
ANY  /v1/*
ANY  /v1beta*
```

## 契约漂移检测

`tests/fixtures/gateway-catalog.json` 是 `GET /api/gateway/catalog` 响应形状的冻结样本。
管理面仓持有同一份文件；任一端改变线上形状都必须同步更新两份 fixture，并提升
`SyncMeta.schema_version`。
