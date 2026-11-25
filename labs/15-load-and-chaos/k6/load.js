// G12 load script for k6 2.x. Environment:
//   MODE=closed  constant-vus: VUS virtual users, each sends a request, waits for the answer, then sleeps THINK s
//   MODE=open    constant-arrival-rate: RATE requests a second started on schedule whatever the answers do,
//                with PREVUS pre-allocated and at most MAXVUS virtual users to carry them
//   MODE=burst   like open, but each scheduled iteration sends BURST requests at once (http.batch); RATE is per
//                TU (default 1s)
//   URL, DURATION (30s), SUMMARY (path of the JSON summary this script writes)
import http from 'k6/http';
import { sleep } from 'k6';

const MODE = __ENV.MODE || 'open';
const DUR = __ENV.DURATION || '30s';

export const options = {
  discardResponseBodies: true,
  batch: 50, batchPerHost: 50,      // let a burst's requests run at once (k6 limits batch concurrency by default)
  summaryTrendStats: ['avg', 'min', 'med', 'max', 'p(90)', 'p(95)', 'p(99)', 'p(99.9)', 'count'],
  scenarios: MODE === 'closed'
    ? { s: { executor: 'constant-vus', vus: Number(__ENV.VUS || 10), duration: DUR } }
    : {
        s: {
          executor: 'constant-arrival-rate', rate: Number(__ENV.RATE || 100), timeUnit: __ENV.TU || '1s', duration: DUR,
          preAllocatedVUs: Number(__ENV.PREVUS || 50), maxVUs: Number(__ENV.MAXVUS || 1000),
        },
      },
};

export default function () {
  if (MODE === 'burst') {
    http.batch(Array.from({ length: Number(__ENV.BURST || 30) }, () => ['GET', __ENV.URL, null, { timeout: '60s' }]));
    return;
  }
  http.get(__ENV.URL, { timeout: '60s' });
  if (MODE === 'closed') sleep(Number(__ENV.THINK || 0.1));
}

export function handleSummary(data) {
  return { [__ENV.SUMMARY || '/out/summary.json']: JSON.stringify(data) };
}
