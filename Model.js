// Pure data normalization, sanitization, bounds checking, and formatting
// helpers for the MartLLM Omarchy plugin. Dual-compatible with QML JS imports
// and Node.js unit tests (module.exports at bottom).

var MAX_STRING_LEN = 120
var MAX_MESSAGE_LEN = 220
var MAX_SERIES_POINTS = 120
var MAX_BREAKDOWN_ROWS = 25
var MAX_ERROR_ROWS = 15
var MAX_MEDIA_ROWS = 15
var VALID_PERIODS = [1, 7, 30, 90]

// Neutralizes markup-shaped input and control characters so untrusted API
// strings cannot trigger Qt AutoText rich-text parsing (e.g. <img src=...>)
// even if forwarded into an Omarchy-owned tooltip or control.
function sanitizePlainText(value, maxLen) {
  var limit = (typeof maxLen === "number" && maxLen > 0) ? Math.floor(maxLen) : MAX_STRING_LEN
  var text = String(value === undefined || value === null ? "" : value)
  // Replace control characters (including CR/LF/TAB/NUL) with a single space.
  text = text.replace(/[\u0000-\u001F\u007F]+/g, " ")
  // Neutralize angle brackets so Qt::mightBeRichText never promotes the string.
  text = text.replace(/</g, "\u2039").replace(/>/g, "\u203A")
  text = text.replace(/\s+/g, " ").replace(/^\s+|\s+$/g, "")
  if (text.length > limit) {
    return text.slice(0, Math.max(1, limit - 1)).replace(/\s+$/, "") + "\u2026"
  }
  return text
}

function finiteNumber(value, fallback) {
  var n = Number(value)
  return isFinite(n) ? n : (fallback !== undefined ? fallback : 0)
}

function nonNegativeNumber(value) {
  var n = finiteNumber(value, 0)
  return n > 0 ? n : 0
}

function validPeriodDays(value) {
  var n = parseInt(String(value || "30"), 10)
  for (var i = 0; i < VALID_PERIODS.length; i++) {
    if (VALID_PERIODS[i] === n) return n
  }
  return 30
}

function validBarDisplay(value) {
  var v = String(value || "balance").toLowerCase()
  if (v === "balance" || v === "spend" || v === "icon") return v
  return "balance"
}

function normalizeTotals(raw) {
  var t = (raw && typeof raw === "object") ? raw : {}
  var requests = Math.round(nonNegativeNumber(t.requests))
  var done = Math.round(nonNegativeNumber(t.done))
  var failed = Math.round(nonNegativeNumber(t.failed))
  var stopped = Math.round(nonNegativeNumber(t.stopped))
  var promptTokens = Math.round(nonNegativeNumber(t.prompt_tokens))
  var completionTokens = Math.round(nonNegativeNumber(t.completion_tokens))
  var cachedTokens = Math.round(nonNegativeNumber(t.cached_tokens))
  var streamed = Math.round(nonNegativeNumber(t.streamed))

  return {
    requests: requests,
    done: done,
    failed: failed,
    stopped: stopped,
    costUsd: nonNegativeNumber(t.cost_usd),
    savedUsd: nonNegativeNumber(t.saved_usd),
    promptTokens: promptTokens,
    completionTokens: completionTokens,
    cachedTokens: cachedTokens,
    totalTokens: promptTokens + completionTokens,
    ttftP50Ms: nonNegativeNumber(t.ttft_p50_ms),
    ttftP95Ms: nonNegativeNumber(t.ttft_p95_ms),
    ttftP99Ms: nonNegativeNumber(t.ttft_p99_ms),
    latencyP50Ms: nonNegativeNumber(t.latency_p50_ms),
    latencyP95Ms: nonNegativeNumber(t.latency_p95_ms),
    latencyP99Ms: nonNegativeNumber(t.latency_p99_ms),
    tpsP50: nonNegativeNumber(t.tps_p50),
    streamed: streamed
  }
}

function normalizeBalance(raw) {
  if (!raw || typeof raw !== "object") return null
  var bal = finiteNumber(raw.balance_usd, NaN)
  var held = nonNegativeNumber(raw.held_usd)
  var avail = finiteNumber(raw.available_usd, NaN)
  if (!isFinite(bal) && !isFinite(avail)) return null
  if (!isFinite(bal)) bal = avail + held
  if (!isFinite(avail)) avail = Math.max(0, bal - held)
  return {
    balanceUsd: Math.max(0, bal),
    heldUsd: held,
    availableUsd: Math.max(0, avail)
  }
}

function normalizeSeries(rawList) {
  if (!Array.isArray(rawList)) return []
  var out = []
  var start = rawList.length > MAX_SERIES_POINTS ? rawList.length - MAX_SERIES_POINTS : 0
  for (var i = start; i < rawList.length; i++) {
    var pt = rawList[i]
    if (!pt || typeof pt !== "object") continue
    var ts = Math.round(nonNegativeNumber(pt.t))
    if (ts <= 0) continue
    var promptT = Math.round(nonNegativeNumber(pt.prompt_tokens))
    var compT = Math.round(nonNegativeNumber(pt.completion_tokens))
    out.push({
      t: ts,
      costUsd: nonNegativeNumber(pt.cost_usd),
      savedUsd: nonNegativeNumber(pt.saved_usd),
      requests: Math.round(nonNegativeNumber(pt.requests)),
      done: Math.round(nonNegativeNumber(pt.done)),
      failed: Math.round(nonNegativeNumber(pt.failed)),
      tokens: promptT + compT
    })
  }
  out.sort(function(a, b) { return a.t - b.t })
  return out
}

function normalizeBreakdown(rawList, nameKeys, totalCost) {
  if (!Array.isArray(rawList)) return []
  var out = []
  for (var i = 0; i < rawList.length && out.length < MAX_BREAKDOWN_ROWS; i++) {
    var row = rawList[i]
    if (!row || typeof row !== "object") continue
    var rawName = ""
    for (var k = 0; k < nameKeys.length; k++) {
      if (row[nameKeys[k]] !== undefined && row[nameKeys[k]] !== null && String(row[nameKeys[k]]) !== "") {
        rawName = String(row[nameKeys[k]])
        break
      }
    }
    var name = sanitizePlainText(rawName || "unknown", MAX_STRING_LEN)
    var costUsd = nonNegativeNumber(row.cost_usd)
    var prevCostUsd = nonNegativeNumber(row.prev_cost_usd)
    var savedUsd = nonNegativeNumber(row.saved_usd)
    var requests = Math.round(nonNegativeNumber(row.requests))
    var done = Math.round(nonNegativeNumber(row.done))
    var failed = Math.round(nonNegativeNumber(row.failed))
    var promptTokens = Math.round(nonNegativeNumber(row.prompt_tokens))
    var completionTokens = Math.round(nonNegativeNumber(row.completion_tokens))
    out.push({
      name: name,
      shortName: shortModelName(name),
      costUsd: costUsd,
      prevCostUsd: prevCostUsd,
      savedUsd: savedUsd,
      requests: requests,
      done: done,
      failed: failed,
      promptTokens: promptTokens,
      completionTokens: completionTokens,
      totalTokens: promptTokens + completionTokens,
      ttftP50Ms: nonNegativeNumber(row.ttft_p50_ms),
      latencyP50Ms: nonNegativeNumber(row.latency_p50_ms),
      tpsP50: nonNegativeNumber(row.tps_p50),
      share: totalCost > 0 ? Math.max(0, Math.min(1, costUsd / totalCost)) : 0
    })
  }
  out.sort(function(a, b) {
    if (b.costUsd !== a.costUsd) return b.costUsd - a.costUsd
    return b.requests - a.requests
  })
  return out
}

function normalizeErrors(rawList) {
  if (!Array.isArray(rawList)) return []
  var out = []
  for (var i = 0; i < rawList.length && out.length < MAX_ERROR_ROWS; i++) {
    var e = rawList[i]
    if (!e || typeof e !== "object") continue
    var httpVal = e.http !== undefined && e.http !== null ? Math.round(nonNegativeNumber(e.http)) : 0
    var sideRaw = String(e.side || "").toLowerCase()
    var side = (sideRaw === "you" || sideRaw === "us") ? sideRaw : "unknown"
    out.push({
      code: sanitizePlainText(e.code || "error", 64),
      http: httpVal,
      side: side,
      count: Math.round(nonNegativeNumber(e.count)),
      model: sanitizePlainText(e.model || "", MAX_STRING_LEN),
      message: sanitizePlainText(e.message || "", MAX_MESSAGE_LEN),
      retryable: e.retryable === true
    })
  }
  out.sort(function(a, b) { return b.count - a.count })
  return out
}

function normalizeMedia(rawList) {
  if (!Array.isArray(rawList)) return []
  var out = []
  for (var i = 0; i < rawList.length && out.length < MAX_MEDIA_ROWS; i++) {
    var m = rawList[i]
    if (!m || typeof m !== "object") continue
    out.push({
      model: sanitizePlainText(m.model || m.name || "media", MAX_STRING_LEN),
      size: sanitizePlainText(m.size || "", 40),
      made: Math.round(nonNegativeNumber(m.made)),
      outputs: Math.round(nonNegativeNumber(m.outputs)),
      seconds: nonNegativeNumber(m.seconds),
      costUsd: nonNegativeNumber(m.cost_usd),
      waitMs: nonNegativeNumber(m.latency_p50_ms || m.wait_ms)
    })
  }
  out.sort(function(a, b) { return b.costUsd - a.costUsd })
  return out
}

function estimateRunwayDays(balance, analytics, periodDays) {
  if (!balance || balance.availableUsd <= 0) return balance ? 0 : null
  if (!analytics) return null

  // Prefer the last 7 daily buckets when viewing 7d/30d/90d (matches MartLLM dashboard).
  var days = validPeriodDays(periodDays)
  var dailyBurn = 0
  if (days >= 7 && Array.isArray(analytics.series) && analytics.series.length > 0) {
    var tail = analytics.series.slice(Math.max(0, analytics.series.length - 7))
    var sum = 0
    for (var i = 0; i < tail.length; i++) sum += nonNegativeNumber(tail[i].costUsd)
    if (sum > 0) dailyBurn = sum / 7
  }
  if (dailyBurn <= 0 && analytics.totals && analytics.totals.costUsd > 0) {
    dailyBurn = analytics.totals.costUsd / Math.max(1, days)
  }
  if (dailyBurn <= 0) return null
  return balance.availableUsd / dailyBurn
}

function normalizeAnalytics(raw, periodDays) {
  if (!raw || typeof raw !== "object") return null
  var totals = normalizeTotals(raw.totals)
  var previous = normalizeTotals(raw.previous)
  var series = normalizeSeries(raw.series)
  var byModel = normalizeBreakdown(raw.by_model, ["model", "name", "id"], totals.costUsd)
  var byKey = normalizeBreakdown(raw.by_key, ["name", "label", "key", "key_id", "id"], totals.costUsd)
  var byKind = normalizeBreakdown(raw.by_kind, ["kind", "type", "name", "id"], totals.costUsd)
  var errors = normalizeErrors(raw.errors)
  var media = normalizeMedia(raw.media)
  var peak = (raw.peak && typeof raw.peak === "object")
    ? { t: Math.round(nonNegativeNumber(raw.peak.t)), requests: Math.round(nonNegativeNumber(raw.peak.requests)) }
    : { t: 0, requests: 0 }

  return {
    days: validPeriodDays(periodDays),
    totals: totals,
    previous: previous,
    series: series,
    byModel: byModel,
    byKey: byKey,
    byKind: byKind,
    errors: errors,
    media: media,
    peak: peak,
    limited: raw.limited === true
  }
}

function parseFetchResponse(rawText) {
  try {
    var data = JSON.parse(String(rawText || ""))
    if (!data || typeof data !== "object") {
      return { ok: false, errorCode: "invalid_json", error: "Malformed helper response" }
    }
    var days = validPeriodDays(data.days)
    var balance = normalizeBalance(data.balance)
    var analytics = normalizeAnalytics(data.analytics, days)
    var runwayDays = estimateRunwayDays(balance, analytics, days)

    return {
      ok: data.ok === true,
      status: Math.round(nonNegativeNumber(data.status)),
      errorCode: sanitizePlainText(data.errorCode || "", 64),
      error: sanitizePlainText(data.error || "", MAX_MESSAGE_LEN),
      keySource: sanitizePlainText(data.keySource || "", 32),
      hasSavedKey: data.hasSavedKey === true,
      days: days,
      tz: sanitizePlainText(data.tz || "UTC", 64),
      fetchedAt: Math.round(nonNegativeNumber(data.fetchedAt)),
      balance: balance,
      analytics: analytics,
      runwayDays: runwayDays
    }
  } catch (e) {
    return {
      ok: false,
      errorCode: "invalid_json",
      error: "Failed to parse helper output",
      keySource: "",
      hasSavedKey: false,
      days: 30,
      tz: "UTC",
      fetchedAt: 0,
      balance: null,
      analytics: null,
      runwayDays: null
    }
  }
}

function shortModelName(name) {
  var clean = sanitizePlainText(name, MAX_STRING_LEN)
  if (clean.length <= 30) return clean
  var slash = clean.indexOf("/")
  if (slash > 0 && slash < clean.length - 1) {
    var tail = clean.slice(slash + 1)
    if (tail.length <= 30) return tail
    return tail.slice(0, 29) + "\u2026"
  }
  return clean.slice(0, 29) + "\u2026"
}

function numFmt(fmt) {
  return typeof fmt === "function"
    ? fmt
    : function(v, d) {
        var n = Number(v)
        if (!isFinite(n)) return "0"
        return d === undefined ? String(n) : n.toFixed(d)
      }
}

function formatUsd(value, fmt, compact) {
  var n = finiteNumber(value, NaN)
  if (!isFinite(n)) return "\u2014"
  var sign = n < 0 ? "-" : ""
  var abs = Math.abs(n)
  var f = numFmt(fmt)
  if (compact && abs >= 1000000) return sign + "$" + f(abs / 1000000, 2) + "M"
  if (compact && abs >= 1000) return sign + "$" + f(abs / 1000, 1) + "k"
  if (abs > 0 && abs < 0.01) return sign + "$" + f(abs, 4)
  return sign + "$" + f(abs, 2)
}

function formatCompactCount(value, fmt) {
  var n = nonNegativeNumber(value)
  var f = numFmt(fmt)
  if (n >= 1000000000) return f(n / 1000000000, 2) + "B"
  if (n >= 1000000) return f(n / 1000000, n >= 10000000 ? 1 : 2) + "M"
  if (n >= 1000) return f(n / 1000, n >= 10000 ? 0 : 1) + "K"
  return f(Math.round(n))
}

function formatPercent(ratio, fmt, decimals) {
  var r = finiteNumber(ratio, NaN)
  if (!isFinite(r)) return "\u2014"
  var pct = Math.max(0, Math.min(100, r * 100))
  var dec = decimals !== undefined ? decimals : (pct >= 99.95 || pct === 0 ? 0 : 1)
  return numFmt(fmt)(pct, dec) + "%"
}

function formatLatencyMs(ms, fmt) {
  var n = nonNegativeNumber(ms)
  if (n <= 0) return "\u2014"
  var f = numFmt(fmt)
  if (n >= 1000) return f(n / 1000, n >= 10000 ? 1 : 2) + " s"
  return f(Math.round(n)) + " ms"
}

function formatTps(tps, fmt) {
  var n = nonNegativeNumber(tps)
  if (n <= 0) return "\u2014"
  var f = numFmt(fmt)
  return f(n, n >= 100 ? 0 : 1) + " tok/s"
}

function computeDelta(current, previous, fmt) {
  var cur = nonNegativeNumber(current)
  var prev = nonNegativeNumber(previous)
  if (prev <= 0) {
    if (cur <= 0) return { direction: "flat", text: "", pct: 0 }
    return { direction: "up", text: "new", pct: 100 }
  }
  var pct = ((cur - prev) / prev) * 100
  if (Math.abs(pct) < 0.5) return { direction: "flat", text: "0%", pct: 0 }
  var arrow = pct > 0 ? "\u2191" : "\u2193"
  var absPct = Math.abs(pct)
  var text = arrow + numFmt(fmt)(absPct, absPct >= 100 ? 0 : 1) + "%"
  return {
    direction: pct > 0 ? "up" : "down",
    text: text,
    pct: pct
  }
}

function formatRunway(runwayDays, tFn, tnFn, fmt) {
  if (runwayDays === null || runwayDays === undefined || !isFinite(runwayDays)) return ""
  var t = typeof tFn === "function" ? tFn : function(k) { return k }
  var tn = typeof tnFn === "function" ? tnFn : function(k) { return k }
  if (runwayDays <= 0) return t("balance.runwayEmpty")
  if (runwayDays < 1) return t("balance.runwayUnderDay")
  if (runwayDays > 365) return t("balance.runwayOverYear")
  var rounded = Math.round(runwayDays)
  return tn("balance.runwayDays", rounded).replace("%1", numFmt(fmt)(rounded))
}

function formatRelativeAge(fetchedAtSec, nowMs, tFn, tnFn, fmt) {
  if (!fetchedAtSec || fetchedAtSec <= 0) return ""
  var t = typeof tFn === "function" ? tFn : function(k) { return k }
  var tn = typeof tnFn === "function" ? tnFn : function(k) { return k }
  var diffSec = Math.max(0, Math.floor((nowMs / 1000) - fetchedAtSec))
  if (diffSec < 45) return t("status.justNow")
  var mins = Math.floor(diffSec / 60)
  if (mins < 60) return tn("status.minutesAgo", mins).replace("%1", numFmt(fmt)(mins))
  var hours = Math.floor(mins / 60)
  return tn("status.hoursAgo", hours).replace("%1", numFmt(fmt)(hours))
}

function barLabel(balance, analytics, displayMode, fmt) {
  var mode = validBarDisplay(displayMode)
  if (mode === "icon") return ""
  if (mode === "spend") {
    if (!analytics || !analytics.totals) return ""
    return formatUsd(analytics.totals.costUsd, fmt, true)
  }
  if (!balance) return ""
  return formatUsd(balance.availableUsd, fmt, true)
}

function isLowBalance(balance, thresholdUsd) {
  var limit = finiteNumber(thresholdUsd, 0)
  if (limit <= 0 || !balance) return false
  return balance.availableUsd <= limit
}

function seriesMax(series, metric) {
  if (!Array.isArray(series) || series.length === 0) return 0
  var maxVal = 0
  for (var i = 0; i < series.length; i++) {
    var v = metric === "requests" ? nonNegativeNumber(series[i].requests) : nonNegativeNumber(series[i].costUsd)
    if (v > maxVal) maxVal = v
  }
  return maxVal
}

function buildBarTooltip(balance, analytics, periodDays, tFn, fmt) {
  var t = typeof tFn === "function" ? tFn : function(k) { return k }
  var lines = ["MartLLM"]
  if (balance) {
    lines.push(t("tooltip.balance").replace("%1", formatUsd(balance.availableUsd, fmt, false)))
  }
  if (analytics && analytics.totals) {
    var periodLabel = periodDays === 1 ? "24h" : (periodDays + "d")
    lines.push(
      t("tooltip.spend")
        .replace("%1", periodLabel)
        .replace("%2", formatUsd(analytics.totals.costUsd, fmt, false))
    )
    if (analytics.totals.savedUsd > 0) {
      lines.push(t("tooltip.saved").replace("%1", formatUsd(analytics.totals.savedUsd, fmt, false)))
    }
  }
  return sanitizePlainText(lines.join(" \u00B7 "), MAX_MESSAGE_LEN)
}

if (typeof module !== "undefined") {
  module.exports = {
    MAX_STRING_LEN: MAX_STRING_LEN,
    MAX_MESSAGE_LEN: MAX_MESSAGE_LEN,
    MAX_SERIES_POINTS: MAX_SERIES_POINTS,
    MAX_BREAKDOWN_ROWS: MAX_BREAKDOWN_ROWS,
    MAX_ERROR_ROWS: MAX_ERROR_ROWS,
    MAX_MEDIA_ROWS: MAX_MEDIA_ROWS,
    sanitizePlainText: sanitizePlainText,
    validPeriodDays: validPeriodDays,
    validBarDisplay: validBarDisplay,
    normalizeBalance: normalizeBalance,
    normalizeAnalytics: normalizeAnalytics,
    parseFetchResponse: parseFetchResponse,
    estimateRunwayDays: estimateRunwayDays,
    shortModelName: shortModelName,
    formatUsd: formatUsd,
    formatCompactCount: formatCompactCount,
    formatPercent: formatPercent,
    formatLatencyMs: formatLatencyMs,
    formatTps: formatTps,
    computeDelta: computeDelta,
    formatRunway: formatRunway,
    formatRelativeAge: formatRelativeAge,
    barLabel: barLabel,
    isLowBalance: isLowBalance,
    seriesMax: seriesMax,
    buildBarTooltip: buildBarTooltip
  }
}
