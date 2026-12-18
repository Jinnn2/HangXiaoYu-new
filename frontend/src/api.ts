// 前端只通过 HTTP 调用后端接口，不接触数据库。

export class ApiError extends Error {
  status: number;
  constructor(message: string, status: number) {
    super(message);
    this.status = status;
  }
}

export async function api<T = unknown>(path: string, options: { method?: string; body?: unknown } = {}): Promise<T> {
  const res = await fetch(`/api${path}`, {
    method: options.method ?? (options.body !== undefined ? "POST" : "GET"),
    headers: options.body !== undefined ? { "Content-Type": "application/json" } : undefined,
    body: options.body !== undefined ? JSON.stringify(options.body) : undefined,
    credentials: "same-origin",
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) throw new ApiError(data.detail ?? `请求失败（${res.status}）`, res.status);
  return data as T;
}

export const get = <T,>(path: string) => api<T>(path);
export const post = <T,>(path: string, body: unknown = {}) => api<T>(path, { method: "POST", body });
export const put = <T,>(path: string, body: unknown = {}) => api<T>(path, { method: "PUT", body });
export const del = <T,>(path: string) => api<T>(path, { method: "DELETE" });

export type ListingStatus = "ON_SALE" | "PAYMENT_RESERVED" | "TRADING" | "RELIST_BUFFER" | "OFF_SHELF" | "SOLD" | "AUCTION";
export type OrderStatus =
  | "PENDING_PAYMENT" | "PENDING_DELIVERY" | "PENDING_RECEIPT" | "UNDER_REVIEW"
  | "COMPLETED" | "CANCELED" | "PAYMENT_EXPIRED";

export interface Me {
  user_id: number;
  student_no: string;
  display_name: string;
  role: "USER" | "ADMIN";
  spendable_points: number;
  escrow_points: number;
  buyer_reward_points: number;
  pending_reward_points: number;
  seller_reputation: number;
  completed_sales: number;
  frozen_points: number;
  created_at: string;
}

export interface Category { category_id: number; name: string }

export interface Listing {
  listing_id: number;
  title: string;
  description: string;
  condition_level: number;
  original_price_points: number | null;
  current_price_points: number;
  image_url: string | null;
  status: ListingStatus;
  relist_blocked: boolean;
  created_at: string;
  updated_at: string;
  category_id: number;
  category_name: string;
  seller_id: number;
  seller_name: string;
  seller_reputation: number;
  favorite_count: number;
  last_canceled_at?: string | null;
  exchange_ref?: ExchangeRef | null;
}

// 市场 ⇄ 交易所的"桥"：同类东西在交易所的价格
export interface ExchangeRef {
  product_code: string; product_name: string;
  spot_symbol: string | null; spot_price: number | null;
  futures_symbol: string | null; futures_price: number | null;
}

export interface ListingDetail extends Listing {
  price_history: { history_id: number; price_points: number; change_type: "INITIAL" | "REPRICE"; changed_at: string }[];
  is_favorite: boolean;
  my_active_order_id: number | null;
  active_auction_id: number | null;
}

export interface Order {
  order_id: number;
  listing_id: number;
  listing_title: string;
  image_url: string | null;
  category_name: string;
  buyer_id: number;
  buyer_name: string;
  seller_id: number;
  seller_name: string;
  price_snapshot_points: number;
  status: OrderStatus;
  created_at: string;
  payment_deadline_at: string;
  paid_at: string | null;
  delivered_at: string | null;
  auto_complete_at: string | null;
  completed_at: string | null;
  completion_method: "BUYER_CONFIRMED" | "AUTO" | null;
  canceled_at: string | null;
  cancel_reason: string | null;
  open_review_id: number | null;
  open_review_reason: string | null;
  origin: "MARKET" | "AUCTION" | "SPOT" | "FUTURES_DELIVERY";
  server_time: string;
}

export interface OrderDetail extends Order {
  my_role: "buyer" | "seller" | "admin";
  reviews: { review_id: number; reason: string; previous_status: string; opened_at: string; decision: string | null; resolved_at: string | null }[];
  transfers: { event_type: string; occurred_at: string; delta_points: number; owner_type: string; user_id: number | null }[];
}

export interface LedgerRow {
  ledger_id: number;
  transfer_id: number;
  order_id: number | null;
  event_type: "GRANT" | "PAYMENT" | "SETTLEMENT" | "REFUND" | "BID_HOLD" | "BID_RELEASE" | "AUCTION_PAYMENT" | "SPOT_HOLD" | "SPOT_RELEASE" | "SPOT_PAYMENT"
    | "MARGIN_IN" | "MARGIN_OUT" | "VARIATION" | "INSURANCE_FUND" | "INSURANCE_COVER" | "DELIVERY_PAYMENT" | "DEFAULT_PENALTY";
  auction_id: number | null;
  occurred_at: string;
  delta_points: number;
  listing_title: string | null;
}

export type EstimateBasis = "SAME_ITEM" | "CATEGORY" | "DEFAULT";

export interface Estimate {
  suggested_price_points: number;
  low_price_points: number;
  high_price_points: number;
  sample_count: number;
  market_ratio: number | null;
  basis?: EstimateBasis;
}

export interface ValuationSample {
  order_id: number;
  title: string;
  condition_level: number;
  original_price_points: number | null;
  price_points: number;
  completed_at: string;
  similarity: number;
  same_item: boolean;
  adjusted_price: number;
}

export interface SameItemListing {
  listing_id: number;
  title: string;
  condition_level: number;
  current_price_points: number;
  created_at: string;
  similarity: number;
}

// 估价接口的完整返回：估价结果 + 参考成交 + 同款在售
export interface MarketEstimate extends Estimate {
  basis: EstimateBasis;
  same_item_count: number;
  same_item_median: number | null;
  listing_count: number;
  listing_min: number | null;
  listing_median: number | null;
  samples: ValuationSample[];
  listings: SameItemListing[];
}

export interface Valuation extends Estimate {
  basis: EstimateBasis;
  valuation_id: number;
  category_id: number;
  category_name: string;
  item_name: string;
  condition_level: number;
  original_price_points: number;
  created_at: string;
}

// ------------------------------------------------------------------ 拍卖
export type AuctionPhase = "UPCOMING" | "LIVE" | "CLOSING" | "SOLD" | "UNSOLD" | "CANCELED";

export interface Auction {
  auction_id: number;
  listing_id: number;
  title: string;
  description: string;
  condition_level: number;
  original_price_points: number | null;
  image_url: string | null;
  category_id: number;
  category_name: string;
  seller_id: number;
  seller_name: string;
  seller_reputation: number;
  start_price_points: number;
  min_increment_points: number;
  has_reserve: boolean;
  reserve_met: boolean;
  starts_at: string;
  original_ends_at: string;
  ends_at: string;
  extension_count: number;
  status: "OPEN" | "SOLD" | "UNSOLD" | "CANCELED";
  order_id: number | null;
  created_at: string;
  closed_at: string | null;
  phase: AuctionPhase;
  leading_bid_id: number | null;
  current_price_points: number | null;
  leading_bidder_id: number | null;
  leading_bidder_name: string | null;
  next_min_bid_points: number;
  bid_count: number;
  bidder_count: number;
  my_max_bid_points?: number;
  my_bid_count?: number;
}

export interface AuctionBid {
  bid_id: number;
  auction_id: number;
  bidder_id: number;
  bidder_name: string;
  amount_points: number;
  placed_at: string;
  status: "LEADING" | "OUTBID" | "WON" | "RELEASED";
}

export interface UserAssets {
  available_points: number; escrow_points: number; auction_hold_points: number; spot_hold_points: number;
  margin_points: number; unsettled_pnl: number; total_points: number;
}

export interface AuctionDetail extends Auction {
  exchange_ref?: ExchangeRef | null;
  bids: AuctionBid[];
  server_time: string;
  is_seller: boolean;
  my_leading: boolean;
  my_spendable_points: number | null;
  reserve_price_points?: number | null;
  new_bid_id?: number;
}

export interface AuctionStats {
  live_count: number;
  upcoming_count: number;
  sold_count: number;
  live_value_points: number;
  bids_24h: number;
}

// ------------------------------------------------------------------ 交易所
export interface ExContract {
  contract_id: number;
  symbol: string;
  kind: "SPOT" | "FUTURES";
  status: "TRADING" | "HALTED" | "EXPIRED" | "DELIVERED";
  prev_settle_price: number;
  next_settle_at: string;
  product_code: string;
  product_name: string;
  unit_desc: string;
  tick_size: number;
  limit_pct: number;
  category_name: string;
  description: string;
  limit_down: number;
  limit_up: number;
  last_price: number;
  last_trade_time: string | null;
  change_points: number;
  change_pct: string;
  high_24h: number | null;
  low_24h: number | null;
  volume_24h: number;
  turnover_24h: number;
  trades_24h: number;
  best_bid: number | null;
  best_ask: number | null;
  delivery_at: string | null;
  last_trade_at: string | null;
  initial_margin_pct: number;
  maint_margin_pct: number;
  open_interest: number;
  spark: number[];
}

export interface BookLevel { price: number; qty: number; orders: number }

export interface ExOrder {
  ex_order_id: number;
  contract_id: number;
  symbol: string;
  product_name: string;
  side: "BUY" | "SELL";
  order_type: "LIMIT" | "MARKET";
  price: number;
  qty: number;
  filled_qty: number;
  remaining_qty: number;
  status: "NEW" | "PARTIAL" | "FILLED" | "CANCELED";
  source: "USER" | "BOT" | "LIQUIDATION";
  created_at: string;
  avg_fill_price: string | null;
}

export interface ExPosition {
  contract_id: number;
  symbol: string;
  product_name: string;
  contract_status: ExContract["status"];
  delivery_at: string;
  net_qty: number;
  avg_price: string | null;
  last_price: number;
  prev_settle_price: number;
  float_pnl: string | null;
  unsettled_pnl: number;
  realized_pnl: number;
  position_margin: number;
  maint_margin: number;
  opened_at: string | null;
}

export interface ExMargin {
  margin_points: number;
  need_points: number;
  maint_points: number;
  equity_points: number;
  unsettled_pnl: number;
  risk_pct: string | null;
}

export interface SettlementFlow {
  settlement_id: number;
  price: number;
  settled_at: string;
  gain_points: number;
  loss_points: number;
  net_points: number;
  legs: number;
  insurance_cover_points: number;
}

export interface ExPlaced extends ExOrder {
  fills: { ex_trade_id: number; price: number; qty: number; executed_at: string; order_id: number }[];
}

export interface ExContractDetail extends ExContract {
  book: { bids: BookLevel[]; asks: BookLevel[] };
  trades: { ex_trade_id: number; price: number; qty: number; taker_side: "BUY" | "SELL"; executed_at: string }[];
  settlements: { price: number; volume: number; settled_at: string }[];
  server_time: string;
  my_orders: ExOrder[];
  my_spendable_points: number | null;
  settlement_flows: SettlementFlow[];
  market_ref: { on_sale_count: number; min_price: number; cheapest_listing_id: number } | null;
  my_position: ExPosition | null;
  my_margin: ExMargin | null;
}

export interface Candle { bucket: string; open: number; high: number; low: number; close: number; volume: number }
