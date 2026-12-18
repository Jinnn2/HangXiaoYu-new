// 跨模块的公共组件：市场 ⇄ 拍卖 ⇄ 交易所之间的"桥"、钱包明细、数据库透视条。
// 颜色全部取自 index.css 的语义变量：行动色 brand、价格 up/down、模块辅助色 acc-*。
import { useEffect, useState } from "react";
import { Link } from "react-router";
import { ArrowRight, CandlestickChart, Database, Store } from "lucide-react";
import type { ExchangeRef, UserAssets } from "./api";

// ------------------------------------------------------------------ 模块标记
export function ModuleTag({ kind, children }: { kind: "market" | "auction" | "exchange"; children: React.ReactNode }) {
  const cls = { market: "bg-acc-market/12 text-acc-market", auction: "bg-acc-auction/12 text-acc-auction", exchange: "bg-acc-exchange/12 text-acc-exchange" }[kind];
  return <span className={`inline-flex shrink-0 items-center rounded-md px-1.5 py-px text-[10.5px] font-bold tracking-wide ${cls}`}>{children}</span>;
}

// ------------------------------------------------------------------ 商品卡片上的小标记
export function ExchangeRefTag({ r }: { r: ExchangeRef }) {
  const sym = r.spot_symbol ?? r.futures_symbol, price = r.spot_price ?? r.futures_price;
  if (!sym) return null;
  return (
    <span className="flex items-center gap-1 text-[11px] text-slate-500">
      <ModuleTag kind="exchange">{r.spot_symbol ? "交易所" : "期货"}</ModuleTag>
      {sym} 参考价 <b className="font-mono text-acc-exchange">{price}</b>
    </span>
  );
}

// ------------------------------------------------------------------ 详情页里的"桥"：同类东西在交易所的价格
export function ExchangeBridge({ r, compare }: { r: ExchangeRef; compare?: number }) {
  const rows = [
    r.spot_symbol && { sym: r.spot_symbol, price: r.spot_price!, label: "现货" },
    r.futures_symbol && { sym: r.futures_symbol, price: r.futures_price!, label: "期货" },
  ].filter(Boolean) as { sym: string; price: number; label: string }[];
  if (rows.length === 0) return null;
  return (
    <div className="rounded-xl border border-dashed border-brand-300 bg-brand-50/60 p-3">
      <p className="flex items-center gap-1.5 text-xs font-semibold text-slate-600"><CandlestickChart className="size-3.5 text-acc-exchange" />同类标的在交易所 · {r.product_name}</p>
      <div className="mt-2 flex flex-wrap gap-2">
        {rows.map((x) => (
          <Link key={x.sym} to={`/exchange/${x.sym}`} className="group flex items-center gap-2 rounded-lg bg-white px-3 py-1.5 text-xs ring-1 ring-slate-200 hover:ring-brand-300">
            <ModuleTag kind="exchange">{x.label}</ModuleTag>
            <b className="text-slate-800">{x.sym}</b>
            <span className="font-mono text-sm font-bold text-slate-900">{x.price}</span>
            {compare != null && <span className={`font-mono text-[11px] ${compare <= x.price ? "text-down" : "text-up"}`}>{compare <= x.price ? "低于" : "高于"}交易所 {Math.abs(compare - x.price)}</span>}
            <ArrowRight className="size-3 text-brand-500 transition group-hover:translate-x-0.5" />
          </Link>
        ))}
      </div>
    </div>
  );
}

// ------------------------------------------------------------------ 交易所里的反向"桥"：同类东西在二手市场
export function MarketBridge({ m }: { m: { on_sale_count: number; min_price: number; cheapest_listing_id: number } }) {
  return (
    <Link to={`/listings/${m.cheapest_listing_id}`} className="group flex items-center gap-2 rounded-lg border border-dashed border-brand-500/50 bg-brand-500/10 px-3 py-1.5 text-[11.5px] text-slate-300 hover:border-brand-400">
      <Store className="size-3.5 text-brand-400" />二手市场同类在售 <b className="font-mono text-white">{m.on_sale_count}</b> 件 · 最低 <b className="font-mono text-white">{m.min_price}</b>
      <ArrowRight className="size-3 text-brand-400 transition group-hover:translate-x-0.5" />
    </Link>
  );
}

// ------------------------------------------------------------------ 钱包：总资产与各项占用（顶栏与看板共用口径：hxy.v_user_assets）
export const ASSET_PARTS: { key: keyof UserAssets; label: string; color: string; to?: string }[] = [
  { key: "available_points", label: "可用积分", color: "#3b93f6" },
  { key: "escrow_points", label: "订单托管", color: "#f59e0b", to: "/orders" },
  { key: "auction_hold_points", label: "拍卖冻结", color: "#f97316", to: "/auctions" },
  { key: "spot_hold_points", label: "现货挂单冻结", color: "#6366f1", to: "/exchange" },
  { key: "margin_points", label: "期货保证金", color: "#8b5cf6", to: "/exchange" },
];

export function WalletBreakdown({ a }: { a: UserAssets }) {
  const base = Math.max(1, ASSET_PARTS.reduce((x, p) => x + Math.max(0, a[p.key]), 0));
  return (
    <div>
      <div className="flex items-baseline justify-between">
        <span className="text-xs text-slate-500">总资产</span>
        <span className="text-xs text-slate-500">可用 <b className="font-mono text-slate-800">{a.available_points.toLocaleString()}</b></span>
      </div>
      <p className="font-mono text-3xl font-bold tracking-tight text-slate-900">{a.total_points.toLocaleString()}</p>
      <div className="my-2.5 flex h-2 overflow-hidden rounded-full bg-slate-100">
        {ASSET_PARTS.map((p) => a[p.key] > 0 && <div key={p.key} style={{ width: `${(a[p.key] / base) * 100}%`, background: p.color }} />)}
      </div>
      <ul className="space-y-1 text-xs">
        {ASSET_PARTS.map((p) => (
          <li key={p.key} className="flex items-center justify-between">
            <span className="flex items-center gap-1.5 text-slate-500"><span className="size-2 rounded-full" style={{ background: p.color }} />{p.label}</span>
            <b className={`font-mono ${a[p.key] ? "text-slate-800" : "text-slate-300"}`}>{a[p.key].toLocaleString()}</b>
          </li>
        ))}
        <li className="flex items-center justify-between" title="按最新价估算，下次盯市结算才会划转">
          <span className="flex items-center gap-1.5 text-slate-500"><span className="size-2 rounded-full border border-slate-400" />期货未结算盈亏</span>
          <b className={`font-mono ${a.unsettled_pnl > 0 ? "text-up" : a.unsettled_pnl < 0 ? "text-down" : "text-slate-300"}`}>{a.unsettled_pnl > 0 ? "+" : ""}{a.unsettled_pnl}</b>
        </li>
      </ul>
    </div>
  );
}

// ------------------------------------------------------------------ 数据库透视条（浅色版；交易所与拍卖有各自的深色版）
export function TxLens({ title, fn, steps, pulse }: { title: string; fn: string; steps: string[]; pulse: number }) {
  const [active, setActive] = useState(-1);
  useEffect(() => {
    if (!pulse) return;
    let i = 0;
    setActive(0);
    const t = setInterval(() => { i += 1; if (i >= steps.length) { clearInterval(t); setTimeout(() => setActive(-1), 1200); } else setActive(i); }, 320);
    return () => clearInterval(t);
  }, [pulse, steps.length]);
  return (
    <div className="rounded-xl border border-slate-200 bg-slate-50/70 p-3">
      <p className="flex items-center gap-1.5 text-xs font-semibold text-slate-700">
        <Database className="size-3.5 text-acc-exchange" />数据库透视 <code className="font-mono text-[11px] text-acc-exchange">{fn}</code>
        <span className="ml-auto font-normal text-slate-400">{title}</span>
      </p>
      <ol className="mt-2 space-y-0.5 font-mono text-[11px] text-slate-500">
        {steps.map((s, i) => (
          <li key={i} className={`rounded px-1.5 py-0.5 transition ${active === i ? "bg-pending/15 text-slate-900 ring-1 ring-pending/40" : ""}`}>{i + 1}. {s}</li>
        ))}
      </ol>
    </div>
  );
}
