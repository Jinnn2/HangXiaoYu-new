// 拍卖模块共用组件：服务器时钟、倒计时、滚动数字、拍卖卡片、发起拍卖弹窗。
import { useEffect, useMemo, useRef, useState } from "react";
import { Link } from "react-router";
import { Clock, Flame, Gavel, Timer, Users } from "lucide-react";
import { post, type Auction, type AuctionDetail } from "./api";
import { Cover, Modal, useAction } from "./ui";

// ------------------------------------------------------------------ 时钟
// 以服务器时间为准：用 server_time 与本地时间的差值校正；tick 毫秒刷新一次。
export function useServerNow(serverTime: string | undefined, tick = 250) {
  const offset = useMemo(() => (serverTime ? new Date(serverTime).getTime() - Date.now() : 0), [serverTime]);
  const [now, setNow] = useState(() => Date.now() + offset);
  useEffect(() => {
    setNow(Date.now() + offset);
    const t = setInterval(() => setNow(Date.now() + offset), tick);
    return () => clearInterval(t);
  }, [offset, tick]);
  return now;
}

export function splitDuration(ms: number) {
  const s = Math.max(0, Math.floor(ms / 1000));
  return { d: Math.floor(s / 86400), h: Math.floor((s % 86400) / 3600), m: Math.floor((s % 3600) / 60), s: s % 60 };
}

export function fmtRemain(ms: number) {
  const { d, h, m, s } = splitDuration(ms);
  const p = (n: number) => String(n).padStart(2, "0");
  if (d > 0) return `${d} 天 ${h} 小时`;
  if (h > 0) return `${h}:${p(m)}:${p(s)}`;
  return `${p(m)}:${p(s)}`;
}

// ------------------------------------------------------------------ 滚动数字：数值变化时从旧值滚到新值并闪光
export function RollingNumber({ value, className = "" }: { value: number; className?: string }) {
  const [shown, setShown] = useState(value);
  const [flash, setFlash] = useState(0);
  const from = useRef(value);
  useEffect(() => {
    if (value === from.current) return;
    const start = performance.now(), a = from.current, b = value, dur = 700;
    let raf = 0;
    const step = (t: number) => {
      const k = Math.min(1, (t - start) / dur);
      const eased = 1 - Math.pow(1 - k, 3);
      setShown(Math.round(a + (b - a) * eased));
      if (k < 1) raf = requestAnimationFrame(step);
    };
    raf = requestAnimationFrame(step);
    from.current = value;
    setFlash((f) => f + 1);
    return () => cancelAnimationFrame(raf);
  }, [value]);
  return <span key={flash} className={`inline-block tabular-nums ${flash ? "price-flash" : ""} ${className}`}>{shown.toLocaleString()}</span>;
}

// ------------------------------------------------------------------ 阶段标签
export function PhaseChip({ a, now, dark }: { a: Auction; now: number; dark?: boolean }) {
  const remain = new Date(a.ends_at).getTime() - now;
  const base = "chip font-semibold backdrop-blur";
  if (a.phase === "LIVE" && remain > 0) {
    const urgent = remain < 60_000;
    return (
      <span className={`${base} ${urgent ? "bg-rose-500 text-white" : dark ? "bg-white/10 text-white" : "bg-white/90 text-rose-600"}`}>
        <span className={urgent ? "size-2 rounded-full bg-white animate-urgent" : "live-dot"} />
        {urgent ? "即将落槌" : "竞拍中"}
      </span>
    );
  }
  if (a.phase === "LIVE" || a.phase === "CLOSING") return <span className={`${base} bg-amber-400 text-amber-950`}><Gavel className="size-3" />落槌中</span>;
  if (a.phase === "UPCOMING") return <span className={`${base} ${dark ? "bg-sky-400/20 text-sky-200" : "bg-white/90 text-sky-700"}`}><Clock className="size-3" />即将开始</span>;
  if (a.phase === "SOLD") return <span className={`${base} bg-emerald-500 text-white`}><Gavel className="size-3" />已成交</span>;
  if (a.phase === "UNSOLD") return <span className={`${base} bg-slate-500/80 text-white`}>流拍</span>;
  return <span className={`${base} bg-slate-400/80 text-white`}>已撤销</span>;
}

// ------------------------------------------------------------------ 拍卖卡片（大厅）
export function AuctionCard({ a, now }: { a: Auction; now: number }) {
  const ends = new Date(a.ends_at).getTime(), starts = new Date(a.starts_at).getTime();
  const remain = ends - now;
  const live = a.phase === "LIVE" && remain > 0;
  const total = ends - starts;
  const pct = live ? Math.max(0, Math.min(100, (remain / total) * 100)) : 0;
  const urgent = live && remain < 60_000;
  const price = a.current_price_points ?? a.start_price_points;
  return (
    <Link to={`/auctions/${a.auction_id}`} className={`group card relative flex flex-col overflow-hidden transition duration-200 hover:-translate-y-0.5 hover:shadow-lift ${urgent ? "ring-2 ring-rose-400" : ""}`}>
      <div className="relative aspect-[4/3] overflow-hidden">
        <Cover title={a.title} category={a.category_name} imageUrl={a.image_url} className="size-full transition duration-500 group-hover:scale-105" />
        <div className="absolute inset-x-0 bottom-0 h-20 bg-gradient-to-t from-black/60 to-transparent" />
        <div className="absolute left-2.5 top-2.5"><PhaseChip a={a} now={now} /></div>
        {a.extension_count > 0 && live && (
          <span className="chip absolute right-2.5 top-2.5 bg-orange-500 text-white"><Flame className="size-3" />延时 ×{a.extension_count}</span>
        )}
        <div className="absolute inset-x-3 bottom-2.5 flex items-end justify-between text-white">
          <div>
            <p className="text-[10px] font-medium uppercase tracking-wider opacity-80">{a.bid_count > 0 ? "当前价" : "起拍价"}</p>
            <p className="text-2xl font-extrabold tabular-nums leading-none drop-shadow">{price.toLocaleString()}<span className="ml-1 text-xs font-medium opacity-80">积分</span></p>
          </div>
          <div className="text-right text-xs font-semibold tabular-nums">
            {live && <span className={urgent ? "animate-urgent text-rose-200" : ""}><Timer className="mr-1 inline size-3.5" />{fmtRemain(remain)}</span>}
            {a.phase === "UPCOMING" && <span>{fmtRemain(starts - now)} 后开拍</span>}
          </div>
        </div>
      </div>
      {live && <div className="h-1 bg-slate-100"><div className={`h-full transition-[width] duration-1000 ${urgent ? "bg-rose-500" : "bg-gradient-to-r from-orange-400 to-rose-500"}`} style={{ width: `${pct}%` }} /></div>}
      <div className="flex flex-1 flex-col p-4">
        <h3 className="line-clamp-2 min-h-[2.5rem] text-[15px] font-semibold leading-snug text-slate-800 group-hover:text-orange-700">{a.title}</h3>
        <div className="mt-auto flex items-center justify-between pt-3 text-xs text-slate-500">
          <span className="flex items-center gap-3">
            <span className="flex items-center gap-1"><Gavel className="size-3.5" />{a.bid_count} 次出价</span>
            <span className="flex items-center gap-1"><Users className="size-3.5" />{a.bidder_count} 人</span>
          </span>
          {a.my_max_bid_points !== undefined ? (
            <span className={`font-semibold ${a.leading_bid_id && a.my_max_bid_points === a.current_price_points ? "text-emerald-600" : "text-slate-500"}`}>
              我的最高 {a.my_max_bid_points}
            </span>
          ) : (
            <span>{a.seller_name}</span>
          )}
        </div>
      </div>
    </Link>
  );
}

// ------------------------------------------------------------------ 发起拍卖
const DURATIONS = [
  { label: "3 分钟（演示）", minutes: 3 },
  { label: "10 分钟", minutes: 10 },
  { label: "1 小时", minutes: 60 },
  { label: "1 天", minutes: 1440 },
  { label: "3 天", minutes: 4320 },
];

export function CreateAuctionModal({ open, onClose, listingId, suggestedPrice, onCreated }: {
  open: boolean; onClose: () => void; listingId: number; suggestedPrice: number; onCreated: (a: AuctionDetail) => void;
}) {
  const [start, setStart] = useState(Math.max(1, Math.round(suggestedPrice * 0.5)));
  const [inc, setInc] = useState(Math.max(1, Math.round(suggestedPrice * 0.05)));
  const [reserve, setReserve] = useState<string>("");
  const [minutes, setMinutes] = useState(10);
  const [delay, setDelay] = useState(0);
  const { busy, run } = useAction();
  const submit = () => run("create", async () => {
    const a = await post<AuctionDetail>(`/listings/${listingId}/auction`, {
      start_price: start, min_increment: inc, reserve_price: reserve ? Number(reserve) : null,
      duration_minutes: minutes, starts_in_minutes: delay,
    });
    onCreated(a);
  }, "拍卖已发起");
  return (
    <Modal open={open} onClose={onClose} title="发起拍卖" footer={
      <>
        <button className="btn-secondary" onClick={onClose}>取消</button>
        <button className="btn bg-gradient-to-r from-orange-500 to-rose-500 text-white shadow-sm shadow-orange-500/30" disabled={busy === "create"} onClick={submit}>
          <Gavel className="size-4" />开始拍卖
        </button>
      </>
    }>
      <div className="space-y-4 text-sm">
        <div className="grid grid-cols-2 gap-3">
          <div><label className="label">起拍价</label><input className="input" type="number" min={1} value={start} onChange={(e) => setStart(Number(e.target.value))} /></div>
          <div><label className="label">每次最少加价</label><input className="input" type="number" min={1} value={inc} onChange={(e) => setInc(Number(e.target.value))} /></div>
        </div>
        <div>
          <label className="label">保留价（可选，不公开）</label>
          <input className="input" type="number" min={start} placeholder="低于此价不成交" value={reserve} onChange={(e) => setReserve(e.target.value)} />
        </div>
        <div>
          <label className="label">拍卖时长</label>
          <div className="flex flex-wrap gap-2">
            {DURATIONS.map((d) => (
              <button key={d.minutes} onClick={() => setMinutes(d.minutes)} className={`rounded-full border px-3 py-1.5 text-xs font-medium transition ${minutes === d.minutes ? "border-orange-400 bg-orange-50 text-orange-700" : "border-slate-200 text-slate-600 hover:bg-slate-50"}`}>{d.label}</button>
            ))}
          </div>
        </div>
        <div>
          <label className="label">开始时间</label>
          <div className="flex gap-2">
            {[{ l: "立即开始", v: 0 }, { l: "10 分钟后", v: 10 }, { l: "1 小时后", v: 60 }].map((d) => (
              <button key={d.v} onClick={() => setDelay(d.v)} className={`rounded-full border px-3 py-1.5 text-xs font-medium transition ${delay === d.v ? "border-orange-400 bg-orange-50 text-orange-700" : "border-slate-200 text-slate-600 hover:bg-slate-50"}`}>{d.l}</button>
            ))}
          </div>
        </div>
        <ul className="space-y-1 rounded-xl bg-orange-50 p-3 text-xs leading-relaxed text-orange-900">
          <li>· 价高者得：每次出价的积分立即冻结，被超越时原额退回。</li>
          <li>· 防狙击：结束前 60 秒内有人出价，结束时间顺延 60 秒。</li>
          <li>· 成交后自动生成已付款订单，之后照常交付、确认收货。</li>
          <li>· 有人出价后不能撤销拍卖。</li>
        </ul>
      </div>
    </Modal>
  );
}
