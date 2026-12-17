import { useEffect, useState } from "react";
import { Link } from "react-router";
import { Activity, CalendarClock, Gavel, Layers, Trophy } from "lucide-react";
import { get, type Auction, type AuctionStats } from "../api";
import { useAuth } from "../auth";
import { AuctionCard, useServerNow } from "../auction";
import { Empty, PageLoading } from "../ui";

type Tab = "live" | "upcoming" | "ended" | "mine";
interface ListResp { items: Auction[]; total: number; server_time: string }

const TABS: { key: Tab; label: string }[] = [
  { key: "live", label: "竞拍中" },
  { key: "upcoming", label: "即将开始" },
  { key: "ended", label: "已结束" },
  { key: "mine", label: "我的拍卖" },
];

function StatTile({ icon, label, value, accent }: { icon: React.ReactNode; label: string; value: React.ReactNode; accent: string }) {
  return (
    <div className="rounded-2xl border border-white/10 bg-white/5 p-4 backdrop-blur">
      <div className={`mb-2 grid size-8 place-items-center rounded-lg ${accent}`}>{icon}</div>
      <p className="text-2xl font-extrabold tabular-nums text-white">{value}</p>
      <p className="text-xs text-slate-400">{label}</p>
    </div>
  );
}

export default function AuctionHall() {
  const { me } = useAuth();
  const [tab, setTab] = useState<Tab>("live");
  const [data, setData] = useState<ListResp | null>(null);
  const [mine, setMine] = useState<{ selling: Auction[]; bidding: Auction[] } | null>(null);
  const [stats, setStats] = useState<AuctionStats | null>(null);
  const [serverTime, setServerTime] = useState<string>();
  const now = useServerNow(serverTime, 500);

  useEffect(() => {
    let alive = true;
    const load = () => {
      get<AuctionStats>("/auctions/stats").then((s) => alive && setStats(s));
      if (tab === "mine") {
        if (me) get<{ selling: Auction[]; bidding: Auction[] }>("/me/auctions").then((m) => alive && setMine(m));
      } else {
        get<ListResp>(`/auctions?phase=${tab}&page_size=60`).then((r) => { if (alive) { setData(r); setServerTime(r.server_time); } });
      }
    };
    load();
    const t = setInterval(load, 4000);  // 大厅轻量轮询；单场拍卖页用实时推送
    return () => { alive = false; clearInterval(t); };
  }, [tab, me]);

  const items = tab === "mine" ? null : data?.items;

  return (
    <div className="animate-fade-up space-y-6">
      <section className="stage-bg relative overflow-hidden rounded-3xl px-6 py-8 text-white sm:px-10 sm:py-10">
        <Gavel className="pointer-events-none absolute -right-6 -top-4 size-56 rotate-12 text-white/5" />
        <div className="relative grid gap-8 lg:grid-cols-[1.2fr_1fr] lg:items-end">
          <div>
            <p className="mb-3 inline-flex items-center gap-2 rounded-full bg-white/10 px-3 py-1 text-xs font-medium text-orange-200">
              <span className="live-dot" />拍卖大厅 · 价高者得
            </p>
            <h1 className="text-3xl font-extrabold tracking-tight sm:text-4xl">好东西，<span className="bg-gradient-to-r from-orange-300 to-rose-400 bg-clip-text text-transparent">拍</span>给最想要的人</h1>
            <p className="mt-3 max-w-xl text-sm leading-relaxed text-slate-300">
              每一次出价都是一个数据库事务：锁住拍卖行、退回上一位领先者、冻结你的积分，最后 60 秒出价自动顺延。并发出价由行锁串行化，账本始终平衡。
            </p>
            <div className="mt-5 flex flex-wrap gap-2">
              <Link to="/my/listings" className="btn bg-gradient-to-r from-orange-500 to-rose-500 text-white shadow-lg shadow-orange-500/30 hover:brightness-110"><Gavel className="size-4" />把我的闲置拿来拍</Link>
            </div>
          </div>
          <div className="grid grid-cols-2 gap-3">
            <StatTile icon={<Activity className="size-4" />} label="正在竞拍" value={stats?.live_count ?? "—"} accent="bg-rose-500/20 text-rose-300" />
            <StatTile icon={<Layers className="size-4" />} label="竞拍中总价值（积分）" value={stats ? Number(stats.live_value_points).toLocaleString() : "—"} accent="bg-orange-500/20 text-orange-300" />
            <StatTile icon={<Gavel className="size-4" />} label="24 小时出价次数" value={stats?.bids_24h ?? "—"} accent="bg-indigo-500/20 text-indigo-300" />
            <StatTile icon={<Trophy className="size-4" />} label="累计成交" value={stats?.sold_count ?? "—"} accent="bg-emerald-500/20 text-emerald-300" />
          </div>
        </div>
      </section>

      <div className="inline-flex rounded-full bg-slate-100 p-1">
        {TABS.filter((t) => t.key !== "mine" || me).map((t) => (
          <button key={t.key} onClick={() => setTab(t.key)} className={`rounded-full px-4 py-1.5 text-sm font-medium transition ${tab === t.key ? "bg-white text-slate-900 shadow-sm" : "text-slate-500 hover:text-slate-700"}`}>
            {t.label}
            {t.key === "live" && stats ? <span className="ml-1 text-xs text-rose-500">{stats.live_count}</span> : null}
            {t.key === "upcoming" && stats ? <span className="ml-1 text-xs text-slate-400">{stats.upcoming_count}</span> : null}
          </button>
        ))}
      </div>

      {tab === "mine" ? (
        !mine ? <PageLoading /> : (
          <div className="space-y-8">
            <Group title="我参与的" items={mine.bidding} now={now} empty="还没有参与过拍卖" />
            <Group title="我发起的" items={mine.selling} now={now} empty="在「我的商品」里选一件闲置发起拍卖" />
          </div>
        )
      ) : !items ? <PageLoading /> : items.length === 0 ? (
        <Empty icon={tab === "upcoming" ? <CalendarClock className="size-6" /> : <Gavel className="size-6" />}
          title={tab === "live" ? "暂时没有正在进行的拍卖" : tab === "upcoming" ? "暂时没有预约的拍卖" : "还没有结束的拍卖"}
          action={<Link to="/my/listings" className="btn-primary">发起一场拍卖</Link>} />
      ) : (
        <div className="grid grid-cols-2 gap-4 md:grid-cols-3 lg:grid-cols-4">
          {items.map((a) => <AuctionCard key={a.auction_id} a={a} now={now} />)}
        </div>
      )}
    </div>
  );
}

function Group({ title, items, now, empty }: { title: string; items: Auction[]; now: number; empty: string }) {
  return (
    <div>
      <h2 className="mb-3 font-semibold text-slate-900">{title}<span className="ml-1.5 text-sm font-normal text-slate-400">{items.length}</span></h2>
      {items.length === 0 ? <p className="text-sm text-slate-500">{empty}</p> : (
        <div className="grid grid-cols-2 gap-4 md:grid-cols-3 lg:grid-cols-4">
          {items.map((a) => <AuctionCard key={a.auction_id} a={a} now={now} />)}
        </div>
      )}
    </div>
  );
}
