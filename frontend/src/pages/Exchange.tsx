// 交易所终端（现货）：深色主题、红涨绿跌。行情与盘口经 /api/exchange/stream 实时推送。
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Link, useNavigate, useParams } from "react-router";
import {
  createChart, CrosshairMode, LineStyle, type IChartApi, type ISeriesApi, type IPriceLine, type UTCTimestamp,
} from "lightweight-charts";
import { ArrowLeft, Database, Gavel, Lock, Radio, Store, Zap } from "lucide-react";
import { get, post, type ExContract, type ExContractDetail, type ExOrder, type ExPlaced, type Candle } from "../api";
import { useAuth } from "../auth";
import { useServerNow, fmtRemain } from "../auction";
import { useToast } from "../ui";

const UP = "#ff3b5c", DOWN = "#00c58e";
const TZ_OFFSET = -new Date().getTimezoneOffset() * 60;  // lightweight-charts 按 UTC 显示，平移到本地时区
const INTERVALS = ["1m", "5m", "15m", "1h", "4h", "1d"] as const;
type Interval = (typeof INTERVALS)[number];

const tone = (v: number) => (v > 0 ? "text-[#ff3b5c]" : v < 0 ? "text-[#00c58e]" : "text-slate-300");
const sign = (v: number) => (v > 0 ? `+${v}` : `${v}`);
const toBar = (c: Candle) => ({ time: (Math.floor(new Date(c.bucket).getTime() / 1000) + TZ_OFFSET) as UTCTimestamp, open: c.open, high: c.high, low: c.low, close: c.close });
const toVol = (c: Candle) => ({ time: (Math.floor(new Date(c.bucket).getTime() / 1000) + TZ_OFFSET) as UTCTimestamp, value: c.volume, color: c.close >= c.open ? "rgba(255,59,92,.45)" : "rgba(0,197,142,.45)" });

function Spark({ values, up }: { values: number[]; up: boolean }) {
  if (values.length < 2) return <div className="h-6" />;
  const min = Math.min(...values), max = Math.max(...values), W = 200, H = 24;
  const d = values.map((v, i) => `${i ? "L" : "M"}${(i * W) / (values.length - 1)},${max === min ? H / 2 : H - 2 - ((v - min) * (H - 4)) / (max - min)}`).join(" ");
  return (
    <svg viewBox={`0 0 ${W} ${H}`} preserveAspectRatio="none" className="mt-1 h-6 w-full">
      <path d={d} fill="none" stroke={up ? UP : DOWN} strokeWidth="1.5" vectorEffect="non-scaling-stroke" />
    </svg>
  );
}

// ------------------------------------------------------------------ K 线
function CandleChart({ symbol, interval, prevSettle, tick }: { symbol: string; interval: Interval; prevSettle: number; tick: number }) {
  const box = useRef<HTMLDivElement>(null);
  const chart = useRef<IChartApi | null>(null);
  const candles = useRef<ISeriesApi<"Candlestick"> | null>(null);
  const volume = useRef<ISeriesApi<"Histogram"> | null>(null);
  const settleLine = useRef<IPriceLine | null>(null);

  useEffect(() => {
    if (!box.current) return;
    const c = createChart(box.current, {
      autoSize: true,
      layout: { background: { color: "transparent" }, textColor: "#7b8598", fontSize: 11 },
      grid: { vertLines: { color: "rgba(28,35,49,.6)" }, horzLines: { color: "rgba(28,35,49,.6)" } },
      crosshair: { mode: CrosshairMode.Normal },
      rightPriceScale: { borderColor: "#1c2331", scaleMargins: { top: 0.08, bottom: 0.26 } },
      timeScale: { borderColor: "#1c2331", timeVisible: true, secondsVisible: false, rightOffset: 4 },
    });
    candles.current = c.addCandlestickSeries({ upColor: UP, downColor: DOWN, borderUpColor: UP, borderDownColor: DOWN, wickUpColor: UP, wickDownColor: DOWN });
    volume.current = c.addHistogramSeries({ priceFormat: { type: "volume" }, priceScaleId: "vol" });
    c.priceScale("vol").applyOptions({ scaleMargins: { top: 0.8, bottom: 0 } });
    chart.current = c;
    // 容器宽度变化（窗口缩放、侧栏折叠）后重新铺满，避免一半画布空着
    let lastWidth = box.current.clientWidth;
    const ro = new ResizeObserver(([entry]) => {
      const w = entry.contentRect.width;
      if (Math.abs(w - lastWidth) > 40) { lastWidth = w; requestAnimationFrame(() => c.timeScale().fitContent()); }
    });
    ro.observe(box.current);
    return () => { ro.disconnect(); c.remove(); chart.current = null; settleLine.current = null; };
  }, []);

  // 切换合约或周期：整体加载
  useEffect(() => {
    let alive = true;
    get<Candle[]>(`/exchange/contracts/${symbol}/candles?interval=${interval}&limit=400`).then((rows) => {
      if (!alive || !candles.current || !volume.current) return;
      candles.current.applyOptions({ priceFormat: { type: "price", precision: 0, minMove: tick } });
      candles.current.setData(rows.map(toBar));
      volume.current.setData(rows.map(toVol));
      chart.current?.timeScale().fitContent();
    });
    return () => { alive = false; };
  }, [symbol, interval, tick]);

  useEffect(() => {
    if (!candles.current) return;
    if (settleLine.current) candles.current.removePriceLine(settleLine.current);
    settleLine.current = candles.current.createPriceLine({ price: prevSettle, color: "#f5b942", lineWidth: 1, lineStyle: LineStyle.Dashed, axisLabelVisible: true, title: "结算价" });
  }, [prevSettle, symbol]);

  // 有新成交时只更新最后两根，不打乱用户缩放
  useEffect(() => {
    const onTrade = (e: Event) => {
      if ((e as CustomEvent).detail !== symbol) return;
      get<Candle[]>(`/exchange/contracts/${symbol}/candles?interval=${interval}&limit=2`).then((rows) => {
        rows.forEach((r) => { candles.current?.update(toBar(r)); volume.current?.update(toVol(r)); });
      });
    };
    window.addEventListener("hxy-ex-trade", onTrade);
    return () => window.removeEventListener("hxy-ex-trade", onTrade);
  }, [symbol, interval]);

  return <div ref={box} className="h-full w-full" />;
}

// ------------------------------------------------------------------ 盘口
function OrderBook({ d, onPick, flash }: { d: ExContractDetail; onPick: (p: number) => void; flash: Set<string> }) {
  const asks = d.book.asks.slice(0, 8).reverse(), bids = d.book.bids.slice(0, 8);
  const maxQty = Math.max(1, ...d.book.asks.slice(0, 8).map((x) => x.qty), ...bids.map((x) => x.qty));
  let cum = 0;
  const askCum = d.book.asks.slice(0, 8).map((x) => (cum += x.qty)).reverse();
  cum = 0;
  const bidCum = bids.map((x) => (cum += x.qty));
  const row = (side: "ask" | "bid", lv: { price: number; qty: number; orders: number }, total: number) => (
    <button key={`${side}${lv.price}`} onClick={() => onPick(lv.price)}
      className={`relative grid w-full grid-cols-3 px-3 py-[3px] text-left font-mono text-xs tabular-nums hover:bg-white/[0.04] ${flash.has(`${side}${lv.price}`) ? "animate-step-glow" : ""}`}>
      <span className="absolute inset-y-0 right-0" style={{ width: `${(lv.qty / maxQty) * 100}%`, background: side === "ask" ? "rgba(0,197,142,.12)" : "rgba(255,59,92,.12)" }} />
      <span className={`relative ${side === "ask" ? "text-[#00c58e]" : "text-[#ff3b5c]"}`}>{lv.price}</span>
      <span className="relative text-right text-slate-200">{lv.qty}</span>
      <span className="relative text-right text-slate-500">{total}</span>
    </button>
  );
  const spread = d.best_ask != null && d.best_bid != null ? d.best_ask - d.best_bid : null;
  return (
    <div className="flex min-h-0 flex-col">
      <div className="grid grid-cols-3 px-3 py-1.5 text-[11px] text-slate-500"><span>价格</span><span className="text-right">数量</span><span className="text-right">累计</span></div>
      <div className="flex min-h-[184px] flex-col justify-end">
        {asks.length === 0 ? <p className="py-3 text-center text-xs text-[#ff3b5c]">卖盘为空 · {d.last_price >= d.limit_up ? "涨停封板" : "暂无卖单"}</p> : asks.map((a, i) => row("ask", a, askCum[i]))}
      </div>
      <div className="flex items-center justify-between border-y border-[#1c2331] px-3 py-2">
        <span className={`font-mono text-xl font-bold tabular-nums ${tone(d.change_points)}`}>{d.last_price}</span>
        <span className="text-[11px] text-slate-500">{spread != null ? `价差 ${spread}` : "—"}</span>
      </div>
      <div className="min-h-[184px]">
        {bids.length === 0 ? <p className="py-3 text-center text-xs text-[#00c58e]">买盘为空 · {d.last_price <= d.limit_down ? "跌停封板" : "暂无买单"}</p> : bids.map((b, i) => row("bid", b, bidCum[i]))}
      </div>
    </div>
  );
}

// ------------------------------------------------------------------ 下单面板
function OrderForm({ d, pickedPrice, onPlaced }: { d: ExContractDetail; pickedPrice: number | null; onPlaced: (o: ExPlaced) => void }) {
  const { me, refresh } = useAuth();
  const toast = useToast();
  const navigate = useNavigate();
  const [side, setSide] = useState<"BUY" | "SELL">("BUY");
  const [type, setType] = useState<"LIMIT" | "MARKET">("LIMIT");
  const [price, setPrice] = useState<number>(0);
  const [qty, setQty] = useState(1);
  const [busy, setBusy] = useState(false);
  useEffect(() => { setPrice((side === "BUY" ? d.best_ask : d.best_bid) ?? d.last_price); }, [d.symbol, side]);  // eslint-disable-line react-hooks/exhaustive-deps
  useEffect(() => { if (pickedPrice) { setPrice(pickedPrice); setType("LIMIT"); } }, [pickedPrice]);
  const freeze = side === "BUY" ? (type === "LIMIT" ? price : d.limit_up) * qty : 0;
  const avail = d.my_spendable_points ?? 0;
  const outOfBand = type === "LIMIT" && (price < d.limit_down || price > d.limit_up);
  const submit = async () => {
    if (!me) return navigate(`/login?next=/exchange/${d.symbol}`);
    setBusy(true);
    try {
      const o = await post<ExPlaced>("/exchange/orders", { symbol: d.symbol, side, order_type: type, price: type === "LIMIT" ? price : null, qty });
      const filled = o.fills.reduce((s, f) => s + f.qty, 0);
      toast("success", filled > 0
        ? `成交 ${filled} ${d.unit_desc}，均价 ${o.avg_fill_price}，已生成 ${o.fills.length} 张现货订单`
        : type === "MARKET" ? "没有可成交的对手盘，市价单已撤销" : `已挂单：${side === "BUY" ? "买入" : "卖出"} ${qty} @ ${price}`);
      onPlaced(o);
      refresh();
    } catch (e) {
      toast("error", e instanceof Error ? e.message : String(e));
    } finally {
      setBusy(false);
    }
  };
  const buy = side === "BUY";
  return (
    <div className="space-y-3 p-3">
      <div className="grid grid-cols-2 gap-1 rounded-lg bg-[#0b0f15] p-1">
        <button onClick={() => setSide("BUY")} className={`rounded-md py-1.5 text-sm font-bold transition ${buy ? "bg-[#ff3b5c] text-white shadow-[0_0_16px_rgba(255,59,92,.4)]" : "text-slate-400"}`}>买入</button>
        <button onClick={() => setSide("SELL")} className={`rounded-md py-1.5 text-sm font-bold transition ${!buy ? "bg-[#00c58e] text-white shadow-[0_0_16px_rgba(0,197,142,.35)]" : "text-slate-400"}`}>卖出</button>
      </div>
      <div className="flex gap-3 text-xs">
        {(["LIMIT", "MARKET"] as const).map((t) => (
          <button key={t} onClick={() => setType(t)} className={`pb-1 font-semibold ${type === t ? "border-b-2 border-[#3d8bff] text-white" : "text-slate-500"}`}>{t === "LIMIT" ? "限价" : "市价"}</button>
        ))}
        <span className="ml-auto text-slate-500">涨停 <span className="font-mono text-[#ff3b5c]">{d.limit_up}</span> · 跌停 <span className="font-mono text-[#00c58e]">{d.limit_down}</span></span>
      </div>
      {type === "LIMIT" ? (
        <label className="flex items-center rounded-lg border border-[#273042] bg-[#0b0f15] focus-within:border-[#3d8bff]">
          <span className="px-3 text-xs text-slate-500">价格</span>
          <button className="px-2 text-slate-400 hover:text-white" onClick={() => setPrice((p) => p - d.tick_size)}>−</button>
          <input type="number" value={price || ""} onChange={(e) => setPrice(Number(e.target.value))} className={`w-full bg-transparent py-2 text-right font-mono text-sm outline-none ${outOfBand ? "text-amber-300" : "text-white"}`} />
          <button className="px-2 text-slate-400 hover:text-white" onClick={() => setPrice((p) => p + d.tick_size)}>+</button>
        </label>
      ) : (
        <div className="rounded-lg border border-dashed border-[#273042] px-3 py-2 text-xs text-slate-400">以对手盘最优价立即成交，未成交部分自动撤销（保护价 {buy ? d.limit_up : d.limit_down}）</div>
      )}
      <label className="flex items-center rounded-lg border border-[#273042] bg-[#0b0f15] focus-within:border-[#3d8bff]">
        <span className="px-3 text-xs text-slate-500">数量</span>
        <button className="px-2 text-slate-400 hover:text-white" onClick={() => setQty((q) => Math.max(1, q - 1))}>−</button>
        <input type="number" value={qty} min={1} onChange={(e) => setQty(Math.max(1, Number(e.target.value)))} className="w-full bg-transparent py-2 text-right font-mono text-sm text-white outline-none" />
        <span className="px-2 text-xs text-slate-500">{d.unit_desc}</span>
      </label>
      <div className="flex gap-1">
        {[1, 2, 5, 10].map((n) => <button key={n} onClick={() => setQty(n)} className={`flex-1 rounded-md border py-1 font-mono text-xs ${qty === n ? "border-[#3d8bff] text-white" : "border-[#273042] text-slate-400 hover:text-white"}`}>{n}</button>)}
      </div>
      <div className="space-y-1 text-xs text-slate-400">
        <div className="flex justify-between"><span>可用积分</span><span className="font-mono text-slate-200">{me ? avail.toLocaleString() : "—"}</span></div>
        <div className="flex justify-between"><span>{buy ? "需冻结" : "卖出不冻结积分"}</span><span className={`font-mono ${freeze > avail ? "text-amber-300" : "text-slate-200"}`}>{buy ? freeze.toLocaleString() : "成交后按订单交付"}</span></div>
      </div>
      <button disabled={busy || outOfBand || (buy && !!me && freeze > avail)} onClick={submit}
        className={`w-full rounded-lg py-2.5 text-sm font-bold text-white transition hover:brightness-110 disabled:opacity-40 ${buy ? "bg-[#ff3b5c]" : "bg-[#00c58e]"}`}>
        {!me ? "登录后交易" : outOfBand ? "价格超出涨跌停" : `${buy ? "买入" : "卖出"} ${d.product_code}`}
      </button>
      <p className="text-[11px] leading-relaxed text-slate-500">现货成交即生成实物订单：买方积分进入平台托管，卖方交付、买方确认收货后结算。</p>
    </div>
  );
}

// ------------------------------------------------------------------ 数据库透视
const MATCH_STEPS = [
  "pg_advisory_xact_lock(7101, 合约编号) —— 同一合约串行撮合，不同合约并行",
  "INSERT ex_order；买单 SPOT_HOLD 冻结 数量 × 限价",
  "沿部分索引 ex_book_ask / ex_book_bid 取最优对手（价格优先、时间优先）",
  "INSERT ex_trade（成交价 = 被动方挂单价）；生成现货商品与订单",
  "SPOT_PAYMENT 冻结 → 托管；价格改善差额 SPOT_RELEASE 退回",
  "COMMIT：复式记账检查通过 → NOTIFY hxy_live → 所有终端刷新",
];

interface Tick { key: string; txid: number; text: string; table: string }

function DbLens({ feed, pulse }: { feed: Tick[]; pulse: number }) {
  const [active, setActive] = useState(-1);
  useEffect(() => {
    if (!pulse) return;
    let i = 0;
    setActive(0);
    const t = setInterval(() => { i += 1; if (i >= MATCH_STEPS.length) { clearInterval(t); setTimeout(() => setActive(-1), 800); } else setActive(i); }, 200);
    return () => clearInterval(t);
  }, [pulse]);
  return (
    <div className="grid h-full min-h-0 gap-3 p-3 md:grid-cols-[1.2fr_1fr]">
      <ol className="space-y-1">
        {MATCH_STEPS.map((s, i) => (
          <li key={i} className={`rounded-md px-2 py-1 font-mono text-[11px] transition ${active === i ? "bg-amber-400/15 text-amber-200 ring-1 ring-amber-300/40" : "text-sky-300/70"}`}>{i + 1}. {s}</li>
        ))}
      </ol>
      <div className="min-h-0 overflow-auto">
        <p className="mb-1 text-[10px] uppercase tracking-wider text-slate-500">LISTEN hxy_live</p>
        {feed.length === 0 ? <p className="text-xs text-slate-500">等待成交…</p> : (
          <ul className="space-y-0.5 font-mono text-[11px]">
            {feed.map((e) => (
              <li key={e.key} className="animate-slide-in flex gap-2 text-slate-300">
                <span className="text-slate-500">tx {e.txid}</span>
                <span className={e.table === "ex_trade" ? "text-amber-300" : "text-sky-300"}>{e.table}</span>
                <span className="truncate">{e.text}</span>
              </li>
            ))}
          </ul>
        )}
      </div>
    </div>
  );
}

// ------------------------------------------------------------------ 页面
export default function ExchangePage() {
  const { symbol: urlSymbol } = useParams();
  const navigate = useNavigate();
  const { me, refresh } = useAuth();
  const toast = useToast();
  const [list, setList] = useState<ExContract[] | null>(null);
  const [d, setD] = useState<ExContractDetail | null>(null);
  const [interval, setIntervalState] = useState<Interval>("1h");
  const [picked, setPicked] = useState<number | null>(null);
  const [tab, setTab] = useState<"open" | "history" | "db">("db");
  const [feed, setFeed] = useState<Tick[]>([]);
  const [pulse, setPulse] = useState(0);
  const [flash, setFlash] = useState<Set<string>>(new Set());
  const [lastFlash, setLastFlash] = useState(0);
  const symbol = (urlSymbol ?? list?.[0]?.symbol ?? "").toUpperCase();
  const now = useServerNow(d?.server_time, 1000);

  const loadList = useCallback(() => get<{ items: ExContract[] }>("/exchange/contracts").then((r) => setList(r.items)), []);
  const loadDetail = useCallback(() => {
    if (!symbol) return;
    get<ExContractDetail>(`/exchange/contracts/${symbol}`).then((next) => {
      setD((prev) => {
        if (prev && prev.symbol === next.symbol) {
          const key = (s: string, x: { price: number; qty: number }) => `${s}${x.price}:${x.qty}`;
          const old = new Set([...prev.book.asks.map((x) => key("ask", x)), ...prev.book.bids.map((x) => key("bid", x))]);
          const changed = new Set<string>();
          next.book.asks.forEach((x) => !old.has(key("ask", x)) && changed.add(`ask${x.price}`));
          next.book.bids.forEach((x) => !old.has(key("bid", x)) && changed.add(`bid${x.price}`));
          setFlash(changed);
          if (next.last_price !== prev.last_price) setLastFlash((k) => k + 1);
        }
        return next;
      });
    });
  }, [symbol]);

  useEffect(() => { loadList(); const t = setInterval(loadList, 15000); return () => clearInterval(t); }, [loadList]);
  useEffect(() => { setD(null); setPicked(null); loadDetail(); }, [loadDetail]);
  useEffect(() => { if (!urlSymbol && list?.length) navigate(`/exchange/${list[0].symbol}`, { replace: true }); }, [urlSymbol, list, navigate]);

  // 实时推送：成交、盘口变化、结算价
  const symbolRef = useRef(symbol);
  symbolRef.current = symbol;
  const contractIdRef = useRef<number | null>(null);
  contractIdRef.current = d?.contract_id ?? null;
  useEffect(() => {
    const es = new EventSource("/api/exchange/stream");
    let tDetail: ReturnType<typeof setTimeout> | undefined, tList: ReturnType<typeof setTimeout> | undefined;
    es.onmessage = (m) => {
      const e = JSON.parse(m.data);
      const r = e.row ?? {};
      const mine = r.contract_id === contractIdRef.current;
      if (e.table === "ex_trade") {
        if (mine) {
          window.dispatchEvent(new CustomEvent("hxy-ex-trade", { detail: symbolRef.current }));
          setPulse((k) => k + 1);
        }
        clearTimeout(tList);
        tList = setTimeout(loadList, 400);
      }
      if (mine) {
        const text = e.table === "ex_trade" ? `成交 ${r.qty} @ ${r.price}（主动${r.taker_side === "BUY" ? "买" : "卖"}）`
          : e.table === "ex_order" ? `${e.op === "INSERT" ? "挂单" : "挂单更新"} ${r.side === "BUY" ? "买" : "卖"} @ ${r.price} → ${r.status}`
          : `结算价 ${r.prev_settle_price} · ${r.status}`;
        setFeed((f) => [{ key: `${e.txid}-${f.length}-${Math.random()}`, txid: e.txid, text, table: e.table }, ...f].slice(0, 40));
        clearTimeout(tDetail);
        tDetail = setTimeout(loadDetail, 120);
      }
    };
    return () => { clearTimeout(tDetail); clearTimeout(tList); es.close(); };
  }, [loadDetail, loadList]);

  const cancel = (o: ExOrder) => post(`/exchange/orders/${o.ex_order_id}/cancel`).then(() => { toast("success", "已撤单，冻结积分已退回"); loadDetail(); refresh(); })
    .catch((e) => toast("error", e.message));

  const tape = useMemo(() => (list ?? []).concat(list ?? []), [list]);
  const openOrders = d?.my_orders.filter((o) => o.status === "NEW" || o.status === "PARTIAL") ?? [];
  const histOrders = d?.my_orders.filter((o) => o.status === "FILLED" || o.status === "CANCELED") ?? [];

  return (
    <div className="flex h-screen flex-col overflow-hidden bg-[#07090d] text-[13px] text-[#d7deea]">
      {/* 顶栏 */}
      <header className="flex h-12 shrink-0 items-center gap-4 border-b border-[#1c2331] bg-gradient-to-b from-[#0c1017] to-[#090c12] px-4">
        <Link to="/" className="flex items-center gap-2 text-slate-400 hover:text-white"><ArrowLeft className="size-4" /></Link>
        <div className="flex items-center gap-2.5">
          <span className="grid size-7 place-items-center rounded-lg bg-gradient-to-br from-sky-500 to-indigo-500 shadow-[0_0_18px_rgba(99,102,241,.55)]"><Zap className="size-4 text-white" /></span>
          <div className="leading-tight"><p className="text-sm font-extrabold tracking-wide text-white">航小鱼交易所</p><p className="text-[10px] tracking-[2px] text-slate-500">CAMPUS EXCHANGE</p></div>
        </div>
        <nav className="ml-4 hidden gap-1 rounded-lg border border-[#1c2331] bg-[#0b0f15] p-1 text-xs font-semibold sm:flex">
          <span className="rounded-md bg-[#121823] px-3 py-1 text-white">现货 · 立即交割</span>
          <span className="cursor-not-allowed px-3 py-1 text-slate-600" title="第三阶段开放">期货 · 到期交割</span>
        </nav>
        <div className="ml-auto flex items-center gap-3 text-xs">
          <Link to="/auctions" className="hidden items-center gap-1 text-slate-400 hover:text-white md:flex"><Gavel className="size-3.5" />拍卖</Link>
          <Link to="/" className="hidden items-center gap-1 text-slate-400 hover:text-white md:flex"><Store className="size-3.5" />二手市场</Link>
          <span className="flex items-center gap-2 rounded-full border border-[#1c2331] bg-[#0b0f15] px-3 py-1"><span className="size-1.5 animate-pulse rounded-full bg-[#00c58e]" /><Radio className="size-3 text-slate-500" />实时</span>
          {me ? <span className="font-mono text-slate-300">{me.display_name} · {me.spendable_points.toLocaleString()} 分</span> : <Link to="/login?next=/exchange" className="rounded-md bg-[#3d8bff] px-3 py-1 font-semibold text-white">登录</Link>}
        </div>
      </header>

      {/* 滚动行情带 */}
      <div className="relative h-7 shrink-0 overflow-hidden border-b border-[#1c2331] bg-[#080b10]">
        <div className="animate-marquee absolute left-0 top-0 flex h-7 items-center gap-9 whitespace-nowrap pl-5 text-xs">
          {tape.map((c, i) => (
            <span key={i}><b className="mr-1.5 text-white">{c.symbol}</b><span className="font-mono">{c.last_price}</span> <span className={`font-mono ${tone(c.change_points)}`}>{sign(Number(c.change_pct))}%</span></span>
          ))}
        </div>
      </div>

      <div className="grid min-h-0 flex-1 grid-cols-[230px_minmax(0,1fr)_300px] gap-px bg-[#1c2331]">
        {/* 合约列表 */}
        <aside className="min-h-0 overflow-auto bg-[#0e1219]">
          <p className="px-3 pb-1 pt-3 text-[11px] font-bold tracking-[1.5px] text-slate-500">现货 · 立即交割</p>
          {(list ?? []).map((c) => (
            <Link key={c.symbol} to={`/exchange/${c.symbol}`} className={`block border-l-2 px-3 py-2.5 transition hover:bg-[#121823] ${c.symbol === symbol ? "border-[#3d8bff] bg-gradient-to-r from-[#3d8bff]/15 to-transparent" : "border-transparent"}`}>
              <div className="flex items-baseline justify-between">
                <span className="text-[12.5px] font-bold text-white">{c.symbol}</span>
                <span className={`font-mono font-bold ${tone(c.change_points)}`}>{c.last_price}</span>
              </div>
              <div className="flex items-baseline justify-between text-[11px]">
                <span className="truncate text-slate-500">{c.product_name}</span>
                <span className={`font-mono ${tone(c.change_points)}`}>{sign(Number(c.change_pct))}%</span>
              </div>
              <Spark values={c.spark} up={c.change_points >= 0} />
            </Link>
          ))}
          <p className="px-3 pb-1 pt-4 text-[11px] font-bold tracking-[1.5px] text-slate-600">期货 · 到期交割</p>
          <p className="px-3 text-[11px] text-slate-600">第三阶段开放：保证金、盯市结算、强平与到期实物交割。</p>
        </aside>

        {/* 中间：合约头 + K 线 + 委托 */}
        <section className="grid min-h-0 grid-rows-[auto_minmax(0,1fr)_200px] bg-[#0e1219]">
          {!d ? <div className="row-span-3 grid place-items-center text-slate-500">加载中…</div> : (
            <>
              <div className="flex flex-wrap items-end gap-x-6 gap-y-2 border-b border-[#1c2331] px-4 py-3">
                <div><p className="text-lg font-bold tracking-wide text-white">{d.symbol}</p><p className="text-xs text-slate-500">{d.product_name} · 每{d.unit_desc}</p></div>
                <p key={lastFlash} className={`font-mono text-[34px] font-bold leading-none ${tone(d.change_points)} ${lastFlash ? "price-flash" : ""}`}>{d.last_price}</p>
                <div className={`font-mono text-sm ${tone(d.change_points)}`}>{sign(d.change_points)}<br />{sign(Number(d.change_pct))}%</div>
                {[["24h 最高", d.high_24h ?? "—"], ["24h 最低", d.low_24h ?? "—"], ["24h 成交", `${d.volume_24h} ${d.unit_desc}`], ["24h 成交额", Number(d.turnover_24h).toLocaleString()], ["结算价", d.prev_settle_price]].map(([k, v]) => (
                  <div key={k as string} className="text-[11px] text-slate-500">{k}<b className="mt-0.5 block font-mono text-[13px] text-slate-200">{v}</b></div>
                ))}
                <div className="ml-auto rounded-lg border border-[#f5b942]/40 bg-[#0b0f15] px-3 py-1.5 shadow-[0_0_18px_rgba(245,185,66,.1)]">
                  <p className="text-[10px] tracking-wider text-slate-500">距下次结算</p>
                  <p className="font-mono text-base font-bold text-[#f5b942]">{fmtRemain(new Date(d.next_settle_at).getTime() - now)}</p>
                </div>
                {d.status !== "TRADING" && <span className="rounded bg-amber-500/20 px-2 py-1 text-xs font-bold text-amber-300">暂停交易</span>}
              </div>
              <div className="relative min-h-0">
                <div className="absolute left-3 top-2 z-10 flex gap-1">
                  {INTERVALS.map((iv) => <button key={iv} onClick={() => setIntervalState(iv)} className={`rounded px-2 py-0.5 font-mono text-[11px] ${interval === iv ? "bg-[#3d8bff] text-white" : "text-slate-500 hover:text-white"}`}>{iv}</button>)}
                </div>
                <CandleChart symbol={d.symbol} interval={interval} prevSettle={d.prev_settle_price} tick={d.tick_size} />
              </div>
              <div className="flex min-h-0 flex-col border-t border-[#1c2331]">
                <div className="flex gap-4 border-b border-[#1c2331] px-3 text-xs font-semibold">
                  {([["db", "数据库透视"], ["open", `当前委托 ${openOrders.length}`], ["history", "历史委托"]] as const).map(([k, l]) => (
                    <button key={k} onClick={() => setTab(k)} className={`py-2 ${tab === k ? "border-b-2 border-[#3d8bff] text-white" : "text-slate-500"}`}>{k === "db" && <Database className="mr-1 inline size-3" />}{l}</button>
                  ))}
                </div>
                <div className="min-h-0 flex-1 overflow-auto">
                  {tab === "db" ? <DbLens feed={feed} pulse={pulse} /> : !me ? (
                    <p className="p-4 text-xs text-slate-500"><Lock className="mr-1 inline size-3" />登录后查看委托</p>
                  ) : (
                    <table className="w-full text-xs">
                      <thead className="text-slate-500"><tr className="text-left">{["时间", "方向", "类型", "价格", "数量", "已成交", "均价", "状态", ""].map((h) => <th key={h} className="px-3 py-1.5 font-medium">{h}</th>)}</tr></thead>
                      <tbody className="font-mono">
                        {(tab === "open" ? openOrders : histOrders).map((o) => (
                          <tr key={o.ex_order_id} className="border-t border-[#1c2331]">
                            <td className="px-3 py-1.5 text-slate-400">{new Date(o.created_at).toLocaleTimeString()}</td>
                            <td className={`px-3 ${o.side === "BUY" ? "text-[#ff3b5c]" : "text-[#00c58e]"}`}>{o.side === "BUY" ? "买入" : "卖出"}</td>
                            <td className="px-3 text-slate-400">{o.order_type === "LIMIT" ? "限价" : "市价"}</td>
                            <td className="px-3">{o.order_type === "LIMIT" ? o.price : "—"}</td>
                            <td className="px-3">{o.qty}</td>
                            <td className="px-3">{o.filled_qty}</td>
                            <td className="px-3">{o.avg_fill_price ?? "—"}</td>
                            <td className="px-3 text-slate-400">{{ NEW: "未成交", PARTIAL: "部分成交", FILLED: "全部成交", CANCELED: "已撤销" }[o.status]}</td>
                            <td className="px-3 text-right">{(o.status === "NEW" || o.status === "PARTIAL") && <button onClick={() => cancel(o)} className="text-[#3d8bff] hover:underline">撤单</button>}</td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  )}
                </div>
              </div>
            </>
          )}
        </section>

        {/* 右侧：盘口 + 逐笔 + 下单 */}
        <aside className="flex min-h-0 flex-col overflow-auto bg-[#0e1219]">
          <p className="shrink-0 border-b border-[#1c2331] px-3 py-2 text-xs font-bold tracking-wide text-slate-300">盘口 <span className="font-normal text-slate-600">价格优先 · 时间优先</span></p>
          <div className="shrink-0">{d && <OrderBook d={d} onPick={setPicked} flash={flash} />}</div>
          <p className="shrink-0 border-y border-[#1c2331] px-3 py-2 text-xs font-bold tracking-wide text-slate-300">逐笔成交</p>
          <div className="h-36 shrink-0 overflow-auto">
            {d?.trades.slice(0, 30).map((t, i) => (
              <div key={t.ex_trade_id} className={`grid grid-cols-3 px-3 py-[2px] font-mono text-[11.5px] ${i === 0 ? "animate-slide-in" : ""}`}>
                <span className={t.taker_side === "BUY" ? "text-[#ff3b5c]" : "text-[#00c58e]"}>{t.price}</span>
                <span className="text-right text-slate-300">{t.qty}</span>
                <span className="text-right text-slate-500">{new Date(t.executed_at).toLocaleTimeString()}</span>
              </div>
            ))}
          </div>
          <div className="shrink-0 border-t border-[#1c2331]">{d && <OrderForm d={d} pickedPrice={picked} onPlaced={() => loadDetail()} />}</div>
        </aside>
      </div>
    </div>
  );
}
