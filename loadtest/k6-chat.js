// k6 load test for the vLLM OpenAI-compatible API. Runs in-cluster as a Job (loadtest/k6-job.yaml, started by
// loadtest/run.sh) against http://vllm.llm:8000. Same prompts, max_tokens and sampling settings on every run, so
// runs are comparable.
//
// Env (set by run.sh through the ConfigMap k6-env; all optional except PROFILE):
//   PROFILE        smoke | warmup | baseline | ramp | steady      (see PROFILES below)
//   TEST_NAME      label stored in the summary (results/raw/<TEST_NAME>/)
//   BASE_URL       default http://vllm.llm:8000
//   MODEL          default: first model from /v1/models
//   MAX_TOKENS     default 64
//   TEMPERATURE    default 0     (set explicitly: vLLM otherwise applies the model's generation_config,
//   TOP_P          default 1      Llama 3.1 = temperature 0.6 / top_p 0.9, found in the Phase 3 traces)
//   IGNORE_EOS     default true  (vLLM extra param: always generate exactly MAX_TOKENS tokens → equal work per request)
//   RAMP_VUS       ramp profile: comma-separated VU levels, one stage each (default 1,5,10,20,40,64 = T3;
//                  T4 on the timeslice setup: RAMP_VUS=1,5,10,20)
//   STAGE_SECONDS  ramp profile: seconds per stage (default 180; use 300 for the KEDA test so scale-up can finish)
//   VUS, DURATION_S  steady profile: VUs (default 10) and seconds (default 120)
//   MAX_VUS        upper limit for any VU level (default 64: what one k6 Job with a 1-CPU limit was tested with)
//   SLEEP_S        think time between requests per VU (default 0 = closed loop, back to back)
//   CONN_REUSE     default false = a new TCP connection per request. Kubernetes Services balance per
//                  CONNECTION (kube-proxy), so with keep-alive every VU stays on the pod it first reached and a
//                  pod added by KEDA gets no traffic (Session 4: scaled pod served 0 requests). true = keep-alive.
import http from 'k6/http';
import { check, sleep } from 'k6';
import exec from 'k6/execution';
import { Counter, Rate, Trend } from 'k6/metrics';

const PROMPTS = JSON.parse(open('./prompts.json'));

const env = (k, d) => (__ENV[k] !== undefined && __ENV[k] !== '' ? __ENV[k] : d);
const PROFILE = env('PROFILE', 'smoke');
const TEST_NAME = env('TEST_NAME', PROFILE);
const BASE_URL = env('BASE_URL', 'http://vllm.llm:8000');
const MAX_TOKENS = Number(env('MAX_TOKENS', 64));
const TEMPERATURE = Number(env('TEMPERATURE', 0));
const TOP_P = Number(env('TOP_P', 1));
const IGNORE_EOS = env('IGNORE_EOS', 'true') === 'true';
const SLEEP_S = Number(env('SLEEP_S', 0));
const STAGE_S = Number(env('STAGE_SECONDS', 180));
const CONN_REUSE = env('CONN_REUSE', 'false') === 'true';
const RAMP_S = 10; // seconds to move between VU levels at the start of each stage
const MAX_VUS = Number(env('MAX_VUS', 64));

// RAMP_VUS="1,5,10" -> [1, 5, 10]; every level a whole number from 1 to MAX_VUS.
export function parseVus(text) {
  const levels = String(text).split(',').map((x) => x.trim()).filter((x) => x !== '');
  if (levels.length === 0) throw new Error('RAMP_VUS is empty (example: RAMP_VUS=1,5,10,20,40,64)');
  return levels.map((x) => {
    const n = Number(x);
    if (!Number.isInteger(n) || n < 1 || n > MAX_VUS) {
      throw new Error(`bad VU level '${x}' (whole number 1..${MAX_VUS}; raise MAX_VUS to go higher)`);
    }
    return n;
  });
}
if (!(STAGE_S > RAMP_S)) throw new Error(`STAGE_SECONDS must be > ${RAMP_S}`);

// Each stage = [VUs, seconds]. Requests are tagged with their stage, so the summary has p50/p95,
// req/s and tokens/s per stage (T3 needs them per VU level).
const PROFILES = {
  smoke:    [[2, 60]],                                         // S11 dry run
  warmup:   [[1, 120]],                                        // T1 (results discarded)
  baseline: [[1, 300]],                                        // T2 best-case latency
  ramp:     parseVus(env('RAMP_VUS', '1,5,10,20,40,64')).map((v) => [v, STAGE_S]),   // T3 / T4
  steady:   [[parseVus(env('VUS', 10))[0], Number(env('DURATION_S', 120))]],      // S12 dry burst, T5
};
if (!PROFILES[PROFILE]) throw new Error(`unknown PROFILE ${PROFILE} (use ${Object.keys(PROFILES).join(' | ')})`);

export const STAGES = PROFILES[PROFILE].map(([vus, seconds], i) => ({
  name: `s${i + 1}_vus${String(vus).padStart(2, '0')}`, vus, seconds,
}));
const TOTAL_S = STAGES.reduce((a, s) => a + s.seconds, 0);

// Custom metrics (tagged per stage like the built-in http_req_* metrics).
const genTokens = new Counter('gen_tokens');            // completion tokens returned
const promptTokens = new Counter('prompt_tokens');      // prompt tokens (incl. chat template)
const reqTokS = new Trend('req_tokens_per_s');          // completion tokens / request duration, per request
const okRate = new Rate('ok');                          // 200 + a completion with the expected length

// Submetrics only appear in the summary if a threshold names them, so each stage (and the chat requests as a
// whole, without setup's GET /v1/models) gets always-true thresholds; the real pass/fail thresholds are the
// first two.
const thresholds = {
  'http_req_failed{name:chat}': ['rate<0.01'],   // T3: "max req/s with < 1% errors"
  ok: ['rate>0.99'],
  'http_reqs{name:chat}': ['count>=0'],
  'http_req_duration{name:chat}': ['max>=0'],
};
for (const s of STAGES) {
  thresholds[`http_req_duration{stage:${s.name}}`] = ['max>=0'];
  thresholds[`gen_tokens{stage:${s.name}}`] = ['count>=0'];
  thresholds[`http_req_failed{stage:${s.name}}`] = ['rate>=0'];
}

export const options = {
  scenarios: {
    chat: {
      executor: 'ramping-vus',
      startVUs: STAGES[0].vus,
      stages: STAGES.flatMap((s) => [
        { target: s.vus, duration: `${RAMP_S}s` },
        { target: s.vus, duration: `${s.seconds - RAMP_S}s` },
      ]),
      gracefulRampDown: '60s',   // let in-flight requests finish when VUs drop at the end
      gracefulStop: '60s',
    },
  },
  thresholds,
  noConnectionReuse: !CONN_REUSE,   // see CONN_REUSE above
  summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max', 'count'],
  discardResponseBodies: false,
};

export function stageAt(elapsedS) {   // stage name for a time offset from the scenario start
  let t = 0;
  for (const s of STAGES) {
    t += s.seconds;
    if (elapsedS < t) return s.name;
  }
  return STAGES[STAGES.length - 1].name;   // graceful ramp-down tail counts as the last stage
}

export function setup() {
  let model = env('MODEL', '');
  if (!model) {
    const r = http.get(`${BASE_URL}/v1/models`, { tags: { name: 'models' } });
    if (r.status !== 200) throw new Error(`GET ${BASE_URL}/v1/models -> ${r.status}: is vLLM Ready?`);
    model = r.json('data.0.id');
  }
  return { model, t0Ms: Date.now() };   // t0 ≈ scenario start (setup finishes right before it)
}

export default function (data) {
  const elapsedS = (Date.now() - exec.scenario.startTime) / 1000;
  const stage = stageAt(elapsedS);
  const tags = { name: 'chat', stage };
  // Round-robin over the prompt set, offset per VU, so concurrent VUs send different prompts.
  const prompt = PROMPTS[(exec.vu.idInTest * 7 + exec.vu.iterationInScenario) % PROMPTS.length];
  const body = {
    model: data.model,
    messages: [
      { role: 'system', content: 'You are a concise technical assistant.' },
      { role: 'user', content: prompt },
    ],
    max_tokens: MAX_TOKENS,
    temperature: TEMPERATURE,
    top_p: TOP_P,
    stream: false,
  };
  if (IGNORE_EOS) body.ignore_eos = true;

  const res = http.post(`${BASE_URL}/v1/chat/completions`, JSON.stringify(body), {
    headers: { 'Content-Type': 'application/json' },
    timeout: '120s',
    tags,
  });

  let usage = null;
  if (res.status === 200) {
    try { usage = res.json('usage'); } catch (e) { usage = null; }
  }
  const good = check(res, {
    'status 200': (r) => r.status === 200,
    'has usage': () => usage !== null,
    'full length': () => !IGNORE_EOS || (usage !== null && usage.completion_tokens === MAX_TOKENS),
  }, tags);
  okRate.add(good, tags);
  if (usage) {
    genTokens.add(usage.completion_tokens, tags);
    promptTokens.add(usage.prompt_tokens, tags);
    if (res.timings.duration > 0) reqTokS.add(usage.completion_tokens / (res.timings.duration / 1000), tags);
  }
  if (SLEEP_S > 0) sleep(SLEEP_S);
}

// ---------------------------------------------------------------------------------------------------------
// End-of-test output: a short table on stdout, then the full JSON between markers (run.sh cuts it out of the
// Job log into results/raw/<test>/k6-summary.json; no files need to be copied out of the finished pod).
const val = (m, stat) => (m && m.values && m.values[stat] !== undefined ? m.values[stat] : null);
const fmt = (x, d = 2) => (x === null || Number.isNaN(x) ? '-' : Number(x).toFixed(d));

export function buildReport(data) {
  const M = data.metrics;
  const t0 = data.setup_data ? data.setup_data.t0Ms : null;
  let offset = 0;
  const stages = STAGES.map((s) => {
    const dur = M[`http_req_duration{stage:${s.name}}`];
    const tok = M[`gen_tokens{stage:${s.name}}`];
    const fail = M[`http_req_failed{stage:${s.name}}`];
    const n = val(dur, 'count') || 0;
    const row = {
      stage: s.name, vus: s.vus, seconds: s.seconds,
      start_ms: t0 === null ? null : t0 + offset * 1000,
      end_ms: t0 === null ? null : t0 + (offset + s.seconds) * 1000,
      requests: n,
      req_per_s: n / s.seconds,
      gen_tokens_per_s: (val(tok, 'count') || 0) / s.seconds,
      error_rate: val(fail, 'rate'),
      p50_s: val(dur, 'med') === null ? null : val(dur, 'med') / 1000,
      p95_s: val(dur, 'p(95)') === null ? null : val(dur, 'p(95)') / 1000,
      p99_s: val(dur, 'p(99)') === null ? null : val(dur, 'p(99)') / 1000,
    };
    offset += s.seconds;
    return row;
  });
  // Totals = chat requests only (setup's GET /v1/models is not a test request: Session 4 totals were +1).
  const chatDur = M['http_req_duration{name:chat}'];
  const total = {
    requests: val(M['http_reqs{name:chat}'], 'count'),
    error_rate: val(M['http_req_failed{name:chat}'], 'rate'),
    ok_rate: val(M.ok, 'rate'),
    gen_tokens: val(M.gen_tokens, 'count'),
    prompt_tokens: val(M.prompt_tokens, 'count'),
    p50_s: val(chatDur, 'med') === null ? null : val(chatDur, 'med') / 1000,
    p95_s: val(chatDur, 'p(95)') === null ? null : val(chatDur, 'p(95)') / 1000,
    req_tokens_per_s_med: val(M.req_tokens_per_s, 'med'),
  };
  const thresholdsFailed = Object.entries(M)
    .filter(([, m]) => m.thresholds && Object.values(m.thresholds).some((t) => t.ok === false))
    .map(([k]) => k);
  return {
    test_name: TEST_NAME, profile: PROFILE, base_url: BASE_URL,
    model: data.setup_data ? data.setup_data.model : null,
    request: { max_tokens: MAX_TOKENS, temperature: TEMPERATURE, top_p: TOP_P, ignore_eos: IGNORE_EOS, sleep_s: SLEEP_S, conn_reuse: CONN_REUSE, prompts: PROMPTS.length },
    planned_seconds: TOTAL_S, scenario_start_ms: t0,
    stages, total, thresholds_failed: thresholdsFailed,
    k6: data,
  };
}

export function handleSummary(data) {
  const r = buildReport(data);
  const lines = [
    `test=${r.test_name} profile=${r.profile} model=${r.model} max_tokens=${MAX_TOKENS} temperature=${TEMPERATURE} top_p=${TOP_P} ignore_eos=${IGNORE_EOS} conn_reuse=${CONN_REUSE}`,
    'stage          VUs   reqs   req/s   tok/s   err%    p50 s   p95 s   p99 s',
    ...r.stages.map((s) => [
      s.stage.padEnd(13), String(s.vus).padStart(4), String(s.requests).padStart(6),
      fmt(s.req_per_s).padStart(7), fmt(s.gen_tokens_per_s, 1).padStart(7),
      fmt(s.error_rate === null ? null : s.error_rate * 100).padStart(6),
      fmt(s.p50_s).padStart(8), fmt(s.p95_s).padStart(7), fmt(s.p99_s).padStart(7),
    ].join(' ')),
    `total: requests=${r.total.requests} errors=${fmt((r.total.error_rate || 0) * 100)}% ok=${fmt((r.total.ok_rate || 0) * 100)}% ` +
      `gen_tokens=${r.total.gen_tokens} p50=${fmt(r.total.p50_s)}s p95=${fmt(r.total.p95_s)}s per-request tok/s (median)=${fmt(r.total.req_tokens_per_s_med, 1)}`,
    `thresholds failed: ${r.thresholds_failed.length ? r.thresholds_failed.join(', ') : 'none'}`,
  ];
  return {
    stdout: `\n${lines.join('\n')}\n=====K6_SUMMARY_JSON_BEGIN=====\n${JSON.stringify(r)}\n=====K6_SUMMARY_JSON_END=====\n`,
  };
}