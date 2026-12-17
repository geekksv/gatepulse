import http from 'k6/http';
import { check, sleep } from 'k6';

export const options = {
  vus: 20,
  duration: '60s',
  thresholds: {
    http_req_failed: ['rate<0.01'],
    http_req_duration: ['p(95)<300'],
  },
};

export default function () {
  const r = http.get(__ENV.URL || 'http://localhost/healthz');
  check(r, { 'status 200': (x) => x.status === 200 });
  sleep(0.5);
}
