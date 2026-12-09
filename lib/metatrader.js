"use strict";

/**
 * MetaTrader auto-journal.
 *
 * Two ways in, both ending as the same list of trades:
 *  - the Tradera connector (an Expert Advisor in MT4/MT5) posts the account's
 *    open and closed trades as JSON;
 *  - a statement file the user uploads (MT4 "Detailed Statement" / MT5
 *    "Report" saved as HTML, or a CSV with headers).
 *
 * Each trade keeps a stable id "mt:<account>:<ticket>" so the connector and
 * statement imports never create duplicates.
 */

const reader = require("./setup-reader");

const FX = "EUR|GBP|USD|JPY|CHF|AUD|CAD|NZD|MXN|PLN|ZAR|SEK|NOK|SGD|HKD|TRY|CNH|DKK|HUF|CZK";

/** MetaTrader symbol → Tradera market (EURUSD.m → EURUSD, Volatility 75 Index → R_75, XAUUSDm → XAUUSD). */
function mapSymbol(raw, known) {
  const up = String(raw || "").toUpperCase().trim();
  if (!up) return "";
  const hits = reader.findSymbols(up, known);
  if (hits.length) return hits[0].symbol;
  const metal = up.match(/^(XAU|XAG|XPT|XPD)(USD|EUR)/);
  if (metal) return metal[1] + metal[2];
  const fx = up.match(new RegExp("^(" + FX + ")(" + FX + ")"));
  if (fx && fx[1] !== fx[2]) return fx[1] + fx[2];
  const clean = up.replace(/[^A-Z0-9_].*$/, "");
  const again = reader.findSymbols(clean, known);
  return again.length ? again[0].symbol : clean.slice(0, 24);
}

const num = v => {
  if (v === null || v === undefined || v === "") return null;
  const n = Number(String(v).replace(/\s+/g, "").replace(/,(?=\d{3}\b)/g, ""));
  return Number.isFinite(n) ? n : null;
};

/** "2026.12.01 14:32:05" (MetaTrader) or ISO → ISO string, or null. */
function mtTime(v) {
  const s = String(v || "").trim();
  if (!s) return null;
  const m = s.match(/^(\d{4})[.\-/](\d{2})[.\-/](\d{2})[ T](\d{2}):(\d{2})(?::(\d{2}))?/);
  if (m) return new Date(Date.UTC(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +(m[6] || 0))).toISOString();
  const d = new Date(s);
  return Number.isNaN(d.getTime()) ? null : d.toISOString();
}

/**
 * Clean one trade from the connector or a statement. Returns null for
 * anything that isn't a buy or sell (balance, credit, deposits…).
 */
function cleanTrade(t, known) {
  if (!t || typeof t !== "object") return null;
  const type = String(t.type || "").toLowerCase();
  const direction = /^buy/.test(type) ? "long" : /^sell/.test(type) ? "short" : null;
  if (!direction) return null;
  const ticket = String(t.ticket || t.position || "").replace(/[^\w-]/g, "").slice(0, 40);
  const symbol = mapSymbol(t.symbol, known);
  const openPrice = num(t.openPrice);
  if (!ticket || !symbol || openPrice === null) return null;
  const closeTime = mtTime(t.closeTime);
  const closePrice = num(t.closePrice);
  const closed = t.state === "closed" || (t.state === undefined && !!closeTime && closePrice !== null);
  const zeroToNull = v => (v === null || v === 0 ? null : v);
  return {
    ticket,
    symbol,
    rawSymbol: String(t.symbol || "").slice(0, 40),
    direction,
    volume: num(t.volume),
    openPrice,
    openTime: mtTime(t.openTime),
    sl: zeroToNull(num(t.sl)),
    tp: zeroToNull(num(t.tp)),
    closed,
    closePrice: closed ? closePrice : null,
    closeTime: closed ? closeTime : null,
    profit: num(t.profit) || 0,
    commission: num(t.commission) || 0,
    swap: num(t.swap) || 0,
    comment: String(t.comment || "").slice(0, 120)
  };
}

// ------------------------------------------------------------- statements

const decode = s => String(s)
  .replace(/<br\s*\/?>/gi, " ")
  .replace(/<[^>]+>/g, "")
  .replace(/&nbsp;|&#160;/gi, " ")
  .replace(/&amp;/gi, "&").replace(/&lt;/gi, "<").replace(/&gt;/gi, ">").replace(/&quot;/gi, '"').replace(/&#39;/gi, "'")
  .replace(/\s+/g, " ").trim();

/** HTML table rows → arrays of cell text (colspan cells are repeated so columns line up). */
function htmlRows(html) {
  const rows = [];
  const trRe = /<tr[^>]*>([\s\S]*?)(?=<tr[\s>]|<\/table>|$)/gi;
  let m;
  while ((m = trRe.exec(html))) {
    const cells = [];
    const tdRe = /<t[dh]([^>]*)>([\s\S]*?)(?=<t[dh][\s>]|<\/tr>|$)/gi;
    let c;
    while ((c = tdRe.exec(m[1]))) {
      const span = Number((c[1].match(/colspan\s*=\s*"?(\d+)/i) || [])[1] || 1);
      const hidden = /display\s*:\s*none/i.test(c[1]) || /class\s*=\s*"?hidden/i.test(c[1]);
      const text = decode(c[2].replace(/<\/t[dh]>[\s\S]*$/i, ""));
      if (hidden) continue;
      cells.push(text);
      for (let i = 1; i < Math.min(span, 20); i++) cells.push("");
    }
    if (cells.some(x => x)) rows.push(cells);
  }
  return rows;
}

const isDate = s => /^\d{4}[.\-/]\d{2}[.\-/]\d{2}[ T]\d{2}:\d{2}/.test(String(s || ""));
const isTicket = s => /^\d{3,}$/.test(String(s || ""));
const isSide = s => /^(buy|sell)(\s|$)/i.test(String(s || ""));

/**
 * MT4 Detailed Statement rows:
 *   Ticket | Open Time | Type | Size | Item | Price | S/L | T/P | Close Time | Price | Commission | Taxes | Swap | Profit
 * MT5 Report "Positions" rows:
 *   Time | Position | Symbol | Type | Volume | Price | S/L | T/P | Time | Price | Commission | Swap | Profit
 */
function parseHtmlStatement(html) {
  const rows = htmlRows(html);
  const account = (String(html).replace(/<[^>]+>/g, " ").match(/Account:?\s*(\d{3,})/i) || [])[1] || null;
  const isMt5 = /Positions/i.test(html) && /Deals/i.test(html);
  const trades = [];
  let section = "";
  for (const r of rows) {
    const filled = r.filter(x => x !== "");
    if (filled.length === 1) { section = filled[0].toLowerCase(); continue; }
    // MT5 lists every trade again under Orders and Deals; MT4 lists pending orders separately.
    if (isMt5 && !/position/.test(section)) continue;
    if (!isMt5 && /working|pending/.test(section)) continue;
    const t = rowTrade(r, isMt5);
    if (t) trades.push(t);
  }
  return { account, trades };
}

/** Read one statement row by anchoring on the Buy/Sell cell and the dates, so blank S/L or T/P cells don't shift columns. */
function rowTrade(r, mt5) {
  const iType = r.findIndex(isSide);
  if (iType < 0) return null;
  const before = r.slice(0, iType).filter(x => x !== "");
  const after = r.slice(iType + 1);
  const iClose = after.findIndex(isDate);
  const filledIdx = after.map((x, i) => (x !== "" ? i : -1)).filter(i => i >= 0 && (iClose < 0 || i < iClose));
  let ticket, openTime, symbol, volume, iOpenPrice;
  if (mt5) {
    if (before.length < 3 || !isDate(before[0]) || !isTicket(before[1])) return null;
    [openTime, ticket, symbol] = before;
    volume = after[filledIdx[0]];
    iOpenPrice = filledIdx[1];
  } else {
    if (before.length < 2 || !isTicket(before[0]) || !isDate(before[1])) return null;
    [ticket, openTime] = before;
    volume = after[filledIdx[0]];
    symbol = after[filledIdx[1]];
    iOpenPrice = filledIdx[2];
  }
  if (iOpenPrice === undefined) return null;
  const openPrice = after[iOpenPrice];
  const sl = after[iOpenPrice + 1];
  const tp = after[iOpenPrice + 2];
  const tail = (iClose >= 0 ? after.slice(iClose + 1) : after.slice(iOpenPrice + 3)).filter(x => x !== "");
  const closed = iClose >= 0;
  return {
    ticket, openTime, type: r[iType], volume, symbol, openPrice, sl, tp,
    closeTime: closed ? after[iClose] : null,
    closePrice: closed ? tail[0] : null,
    commission: closed ? tail[mt5 ? tail.length - 3 : tail.length - 4] : 0,
    swap: tail[tail.length - 2],
    profit: tail[tail.length - 1],
    state: closed ? "closed" : "open"
  };
}

/** CSV with a header row (MT5 history export, or any sheet with similar columns). */
function parseCsvStatement(text) {
  const lines = String(text).replace(/\r/g, "").split("\n").filter(l => l.trim());
  if (lines.length < 2) return { account: null, trades: [] };
  const sep = (lines[0].match(/;/g) || []).length > (lines[0].match(/,/g) || []).length ? ";" : lines[0].includes("\t") ? "\t" : ",";
  const split = l => {
    const out = []; let cur = ""; let q = false;
    for (const ch of l) {
      if (ch === '"') q = !q;
      else if (ch === sep && !q) { out.push(cur.trim()); cur = ""; }
      else cur += ch;
    }
    out.push(cur.trim());
    return out;
  };
  const head = split(lines[0]).map(h => h.toLowerCase().replace(/[^a-z/ ]/g, "").trim());
  const find = (...names) => head.findIndex(h => names.includes(h));
  const times = head.map((h, i) => (/time|date/.test(h) ? i : -1)).filter(i => i >= 0);
  const prices = head.map((h, i) => (h === "price" ? i : -1)).filter(i => i >= 0);
  const col = {
    ticket: find("ticket", "position", "order", "deal", "id"),
    symbol: find("symbol", "item", "instrument"),
    type: find("type", "side", "direction"),
    volume: find("volume", "size", "lots", "lot"),
    openTime: find("open time", "opentime", "time open") >= 0 ? find("open time", "opentime", "time open") : times[0],
    openPrice: find("open price", "openprice", "price open") >= 0 ? find("open price", "openprice", "price open") : prices[0],
    sl: find("s/l", "sl", "stop loss", "stoploss"),
    tp: find("t/p", "tp", "take profit", "takeprofit"),
    closeTime: find("close time", "closetime", "time close") >= 0 ? find("close time", "closetime", "time close") : times[1],
    closePrice: find("close price", "closeprice", "price close") >= 0 ? find("close price", "closeprice", "price close") : prices[1],
    commission: find("commission", "commissions"),
    swap: find("swap", "swaps"),
    profit: find("profit", "pl", "pnl", "net profit")
  };
  const get = (cells, k) => (col[k] === undefined || col[k] < 0 ? "" : cells[col[k]]);
  const trades = lines.slice(1).map(l => {
    const c = split(l);
    return {
      ticket: get(c, "ticket"), symbol: get(c, "symbol"), type: get(c, "type"), volume: get(c, "volume"),
      openTime: get(c, "openTime"), openPrice: get(c, "openPrice"), sl: get(c, "sl"), tp: get(c, "tp"),
      closeTime: get(c, "closeTime"), closePrice: get(c, "closePrice"),
      commission: get(c, "commission"), swap: get(c, "swap"), profit: get(c, "profit")
    };
  });
  return { account: null, trades };
}

/** Any statement file → { account, trades (cleaned) }. */
function parseStatement(text, known) {
  const s = String(text || "");
  const raw = /<t[rd][\s>]/i.test(s) ? parseHtmlStatement(s) : parseCsvStatement(s);
  const seen = new Set();
  const trades = raw.trades.map(t => cleanTrade(t, known)).filter(t => {
    if (!t || seen.has(t.ticket)) return false;
    seen.add(t.ticket);
    return true;
  });
  return { account: raw.account, trades };
}

module.exports = { mapSymbol, cleanTrade, parseStatement, mtTime };
