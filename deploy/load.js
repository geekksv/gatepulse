// k6 load test: GET /healthz through Traefik (the full path: TLS -> Traefik -> API -> Postgres + Redis).
// Usage: k6 run -e URL=https://your-domain/healthz deploy/load.js
//        k6 run -e URL=... -e DURATION=90s -e SUMMARY=/tmp/k6.json deploy/load.js
// 20 virtual users x 2 requests/s each = ~40 req/s, below Traefik's 50 req/s per-IP limit.
import http from 'k6/http';
import { check, sleep } from 'k6';

export const options = {
  vus: Number(__ENV.VUS || 20),
  duration: __ENV.DURATION || '60s',
  insecureSkipTLSVerify: __ENV.INSECURE === '1',
  thresholds: {
    http_req_failed: ['rate<0.01'],
    http_req_duration: ['p(95)<300'],
  },
};

export default function () {
  const r = http.get(__ENV.URL || 'https://localhost/healthz', { timeout: '5s' });
  check(r, { 'status 200': (x) => x.status === 200 });
  sleep(0.5);
}

// Short, readable summary (and a JSON file for deploy/stats.sh when SUMMARY is set).
export function handleSummary(data) {
  const m = data.metrics;
  const total = m.http_reqs.values.count;
  const failed = Math.round(m.http_req_failed.values.rate * total);
  const text =
    `requests: ${total}  failed: ${failed}  success: ${(100 * (total - failed) / total).toFixed(2)}%\n` +
    `throughput: ${m.http_reqs.values.rate.toFixed(1)} req/s\n` +
    `latency p50: ${m.http_req_duration.values.med.toFixed(1)} ms  ` +
    `p95: ${m.http_req_duration.values['p(95)'].toFixed(1)} ms  ` +
    `max: ${m.http_req_duration.values.max.toFixed(1)} ms\n`;
  const out = { stdout: text };
  if (__ENV.SUMMARY) {
    out[__ENV.SUMMARY] = JSON.stringify({ total, failed, rps: m.http_reqs.values.rate,
      p50: m.http_req_duration.values.med, p95: m.http_req_duration.values['p(95)'] });
  }
  return out;
}
