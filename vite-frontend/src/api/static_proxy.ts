import Network from "@/api/network";

export type StaticProxyProtocol = "socks5" | "http";
export type StaticProxyStatus = "unknown" | "online" | "offline";
export type StaticProxySourceType = "node" | "tunnel";
export type StaticProxySyncStatus = "pending" | "applied" | "failed";

export interface StaticProxyItem {
  id: number;
  name: string;
  protocol: StaticProxyProtocol;
  host: string;
  port: number;
  username: string;
  hasPassword: boolean;
  udpEnabled: boolean;
  countryCode: string;
  region: string;
  tags: string[];
  exitIp: string;
  latencyMs: number | null;
  status: StaticProxyStatus;
  probeReason: string;
  lastCheckedAt: number | null;
  expiresAt: number | null;
  expired: boolean;
  remark: string;
  enabled: boolean;
  bindingCount: number;
  revision: number;
  createdAt: number;
  updatedAt: number;
}

export interface StaticProxyMutationPayload {
  id?: number;
  name: string;
  protocol: StaticProxyProtocol;
  host: string;
  port: number;
  username: string;
  password?: string;
  clearPassword?: boolean;
  udpEnabled: boolean;
  countryCode: string;
  region: string;
  tags: string[];
  expiresAt: number | null;
  remark: string;
  enabled: boolean;
}

export interface StaticProxyImportEntry {
  line: number;
  rawMasked: string;
  name: string;
  protocol: StaticProxyProtocol;
  host: string;
  port: number;
  username: string;
  hasPassword: boolean;
  remark: string;
  valid: boolean;
  errorCode?: string;
  error?: string;
}

export interface StaticProxyImportPreview {
  items: StaticProxyImportEntry[];
  totalCount: number;
  validCount: number;
  invalidCount: number;
}

export interface StaticProxyProbeResult {
  proxyId: number;
  revision: number;
  ok: boolean;
  status: StaticProxyStatus;
  exitIp?: string;
  latencyMs?: number;
  errorCode?: string;
  error?: string;
  checkedAt: number;
}

export interface StaticProxyNodeSource {
  sourceType: "node";
  sourceId: number;
  nodeId: number;
  nodeName: string;
  nodeOnline: boolean;
  kernelId: number;
  kernelType: string;
  kernelStatus: string;
  inboundId: number;
  inboundName: string;
  protocol: string;
  shareAddress: string;
  sharePort: number;
  enabled: boolean;
  compatible: boolean;
  reason?: string;
}

export interface StaticProxyTunnelSource {
  sourceType: "tunnel";
  sourceId: number;
  sourceRelayId: number;
  tunnelName: string;
  relayName: string;
  forwardId: number;
  forwardStatus: number;
  shareHost: string;
  entries: Array<{
    Host?: string;
    Port?: number;
    host?: string;
    port?: number;
  }>;
  targetNodeId: number;
  targetNodeName: string;
  targetNodeOnline: boolean;
  targetKernelId: number;
  targetKernelType: string;
  targetInboundId: number;
  targetInboundName: string;
  targetProtocol: string;
  compatible: boolean;
  reason?: string;
}

export interface StaticProxySourcesData {
  nodes: StaticProxyNodeSource[];
  tunnels: StaticProxyTunnelSource[];
  rawTunnels: Array<{
    id: number;
    name: string;
    status: number;
    relayCount: number;
  }>;
  nodeGroups: Array<{ id: number; name: string }>;
}

export interface StaticProxyBindingItem {
  id: number;
  name: string;
  staticProxyId: number;
  staticProxyName: string;
  staticProxyProtocol: StaticProxyProtocol;
  staticProxyHost: string;
  staticProxyPort: number;
  staticProxyExitIp: string;
  staticProxyStatus: StaticProxyStatus;
  staticProxyLatencyMs: number | null;
  staticProxyRegion: string;
  staticProxyUdpEnabled: boolean;
  staticProxyActive: boolean;
  sourceType: StaticProxySourceType;
  sourceId: number;
  sourceRelayId: number | null;
  sourceLabel: string;
  entryEndpoints: string[];
  targetNodeId: number;
  targetNodeName: string;
  targetKernelId: number;
  targetKernelType: string;
  targetInboundId: number;
  targetInboundName: string;
  targetInboundProtocol: string;
  routeUser: string;
  hasExportToken: boolean;
  groupIds: number[];
  compatibleFormats: string[];
  incompatibleReason?: string;
  syncStatus: StaticProxySyncStatus;
  syncError?: string;
  desiredRevision: number;
  appliedRevision: number;
  chainSummary: string;
  enabled: boolean;
  sortOrder: number;
  createdAt: number;
  updatedAt: number;
}

export interface StaticProxyBindingShareEntry {
  name: string;
  kind: "direct" | "relay";
  host: string;
  port: number;
  uri: string;
  surge: string;
}

export interface StaticProxyBindingProbeResult {
  ok: boolean;
  mode: "end_to_end" | "split_check";
  kernelSynced: boolean;
  entryReachable: boolean;
  entryLatencyMs: number;
  upstreamOk: boolean;
  exitIp?: string;
  latencyMs?: number;
  errorCode?: string;
  error?: string;
  checkedAt: number;
}

export const listStaticProxies = (params?: {
  query?: string;
  status?: string;
  protocol?: string;
  countryCode?: string;
  enabled?: boolean;
  page?: number;
  pageSize?: number;
}) =>
  Network.post<{ items: StaticProxyItem[]; total: number }>(
    "/static-proxy/list",
    params ?? {},
  );

export const createStaticProxy = (payload: StaticProxyMutationPayload) =>
  Network.post<StaticProxyItem>("/static-proxy/create", payload);

export const updateStaticProxy = (payload: StaticProxyMutationPayload) =>
  Network.post<StaticProxyItem>("/static-proxy/update", payload);

export const deleteStaticProxy = (id: number) =>
  Network.post<void>("/static-proxy/delete", { id });

export const previewStaticProxyImport = (payload: {
  text: string;
  defaultProtocol: StaticProxyProtocol;
  remarkSeparator: string;
}) =>
  Network.post<StaticProxyImportPreview>(
    "/static-proxy/import/preview",
    payload,
  );

export const importStaticProxies = (payload: {
  text: string;
  defaultProtocol: StaticProxyProtocol;
  remarkSeparator: string;
  countryCode?: string;
  region?: string;
  tags?: string[];
  udpEnabled?: boolean;
  expiresAt?: number | null;
  enabled?: boolean;
}) =>
  Network.post<{
    createdCount: number;
    skippedCount: number;
    createdIds: number[];
    invalidItems: StaticProxyImportEntry[];
  }>("/static-proxy/import", payload);

export const probeStaticProxy = (id: number) =>
  Network.post<{
    result: StaticProxyProbeResult;
    item: StaticProxyItem | null;
  }>("/static-proxy/probe", { id }, { timeout: 25000 });

export const MAX_STATIC_PROXY_BATCH_PROBE = 100;

export const probeStaticProxyBatch = (ids?: number[]) =>
  Network.post<{
    totalCount: number;
    onlineCount: number;
    offlineCount: number;
    results: StaticProxyProbeResult[];
    omittedCount: number;
  }>("/static-proxy/probe-batch", { ids: ids ?? [] }, { timeout: 150000 });

export const listStaticProxyBindings = () =>
  Network.post<{ items: StaticProxyBindingItem[] }>(
    "/static-proxy-binding/list",
    {},
  );

export const getStaticProxyBindingSources = () =>
  Network.post<StaticProxySourcesData>("/static-proxy-binding/sources", {});

export const createStaticProxyBinding = (payload: {
  name?: string;
  staticProxyId: number;
  sourceType: StaticProxySourceType;
  sourceId: number;
  sourceRelayId?: number | null;
  groupIds?: number[];
  enabled?: boolean;
}) =>
  Network.post<StaticProxyBindingItem>("/static-proxy-binding/create", payload);

export const updateStaticProxyBinding = (payload: {
  id: number;
  name: string;
  staticProxyId: number;
  sourceType: StaticProxySourceType;
  sourceId: number;
  sourceRelayId?: number | null;
  groupIds?: number[];
  enabled: boolean;
}) =>
  Network.post<StaticProxyBindingItem>("/static-proxy-binding/update", payload);

export const deleteStaticProxyBinding = (id: number) =>
  Network.post<void>("/static-proxy-binding/delete", { id });

export const toggleStaticProxyBinding = (id: number, enabled: boolean) =>
  Network.post<StaticProxyBindingItem>("/static-proxy-binding/toggle", {
    id,
    enabled,
  });

export const batchCreateStaticProxyBindings = (payload: {
  sources: Array<{
    sourceType: StaticProxySourceType;
    sourceId: number;
    sourceRelayId?: number | null;
  }>;
  staticProxyIds: number[];
  namePrefix?: string;
  groupIds?: number[];
  enabled?: boolean;
}) =>
  Network.post<{
    createdCount: number;
    createdIds: number[];
    skipped: string[];
    warnings: string[];
  }>("/static-proxy-binding/batch-create", payload, { timeout: 60000 });

export const rebindStaticProxyBinding = (id: number, staticProxyId: number) =>
  Network.post<StaticProxyBindingItem>("/static-proxy-binding/rebind", {
    id,
    staticProxyId,
  });

export const setStaticProxyBindingGroups = (
  bindingId: number,
  groupIds: number[],
) =>
  Network.post<StaticProxyBindingItem>("/static-proxy-binding/groups", {
    bindingId,
    groupIds,
  });

export const getStaticProxyBindingShare = (id: number) =>
  Network.post<{ entries: StaticProxyBindingShareEntry[] }>(
    "/static-proxy-binding/share",
    { id },
  );

export const manageStaticProxyBindingExportToken = (
  id: number,
  revoke = false,
) =>
  Network.post<{
    hasExportToken: boolean;
    token?: string;
    path?: string;
  }>("/static-proxy-binding/export-token", { id, revoke });

export const probeStaticProxyBinding = (id: number) =>
  Network.post<StaticProxyBindingProbeResult>(
    "/static-proxy-binding/probe",
    { id },
    { timeout: 25000 },
  );

export const retryStaticProxyBindingSync = (kernelId = 0) =>
  Network.post<{ retriedCount: number; warnings: string[] }>(
    "/static-proxy-binding/retry",
    { kernelId },
    { timeout: 60000 },
  );
