"""交易所（现货 + 期货）：行情、盘口、K 线、逐笔成交、下单 / 撤单、我的委托与持仓、公开行情推送。

撮合、冻结、成交生成订单、保证金、盯市结算、强平与交割全部在数据库存储过程
（db/12_exchange.sql、db/13_futures.sql）中完成，这里只负责参数绑定与权限。
"""

from __future__ import annotations

import asyncio
import json
from typing import Literal, Optional

from fastapi import APIRouter, Depends, Query, Request
from fastapi.responses import StreamingResponse
from pydantic import BaseModel, Field

from ..db import BusinessError, fetch_all, fetch_one, fetch_value
from ..deps import admin_user, current_user, optional_user
from ..live import hub

router = APIRouter(prefix="/api", tags=["交易所"])

HEARTBEAT_SECONDS = 15
CANDLE_INTERVALS = {"1m": "1 minute", "5m": "5 minutes", "15m": "15 minutes", "1h": "1 hour", "4h": "4 hours", "1d": "1 day"}


class OrderIn(BaseModel):
    symbol: str = Field(min_length=1, max_length=20)
    side: Literal["BUY", "SELL"]
    order_type: Literal["LIMIT", "MARKET"] = "LIMIT"
    price: Optional[int] = Field(default=None, gt=0)
    qty: int = Field(ge=1, le=1000)


class ContractStatusIn(BaseModel):
    status: Literal["TRADING", "HALTED"]


EX_REF_SQL = ("SELECT listing_id, product_code, product_name, spot_symbol, spot_price, futures_symbol, futures_price "
              "FROM hxy.v_listing_ex_ref WHERE listing_id = ANY(%s)")


def ex_refs(listing_ids: list[int]) -> dict[int, dict]:
    """商品 → 交易所参考价（同分类且标题含品种关键词）。供市场与拍卖页面显示"桥"。"""
    if not listing_ids:
        return {}
    return {r.pop("listing_id"): r for r in fetch_all(EX_REF_SQL, (listing_ids,))}


def contract_id_of(symbol: str) -> int:
    cid = fetch_value("SELECT contract_id FROM hxy.ex_contract WHERE symbol = %s", (symbol.upper(),))
    if cid is None:
        raise BusinessError("合约不存在", 404)
    return cid


@router.get("/exchange/contracts")
def contracts():
    """行情列表，附最近 24 小时的小时收盘价（迷你走势图）。"""
    rows = fetch_all("SELECT * FROM hxy.v_ex_ticker ORDER BY kind, symbol")
    sparks = fetch_all(
        "SELECT c.contract_id, array_agg(k.close ORDER BY k.bucket) AS closes "
        "FROM hxy.ex_contract c CROSS JOIN LATERAL hxy.ex_candles(c.contract_id, INTERVAL '1 hour', 24) k "
        "GROUP BY c.contract_id")
    by_id = {s["contract_id"]: s["closes"] for s in sparks}
    for r in rows:
        r["spark"] = by_id.get(r["contract_id"], [])
    return {"items": rows, "server_time": fetch_value("SELECT clock_timestamp()")}


def book(contract_id: int, depth: int) -> dict:
    return {
        "bids": fetch_all("SELECT price, qty, orders FROM hxy.v_ex_book WHERE contract_id = %s AND side = 'BUY' "
                          "ORDER BY price DESC LIMIT %s", (contract_id, depth)),
        "asks": fetch_all("SELECT price, qty, orders FROM hxy.v_ex_book WHERE contract_id = %s AND side = 'SELL' "
                          "ORDER BY price ASC LIMIT %s", (contract_id, depth)),
    }


@router.get("/exchange/contracts/{symbol}")
def contract_detail(symbol: str, depth: int = Query(10, ge=1, le=50), user=Depends(optional_user)):
    cid = contract_id_of(symbol)
    data = fetch_one("SELECT * FROM hxy.v_ex_ticker WHERE contract_id = %s", (cid,))
    data["book"] = book(cid, depth)
    data["trades"] = fetch_all(
        "SELECT ex_trade_id, price, qty, taker_side, executed_at FROM hxy.v_ex_trades "
        "WHERE contract_id = %s ORDER BY executed_at DESC, ex_trade_id DESC LIMIT 60", (cid,))
    data["settlements"] = fetch_all(
        "SELECT price, volume, settled_at FROM hxy.ex_settlement WHERE contract_id = %s "
        "ORDER BY settled_at DESC LIMIT 10", (cid,))
    # 反向的桥：同类东西在二手市场的在售件数与最低价
    data["market_ref"] = fetch_one(
        "SELECT on_sale_count, min_price, cheapest_listing_id FROM hxy.v_ex_product_market WHERE product_id = %s",
        (data["product_id"],))
    data["settlement_flows"] = []
    if data["kind"] == "FUTURES":
        # 最近几次有划转的盯市结算：盈利合计 = 亏损合计，净额恒为 0
        data["settlement_flows"] = fetch_all(
            "SELECT settlement_id, price, settled_at, gain_points, loss_points, net_points, legs, insurance_cover_points "
            "FROM hxy.v_ex_settlement_flow WHERE contract_id = %s AND legs > 0 "
            "ORDER BY settlement_id DESC LIMIT 8", (cid,))
    data["server_time"] = fetch_value("SELECT clock_timestamp()")
    data["my_orders"] = []
    data["my_spendable_points"] = None
    data["my_position"] = None
    data["my_margin"] = None
    if user:
        if data["kind"] == "FUTURES":
            data["my_position"] = fetch_one(
                "SELECT * FROM hxy.v_ex_positions WHERE user_id = %s AND contract_id = %s", (user["user_id"], cid))
            data["my_margin"] = my_margin_of(user["user_id"])
        data["my_orders"] = fetch_all(
            "SELECT * FROM hxy.v_ex_orders WHERE user_id = %s AND contract_id = %s "
            "ORDER BY (status IN ('NEW', 'PARTIAL')) DESC, ex_order_id DESC LIMIT 30", (user["user_id"], cid))
        data["my_spendable_points"] = fetch_value(
            "SELECT balance_points FROM hxy.point_account WHERE owner_type = 'USER' AND user_id = %s",
            (user["user_id"],))
    return data


def my_margin_of(user_id: int) -> dict:
    row = fetch_one("SELECT * FROM hxy.v_ex_margin WHERE user_id = %s", (user_id,))
    return row or {"user_id": user_id, "margin_points": 0, "need_points": 0, "maint_points": 0,
                   "equity_points": 0, "unsettled_pnl": 0, "risk_pct": None}


@router.get("/exchange/contracts/{symbol}/book")
def contract_book(symbol: str, depth: int = Query(10, ge=1, le=50)):
    return book(contract_id_of(symbol), depth)


@router.get("/exchange/contracts/{symbol}/candles")
def candles(symbol: str, interval: Literal["1m", "5m", "15m", "1h", "4h", "1d"] = "15m",
            limit: int = Query(300, ge=1, le=1000)):
    return fetch_all("SELECT * FROM hxy.ex_candles(%s, %s::interval, %s)",
                     (contract_id_of(symbol), CANDLE_INTERVALS[interval], limit))


@router.post("/exchange/orders")
def place_order(body: OrderIn, user=Depends(current_user)):
    cid = contract_id_of(body.symbol)
    if body.order_type == "LIMIT" and body.price is None:
        raise BusinessError("限价单需要填写价格")
    order_id = fetch_value("SELECT hxy.ex_place_order(%s, %s, %s, %s, %s, %s)",
                           (cid, user["user_id"], body.side, body.order_type,
                            body.price if body.order_type == "LIMIT" else None, body.qty))
    order = fetch_one("SELECT * FROM hxy.v_ex_orders WHERE ex_order_id = %s", (order_id,))
    # 本次成交及其生成的现货订单
    order["fills"] = fetch_all(
        "SELECT ex_trade_id, price, qty, executed_at, order_id FROM hxy.ex_trade "
        "WHERE buy_order_id = %s OR sell_order_id = %s ORDER BY ex_trade_id", (order_id, order_id))
    return order


@router.post("/exchange/orders/{ex_order_id}/cancel")
def cancel_order(ex_order_id: int, user=Depends(current_user)):
    fetch_value("SELECT hxy.ex_cancel_order(%s, %s)", (ex_order_id, user["user_id"]))
    return fetch_one("SELECT * FROM hxy.v_ex_orders WHERE ex_order_id = %s", (ex_order_id,))


@router.get("/me/exchange/orders")
def my_orders(status: Literal["open", "all"] = "all", user=Depends(current_user)):
    return fetch_all(
        "SELECT * FROM hxy.v_ex_orders WHERE user_id = %s "
        "AND (%s = 'all' OR status IN ('NEW', 'PARTIAL')) ORDER BY ex_order_id DESC LIMIT 200",
        (user["user_id"], status))


@router.get("/exchange/overview")
def overview():
    """交易所主页：全市场统计、最近成交、最近一次期货盯市结算。"""
    stats = fetch_one(
        "SELECT COUNT(*) FILTER (WHERE kind = 'SPOT') AS spot_count, COUNT(*) FILTER (WHERE kind = 'FUTURES') AS futures_count, "
        "SUM(turnover_24h) AS turnover_24h, SUM(volume_24h) AS volume_24h, SUM(trades_24h) AS trades_24h, "
        "SUM(open_interest) AS open_interest FROM hxy.v_ex_ticker WHERE status IN ('TRADING', 'HALTED')")
    stats["insurance_points"] = fetch_value(
        "SELECT balance_points FROM hxy.point_account WHERE owner_type = 'PLATFORM_INSURANCE'")
    stats["active_traders_24h"] = fetch_value(
        "SELECT COUNT(DISTINCT o.user_id) FROM hxy.ex_trade t JOIN hxy.ex_order o "
        "ON o.ex_order_id IN (t.buy_order_id, t.sell_order_id) WHERE t.executed_at >= clock_timestamp() - INTERVAL '24 hours'")
    return {
        "stats": stats,
        "recent_trades": fetch_all(
            "SELECT ex_trade_id, symbol, price, qty, taker_side, executed_at FROM hxy.v_ex_trades "
            "ORDER BY executed_at DESC, ex_trade_id DESC LIMIT 20"),
        "last_flow": fetch_one(
            "SELECT * FROM hxy.v_ex_settlement_flow WHERE legs > 0 ORDER BY settled_at DESC, settlement_id DESC LIMIT 1"),
        "server_time": fetch_value("SELECT clock_timestamp()"),
    }


@router.get("/me/assets")
def my_assets(user=Depends(current_user)):
    """顶栏钱包：总资产与各项占用。"""
    return fetch_one("SELECT * FROM hxy.v_user_assets WHERE user_id = %s", (user["user_id"],))


@router.get("/me/exchange/positions")
def my_positions(user=Depends(current_user)):
    """我的期货持仓、保证金账户与交割记录。"""
    uid = user["user_id"]
    return {
        "positions": fetch_all("SELECT * FROM hxy.v_ex_positions WHERE user_id = %s ORDER BY symbol", (uid,)),
        "margin": my_margin_of(uid),
        "deliveries": fetch_all(
            "SELECT delivery_id, symbol, qty, price, amount_points, bond_points, outcome, order_id, order_status, "
            "delivered_at, CASE WHEN buyer_id = %s THEN 'BUYER' ELSE 'SELLER' END AS role "
            "FROM hxy.v_ex_deliveries WHERE buyer_id = %s OR seller_id = %s ORDER BY delivery_id DESC LIMIT 50",
            (uid, uid, uid)),
    }


@router.post("/admin/exchange/contracts/{contract_id}/status")
def set_contract_status(contract_id: int, body: ContractStatusIn, admin=Depends(admin_user)):
    fetch_value("SELECT hxy.ex_set_contract_status(%s, %s, %s)", (admin["user_id"], contract_id, body.status))
    return fetch_one("SELECT * FROM hxy.v_ex_ticker WHERE contract_id = %s", (contract_id,))


# ---------------------------------------------------------------- 公开行情推送
# 只转发交易所相关的变化，并去掉下单人身份：成交（价格、数量、方向）、盘口变动信号（含是否强平单）、
# 合约状态与结算价。持仓、保证金与交割记录属于个人数据，不在公开推送中出现。
def public_exchange_event(payload: str) -> str | None:
    try:
        event = json.loads(payload)
    except ValueError:
        return None
    table, row = event.get("table"), event.get("row") or {}
    if table == "ex_trade":
        out = {k: row.get(k) for k in ("ex_trade_id", "contract_id", "price", "qty", "taker_side", "executed_at")}
    elif table == "ex_order":
        out = {k: row.get(k) for k in ("contract_id", "side", "price", "status", "source")}
    elif table == "ex_contract":
        out = {k: row.get(k) for k in ("contract_id", "symbol", "status", "prev_settle_price", "next_settle_at")}
    elif table == "ex_settlement":
        out = {k: row.get(k) for k in ("settlement_id", "contract_id", "price", "volume", "settled_at")}
    else:
        return None
    return json.dumps({"table": table, "op": event.get("op"), "txid": event.get("txid"), "row": out},
                      ensure_ascii=False)


@router.get("/exchange/stream")
async def exchange_stream(request: Request):
    queue = hub.subscribe()

    async def events():
        try:
            yield "retry: 3000\n\n"
            while True:
                if await request.is_disconnected():
                    break
                try:
                    payload = await asyncio.wait_for(queue.get(), timeout=HEARTBEAT_SECONDS)
                except asyncio.TimeoutError:
                    yield ": ping\n\n"
                    continue
                public = public_exchange_event(payload)
                if public is not None:
                    yield f"data: {public}\n\n"
        finally:
            hub.unsubscribe(queue)

    return StreamingResponse(events(), media_type="text/event-stream",
                             headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"})
