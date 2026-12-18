"""交易所（现货）：行情、盘口、K 线、逐笔成交、下单 / 撤单、我的委托、公开行情推送。

撮合、冻结、成交生成订单全部在数据库存储过程（db/12_exchange.sql）中完成，这里只负责参数绑定与权限。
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
    data["server_time"] = fetch_value("SELECT clock_timestamp()")
    data["my_orders"] = []
    data["my_spendable_points"] = None
    if user:
        data["my_orders"] = fetch_all(
            "SELECT * FROM hxy.v_ex_orders WHERE user_id = %s AND contract_id = %s "
            "ORDER BY (status IN ('NEW', 'PARTIAL')) DESC, ex_order_id DESC LIMIT 30", (user["user_id"], cid))
        data["my_spendable_points"] = fetch_value(
            "SELECT balance_points FROM hxy.point_account WHERE owner_type = 'USER' AND user_id = %s",
            (user["user_id"],))
    return data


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


@router.post("/admin/exchange/contracts/{contract_id}/status")
def set_contract_status(contract_id: int, body: ContractStatusIn, admin=Depends(admin_user)):
    fetch_value("SELECT hxy.ex_set_contract_status(%s, %s, %s)", (admin["user_id"], contract_id, body.status))
    return fetch_one("SELECT * FROM hxy.v_ex_ticker WHERE contract_id = %s", (contract_id,))


# ---------------------------------------------------------------- 公开行情推送
# 只转发交易所相关的变化，并去掉下单人身份：成交（价格、数量、方向）、盘口变动信号、合约状态 / 结算价。
def public_exchange_event(payload: str) -> str | None:
    try:
        event = json.loads(payload)
    except ValueError:
        return None
    table, row = event.get("table"), event.get("row") or {}
    if table == "ex_trade":
        out = {k: row.get(k) for k in ("ex_trade_id", "contract_id", "price", "qty", "taker_side", "executed_at")}
    elif table == "ex_order":
        out = {k: row.get(k) for k in ("contract_id", "side", "price", "status")}
    elif table == "ex_contract":
        out = {k: row.get(k) for k in ("contract_id", "symbol", "status", "prev_settle_price", "next_settle_at")}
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
