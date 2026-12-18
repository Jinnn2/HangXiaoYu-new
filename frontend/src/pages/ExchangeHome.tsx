// 交易所主页：全市场概览。现货与期货两张行情表、涨跌榜、全市场逐笔、我的持仓、最近一次盯市结算。
// 页面本身是浅色（全站外壳），只有顶部"正在进行"的行情区是深色表面（ink-*）。
import { useCallback, useEffect, useMemo, useState } from "react";
import { Link, useNavigate } from "react-router";
import { ArrowRight, CandlestickChart, Database, Layers, ShieldCheck, Sigma, Timer } from "lucide-react";
import { get, type ExContract, type ExPosition, type ExMargin, type SettlementFlow } from "../api";
import { useAuth } from "../auth";
import { ModuleTag } from "../bridge";

interface Overview {
  stats: { spot_count: number; futures_count: number; turnover_24h: number; volume_24h: number; trades_24h: number; open_interest: number; insurance_points: number; active_traders_24h: number };
  recent_trades: { ex_trade_id: number; symbol: string; price: number; qty: number; taker_side: "BUY" | "SELL"; executed_at: string }[];
  last_flow: (SettlementFlow & { symbol: string }) | null;
  server_time: string;
}

const tone = (v: number) => (v > 0 ? "text-up" : v < 0 ? "text-down" : "text-slate-400");
const pct = (c: ExContract) => `${Number(c.change_pct) > 0 ? "+" : ""}${c.change_pct}%`;

function Spark({ values, up, className = "h-8 w-24" }: { values: number[]; up: boolean; className?: string }) {
  if (values.length < 2) return <div className={className} />;
  const min = Math.min(...values), max = Math.max(...values), W = 100, H = 32;
  const pts = values.map((v, i) => [(i * W) / (values.length - 1), max === min ? H / 2 : H - 2 - ((v - min) * (H - 4)) / (max - min)]);
  const d = pts.map(([x, y], i) => `${i ? "L" : "M"}${x},${y}`).join(" ");
  const color = up ? "var(--color-up)" : "var(--color-down)";
  return (
    <svg viewBox={`0 0 ${W} ${H}`} preserveAspectRatio="none" className={className}>
      <path d={`${d} L${W},${H} L0,${H} Z`} fill={color} opacity=".1" />
      <path d={d} fill="none" stroke={color} strokeWidth="1.6" vectorEffect="non-scaling-stroke" />
    </svg>
  );
}

function daysTo(iso: string | null) {
  if (!iso) return "";
  const d = Math.ceil((new Date(iso).getTime() - Date.now()) / 86400000);
  return d > 0 ? `${d} 天后交割` : "交割中";
}

export default function ExchangeHome() {
  const { me } = useAuth();
  const navigate = useNavigate();
  const [list, setList] = useState<ExContract[] | null>(null);
  const [ov, setOv] = useState<Overview | null>(null);
  const [mine, setMine] = useState<{ positions: ExPosition[]; margin: ExMargin } | null>(null);
  const [flashId, setFlashId] = useState<number | null>(null);

  const load = useCallback(() => {
    get<{ items: ExContract[] }>("/exchange/contracts").then((r) => setList(r.items));
    get<Overview>("/exchange/overview").then((o) => { setOv(o); setFlashId(o.recent_trades[0]?.ex_trade_id ?? null); });
  }, []);
  useEffect(() => { load(); }, [load]);
  useEffect(() => { if (me) get<{ positions: ExPosition[]; margin: ExMargin }>("/me/exchange/positions").then(setMine); }, [me]);

  // 实时：任何合约成交都刷新行情与全市场逐笔（节流）
  useEffect(() => {
    const es = new EventSource("/api/exchange/stream");
    let t: ReturnType<typeof setTimeout> | undefined;
    es.onmessage = (m) => {
      const e = JSON.parse(m.data);
      if (e.table === "ex_trade" || e.table === "ex_settlement") { clearTimeout(t); t = setTimeout(load, 300); }
    };
    return () => { clearTimeout(t); es.close(); };
  }, [load]);

  const spots = useMemo(() => (list ?? []).filter((c) => c.kind === "SPOT"), [list]);
  const futs = useMemo(() => (list ?? []).filter((c) => c.kind === "FUTURES"), [list]);
  const movers = useMemo(() => [...(list ?? [])].filter((c) => c.status === "TRADING").sort((a, b) => Math.abs(Number(b.change_pct)) - Math.abs(Number(a.change_pct))).slice(0, 4), [list]);
  const s = ov?.stats;

  const row = (c: ExContract) => (
    <tr key={c.symbol} onClick={() => navigate(`/exchange/${c.symbol}`)} className="cursor-pointer border-t border-slate-100 transition hover:bg-slate-50">
      <td className="py-2.5 pl-4">
        <p className="font-bold text-slate-900">{c.symbol}</p>
        <p className="text-xs text-slate-500">{c.product_name}</p>
      </td>
      <td className="text-right font-mono text-[15px] font-bold text-slate-900">{c.last_price}</td>
      <td className={`text-right font-mono text-sm font-semibold ${tone(c.change_points)}`}>{pct(c)}</td>
      <td className="text-right font-mono text-sm text-slate-600">{c.kind === "SPOT" ? c.volume_24h : c.open_interest}</td>
      <td className="text-right text-xs text-slate-500">
        {c.kind === "SPOT"
          ? <span className="font-mono"><span className="text-up">{c.best_bid ?? "—"}</span> / <span className="text-down">{c.best_ask ?? "—"}</span></span>
          : c.status === "TRADING" ? daysTo(c.delivery_at) : c.status === "DELIVERED" ? "已交割" : "已到期"}
      </td>
      <td className="py-1 pl-4 pr-4"><Spark values={c.spark} up={c.change_points >= 0} /></td>
    </tr>
  );

  const table = (title: string, sub: string, rows: ExContract[], futures: boolean) => (
    <div className="card overflow-hidden">
      <div className="flex items-center justify-between px-4 pt-4">
        <div className="flex items-center gap-2">
          <h2 className="font-semibold text-slate-900">{title}</h2>
          <ModuleTag kind="exchange">{futures ? "保证金 20%" : "成交即生成订单"}</ModuleTag>
        </div>
        <span className="text-xs text-slate-400">{sub}</span>
      </div>
      <table className="mt-2 w-full text-sm">
        <thead className="text-xs text-slate-400">
          <tr>
            <th className="py-1.5 pl-4 text-left font-medium">合约</th>
            <th className="text-right font-medium">最新价</th>
            <th className="text-right font-medium">涨跌幅</th>
            <th className="text-right font-medium">{futures ? "持仓量" : "24h 成交"}</th>
            <th className="text-right font-medium">{futures ? "交割" : "买一 / 卖一"}</th>
            <th className="pr-4 font-medium" />
          </tr>
        </thead>
        <tbody>{rows.map(row)}</tbody>
      </table>
    </div>
  );

  return (
    <div className="animate-fade-up space-y-6">
      {/* 深色行情区 */}
      <section className="relative overflow-hidden rounded-3xl bg-ink-950 p-6 text-ink-text shadow-lift sm:p-8">
        <div className="absolute -right-24 -top-24 size-80 rounded-full bg-acc-exchange/25 blur-3xl" />
        <div className="absolute -bottom-32 left-1/3 size-80 rounded-full bg-brand-500/15 blur-3xl" />
        <div className="relative flex flex-wrap items-end justify-between gap-6">
          <div>
            <p className="flex items-center gap-2 text-xs font-semibold tracking-[3px] text-acc-exchange"><CandlestickChart className="size-4" />CAMPUS EXCHANGE</p>
            <h1 className="mt-2 text-3xl font-extrabold tracking-tight text-white sm:text-4xl">航小鱼交易所</h1>
            <p className="mt-2 max-w-xl text-sm text-slate-400">把校园里的标准物品做成可以撮合交易的合约：现货成交即生成实物订单，期货以保证金交易、按结算价盯市、到期实物交割。和市场、拍卖共用同一个积分账户。</p>
          </div>
          <div className="flex gap-2">
            <Link to={`/exchange/${spots[0]?.symbol ?? ""}`} className="btn bg-white text-slate-900 hover:bg-slate-100">进入现货交易<ArrowRight className="size-4" /></Link>
            <Link to={`/exchange/${futs[0]?.symbol ?? ""}`} className="btn bg-acc-exchange text-white hover:brightness-110">期货</Link>
          </div>
        </div>
        <div className="relative mt-7 grid grid-cols-2 gap-3 md:grid-cols-4">
          {[
            ["24h 成交额", s ? Number(s.turnover_24h).toLocaleString() : "—", `${s?.trades_24h ?? 0} 笔 · ${s?.active_traders_24h ?? 0} 人参与`],
            ["上市合约", s ? `${s.spot_count} + ${s.futures_count}` : "—", "现货 + 期货"],
            ["期货持仓量", s ? `${s.open_interest} 手` : "—", "多头持仓合计（= 空头）"],
            ["风险准备金", s ? Number(s.insurance_points).toLocaleString() : "—", "穿仓时兜底"],
          ].map(([k, v, sub]) => (
            <div key={k} className="rounded-2xl border border-ink-line bg-ink-900/80 p-4 backdrop-blur">
              <p className="text-xs text-slate-500">{k}</p>
              <p className="mt-1 font-mono text-2xl font-bold text-white">{v}</p>
              <p className="mt-0.5 text-[11px] text-slate-500">{sub}</p>
            </div>
          ))}
        </div>
        {/* 涨跌榜 */}
        <div className="relative mt-3 grid grid-cols-2 gap-3 lg:grid-cols-4">
          {movers.map((c) => (
            <Link key={c.symbol} to={`/exchange/${c.symbol}`} className="group rounded-2xl border border-ink-line bg-ink-900/80 p-4 transition hover:border-ink-edge hover:bg-ink-850">
              <div className="flex items-center justify-between">
                <span className="font-bold text-white">{c.symbol}</span>
                <span className={`rounded-md px-1.5 py-0.5 font-mono text-xs font-bold ${c.change_points >= 0 ? "bg-up/15 text-up" : "bg-down/15 text-down"}`}>{pct(c)}</span>
              </div>
              <p className="mt-0.5 truncate text-[11px] text-slate-500">{c.product_name}</p>
              <div className="mt-2 flex items-end justify-between">
                <span className={`font-mono text-2xl font-bold ${tone(c.change_points)}`}>{c.last_price}</span>
                <Spark values={c.spark} up={c.change_points >= 0} className="h-9 w-28" />
              </div>
            </Link>
          ))}
        </div>
      </section>

      <div className="grid gap-6 xl:grid-cols-[minmax(0,1fr)_340px]">
        <div className="min-w-0 space-y-6">
          {table("现货 · 立即交割", "点击进入交易终端", spots, false)}
          {table("期货 · 到期交割", "每个结算周期按结算价盯市划转", futs, true)}
        </div>

        <aside className="space-y-6">
          {/* 我的持仓 */}
          <div className="card p-5">
            <div className="flex items-center justify-between">
              <h2 className="flex items-center gap-1.5 font-semibold text-slate-900"><Layers className="size-4 text-acc-exchange" />我的期货</h2>
              {mine && <span className="text-xs text-slate-500">保证金 <b className="font-mono text-slate-800">{mine.margin.margin_points}</b></span>}
            </div>
            {!me ? <p className="mt-3 text-sm text-slate-500"><Link to="/login?next=/exchange" className="text-brand-600">登录</Link>后查看持仓与保证金</p>
              : !mine || mine.positions.filter((p) => p.net_qty !== 0).length === 0 ? <p className="mt-3 text-sm text-slate-500">暂无持仓</p> : (
                <ul className="mt-3 divide-y divide-slate-100">
                  {mine.positions.filter((p) => p.net_qty !== 0).map((p) => (
                    <li key={p.symbol}>
                      <Link to={`/exchange/${p.symbol}`} className="flex items-center gap-3 py-2 text-sm hover:text-brand-600">
                        <span className={`rounded px-1.5 py-0.5 text-[11px] font-bold ${p.net_qty > 0 ? "bg-up/12 text-up" : "bg-down/12 text-down"}`}>{p.net_qty > 0 ? "多" : "空"} {Math.abs(p.net_qty)}</span>
                        <span className="font-semibold text-slate-800">{p.symbol}</span>
                        <span className={`ml-auto font-mono text-xs ${tone(p.unsettled_pnl)}`}>{p.unsettled_pnl > 0 ? "+" : ""}{p.unsettled_pnl}</span>
                      </Link>
                    </li>
                  ))}
                </ul>
              )}
            {mine?.margin.risk_pct != null && <p className="mt-2 text-xs text-slate-500">风险度（权益 / 维持保证金）<b className={`font-mono ${Number(mine.margin.risk_pct) < 100 ? "text-risk" : "text-done"}`}>{mine.margin.risk_pct}%</b></p>}
          </div>

          {/* 最近一次盯市结算 */}
          {ov?.last_flow && (
            <div className="card p-5">
              <h2 className="flex items-center gap-1.5 font-semibold text-slate-900"><Sigma className="size-4 text-acc-exchange" />最近一次盯市结算</h2>
              <p className="mt-1 text-xs text-slate-500">{ov.last_flow.symbol} @ <b className="font-mono text-settle">{ov.last_flow.price}</b> · {new Date(ov.last_flow.settled_at).toLocaleString()}</p>
              <div className="mt-3 flex items-center gap-2">
                <div className="flex flex-1 justify-end"><div className="h-3 w-full rounded-l bg-down/70" /></div>
                <span className="rounded-md bg-acc-exchange/12 px-2 py-0.5 font-mono text-sm font-bold text-acc-exchange">Σ = {ov.last_flow.net_points}</span>
                <div className="flex-1"><div className="h-3 w-full rounded-r bg-up/70" /></div>
              </div>
              <div className="mt-1 flex justify-between font-mono text-[11px] text-slate-500"><span>亏损方 −{ov.last_flow.loss_points}</span><span>{ov.last_flow.legs} 条流水</span><span>盈利方 +{ov.last_flow.gain_points}</span></div>
              <p className="mt-2 text-[11px] leading-relaxed text-slate-500">多空守恒（Σ 净持仓 = 0）⇒ 每次结算的盈亏之和恒为 0，一次 VARIATION 转移就能结清全部持仓。</p>
            </div>
          )}

          {/* 全市场逐笔 */}
          <div className="card p-5">
            <h2 className="flex items-center gap-1.5 font-semibold text-slate-900"><Timer className="size-4 text-acc-exchange" />全市场逐笔<span className="ml-auto flex items-center gap-1 text-xs font-normal text-slate-400"><span className="size-1.5 animate-pulse rounded-full bg-done" />实时</span></h2>
            <ul className="mt-2 space-y-0.5 font-mono text-xs">
              {ov?.recent_trades.slice(0, 12).map((t) => (
                <li key={t.ex_trade_id} className={`grid grid-cols-[1fr_auto_auto_auto] gap-3 rounded px-1 py-0.5 ${t.ex_trade_id === flashId ? "animate-slide-in" : ""}`}>
                  <Link to={`/exchange/${t.symbol}`} className="font-sans font-semibold text-slate-700 hover:text-brand-600">{t.symbol}</Link>
                  <span className={t.taker_side === "BUY" ? "text-up" : "text-down"}>{t.price}</span>
                  <span className="text-slate-500">×{t.qty}</span>
                  <span className="text-slate-400">{new Date(t.executed_at).toLocaleTimeString()}</span>
                </li>
              ))}
            </ul>
          </div>

          {/* 规则说明 */}
          <div className="card space-y-3 p-5 text-xs leading-relaxed text-slate-600">
            <p className="flex gap-2"><ShieldCheck className="mt-0.5 size-4 shrink-0 text-done" /><span><b className="text-slate-800">现货</b>：买单按 数量 × 限价 冻结，成交后转入订单托管，走与二手市场相同的交付、确认收货流程。</span></p>
            <p className="flex gap-2"><Layers className="mt-0.5 size-4 shrink-0 text-acc-exchange" /><span><b className="text-slate-800">期货</b>：只占用保证金；跌破维持线强制平仓，穿仓由风险准备金兜底；到期多空配对实物交割。</span></p>
            <p className="flex gap-2"><Database className="mt-0.5 size-4 shrink-0 text-acc-exchange" /><span><b className="text-slate-800">撮合</b>：每个合约一把 <code className="font-mono">pg_advisory_xact_lock</code>，价格优先、时间优先由部分索引的顺序保证。</span></p>
          </div>
        </aside>
      </div>
    </div>
  );
}
