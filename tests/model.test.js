const assert = require("assert")
const fs = require("fs")
const path = require("path")
const Model = require("../Model.js")

let passed = 0
function test(name, fn) {
  fn()
  passed++
  console.log("PASS:", name)
}

test("sanitizePlainText neutralizes HTML/img markup and control chars", () => {
  const tracker = '<img src="https://example.invalid/tracker">\n<b>evil</b>\u0000'
  const out = Model.sanitizePlainText(tracker, 200)
  assert.ok(!out.includes("<"), "must not contain <")
  assert.ok(!out.includes(">"), "must not contain >")
  assert.ok(!out.includes("\n"), "must not contain newline")
  assert.ok(!out.includes("\u0000"), "must not contain NUL")
  assert.ok(out.includes("\u2039img"), "replaces < with safe angle quotation")
})

test("sanitizePlainText enforces maximum length", () => {
  const longText = "a".repeat(300)
  const out = Model.sanitizePlainText(longText, 24)
  assert.strictEqual(out.length, 24)
  assert.ok(out.endsWith("\u2026"))
})

test("parseFetchResponse normalizes balance, analytics, runway, and sorts models", () => {
  const now = 1764800000
  const payload = {
    ok: true,
    status: 200,
    errorCode: "",
    error: "",
    keySource: "plugin",
    hasSavedKey: true,
    days: 30,
    tz: "Europe/Berlin",
    fetchedAt: now,
    balance: {
      object: "balance",
      balance_usd: 25.5,
      held_usd: 0.5,
      available_usd: 25.0
    },
    analytics: {
      totals: {
        requests: 420,
        done: 415,
        failed: 5,
        stopped: 0,
        cost_usd: 15.0,
        saved_usd: 6.5,
        prompt_tokens: 1200000,
        completion_tokens: 300000,
        cached_tokens: 400000,
        ttft_p50_ms: 420,
        ttft_p95_ms: 1400,
        latency_p50_ms: 1900,
        latency_p95_ms: 5200,
        tps_p50: 74.3,
        streamed: 390
      },
      previous: {
        requests: 300,
        done: 300,
        failed: 0,
        cost_usd: 20.0
      },
      series: [
        { t: now - 86400 * 6, cost_usd: 1.0, requests: 20, prompt_tokens: 1000, completion_tokens: 500 },
        { t: now - 86400 * 5, cost_usd: 1.0, requests: 20, prompt_tokens: 1000, completion_tokens: 500 },
        { t: now - 86400 * 4, cost_usd: 1.0, requests: 20, prompt_tokens: 1000, completion_tokens: 500 },
        { t: now - 86400 * 3, cost_usd: 1.0, requests: 20, prompt_tokens: 1000, completion_tokens: 500 },
        { t: now - 86400 * 2, cost_usd: 1.0, requests: 20, prompt_tokens: 1000, completion_tokens: 500 },
        { t: now - 86400 * 1, cost_usd: 1.0, requests: 20, prompt_tokens: 1000, completion_tokens: 500 },
        { t: now, cost_usd: 1.0, requests: 20, prompt_tokens: 1000, completion_tokens: 500 }
      ],
      by_model: [
        { model: "openai/gpt-4.1-mini", cost_usd: 2.0, requests: 100, prompt_tokens: 50000, completion_tokens: 10000 },
        { model: "anthropic/claude-sonnet-4", cost_usd: 10.0, saved_usd: 4.5, requests: 250, prompt_tokens: 900000, completion_tokens: 200000 },
        { model: "<img src=x onerror=alert(1)>", cost_usd: 3.0, requests: 70 }
      ],
      by_kind: [
        { kind: "text", cost_usd: 14.0, requests: 410 },
        { kind: "image", cost_usd: 1.0, requests: 10 }
      ],
      errors: [
        { code: "rate_limited", http: 429, side: "you", count: 5, model: "<script>x</script>", message: "<b>Too fast</b>", retryable: true }
      ],
      peak: { t: now - 3600, requests: 18 },
      limited: false
    }
  }

  const parsed = Model.parseFetchResponse(JSON.stringify(payload))
  assert.strictEqual(parsed.ok, true)
  assert.strictEqual(parsed.balance.availableUsd, 25.0)
  assert.strictEqual(parsed.balance.heldUsd, 0.5)
  assert.strictEqual(parsed.analytics.totals.totalTokens, 1500000)
  assert.strictEqual(parsed.runwayDays, 25.0) // $25 / ($7/7 days)
  assert.strictEqual(parsed.analytics.byModel[0].name, "anthropic/claude-sonnet-4")
  assert.ok(!parsed.analytics.byModel[1].name.includes("<"))
  assert.ok(!parsed.analytics.errors[0].model.includes("<"))
  assert.ok(!parsed.analytics.errors[0].message.includes("<"))
})

test("parseFetchResponse enforces collection bounds on oversized payloads", () => {
  const bigSeries = []
  for (let i = 0; i < 500; i++) bigSeries.push({ t: 1700000000 + i * 3600, cost_usd: 0.1, requests: 1 })
  const bigModels = []
  for (let i = 0; i < 100; i++) bigModels.push({ model: "m-" + i, cost_usd: i * 0.01, requests: 1 })
  const bigErrors = []
  for (let i = 0; i < 50; i++) bigErrors.push({ code: "err_" + i, count: i + 1 })

  const parsed = Model.parseFetchResponse(JSON.stringify({
    ok: true,
    days: 90,
    analytics: {
      totals: { cost_usd: 50, requests: 500 },
      series: bigSeries,
      by_model: bigModels,
      errors: bigErrors
    }
  }))
  assert.strictEqual(parsed.analytics.series.length, Model.MAX_SERIES_POINTS)
  assert.strictEqual(parsed.analytics.byModel.length, Model.MAX_BREAKDOWN_ROWS)
  assert.strictEqual(parsed.analytics.errors.length, Model.MAX_ERROR_ROWS)
})

test("buildBarTooltip produces safe plain text without markup", () => {
  const t = (k) => {
    if (k === "tooltip.balance") return "Balance %1"
    if (k === "tooltip.spend") return "%1 spend %2 <img src=x>"
    if (k === "tooltip.saved") return "Saved %1"
    return k
  }
  const tip = Model.buildBarTooltip(
    { availableUsd: 12.05, balanceUsd: 12.4, heldUsd: 0.35 },
    { totals: { costUsd: 4.2, savedUsd: 1.8 } },
    30,
    t
  )
  assert.ok(!tip.includes("<"))
  assert.ok(!tip.includes(">"))
  assert.ok(tip.includes("$12.05"))
  assert.ok(tip.includes("$4.20"))
  assert.ok(tip.includes("$1.80"))
})

test("formatters handle small costs, compact numbers, latency, and deltas", () => {
  assert.strictEqual(Model.formatUsd(0.0025), "$0.0025")
  assert.strictEqual(Model.formatUsd(12.4), "$12.40")
  assert.strictEqual(Model.formatUsd(1250, null, true), "$1.3k")
  assert.strictEqual(Model.formatCompactCount(950), "950")
  assert.strictEqual(Model.formatCompactCount(15400), "15K")
  assert.strictEqual(Model.formatCompactCount(2450000), "2.45M")
  assert.strictEqual(Model.formatLatencyMs(420), "420 ms")
  assert.strictEqual(Model.formatLatencyMs(2340), "2.34 s")
  assert.strictEqual(Model.formatTps(88.4), "88.4 tok/s")

  const down = Model.computeDelta(15, 20)
  assert.strictEqual(down.direction, "down")
  assert.strictEqual(down.text, "\u219325.0%")

  const up = Model.computeDelta(30, 20)
  assert.strictEqual(up.direction, "up")
  assert.strictEqual(up.text, "\u219150.0%")
})

test("i18n en.json and de.json have matching keys and valid JSON", () => {
  const en = JSON.parse(fs.readFileSync(path.join(__dirname, "../i18n/en.json"), "utf8"))
  const de = JSON.parse(fs.readFileSync(path.join(__dirname, "../i18n/de.json"), "utf8"))
  const enKeys = Object.keys(en).sort()
  const deKeys = Object.keys(de).sort()
  assert.deepStrictEqual(deKeys, enKeys, "en.json and de.json keys must match")
})

test("Panel.qml uses PlainText instead of bare Text elements", () => {
  const qml = fs.readFileSync(path.join(__dirname, "../Panel.qml"), "utf8")
  const bareTextMatches = qml.match(/\bText\s*\{/g) || []
  assert.strictEqual(bareTextMatches.length, 0, "Panel.qml must use PlainText instead of bare Text {}")
})

test("normalizeLive, diffLiveSnapshots, and buildTickerItems track key->model activity safely", () => {
  const prev = Model.normalizeLive({
    latest_bucket_t: 1796335200,
    keys: [
      {
        key_id: "986d73b6-ef6b-4bc9-a8b1-ecb14adb7ded",
        label: "Claude Code",
        requests: 200,
        cost_usd: 0.05,
        active_now: true,
        models: [
          { model: "deepseek/deepseek-v4.1-flash-1017", requests: 200, cost_usd: 0.05, active_now: true }
        ]
      }
    ],
    models: [
      { model: "deepseek/deepseek-v4.1-flash-1017", requests: 200, cost_usd: 0.05, active_now: true }
    ]
  }, {})

  const next = Model.normalizeLive({
    latest_bucket_t: 1796338800,
    keys: [
      {
        key_id: "986d73b6-ef6b-4bc9-a8b1-ecb14adb7ded",
        label: "Claude Code <img src=x>",
        requests: 205,
        cost_usd: 0.052,
        active_now: true,
        models: [
          { model: "deepseek/deepseek-v4.1-flash-1017", requests: 205, cost_usd: 0.052, active_now: true }
        ]
      }
    ],
    models: [
      { model: "deepseek/deepseek-v4.1-flash-1017", requests: 205, cost_usd: 0.052, active_now: true }
    ]
  }, {})

  assert.ok(!next.keys[0].displayName.includes("<"))
  const deltas = Model.diffLiveSnapshots(prev, next, 1796338900)
  assert.strictEqual(deltas.length, 1)
  assert.strictEqual(deltas[0].deltaRequests, 5)
  assert.ok(deltas[0].deltaCostUsd > 0.0019)

  const ticker = Model.buildTickerItems(next, deltas, (k) => k)
  assert.ok(ticker.length >= 1)
  assert.strictEqual(ticker[0].live, true)
  assert.ok(ticker[0].text.includes("deepseek-v4.1-flash-1017"))
  assert.ok(!ticker[0].text.includes("<"))

  const barLive = Model.barLabel({ availableUsd: 33.42 }, null, "balance+live", null, next)
  assert.ok(barLive.includes("$33.42"))
  assert.ok(barLive.includes("deepseek-v4.1-flash-1017"))
})

console.log(`\nAll ${passed} JS tests passed.`)
