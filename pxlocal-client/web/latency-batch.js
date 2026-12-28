// A batch follows the original selection across pagination and filtering.
// Only IDs and outcomes live here. Latency values stay in the regular cache.
export class LatencyBatch {
  constructor(ids) {
    this.outcomes = new Map(ids.map(id => [id, "pending"]));
    this.count = { available: 0, timeout: 0, failed: 0, pending: this.outcomes.size };
  }

  get total() { return this.outcomes.size; }
  get done() { return this.total - this.count.pending; }
  get retryCount() { return this.count.pending || this.count.failed + this.count.timeout; }
  get running() { return Boolean(this.request); }

  nextIDs() {
    const ids = [];
    for (const [id, status] of this.outcomes) {
      if (this.count.pending ? status === "pending" : status !== "available") ids.push(id);
    }
    return ids;
  }

  record(id, outcome) {
    const previous = this.outcomes.get(id);
    if (!previous || previous === outcome) return;
    this.count[previous]--;
    this.count[outcome]++;
    this.outcomes.set(id, outcome);
  }

  start(ids, group) {
    this.group = group;
    this.request = new AbortController();
    this.scores = new Map();
    for (const id of ids) this.record(id, "pending");
    return this.request.signal;
  }

  stop() {
    this.request?.abort();
    this.request = undefined;
    this.scores = undefined;
  }

  get details() {
    const { available, timeout, failed } = this.count;
    return [`可用 ${available}`, timeout && `超时 ${timeout}`, failed && `失败 ${failed}`].filter(Boolean).join(" · ");
  }
}
