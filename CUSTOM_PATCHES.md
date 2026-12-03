# Custom Patches (`static-proxy`)

This document tracks every modification made to upstream `kure29/flyx` files for the **Static IP Proxy Pool & Server-side Chained Outbound** feature. All hooks in upstream files are wrapped in `// [CUSTOM:static-proxy] START` ... `// [CUSTOM:static-proxy] END` (or `{/* [CUSTOM:static-proxy] START */}` ... `{/* [CUSTOM:static-proxy] END */}` in JSX) to keep upstream merges straightforward.

## Added Files (Upstream-Conflict-Free)

| Area | File | Purpose |
|---|---|---|
| Docs | `CUSTOM_PATCHES.md` | Patch registry for upstream sync & merge conflict resolution. |
| Models | `go-backend/internal/store/model/static_proxy.go` | Independent GORM models: `static_proxies`, `static_proxy_bindings`, `static_proxy_binding_groups`, `static_proxy_kernel_sync`. |
| Repo | `go-backend/internal/store/repo/static_proxy.go` | CRUD, transactional pool and binding changes, revision-checked token writes, group linking, lifecycle cleanup, and revision and expiry tracking. |
| Repo Tests | `go-backend/internal/store/repo/static_proxy_test.go` | SQLite migration, delete guards, revision-safe probe updates, sync tracking tests. |
| Domain Service | `go-backend/internal/static_proxy/secrets.go` | Versioned AES-256-GCM encryption derived from `JWT_SECRET`, per-subscription credential derivation, token hashing and credential-safe diagnostic helpers. |
| Domain Service | `go-backend/internal/static_proxy/import.go` | Multi-format proxy list parser & masked preview, endpoint-free default names, and structured per-line errors. |
| Domain Service | `go-backend/internal/static_proxy/probe.go` | SSRF-guarded SOCKS5 (remote DNS `ATYP=0x03`) & HTTP CONNECT HTTPS IP echo prober. |
| Domain Service | `go-backend/internal/static_proxy/service.go` | Inbound protocol compatibility checks, expiry/status helpers, subscription metering trade-off check. |
| Service Tests | `go-backend/internal/static_proxy/static_proxy_test.go` | Import parsing, secret encryption/redaction, and mock SOCKS5/HTTP CONNECT probe tests. |
| Kernel Injection | `go-backend/internal/kernel/static_proxy.go` | Xray & sing-box config injection (`clients`/`users`, deduplicated `static-out-{id}`, UDP/QUIC block/reject, scoped deny precedence, and inbound-specific upstream socket policies). |
| Kernel Tests | `go-backend/internal/kernel/static_proxy_test.go` | Zero-binding byte-identical regression, Xray/sing-box injection, pipeline dedupe/chain tests. |
| HTTP Handlers | `go-backend/internal/http/handler/static_proxy.go` | Pool CRUD, batch import preview/commit, single & batch probe handlers. |
| HTTP Handlers | `go-backend/internal/http/handler/static_proxy_source.go` | Landing node/inbound & relay tunnel source discovery and target validation. |
| HTTP Handlers | `go-backend/internal/http/handler/static_proxy_binding.go` | Binding CRUD, batch permutation creation, hot-rebind, group assignment, share links, export token, probe, retry. |
| HTTP Handlers | `go-backend/internal/http/handler/static_proxy_sync.go` | Kernel binding resolution, sync state tracking, revision/hash acknowledgment, applied expiry bounds, background reconciliation, safe public labels, and diagnostic suppression. |
| HTTP Handlers | `go-backend/internal/http/handler/static_proxy_subscription.go` | Public standalone subscription endpoint `/api/v1/open_api/static-proxy-sub/{token}`. |
| Contract Tests | `go-backend/tests/contract/static_proxy_contract_test.go` | End-to-end pool import, tunnel binding, hot-rebind, subscription redaction, and quota revocation tests. |
| Frontend API | `vite-frontend/src/api/static_proxy.ts` | Typed API client for all static proxy pool & binding endpoints. |
| Frontend UI | `vite-frontend/src/pages/static_proxy/pool.tsx` | Admin page for Static IP Pool management & batch probing. |
| Frontend UI | `vite-frontend/src/pages/static_proxy/proxy-form.tsx` | Create/edit StaticProxy modal. |
| Frontend UI | `vite-frontend/src/pages/static_proxy/import-modal.tsx` | Batch import modal with live debounced masked preview. |
| Frontend UI | `vite-frontend/src/pages/static_proxy/bindings.tsx` | Admin page for Static IP Bindings, chain display, hot-rebind, sync status & probe. |
| Frontend UI | `vite-frontend/src/pages/static_proxy/binding-form.tsx` | Single binding modal & batch permutation (`sources × static_proxies`) modal. |
| Frontend UI | `vite-frontend/src/pages/static_proxy/share-modal.tsx` | Single-node share/QR, standalone subscription token, rebind, and group assignment modals. |

## Modified Upstream Files & Hook Points

| File | Hook Point | Purpose |
|---|---|---|
| `go-backend/internal/store/repo/repository.go` | `autoMigrateModels()` | Register the 4 independent `StaticProxy*` models in GORM `AutoMigrate`. |
| `go-backend/internal/kernel/render.go` | `RenderOptions`, `RenderWith()` | Pass `StaticProxyBindings` to Xray/sing-box renderers. |
| `go-backend/internal/kernel/render_xray.go` | `renderXray()`, `renderXrayWith()` | Inject static credentials and routes before applying outbound IP policies. |
| `go-backend/internal/kernel/render_singbox.go` | `renderSingbox()` | Inject static credentials and routes before applying outbound IP policies. |
| `go-backend/internal/kernel/egress.go` | `applyOutboundIPPolicies()` | Apply the inbound socket/IP family policy to its static upstream outbound. |
| `go-backend/internal/kernel/share.go` | `Endpoint` | Add in-memory `StaticProxyBindingID` field to keep static bindings distinct. |
| `go-backend/internal/kernel/sub_options.go` | `FilterEndpoints()`, `ProcessNodes()` | Prevent `prefer_relay` and `Dedupe` from collapsing distinct static proxy bindings. |
| `go-backend/internal/kernel/sub_chain.go` | `markChain()` | Skip client-side chaining (`ChainRole`) on server-side static proxy bindings. |
| `go-backend/internal/http/handler/handler.go` | `Handler.Register()` | Register `/api/v1/static-proxy/*`, `/api/v1/static-proxy-binding/*`, and `/api/v1/open_api/static-proxy-sub/` routes. |
| `go-backend/internal/http/handler/jobs.go` | `Handler.StartBackgroundJobs()` | Start `runStaticProxySyncLoop()` background reconciliation & expiry worker. |
| `go-backend/internal/http/handler/kernel.go` | Imports, `kernelViews()`, `kernelControl()`, `kernelLogs()`, `inboundSave()`, `buildKernelApplyPayloadWith()`, `buildKernelApplyPayloadSnapshot()`, `checkKernelVersionFits()`, `applyKernelWith()`, `pollNodeKernels()` | Restrict diagnostics, validate the landing protocol and version, and acknowledge only the captured revision and rendered hash. |
| `go-backend/internal/http/handler/kernel_probe.go` | Imports, `probePublicStaticProxyEntry()` | Resolve and validate a public entry IP before dialing and reuse the structured reachability errors. |
| `go-backend/internal/http/handler/kernel_relay.go` | `inboundRelayDelete()` | Immediately reconcile kernels that carried credentials for the removed relay. |
| `go-backend/internal/http/handler/node_group.go` | `groupSource()`, group view and request types, `nodeGroupView()`, `validate()`, `nodeGroupSave()`, `nodeGroupDelete()`, `nodeGroupPreview()` | Support static-only group create, edit, list, and preview, and reconcile static credentials when associations change. |
| `go-backend/internal/http/handler/subscription.go` | `syncSubscriptions()`, `subscriptionSave()`, `subscriptionDelete()`, `resetSubscriptionLink()`, `subscriptionBatch()` | Push static credentials when subscriptions change, including both previous and updated landing kernels. |
| `go-backend/internal/store/repo/repository_subscription.go` | `SaveSubscription()`, `DeleteSubscription()` | Queue the former and current group kernels in the subscription transaction. |
| `go-backend/internal/store/repo/repository_node_group.go` | `DeleteNodeGroup()` | Queue affected kernels and delete static group links in the same transaction. |
| `go-backend/internal/store/repo/repository_kernel.go` | `DeleteNodeKernel()`, `deleteNodeKernelsTx()`, `DeleteNodeInbound()`, `DeleteInboundRelay()` | Remove orphaned bindings and group links, queue cleanup on live kernels, and remove sync records for deleted kernels. |
| `go-backend/internal/store/repo/repository_flow.go` | `UpdateForwardStatus()` | Queue relay landing kernels atomically on pause or resume. |
| `go-backend/internal/store/repo/repository_mutations.go` | `DeleteForwardCascade()`, `BatchUpdateForwardStatus()` | Queue relay landing kernels on forward removal and batch status changes. |
| `go-backend/internal/store/repo/repository_backup.go` | `exportAll()` | Record why encrypted static proxy rows use the database backup workflow. |
| `doc/guide/backup.md` | Static IP Pool and binding backup instructions | Document database backup for SQLite and PostgreSQL and separate safekeeping of the original `JWT_SECRET`. |
| `go-backend/internal/http/middleware/request_log.go` | `RequestLog()` | Redact `/api/v1/open_api/static-proxy-sub/{token}` tokens from HTTP access logs. |
| `vite-frontend/src/App.tsx` | Lazy imports, `App()` routes | Register admin routes `/static-proxy` and `/static-proxy-bindings`. |
| `vite-frontend/src/layouts/admin.tsx` | `AdminLayout()` | Add desktop sidebar entries for 静态IP池 and 静态组合. |
| `vite-frontend/src/pages/profile.tsx` | `ProfilePage()` | Add H5 "更多 → 管理" shortcuts for static proxy pool & bindings. |
| `vite-frontend/src/layouts/h5.tsx` | `H5Layout()` | Highlight "更多" tab when visiting `/static-proxy` or `/static-proxy-bindings`. |
| `vite-frontend/src/api/index.ts` | `NodeGroupItem`, `NodeGroupDraft` | Include static binding IDs in the normal group API. |
| `vite-frontend/src/pages/subscription/node-groups.tsx` | Imports, `groupSourceText()`, `groupDraftFrom()`, `NodeGroupEditor()` | Display static group members and allow selecting them in the normal group editor. |
