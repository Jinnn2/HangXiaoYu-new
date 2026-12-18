// 交易所终端（现货 + 期货）：深色主题、红涨绿跌。行情与盘口经 /api/exchange/stream 实时推送。
// 期货：保证金交易、持仓与风险度、盯市结算划转（合计恒为 0）、强平全屏告警、到期交割倒计时。
import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Link, useNavigate, useParams } from "react-router";
import {
  createChart, CrosshairMode, LineStyle, type IChartApi, type ISeriesApi, type IPriceLine, type UTCTimestamp,
} from "lightweight-charts";
import { ArrowLeft, Database, Lock, Radio, ShieldAlert, Sigma } from "lucide-react";
import { get, post, type ExContract, type ExContractDetail, type ExOrder, type ExPlaced, type Candle, type SettlementFlow } from "../api";
import { useAuth } from "../auth";
import { MarketBridge } from "../bridge";
import { useServerNow, fmtRemain } from "../auction";
import { useToast } from "../ui";

const UP = "#f0364f", DOWN = "#0ea875";  // 与 index.css 的 --color-up / --color-down 一致（图表库需要具体色值）
const TZ_OFFSET = -new Date().getTimezoneOffset() * 60;  // lightweight-charts 按 UTC 显示，平移到本地时区
const INTERVALS = ["1m", "5m", "15m", "1h", "4h", "1d"] as const;
type Interval = (typeof INTERVALS)[number];

const tone = (v: number) => (v > 0 ? "text-up" : v < 0 ? "text-down" : "text-slate-300");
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
      <span className={`relative ${side === "ask" ? "text-down" : "text-up"}`}>{lv.price}</span>
      <span className="relative text-right text-slate-200">{lv.qty}</span>
      <span className="relative text-right text-slate-500">{total}</span>
    </button>
  );
  const spread = d.best_ask != null && d.best_bid != null ? d.best_ask - d.best_bid : null;
  return (
    <div className="flex min-h-0 flex-col">
      <div className="grid grid-cols-3 px-3 py-1.5 text-[11px] text-slate-500"><span>价格</span><span className="text-right">数量</span><span className="text-right">累计</span></div>
      <div className="flex min-h-[184px] flex-col justify-end">
        {asks.length === 0 ? <p className="py-3 text-center text-xs text-up">卖盘为空 · {d.last_price >= d.limit_up ? "涨停封板" : "暂无卖单"}</p> : asks.map((a, i) => row("ask", a, askCum[i]))}
      </div>
      <div className="flex items-center justify-between border-y border-ink-line px-3 py-2">
        <span className={`font-mono text-xl font-bold tabular-nums ${tone(d.change_points)}`}>{d.last_price}</span>
        <span className="text-[11px] text-slate-500">{spread != null ? `价差 ${spread}` : "—"}</span>
      </div>
      <div className="min-h-[184px]">
        {bids.length === 0 ? <p className="py-3 text-center text-xs text-down">买盘为空 · {d.last_price <= d.limit_down ? "跌停封板" : "暂无买单"}</p> : bids.map((b, i) => row("bid", b, bidCum[i]))}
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
  const fut = d.kind === "FUTURES";
  const pos = d.my_position?.net_qty ?? 0;
  // 期货：减仓部分不占保证金，超出现有持仓的部分按 上一结算价 × 初始保证金比例 估算（以数据库计算为准）
  const opening = fut ? Math.max(0, side === "BUY" ? (pos < 0 ? qty + pos : qty) : (pos > 0 ? qty - pos : qty)) : 0;
  const marginEst = Math.ceil((d.prev_settle_price * opening * d.initial_margin_pct) / 100);
  const freeze = fut ? marginEst : side === "BUY" ? (type === "LIMIT" ? price : d.limit_up) * qty : 0;
  const avail = d.my_spendable_points ?? 0;
  const outOfBand = type === "LIMIT" && (price < d.limit_down || price > d.limit_up);
  const submit = async () => {
    if (!me) return navigate(`/login?next=/exchange/${d.symbol}`);
    setBusy(true);
    try {
      const o = await post<ExPlaced>("/exchange/orders", { symbol: d.symbol, side, order_type: type, price: type === "LIMIT" ? price : null, qty });
      const filled = o.fills.reduce((s, f) => s + f.qty, 0);
      toast("success", filled > 0
        ? fut ? `成交 ${filled} 手，均价 ${o.avg_fill_price}，持仓与保证金已更新`
          : `成交 ${filled} ${d.unit_desc}，均价 ${o.avg_fill_price}，已生成 ${o.fills.length} 张现货订单`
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
      <div className="grid grid-cols-2 gap-1 rounded-lg bg-ink-950 p-1">
        <button onClick={() => setSide("BUY")} className={`rounded-md py-1.5 text-sm font-bold transition ${buy ? "bg-up text-white shadow-[0_0_16px_rgba(255,59,92,.4)]" : "text-slate-400"}`}>买入</button>
        <button onClick={() => setSide("SELL")} className={`rounded-md py-1.5 text-sm font-bold transition ${!buy ? "bg-down text-white shadow-[0_0_16px_rgba(0,197,142,.35)]" : "text-slate-400"}`}>卖出</button>
      </div>
      <div className="flex gap-3 text-xs">
        {(["LIMIT", "MARKET"] as const).map((t) => (
          <button key={t} onClick={() => setType(t)} className={`pb-1 font-semibold ${type === t ? "border-b-2 border-brand-500 text-white" : "text-slate-500"}`}>{t === "LIMIT" ? "限价" : "市价"}</button>
        ))}
        <span className="ml-auto text-slate-500">涨停 <span className="font-mono text-up">{d.limit_up}</span> · 跌停 <span className="font-mono text-down">{d.limit_down}</span></span>
      </div>
      {type === "LIMIT" ? (
        <label className="flex items-center rounded-lg border border-ink-edge bg-ink-950 focus-within:border-brand-500">
          <span className="px-3 text-xs text-slate-500">价格</span>
          <button className="px-2 text-slate-400 hover:text-white" onClick={() => setPrice((p) => p - d.tick_size)}>−</button>
          <input type="number" value={price || ""} onChange={(e) => setPrice(Number(e.target.value))} className={`w-full bg-transparent py-2 text-right font-mono text-sm outline-none ${outOfBand ? "text-amber-300" : "text-white"}`} />
          <button className="px-2 text-slate-400 hover:text-white" onClick={() => setPrice((p) => p + d.tick_size)}>+</button>
        </label>
      ) : (
        <div className="rounded-lg border border-dashed border-ink-edge px-3 py-2 text-xs text-slate-400">以对手盘最优价立即成交，未成交部分自动撤销（保护价 {buy ? d.limit_up : d.limit_down}）</div>
      )}
      <label className="flex items-center rounded-lg border border-ink-edge bg-ink-950 focus-within:border-brand-500">
        <span className="px-3 text-xs text-slate-500">数量</span>
        <button className="px-2 text-slate-400 hover:text-white" onClick={() => setQty((q) => Math.max(1, q - 1))}>−</button>
        <input type="number" value={qty} min={1} onChange={(e) => setQty(Math.max(1, Number(e.target.value)))} className="w-full bg-transparent py-2 text-right font-mono text-sm text-white outline-none" />
        <span className="px-2 text-xs text-slate-500">{d.unit_desc}</span>
      </label>
      <div className="flex gap-1">
        {[1, 2, 5, 10].map((n) => <button key={n} onClick={() => setQty(n)} className={`flex-1 rounded-md border py-1 font-mono text-xs ${qty === n ? "border-brand-500 text-white" : "border-ink-edge text-slate-400 hover:text-white"}`}>{n}</button>)}
      </div>
      <div className="space-y-1 text-xs text-slate-400">
        <div className="flex justify-between"><span>可用积分</span><span className="font-mono text-slate-200">{me ? avail.toLocaleString() : "—"}</span></div>
        {fut ? (
          <>
            <div className="flex justify-between"><span>当前持仓</span><span className={`font-mono ${tone(pos)}`}>{pos === 0 ? "无" : `${pos > 0 ? "多" : "空"} ${Math.abs(pos)} 手`}</span></div>
            <div className="flex justify-between"><span>保证金占用（约 {d.initial_margin_pct}%）</span><span className={`font-mono ${freeze > avail ? "text-amber-300" : "text-slate-200"}`}>{opening === 0 ? "减仓，不占用" : `+${freeze.toLocaleString()}`}</span></div>
          </>
        ) : (
          <div className="flex justify-between"><span>{buy ? "需冻结" : "卖出不冻结积分"}</span><span className={`font-mono ${freeze > avail ? "text-amber-300" : "text-slate-200"}`}>{buy ? freeze.toLocaleString() : "成交后按订单交付"}</span></div>
        )}
      </div>
      <button disabled={busy || outOfBand || d.status !== "TRADING" || ((buy || fut) && !!me && freeze > avail)} onClick={submit}
        className={`w-full rounded-lg py-2.5 text-sm font-bold text-white transition hover:brightness-110 disabled:opacity-40 ${buy ? "bg-up" : "bg-down"}`}>
        {!me ? "登录后交易" : d.status !== "TRADING" ? STATUS_TEXT[d.status] : outOfBand ? "价格超出涨跌停"
          : fut ? (buy ? (pos < 0 ? "买入 · 平空" : "买入 · 开多") : (pos > 0 ? "卖出 · 平多" : "卖出 · 开空"))
          : `${buy ? "买入" : "卖出"} ${d.product_code}`}
      </button>
      <p className="text-[11px] leading-relaxed text-slate-500">
        {fut ? `期货只占用 ${d.initial_margin_pct}% 保证金；每个结算周期按结算价盯市划转盈亏，保证金跌破维持线 ${d.maint_margin_pct}% 将被强制平仓；到期按交割价实物交割。`
          : "现货成交即生成实物订单：买方积分进入平台托管，卖方交付、买方确认收货后结算。"}
      </p>
    </div>
  );
}

// ------------------------------------------------------------------ 数据库透视
const STATUS_TEXT: Record<string, string> = { TRADING: "交易中", HALTED: "暂停交易", EXPIRED: "已到期 · 等待交割", DELIVERED: "已交割" };

const FUT_STEPS = [
  "pg_advisory_xact_lock(7101, 合约编号) —— 同一合约串行撮合，不同合约并行",
  "INSERT ex_order；按最坏持仓算保证金，不足则 MARGIN_IN 从可用补足",
  "沿部分索引 ex_book_ask / ex_book_bid 取最优对手（价格优先、时间优先）",
  "INSERT ex_trade；UPDATE ex_position：买方 +q、卖方 −q",
  "减仓释放的保证金 MARGIN_OUT 退回可用",
  "COMMIT：多空守恒 SUM(net_qty)=0 与复式记账检查通过 → NOTIFY",
];

const MATCH_STEPS = [
  "pg_advisory_xact_lock(7101, 合约编号) —— 同一合约串行撮合，不同合约并行",
  "INSERT ex_order；买单 SPOT_HOLD 冻结 数量 × 限价",
  "沿部分索引 ex_book_ask / ex_book_bid 取最优对手（价格优先、时间优先）",
  "INSERT ex_trade（成交价 = 被动方挂单价）；生成现货商品与订单",
  "SPOT_PAYMENT 冻结 → 托管；价格改善差额 SPOT_RELEASE 退回",
  "COMMIT：复式记账检查通过 → NOTIFY hxy_live → 所有终端刷新",
];

interface Tick { key: string; txid: number; text: string; table: string }

function DbLens({ feed, pulse, futures }: { feed: Tick[]; pulse: number; futures: boolean }) {
  const [active, setActive] = useState(-1);
  const steps = futures ? FUT_STEPS : MATCH_STEPS;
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
        {steps.map((s, i) => (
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
                <span className={e.table === "ex_trade" ? "text-amber-300" : e.table === "ex_settlement" ? "text-fuchsia-300" : e.text.includes("强平") ? "text-red-400" : "text-sky-300"}>{e.table}</span>
                <span className="truncate">{e.text}</span>
              </li>
            ))}
          </ul>
        )}
      </div>
    </div>
  );
}

// ------------------------------------------------------------------ 期货：持仓与保证金风险度
function PositionPanel({ d }: { d: ExContractDetail }) {
  const p = d.my_position, m = d.my_margin;
  if (!m) return <p className="p-4 text-xs text-slate-500"><Lock className="mr-1 inline size-3" />登录后查看持仓与保证金</p>;
  const equity = m.equity_points, maint = m.maint_points, need = m.need_points;
  // 刻度：0 ~ 初始保证金的 1.5 倍；维持线、初始线两条竖线，权益条落在哪一段决定颜色
  const scale = Math.max(1, need * 1.5, equity);
  const pct = (v: number) => `${Math.min(100, (v / scale) * 100)}%`;
  const danger = maint > 0 && equity < maint, warn = !danger && equity < need;
  const net = p?.net_qty ?? 0;
  return (
    <div className="grid gap-3 p-3 md:grid-cols-[1fr_1.3fr]">
      <div className="rounded-lg border border-ink-line bg-ink-950 p-3">
        {net === 0 ? <p className="py-4 text-center text-xs text-slate-500">本合约暂无持仓</p> : (
          <>
            <div className="flex items-baseline gap-3">
              <span className={`rounded px-2 py-0.5 text-xs font-bold ${net > 0 ? "bg-up/20 text-up" : "bg-down/20 text-down"}`}>{net > 0 ? "多头" : "空头"}</span>
              <span className="font-mono text-3xl font-bold text-white">{Math.abs(net)}<span className="ml-1 text-xs text-slate-500">手</span></span>
              <span className="ml-auto text-right text-[11px] text-slate-500">开仓均价<b className="block font-mono text-sm text-slate-200">{p?.avg_price}</b></span>
            </div>
            <div className="mt-3 grid grid-cols-3 gap-2 text-[11px] text-slate-500">
              <div>浮动盈亏<b className={`block font-mono text-sm ${tone(Number(p?.float_pnl))}`}>{sign(Math.round(Number(p?.float_pnl)))}</b></div>
              <div>下次结算划转<b className={`block font-mono text-sm ${tone(p?.unsettled_pnl ?? 0)}`}>{sign(p?.unsettled_pnl ?? 0)}</b></div>
              <div>累计已结算<b className={`block font-mono text-sm ${tone(p?.realized_pnl ?? 0)}`}>{sign(p?.realized_pnl ?? 0)}</b></div>
            </div>
          </>
        )}
      </div>
      <div className={`rounded-lg border p-3 ${danger ? "animate-pulse border-red-500/60 bg-red-500/10" : "border-ink-line bg-ink-950"}`}>
        <div className="flex items-center justify-between text-xs">
          <span className="font-semibold text-slate-300">保证金账户 <span className="font-normal text-slate-500">（全部期货合约共用）</span></span>
          <span className={`font-mono font-bold ${danger ? "text-red-400" : warn ? "text-amber-300" : "text-emerald-300"}`}>
            {m.risk_pct == null ? "无风险敞口" : `权益 / 维持 = ${m.risk_pct}%`}
          </span>
        </div>
        <div className="relative mt-3 h-3 overflow-hidden rounded-full bg-ink-800">
          <div className={`h-full rounded-full transition-all duration-700 ${danger ? "bg-gradient-to-r from-red-600 to-red-400" : warn ? "bg-gradient-to-r from-amber-600 to-amber-300" : "bg-gradient-to-r from-emerald-600 to-emerald-300"}`} style={{ width: pct(equity) }} />
          {maint > 0 && <span className="absolute inset-y-0 w-0.5 bg-red-400" style={{ left: pct(maint) }} title="维持保证金" />}
          {need > 0 && <span className="absolute inset-y-0 w-0.5 bg-sky-300" style={{ left: pct(need) }} title="初始保证金" />}
        </div>
        <div className="mt-1 flex justify-between text-[10px] text-slate-500"><span>0</span><span className="text-red-400">维持线 {maint}</span><span className="text-sky-300">占用 {need}</span></div>
        <div className="mt-2 grid grid-cols-3 gap-2 text-[11px] text-slate-500">
          <div>保证金余额<b className="block font-mono text-sm text-slate-200">{m.margin_points}</b></div>
          <div>未结算盈亏<b className={`block font-mono text-sm ${tone(m.unsettled_pnl)}`}>{sign(m.unsettled_pnl)}</b></div>
          <div>权益<b className="block font-mono text-sm text-slate-200">{equity}</b></div>
        </div>
        {danger && <p className="mt-2 flex items-center gap-1 text-[11px] font-bold text-red-400"><ShieldAlert className="size-3.5" />权益已低于维持保证金：下次结算若可用积分不足以追加，将被强制平仓</p>}
      </div>
    </div>
  );
}

// ------------------------------------------------------------------ 期货：盯市结算划转（盈利合计 = 亏损合计）
function SettlementFlows({ flows }: { flows: SettlementFlow[] }) {
  if (flows.length === 0) return <p className="p-4 text-xs text-slate-500">还没有发生过盯市划转</p>;
  const max = Math.max(1, ...flows.map((f) => f.gain_points));
  return (
    <div className="space-y-1.5 p-3">
      <p className="text-[11px] text-slate-500">每次结算写 <b className="font-mono text-fuchsia-300">1</b> 个 VARIATION 转移、每个有盈亏的持仓一条流水。多空守恒（Σ net_qty = 0）⇒ 盈亏之和恒为 0。</p>
      {flows.map((f) => (
        <div key={f.settlement_id} className="grid grid-cols-[88px_56px_1fr_64px_1fr_72px] items-center gap-2 font-mono text-[11px]">
          <span className="text-slate-500">{new Date(f.settled_at).toLocaleString([], { month: "2-digit", day: "2-digit", hour: "2-digit", minute: "2-digit" })}</span>
          <span className="text-settle">@{f.price}</span>
          <div className="flex justify-end"><div className="h-2.5 rounded-l bg-down/70" style={{ width: `${(f.loss_points / max) * 100}%` }} title={`亏损方 −${f.loss_points}`} /></div>
          <span className="rounded bg-fuchsia-500/15 px-1.5 text-center font-bold text-fuchsia-200"><Sigma className="mr-0.5 inline size-3" />= {f.net_points}</span>
          <div><div className="h-2.5 rounded-r bg-up/70" style={{ width: `${(f.gain_points / max) * 100}%` }} title={`盈利方 +${f.gain_points}`} /></div>
          <span className="text-right text-slate-500">±{f.gain_points} · {f.legs} 腿{f.insurance_cover_points > 0 ? ` · 穿仓 ${f.insurance_cover_points}` : ""}</span>
        </div>
      ))}
    </div>
  );
}

// ------------------------------------------------------------------ 页面
export default function ExchangePage() {
  const { symbol: urlSymbol } = useParams();
  const { me, refresh } = useAuth();
  const toast = useToast();
  const [list, setList] = useState<ExContract[] | null>(null);
  const [d, setD] = useState<ExContractDetail | null>(null);
  const [interval, setIntervalState] = useState<Interval>("1h");
  const [picked, setPicked] = useState<number | null>(null);
  const [tab, setTab] = useState<"open" | "history" | "db" | "position" | "settle">("db");
  const [liq, setLiq] = useState<{ symbol: string; key: number } | null>(null);
  const [settleFlash, setSettleFlash] = useState(0);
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

  // 实时推送：成交、盘口变化、结算价
  const symbolRef = useRef(symbol);
  symbolRef.current = symbol;
  const contractIdRef = useRef<number | null>(null);
  contractIdRef.current = d?.contract_id ?? null;
  const listRef = useRef<ExContract[] | null>(null);
  listRef.current = list;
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
      // 强平：任何合约出现系统强平单都全屏告警（公开推送不含用户身份）
      if (e.table === "ex_order" && e.op === "INSERT" && r.source === "LIQUIDATION") {
        const sym = listRef.current?.find((c) => c.contract_id === r.contract_id)?.symbol ?? "期货合约";
        setLiq({ symbol: sym, key: Date.now() });
      }
      if (e.table === "ex_settlement") {
        clearTimeout(tList);
        tList = setTimeout(loadList, 400);
        if (mine) setSettleFlash((k) => k + 1);
      }
      if (mine) {
        const text = e.table === "ex_trade" ? `成交 ${r.qty} @ ${r.price}（主动${r.taker_side === "BUY" ? "买" : "卖"}）`
          : e.table === "ex_order" ? `${r.source === "LIQUIDATION" ? "强平单" : e.op === "INSERT" ? "挂单" : "挂单更新"} ${r.side === "BUY" ? "买" : "卖"} @ ${r.price} → ${r.status}`
          : e.table === "ex_settlement" ? `结算价 ${r.price}（盯市划转）`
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

  useEffect(() => { if (!liq) return; const t = setTimeout(() => setLiq(null), 3800); return () => clearTimeout(t); }, [liq]);
  useEffect(() => { if (d && d.kind === "SPOT" && (tab === "position" || tab === "settle")) setTab("db"); }, [d, tab]);

  const tape = useMemo(() => (list ?? []).concat(list ?? []), [list]);
  const spots = (list ?? []).filter((c) => c.kind === "SPOT"), futs = (list ?? []).filter((c) => c.kind === "FUTURES");
  const fut = d?.kind === "FUTURES";
  const openOrders = d?.my_orders.filter((o) => o.status === "NEW" || o.status === "PARTIAL") ?? [];
  const histOrders = d?.my_orders.filter((o) => o.status === "FILLED" || o.status === "CANCELED") ?? [];

  return (
    <div className="flex min-h-[calc(100dvh-4rem-1px)] flex-col bg-ink-950 lg:h-[calc(100dvh-4rem-1px)] lg:overflow-hidden text-[13px] text-ink-text">
      {/* 滚动行情带 */}
      <div className="flex h-9 shrink-0 items-center overflow-x-auto border-b border-slate-200 bg-white text-slate-700">
        <Link to="/exchange" className="flex h-full shrink-0 items-center gap-1.5 border-r border-slate-200 px-4 text-xs font-semibold text-slate-600 hover:text-brand-600"><ArrowLeft className="size-3.5" />交易所主页</Link>
        <nav className="flex shrink-0 gap-1 border-r border-slate-200 px-3 text-xs font-semibold">
          <Link to={`/exchange/${spots[0]?.symbol ?? ""}`} className={`rounded-full px-3 py-1 ${!fut ? "bg-slate-900 text-white" : "text-slate-500 hover:text-slate-900"}`}>现货 · 立即交割</Link>
          <Link to={`/exchange/${futs[0]?.symbol ?? ""}`} className={`rounded-full px-3 py-1 ${fut ? "bg-acc-exchange text-white" : "text-slate-500 hover:text-slate-900"}`}>期货 · 到期交割</Link>
        </nav>
      <div className="relative h-full min-w-0 flex-1 overflow-hidden">
        <div className="animate-marquee absolute left-0 top-0 flex h-9 items-center gap-9 whitespace-nowrap pl-5 text-xs">
          {tape.map((c, i) => (
            <span key={i}><b className="mr-1.5 text-slate-900">{c.symbol}</b><span className="font-mono">{c.last_price}</span> <span className={`font-mono ${tone(c.change_points)}`}>{sign(Number(c.change_pct))}%</span></span>
          ))}
        </div>
      </div>
        <span className="flex shrink-0 items-center gap-1.5 border-l border-slate-200 px-4 text-xs text-slate-500"><span className="size-1.5 animate-pulse rounded-full bg-done" /><Radio className="size-3" />实时推送</span>
      </div>

      <div className="grid min-h-0 flex-1 grid-cols-1 gap-px bg-ink-line lg:grid-cols-[230px_minmax(0,1fr)_300px]">
        {/* 合约列表 */}
        <aside className="order-last max-h-96 min-h-0 overflow-auto bg-ink-900 lg:order-none lg:max-h-none">
          <p className="px-3 pb-1 pt-3 text-[11px] font-bold tracking-[1.5px] text-slate-500">现货 · 立即交割</p>
          {spots.map((c) => (
            <Link key={c.symbol} to={`/exchange/${c.symbol}`} className={`block border-l-2 px-3 py-2.5 transition hover:bg-ink-850 ${c.symbol === symbol ? "border-brand-500 bg-gradient-to-r from-brand-500/15 to-transparent" : "border-transparent"}`}>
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
          <p className="px-3 pb-1 pt-4 text-[11px] font-bold tracking-[1.5px] text-fuchsia-300/70">期货 · 到期交割</p>
          {futs.map((c) => (
            <Link key={c.symbol} to={`/exchange/${c.symbol}`} className={`block border-l-2 px-3 py-2.5 transition hover:bg-ink-850 ${c.symbol === symbol ? "border-fuchsia-400 bg-gradient-to-r from-fuchsia-500/15 to-transparent" : "border-transparent"}`}>
              <div className="flex items-baseline justify-between">
                <span className="text-[12.5px] font-bold text-white">{c.symbol}</span>
                <span className={`font-mono font-bold ${tone(c.change_points)}`}>{c.last_price}</span>
              </div>
              <div className="flex items-baseline justify-between text-[11px]">
                <span className="truncate text-slate-500">{c.status === "TRADING" || c.status === "HALTED" ? `交割 ${c.delivery_at?.slice(2, 10)} · 持仓 ${c.open_interest}` : STATUS_TEXT[c.status]}</span>
                <span className={`font-mono ${tone(c.change_points)}`}>{sign(Number(c.change_pct))}%</span>
              </div>
              <Spark values={c.spark} up={c.change_points >= 0} />
            </Link>
          ))}
        </aside>

        {/* 中间：合约头 + K 线 + 委托 */}
        <section className="grid h-[720px] min-h-0 grid-rows-[auto_minmax(0,1fr)_200px] bg-ink-900 lg:h-auto">
          {!d ? <div className="row-span-3 grid place-items-center text-slate-500">加载中…</div> : (
            <>
              <div className="flex flex-wrap items-end gap-x-6 gap-y-2 border-b border-ink-line px-4 py-3">
                <div>
                  <p className="flex items-center gap-2 text-lg font-bold tracking-wide text-white">{d.symbol}
                    {fut && <span className="rounded bg-fuchsia-500/20 px-1.5 py-0.5 text-[10px] font-bold tracking-wider text-fuchsia-200">期货 · {d.initial_margin_pct}% 保证金</span>}
                  </p>
                  <p className="text-xs text-slate-500">{d.product_name} · 每{fut ? "手 1 " : ""}{d.unit_desc}</p>
                </div>
                <p key={lastFlash} className={`font-mono text-[34px] font-bold leading-none ${tone(d.change_points)} ${lastFlash ? "price-flash" : ""}`}>{d.last_price}</p>
                <div className={`font-mono text-sm ${tone(d.change_points)}`}>{sign(d.change_points)}<br />{sign(Number(d.change_pct))}%</div>
                {[["24h 最高", d.high_24h ?? "—"], ["24h 最低", d.low_24h ?? "—"], ["24h 成交", `${d.volume_24h} ${fut ? "手" : d.unit_desc}`],
                  ...(fut ? [["持仓量", `${d.open_interest} 手`], ["维持保证金", `${d.maint_margin_pct}%`]] : [["24h 成交额", Number(d.turnover_24h).toLocaleString()]]),
                  ["结算价", d.prev_settle_price]].map(([k, v]) => (
                  <div key={k as string} className="text-[11px] text-slate-500">{k}<b className="mt-0.5 block font-mono text-[13px] text-slate-200">{v}</b></div>
                ))}
                <div key={settleFlash} className={`ml-auto rounded-lg border border-settle/40 bg-ink-950 px-3 py-1.5 shadow-[0_0_18px_rgba(245,185,66,.1)] ${settleFlash ? "animate-step-glow" : ""}`}>
                  <p className="text-[10px] tracking-wider text-slate-500">{fut ? "距下次盯市结算" : "距下次结算"}</p>
                  <p className="font-mono text-base font-bold text-settle">{d.status === "TRADING" || d.status === "HALTED" ? fmtRemain(new Date(d.next_settle_at).getTime() - now) : "—"}</p>
                </div>
                {fut && d.delivery_at && (
                  <div className="rounded-lg border border-fuchsia-400/40 bg-ink-950 px-3 py-1.5 shadow-[0_0_18px_rgba(217,70,239,.12)]">
                    <p className="text-[10px] tracking-wider text-slate-500">{d.status === "DELIVERED" ? "已交割" : "距最后交易 · 交割"}</p>
                    <p className="font-mono text-base font-bold text-fuchsia-300">
                      {d.status === "DELIVERED" ? d.delivery_at.slice(0, 10) : `${fmtRemain(new Date(d.last_trade_at!).getTime() - now)}`}
                    </p>
                  </div>
                )}
                {d.status !== "TRADING" && <span className="rounded bg-amber-500/20 px-2 py-1 text-xs font-bold text-amber-300">{STATUS_TEXT[d.status]}</span>}
                {d.market_ref && <div className="basis-full"><div className="inline-flex"><MarketBridge m={d.market_ref} /></div></div>}
              </div>
              <div className="relative min-h-0">
                <div className="absolute left-3 top-2 z-10 flex gap-1">
                  {INTERVALS.map((iv) => <button key={iv} onClick={() => setIntervalState(iv)} className={`rounded px-2 py-0.5 font-mono text-[11px] ${interval === iv ? "bg-brand-500 text-white" : "text-slate-500 hover:text-white"}`}>{iv}</button>)}
                </div>
                <CandleChart symbol={d.symbol} interval={interval} prevSettle={d.prev_settle_price} tick={d.tick_size} />
              </div>
              <div className="flex min-h-0 flex-col border-t border-ink-line">
                <div className="flex gap-4 border-b border-ink-line px-3 text-xs font-semibold">
                  {([["db", "数据库透视"], ...(fut ? [["position", `持仓与保证金${d.my_position?.net_qty ? " ●" : ""}`], ["settle", "盯市结算"]] : []), ["open", `当前委托 ${openOrders.length}`], ["history", "历史委托"]] as [typeof tab, string][]).map(([k, l]) => (
                    <button key={k} onClick={() => setTab(k)} className={`py-2 ${tab === k ? "border-b-2 border-brand-500 text-white" : "text-slate-500"}`}>{k === "db" && <Database className="mr-1 inline size-3" />}{k === "settle" && <Sigma className="mr-1 inline size-3" />}{l}</button>
                  ))}
                </div>
                <div className="min-h-0 flex-1 overflow-auto">
                  {tab === "db" ? <DbLens feed={feed} pulse={pulse} futures={fut} />
                    : tab === "position" ? <PositionPanel d={d} />
                    : tab === "settle" ? <SettlementFlows flows={d.settlement_flows} />
                    : !me ? (
                    <p className="p-4 text-xs text-slate-500"><Lock className="mr-1 inline size-3" />登录后查看委托</p>
                  ) : (
                    <table className="w-full text-xs">
                      <thead className="text-slate-500"><tr className="text-left">{["时间", "方向", "类型", "价格", "数量", "已成交", "均价", "状态", ""].map((h) => <th key={h} className="px-3 py-1.5 font-medium">{h}</th>)}</tr></thead>
                      <tbody className="font-mono">
                        {(tab === "open" ? openOrders : histOrders).map((o) => (
                          <tr key={o.ex_order_id} className="border-t border-ink-line">
                            <td className="px-3 py-1.5 text-slate-400">{new Date(o.created_at).toLocaleTimeString()}</td>
                            <td className={`px-3 ${o.side === "BUY" ? "text-up" : "text-down"}`}>{o.side === "BUY" ? "买入" : "卖出"}</td>
                            <td className="px-3 text-slate-400">{o.source === "LIQUIDATION" ? <span className="font-bold text-red-400">强平</span> : o.order_type === "LIMIT" ? "限价" : "市价"}</td>
                            <td className="px-3">{o.order_type === "LIMIT" ? o.price : "—"}</td>
                            <td className="px-3">{o.qty}</td>
                            <td className="px-3">{o.filled_qty}</td>
                            <td className="px-3">{o.avg_fill_price ?? "—"}</td>
                            <td className="px-3 text-slate-400">{{ NEW: "未成交", PARTIAL: "部分成交", FILLED: "全部成交", CANCELED: "已撤销" }[o.status]}</td>
                            <td className="px-3 text-right">{(o.status === "NEW" || o.status === "PARTIAL") && <button onClick={() => cancel(o)} className="text-brand-500 hover:underline">撤单</button>}</td>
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
        <aside className="flex min-h-0 flex-col bg-ink-900 lg:overflow-auto">
          <p className="shrink-0 border-b border-ink-line px-3 py-2 text-xs font-bold tracking-wide text-slate-300">盘口 <span className="font-normal text-slate-600">价格优先 · 时间优先</span></p>
          <div className="shrink-0">{d && <OrderBook d={d} onPick={setPicked} flash={flash} />}</div>
          <p className="shrink-0 border-y border-ink-line px-3 py-2 text-xs font-bold tracking-wide text-slate-300">逐笔成交</p>
          <div className="h-36 shrink-0 overflow-auto">
            {d?.trades.slice(0, 30).map((t, i) => (
              <div key={t.ex_trade_id} className={`grid grid-cols-3 px-3 py-[2px] font-mono text-[11.5px] ${i === 0 ? "animate-slide-in" : ""}`}>
                <span className={t.taker_side === "BUY" ? "text-up" : "text-down"}>{t.price}</span>
                <span className="text-right text-slate-300">{t.qty}</span>
                <span className="text-right text-slate-500">{new Date(t.executed_at).toLocaleTimeString()}</span>
              </div>
            ))}
          </div>
          <div className="shrink-0 border-t border-ink-line">{d && <OrderForm d={d} pickedPrice={picked} onPlaced={() => loadDetail()} />}</div>
        </aside>
      </div>

      {/* 强平全屏告警 */}
      {liq && (
        <div key={liq.key} className="liq-overlay pointer-events-none fixed inset-0 z-50 grid place-items-center">
          <div className="liq-card rounded-2xl border border-red-500/60 bg-[#1a0508]/90 px-12 py-8 text-center shadow-[0_0_80px_rgba(255,40,70,.55)]">
            <ShieldAlert className="mx-auto size-12 text-red-400" />
            <p className="mt-2 text-4xl font-black tracking-[8px] text-red-400">强制平仓</p>
            <p className="mt-2 font-mono text-lg text-white">{liq.symbol}</p>
            <p className="mt-1 text-sm text-red-200/80">保证金跌破维持线 · 系统以市价单平仓（source = LIQUIDATION）</p>
          </div>
        </div>
      )}
    </div>
  );
}
