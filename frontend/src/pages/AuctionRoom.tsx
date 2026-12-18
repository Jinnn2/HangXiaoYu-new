import { useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Link, useNavigate, useParams } from "react-router";
import {
  ChevronLeft, Crown, Database, Flame, Gavel, Lock, Receipt, ShieldCheck, Timer, TrendingUp, Users, X,
} from "lucide-react";
import { get, post, type AuctionBid, type AuctionDetail } from "../api";
import { ExchangeBridge } from "../bridge";
import { useAuth } from "../auth";
import { PhaseChip, RollingNumber, fmtRemain, splitDuration, useServerNow } from "../auction";
import { CONDITION_LABEL, Cover, PageLoading, fmtTime, useAction } from "../ui";

const SNIPE_MS = 60_000;

// ------------------------------------------------------------------ 倒计时环：平时按总时长，最后 60 秒切换为 60 秒刻度并变红
function CountdownRing({ remain, total }: { remain: number; total: number }) {
  const lastMinute = remain <= SNIPE_MS;
  const frac = Math.max(0, Math.min(1, lastMinute ? remain / SNIPE_MS : remain / total));
  const R = 70, C = 2 * Math.PI * R;
  const { d, h, m, s } = splitDuration(remain);
  const p = (n: number) => String(n).padStart(2, "0");
  const big = d > 0 ? `${d}天${h}时` : h > 0 ? `${h}:${p(m)}:${p(s)}` : `${p(m)}:${p(s)}`;
  return (
    <div className="relative size-44 shrink-0">
      <svg viewBox="0 0 160 160" className="size-full -rotate-90">
        <circle cx="80" cy="80" r={R} fill="none" stroke="rgb(255 255 255 / 0.08)" strokeWidth="10" />
        <circle cx="80" cy="80" r={R} fill="none" strokeWidth="10" strokeLinecap="round"
          stroke={lastMinute ? "url(#ring-red)" : "url(#ring-warm)"} strokeDasharray={C} strokeDashoffset={C * (1 - frac)}
          style={{ transition: "stroke-dashoffset 0.25s linear", filter: lastMinute ? "drop-shadow(0 0 8px rgb(244 63 94 / 0.8))" : "drop-shadow(0 0 6px rgb(251 146 60 / 0.5))" }} />
        <defs>
          <linearGradient id="ring-warm" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stopColor="#fdba74" /><stop offset="1" stopColor="#f43f5e" /></linearGradient>
          <linearGradient id="ring-red" x1="0" y1="0" x2="1" y2="1"><stop offset="0" stopColor="#fb7185" /><stop offset="1" stopColor="#e11d48" /></linearGradient>
        </defs>
      </svg>
      <div className="absolute inset-0 flex flex-col items-center justify-center">
        <span className={`font-mono text-3xl font-bold tabular-nums ${lastMinute ? "text-rose-300 animate-urgent" : "text-white"}`}>{big}</span>
        <span className="mt-1 text-[11px] text-slate-400">{lastMinute ? "最后一分钟 · 出价即顺延" : "距离落槌"}</span>
      </div>
    </div>
  );
}

// ------------------------------------------------------------------ 出价阶梯图
function BidLadder({ bids, start, reserve }: { bids: AuctionBid[]; start: number; reserve?: number | null }) {
  const pts = [...bids].sort((a, b) => a.bid_id - b.bid_id);
  const W = 640, H = 220, PL = 44, PR = 16, PT = 18, PB = 26;
  if (pts.length === 0) {
    return <div className="flex h-[220px] items-center justify-center text-sm text-slate-500">还没有人出价 · 起拍价 {start}</div>;
  }
  const t0 = new Date(pts[0].placed_at).getTime(), t1 = Math.max(t0 + 1000, new Date(pts[pts.length - 1].placed_at).getTime());
  const vals = pts.map((b) => b.amount_points).concat(start, reserve ?? start);
  const lo = Math.min(...vals) * 0.92, hi = Math.max(...vals) * 1.06;
  const x = (t: number) => PL + ((t - t0) / (t1 - t0)) * (W - PL - PR);
  const y = (v: number) => PT + ((hi - v) / (hi - lo)) * (H - PT - PB);
  // 阶梯线：每次出价先水平走到出价时刻，再竖直跳到新价格
  let d = `M${PL},${y(start)}`;
  let prevY = y(start);
  pts.forEach((b) => {
    const xx = x(new Date(b.placed_at).getTime());
    d += ` L${xx},${prevY} L${xx},${y(b.amount_points)}`;
    prevY = y(b.amount_points);
  });
  const last = pts[pts.length - 1];
  const lx = x(new Date(last.placed_at).getTime()), ly = y(last.amount_points);
  d += ` L${W - PR},${ly}`;
  const ticks = [lo, (lo + hi) / 2, hi].map((v) => Math.round(v));
  return (
    <svg viewBox={`0 0 ${W} ${H}`} className="w-full">
      <defs>
        <linearGradient id="ladder-fill" x1="0" y1="0" x2="0" y2="1">
          <stop offset="0" stopColor="#f97316" stopOpacity="0.35" />
          <stop offset="1" stopColor="#f97316" stopOpacity="0" />
        </linearGradient>
      </defs>
      {ticks.map((v) => (
        <g key={v}>
          <line x1={PL} x2={W - PR} y1={y(v)} y2={y(v)} stroke="rgb(148 163 184 / 0.15)" />
          <text x={PL - 8} y={y(v) + 4} textAnchor="end" className="fill-slate-500 text-[10px]">{v}</text>
        </g>
      ))}
      <line x1={PL} x2={W - PR} y1={y(start)} y2={y(start)} stroke="#64748b" strokeDasharray="4 4" />
      <text x={W - PR} y={y(start) - 5} textAnchor="end" className="fill-slate-400 text-[10px]">起拍 {start}</text>
      {reserve ? (
        <>
          <line x1={PL} x2={W - PR} y1={y(reserve)} y2={y(reserve)} stroke="#a78bfa" strokeDasharray="2 4" />
          <text x={PL + 4} y={y(reserve) - 5} className="fill-violet-300 text-[10px]">保留价 {reserve}（仅你可见）</text>
        </>
      ) : null}
      <path d={`${d} L${W - PR},${H - PB} L${PL},${H - PB} Z`} fill="url(#ladder-fill)" />
      <path d={d} fill="none" stroke="#fb923c" strokeWidth="2.5" strokeLinejoin="round" />
      {pts.map((b) => (
        <circle key={b.bid_id} cx={x(new Date(b.placed_at).getTime())} cy={y(b.amount_points)} r="3.5" fill="#0f172a" stroke="#fdba74" strokeWidth="2" />
      ))}
      <circle cx={lx} cy={ly} r="10" fill="#f43f5e" opacity="0.35"><animate attributeName="r" values="6;14;6" dur="1.6s" repeatCount="indefinite" /></circle>
      <circle cx={lx} cy={ly} r="5" fill="#f43f5e" />
    </svg>
  );
}

// ------------------------------------------------------------------ "数据库里发生了什么"：一次出价事务的步骤
const TX_STEPS = [
  { sql: "SELECT … FROM auction WHERE auction_id = $1 FOR UPDATE", text: "锁住拍卖行：同时出价的人在这里排队，逐个处理" },
  { sql: "CHECK 时段 · 最低可出价 · 可用积分", text: "最低可出价 = 领先价 + 加价幅度；积分不足直接拒绝" },
  { sql: "UPDATE auction_bid SET status = 'OUTBID' …", text: "上一位领先者被超越，BID_RELEASE 原额退回其积分" },
  { sql: "INSERT INTO auction_bid … ; BID_HOLD", text: "写入新出价，积分冻结到平台「拍卖冻结」账户（复式记账）" },
  { sql: "UPDATE auction SET ends_at = now() + 60s", text: "最后 60 秒内出价：结束时间顺延（防狙击）" },
  { sql: "COMMIT → NOTIFY hxy_live", text: "提交时校验账目平衡，并把变化实时推送给所有观众" },
];

interface FeedEvent { key: string; txid: number; table: string; op: string; text: string; at: number }

function TxAnatomy({ pulse, feed }: { pulse: number; feed: FeedEvent[] }) {
  const [active, setActive] = useState(-1);
  useEffect(() => {
    if (!pulse) return;
    let i = 0;
    setActive(0);
    const t = setInterval(() => { i += 1; if (i >= TX_STEPS.length) { clearInterval(t); setTimeout(() => setActive(-1), 900); } else setActive(i); }, 260);
    return () => clearInterval(t);
  }, [pulse]);
  return (
    <div className="rounded-2xl border border-white/10 bg-slate-900/60 p-5">
      <div className="mb-3 flex items-center gap-2 text-sm font-semibold text-white"><Database className="size-4 text-sky-300" />每次出价，数据库里发生了什么</div>
      <ol className="space-y-1.5">
        {TX_STEPS.map((s, i) => (
          <li key={i} className={`rounded-lg px-3 py-2 transition ${active === i ? "bg-amber-400/15 ring-1 ring-amber-300/40" : active > i ? "bg-white/[0.03]" : ""}`}>
            <p className={`font-mono text-[11px] ${active >= i && active !== -1 ? "text-amber-200" : "text-sky-300/80"}`}>{i + 1}. {s.sql}</p>
            <p className="text-xs text-slate-400">{s.text}</p>
          </li>
        ))}
      </ol>
      <div className="mt-4 border-t border-white/10 pt-3">
        <p className="mb-2 text-[11px] font-medium uppercase tracking-wider text-slate-500">实时事件（LISTEN hxy_live）</p>
        {feed.length === 0 ? <p className="text-xs text-slate-500">等待新的出价…</p> : (
          <ul className="space-y-1 font-mono text-[11px]">
            {feed.slice(0, 8).map((e) => (
              <li key={e.key} className="animate-slide-in flex gap-2 text-slate-300">
                <span className="text-slate-500">tx {e.txid}</span>
                <span className={e.table === "auction_bid" ? "text-orange-300" : "text-sky-300"}>{e.table}</span>
                <span className="text-slate-500">{e.op}</span>
                <span className="truncate">{e.text}</span>
              </li>
            ))}
          </ul>
        )}
      </div>
    </div>
  );
}

// ------------------------------------------------------------------ 落槌 / 流拍 动画
function Confetti() {
  const pieces = useMemo(() => Array.from({ length: 70 }, (_, i) => ({
    left: Math.random() * 100, dx: (Math.random() - 0.5) * 200, rot: Math.random() * 720 - 360,
    dur: 2.2 + Math.random() * 1.8, delay: Math.random() * 0.6,
    color: ["#f97316", "#f43f5e", "#facc15", "#22c55e", "#38bdf8", "#a78bfa"][i % 6],
  })), []);
  return (
    <div className="pointer-events-none absolute inset-0 overflow-hidden">
      {pieces.map((p, i) => (
        <span key={i} className="confetti" style={{ left: `${p.left}%`, background: p.color, ["--dx" as string]: `${p.dx}px`, ["--rot" as string]: `${p.rot}deg`, ["--dur" as string]: `${p.dur}s`, ["--delay" as string]: `${p.delay}s` }} />
      ))}
    </div>
  );
}

function FinaleOverlay({ a, meId, onClose }: { a: AuctionDetail; meId?: number; onClose: () => void }) {
  const sold = a.status === "SOLD";
  const iWon = sold && a.leading_bidder_id === meId;
  return (
    <div className="fixed inset-0 z-50 flex items-center justify-center bg-slate-950/75 p-4 backdrop-blur-sm" onClick={onClose}>
      {sold && <Confetti />}
      <div className="animate-fade-up relative w-full max-w-md rounded-3xl border border-white/10 bg-slate-900 p-8 text-center text-white shadow-2xl" onClick={(e) => e.stopPropagation()}>
        <button className="absolute right-4 top-4 rounded-lg p-1 text-slate-400 hover:bg-white/10" onClick={onClose}><X className="size-4" /></button>
        <div className="mx-auto mb-4 grid size-24 place-items-center">
          <Gavel className={`size-20 ${sold ? "text-amber-300" : "text-slate-400"} animate-hammer`} strokeWidth={1.5} />
        </div>
        <p className={`animate-stamp text-4xl font-black tracking-widest ${sold ? "bg-gradient-to-r from-amber-200 via-orange-300 to-rose-400 bg-clip-text text-transparent" : "text-slate-300"}`}>
          {sold ? "成交！" : "流拍"}
        </p>
        {sold ? (
          <p className="mt-4 text-slate-300">
            <span className="font-semibold text-white">{a.leading_bidder_name}</span> 以
            <span className="mx-1 text-2xl font-extrabold tabular-nums text-amber-300">{a.current_price_points}</span>积分拍得
          </p>
        ) : (
          <p className="mt-4 text-sm text-slate-400">{a.bid_count === 0 ? "无人出价" : "最高出价未达到保留价，冻结积分已原额退回"}，商品回到卖家的下架列表。</p>
        )}
        <p className="mt-2 text-xs text-slate-500">共 {a.bid_count} 次出价 · {a.bidder_count} 人参与{a.extension_count > 0 ? ` · 顺延 ${a.extension_count} 次` : ""}</p>
        {sold && (iWon || a.is_seller) && a.order_id && (
          <Link to={`/orders/${a.order_id}`} className="btn mt-6 w-full bg-gradient-to-r from-orange-500 to-rose-500 py-3 text-white"><Receipt className="size-4" />{iWon ? "查看我的订单" : "去交付"}</Link>
        )}
      </div>
    </div>
  );
}

// ------------------------------------------------------------------ 页面
export default function AuctionRoom() {
  const { id } = useParams();
  const { me, refresh } = useAuth();
  const navigate = useNavigate();
  const [a, setA] = useState<AuctionDetail | null>(null);
  const [error, setError] = useState("");
  const [amount, setAmount] = useState<number>(0);
  const [finale, setFinale] = useState(false);
  const [extendPop, setExtendPop] = useState(0);
  const [pulse, setPulse] = useState(0);
  const [feed, setFeed] = useState<FeedEvent[]>([]);
  const [freshBid, setFreshBid] = useState<number | null>(null);
  const { busy, run } = useAction();
  const prev = useRef<AuctionDetail | null>(null);
  const now = useServerNow(a?.server_time, 200);

  const apply = useCallback((next: AuctionDetail) => {
    const p = prev.current;
    if (p) {
      if (next.extension_count > p.extension_count) setExtendPop((k) => k + 1);
      if (p.status === "OPEN" && next.status !== "OPEN" && next.status !== "CANCELED") setFinale(true);
      if (next.leading_bid_id && next.leading_bid_id !== p.leading_bid_id) { setFreshBid(next.leading_bid_id); setPulse((k) => k + 1); }
    }
    prev.current = next;
    setA(next);
    setAmount((cur) => (cur < next.next_min_bid_points ? next.next_min_bid_points : cur));
  }, []);

  const load = useCallback(() => get<AuctionDetail>(`/auctions/${id}`).then(apply).catch((e) => setError(e.message)), [id, apply]);
  useEffect(() => { prev.current = null; load(); }, [load]);

  // 实时推送：收到本场拍卖的变化就刷新（合并 150ms 内的多条）
  useEffect(() => {
    const es = new EventSource(`/api/auctions/${id}/stream`);
    let timer: ReturnType<typeof setTimeout> | undefined;
    es.onmessage = (m) => {
      const e = JSON.parse(m.data);
      const r = e.row ?? {};
      const text = e.table === "auction_bid"
        ? (e.op === "INSERT" ? `新出价 #${r.bid_id} · ${r.amount_points}` : `出价 #${r.bid_id} → ${r.status}`)
        : `拍卖 ${r.status}${r.extension_count ? ` · 顺延 ${r.extension_count}` : ""}`;
      setFeed((f) => [{ key: `${e.txid}-${e.table}-${r.bid_id ?? r.auction_id}-${e.op}-${f.length}`, txid: e.txid, table: e.table, op: e.op, text, at: Date.now() }, ...f].slice(0, 30));
      clearTimeout(timer);
      timer = setTimeout(load, 150);
    };
    return () => { clearTimeout(timer); es.close(); };
  }, [id, load]);

  // 到点后等待结拍任务落槌；平时低频兜底刷新
  const remain = a ? new Date(a.ends_at).getTime() - now : 0;
  const waitingHammer = !!a && a.status === "OPEN" && a.phase !== "UPCOMING" && remain <= 0;
  useEffect(() => {
    const t = setInterval(load, waitingHammer ? 1000 : 15000);
    return () => clearInterval(t);
  }, [load, waitingHammer]);
  const upcomingStarted = !!a && a.phase === "UPCOMING" && new Date(a.starts_at).getTime() <= now;
  useEffect(() => { if (upcomingStarted) load(); }, [upcomingStarted, load]);

  if (error) return <div className="py-24 text-center text-slate-500">{error}</div>;
  if (!a) return <PageLoading />;

  const live = a.status === "OPEN" && a.phase !== "UPCOMING" && remain > 0;
  const total = new Date(a.ends_at).getTime() - new Date(a.starts_at).getTime();
  const price = a.current_price_points ?? a.start_price_points;
  const canBid = live && me && !a.is_seller;
  const spendable = (a.my_spendable_points ?? 0) + (a.my_leading ? (a.current_price_points ?? 0) : 0);

  const bid = (value: number) => run("bid", async () => {
    const next = await post<AuctionDetail>(`/auctions/${a.auction_id}/bids`, { amount: value });
    apply(next);
    refresh();
  }, `出价 ${value} 成功，积分已冻结`);

  const cancel = () => run("cancel", async () => { apply(await post<AuctionDetail>(`/auctions/${a.auction_id}/cancel`)); }, "拍卖已撤销");

  return (
    <div className="animate-fade-up space-y-6">
      <button onClick={() => navigate(-1)} className="btn-ghost -ml-3 px-3 py-1.5"><ChevronLeft className="size-4" />返回</button>

      {/* ---------------- 舞台 ---------------- */}
      <section className="stage-bg relative overflow-hidden rounded-3xl p-5 text-white sm:p-8">
        <div className="grid gap-8 lg:grid-cols-[minmax(0,1fr)_minmax(0,1.15fr)]">
          <div className="flex gap-5">
            <Cover title={a.title} category={a.category_name} imageUrl={a.image_url} className="aspect-square w-32 shrink-0 rounded-2xl ring-1 ring-white/10 sm:w-44" />
            <div className="min-w-0">
              <div className="flex flex-wrap gap-1.5">
                <PhaseChip a={a} now={now} dark />
                <span className="chip bg-white/10 text-slate-200">{a.category_name}</span>
                <span className="chip bg-white/10 text-slate-200">{CONDITION_LABEL[a.condition_level]}</span>
              </div>
              <h1 className="mt-3 text-2xl font-bold leading-snug">{a.title}</h1>
              <Link to={`/users/${a.seller_id}`} className="mt-2 inline-flex items-center gap-1.5 text-sm text-slate-300 hover:text-white">
                卖家 {a.seller_name}<span className="flex items-center gap-0.5 text-emerald-300"><ShieldCheck className="size-3.5" />{a.seller_reputation}</span>
              </Link>
              <div className="mt-4 grid grid-cols-3 gap-3 text-center text-xs">
                <div className="rounded-xl bg-white/5 px-2 py-2"><p className="text-lg font-bold tabular-nums">{a.start_price_points}</p><p className="text-slate-400">起拍价</p></div>
                <div className="rounded-xl bg-white/5 px-2 py-2"><p className="text-lg font-bold tabular-nums">+{a.min_increment_points}</p><p className="text-slate-400">加价幅度</p></div>
                <div className="rounded-xl bg-white/5 px-2 py-2">
                  <p className={`text-lg font-bold ${!a.has_reserve ? "" : a.reserve_met ? "text-emerald-300" : "text-amber-300"}`}>{!a.has_reserve ? "无" : a.reserve_met ? "已达到" : "未达到"}</p>
                  <p className="text-slate-400">保留价</p>
                </div>
              </div>
            </div>
          </div>

          <div className="flex flex-col items-center gap-6 sm:flex-row sm:items-center">
            <div className="relative">
              {a.phase === "UPCOMING" ? (
                <div className="grid size-44 place-items-center rounded-full border-[10px] border-sky-400/20 text-center">
                  <div><p className="font-mono text-2xl font-bold tabular-nums">{fmtRemain(new Date(a.starts_at).getTime() - now)}</p><p className="text-[11px] text-slate-400">后开拍 · {fmtTime(a.starts_at)}</p></div>
                </div>
              ) : live ? (
                <CountdownRing remain={remain} total={total} />
              ) : (
                <div className="grid size-44 place-items-center rounded-full border-[10px] border-white/10 text-center">
                  {waitingHammer
                    ? <div><Gavel className="mx-auto size-8 animate-hammer text-amber-300" /><p className="mt-2 text-sm text-amber-200">落槌中…</p></div>
                    : <div><p className="text-xl font-bold">{a.status === "SOLD" ? "已成交" : a.status === "UNSOLD" ? "流拍" : "已撤销"}</p><p className="text-[11px] text-slate-400">{fmtTime(a.closed_at)}</p></div>}
                </div>
              )}
              {extendPop > 0 && <span key={extendPop} className="animate-extend-pop absolute -top-3 left-1/2 -translate-x-1/2 whitespace-nowrap rounded-full bg-orange-500 px-3 py-1 text-xs font-bold shadow-lg shadow-orange-500/40"><Flame className="mr-1 inline size-3" />顺延 60 秒</span>}
            </div>
            <div className="text-center sm:text-left">
              <p className="text-xs font-medium uppercase tracking-wider text-slate-400">{a.bid_count > 0 ? (a.status === "SOLD" ? "成交价" : "当前最高价") : "起拍价"}</p>
              <p className="text-6xl font-black leading-none text-white"><RollingNumber value={price} /><span className="ml-2 text-base font-medium text-slate-400">积分</span></p>
              {a.leading_bidder_name ? (
                <p className={`mt-3 inline-flex items-center gap-1.5 rounded-full px-3 py-1 text-sm ${a.my_leading ? "bg-emerald-500/20 text-emerald-200" : "bg-white/10 text-slate-200"}`}>
                  <Crown className="size-4 text-amber-300" />{a.my_leading ? "你目前领先" : `${a.leading_bidder_name} 领先`}
                </p>
              ) : <p className="mt-3 text-sm text-slate-400">还没有人出价，来做第一个</p>}
              <div className="mt-3 flex gap-4 text-xs text-slate-400">
                <span className="flex items-center gap-1"><Gavel className="size-3.5" />{a.bid_count} 次出价</span>
                <span className="flex items-center gap-1"><Users className="size-3.5" />{a.bidder_count} 人</span>
                {a.extension_count > 0 && <span className="flex items-center gap-1 text-orange-300"><Flame className="size-3.5" />顺延 {a.extension_count} 次</span>}
              </div>
            </div>
          </div>
        </div>

        {/* 出价区 */}
        <div className="mt-8 rounded-2xl border border-white/10 bg-white/[0.04] p-4 sm:p-5">
          {a.is_seller ? (
            <div className="flex flex-wrap items-center justify-between gap-3 text-sm text-slate-300">
              <span>这是你发起的拍卖{a.reserve_price_points ? `，保留价 ${a.reserve_price_points}（只有你能看到）` : ""}。</span>
              {a.status === "OPEN" && a.bid_count === 0 && <button className="btn border border-white/15 bg-white/5 text-white hover:bg-white/10" disabled={busy === "cancel"} onClick={cancel}>撤销拍卖</button>}
              {a.status === "SOLD" && a.order_id && <Link to={`/orders/${a.order_id}`} className="btn bg-white text-slate-900"><Receipt className="size-4" />去交付</Link>}
            </div>
          ) : a.status === "SOLD" && a.my_leading && a.order_id ? (
            <div className="flex items-center justify-between gap-3 text-sm"><span className="text-emerald-200">恭喜，你拍得了这件商品！积分已转入订单托管。</span><Link to={`/orders/${a.order_id}`} className="btn bg-white text-slate-900"><Receipt className="size-4" />查看订单</Link></div>
          ) : !live ? (
            <p className="text-center text-sm text-slate-400">{a.phase === "UPCOMING" ? "拍卖开始后即可出价" : "拍卖已结束"}</p>
          ) : !me ? (
            <div className="flex items-center justify-between gap-3 text-sm text-slate-300"><span>登录后参与竞拍</span><Link to={`/login?next=/auctions/${a.auction_id}`} className="btn bg-white text-slate-900">登录出价</Link></div>
          ) : (
            <div className="flex flex-col gap-4 lg:flex-row lg:items-center">
              <div className="flex flex-wrap gap-2">
                {[1, 2, 5].map((k) => {
                  const v = a.next_min_bid_points + (k - 1) * a.min_increment_points;
                  return (
                    <button key={k} onClick={() => setAmount(v)} className={`rounded-xl border px-3.5 py-2 text-sm font-semibold tabular-nums transition ${amount === v ? "border-orange-400 bg-orange-500/20 text-orange-100" : "border-white/15 text-slate-200 hover:bg-white/10"}`}>
                      {k === 1 ? "最低 " : `+${k} 档 `}{v}
                    </button>
                  );
                })}
              </div>
              <div className="flex flex-1 items-center gap-3">
                <div className="relative flex-1">
                  <input type="number" value={amount || ""} min={a.next_min_bid_points} step={a.min_increment_points}
                    onChange={(e) => setAmount(Number(e.target.value))}
                    className="w-full rounded-xl border border-white/15 bg-slate-950/50 px-4 py-3 text-lg font-bold tabular-nums text-white outline-none focus:border-orange-400 focus:ring-4 focus:ring-orange-500/20" />
                  <span className="pointer-events-none absolute right-4 top-1/2 -translate-y-1/2 text-xs text-slate-400">积分</span>
                </div>
                <button disabled={!canBid || busy === "bid" || amount < a.next_min_bid_points || amount > spendable} onClick={() => bid(amount)}
                  className="btn shrink-0 bg-gradient-to-r from-orange-500 to-rose-500 px-6 py-3 text-base text-white shadow-lg shadow-rose-500/30 hover:brightness-110">
                  <Gavel className="size-5" />出价
                </button>
              </div>
              <p className="text-xs leading-relaxed text-slate-400 lg:w-56">
                可用 <span className="font-semibold tabular-nums text-slate-200">{spendable}</span> 积分{a.my_leading ? "（含你当前的冻结）" : ""}。出价即冻结，被超越立即原额退回。
                {amount > spendable && <span className="block text-rose-300"><Lock className="mr-1 inline size-3" />积分不足</span>}
              </p>
            </div>
          )}
        </div>
      </section>

      {/* ---------------- 下方：走势 / 出价记录 / 数据库透视 ---------------- */}
      <div className="grid gap-6 lg:grid-cols-[minmax(0,1.4fr)_minmax(0,1fr)]">
        <div className="space-y-6">
          <div className="card bg-slate-950 p-5 text-white">
            <div className="mb-2 flex items-center justify-between">
              <h2 className="flex items-center gap-2 font-semibold"><TrendingUp className="size-4 text-orange-300" />出价阶梯</h2>
              <span className="text-xs text-slate-500">数据来自 auction_bid 表（只追加，不可修改）</span>
            </div>
            <BidLadder bids={a.bids} start={a.start_price_points} reserve={a.reserve_price_points} />
          </div>
          <div className="card p-5">
            <h2 className="mb-3 flex items-center gap-2 font-semibold text-slate-900"><Timer className="size-4 text-slate-400" />出价记录</h2>
            {a.bids.length === 0 ? <p className="text-sm text-slate-500">还没有人出价。</p> : (
              <ul className="divide-y divide-slate-100">
                {a.bids.map((b, i) => (
                  <li key={b.bid_id} className={`flex items-center gap-3 rounded-lg px-2 py-2.5 ${b.bid_id === freshBid ? "animate-slide-in animate-step-glow" : ""}`}>
                    <span className={`grid size-8 place-items-center rounded-full text-xs font-bold ${i === 0 && (b.status === "LEADING" || b.status === "WON") ? "bg-gradient-to-br from-amber-300 to-orange-500 text-white" : "bg-slate-100 text-slate-500"}`}>
                      {i === 0 && (b.status === "LEADING" || b.status === "WON") ? <Crown className="size-4" /> : b.bidder_name.slice(0, 1)}
                    </span>
                    <div className="min-w-0 flex-1">
                      <p className="text-sm font-medium text-slate-800">{b.bidder_name}{me?.user_id === b.bidder_id && <span className="ml-1.5 text-xs text-brand-600">（我）</span>}</p>
                      <p className="text-xs text-slate-400">{fmtTime(b.placed_at)} · {{ LEADING: "领先 · 冻结中", OUTBID: "被超越 · 已退回", WON: "中标", RELEASED: "已退回" }[b.status]}</p>
                    </div>
                    <span className={`text-lg font-bold tabular-nums ${b.status === "OUTBID" || b.status === "RELEASED" ? "text-slate-400 line-through decoration-1" : "text-rose-500"}`}>{b.amount_points}</span>
                  </li>
                ))}
              </ul>
            )}
          </div>
        </div>
        <div className="space-y-6">
          <div className="stage-bg rounded-2xl"><TxAnatomy pulse={pulse} feed={feed} /></div>
          <div className="card p-5">
            <h2 className="mb-2 font-semibold text-slate-900">商品描述</h2>
            <p className="whitespace-pre-wrap text-sm leading-relaxed text-slate-600">{a.description || "卖家没有填写描述。"}</p>
            <Link to={`/listings/${a.listing_id}`} className="mt-3 inline-block text-sm text-brand-600 hover:underline">查看商品页 →</Link>
            {a.exchange_ref && <div className="mt-4"><ExchangeBridge r={a.exchange_ref} compare={a.current_price_points ?? undefined} /></div>}
          </div>
        </div>
      </div>

      {finale && <FinaleOverlay a={a} meId={me?.user_id} onClose={() => setFinale(false)} />}
    </div>
  );
}
