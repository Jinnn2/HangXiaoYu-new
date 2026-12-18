"""拍卖：拍卖大厅、详情与出价记录、发起 / 撤销拍卖、出价、单场拍卖的实时推送。

出价、结拍、冻结与退回全部在数据库存储过程（db/11_auction.sql）中完成，这里只负责参数绑定与权限。
"""

from __future__ import annotations

import asyncio
import json
from typing import Literal, Optional

from fastapi import APIRouter, Depends, Query, Request
from fastapi.responses import StreamingResponse
from pydantic import BaseModel, Field

from .exchange import ex_refs
from ..db import BusinessError, fetch_all, fetch_one, fetch_value
from ..deps import current_user, optional_user
from ..live import hub

router = APIRouter(prefix="/api", tags=["拍卖"])

HEARTBEAT_SECONDS = 15


class AuctionIn(BaseModel):
    start_price: int = Field(gt=0)
    min_increment: int = Field(gt=0)
    reserve_price: Optional[int] = Field(default=None, gt=0)
    duration_minutes: int = Field(ge=1, le=7 * 24 * 60)
    starts_in_minutes: int = Field(default=0, ge=0, le=7 * 24 * 60)


class BidIn(BaseModel):
    amount: int = Field(gt=0)


# 大厅：进行中（快结束的在前）/ 即将开始 / 已结束（最近结束的在前）。阶段由视图按时间推出。
AUCTION_LIST_SQL = """
SELECT *, COUNT(*) OVER () AS total
  FROM hxy.v_auction_card
 WHERE (CASE %(phase)s
          WHEN 'live'     THEN phase IN ('LIVE', 'CLOSING')
          WHEN 'upcoming' THEN phase = 'UPCOMING'
          ELSE phase IN ('SOLD', 'UNSOLD')
        END)
   AND (%(q)s::text IS NULL OR title ILIKE '%%' || %(q)s || '%%')
   AND (%(category_id)s::int IS NULL OR category_id = %(category_id)s)
 ORDER BY
   CASE WHEN %(phase)s = 'live'     THEN ends_at END ASC,
   CASE WHEN %(phase)s = 'upcoming' THEN starts_at END ASC,
   closed_at DESC NULLS LAST, auction_id DESC
 LIMIT %(limit)s OFFSET %(offset)s
"""


@router.get("/auctions")
def list_auctions(
    phase: Literal["live", "upcoming", "ended"] = "live",
    q: Optional[str] = None,
    category_id: Optional[int] = None,
    page: int = Query(1, ge=1),
    page_size: int = Query(24, ge=1, le=60),
):
    rows = fetch_all(AUCTION_LIST_SQL, {
        "phase": phase, "q": q.strip() if q and q.strip() else None, "category_id": category_id,
        "limit": page_size, "offset": (page - 1) * page_size,
    })
    total = rows[0]["total"] if rows else 0
    for r in rows:
        r.pop("total")
    return {"items": rows, "total": total, "page": page, "page_size": page_size,
            "server_time": fetch_value("SELECT clock_timestamp()")}


@router.get("/auctions/stats")
def auction_stats():
    """大厅顶部的统计条。"""
    return fetch_one("""
        SELECT COUNT(*) FILTER (WHERE phase IN ('LIVE', 'CLOSING')) AS live_count,
               COUNT(*) FILTER (WHERE phase = 'UPCOMING') AS upcoming_count,
               COUNT(*) FILTER (WHERE status = 'SOLD') AS sold_count,
               COALESCE(SUM(current_price_points) FILTER (WHERE phase IN ('LIVE', 'CLOSING')), 0) AS live_value_points,
               (SELECT COUNT(*) FROM hxy.auction_bid
                 WHERE placed_at >= clock_timestamp() - INTERVAL '24 hours') AS bids_24h
          FROM hxy.v_auction_card""")


def auction_detail_data(auction_id: int, user: dict | None) -> dict:
    item = fetch_one("SELECT * FROM hxy.v_auction_card WHERE auction_id = %s", (auction_id,))
    if item is None:
        raise BusinessError("拍卖不存在", 404)
    item["bids"] = fetch_all(
        "SELECT * FROM hxy.v_auction_bids WHERE auction_id = %s ORDER BY bid_id DESC LIMIT 100",
        (auction_id,))
    item["server_time"] = fetch_value("SELECT clock_timestamp()")
    item["exchange_ref"] = ex_refs([item["listing_id"]]).get(item["listing_id"])
    item["is_seller"] = bool(user and user["user_id"] == item["seller_id"])
    item["my_leading"] = bool(user and user["user_id"] == item["leading_bidder_id"])
    item["my_spendable_points"] = None
    if user:
        item["my_spendable_points"] = fetch_value(
            "SELECT balance_points FROM hxy.point_account WHERE owner_type = 'USER' AND user_id = %s",
            (user["user_id"],))
        if item["is_seller"]:  # 保留价只给卖家本人看
            item["reserve_price_points"] = fetch_value(
                "SELECT reserve_price_points FROM hxy.auction WHERE auction_id = %s", (auction_id,))
    return item


@router.get("/auctions/{auction_id}")
def auction_detail(auction_id: int, user=Depends(optional_user)):
    return auction_detail_data(auction_id, user)


@router.post("/listings/{listing_id}/auction")
def create_auction(listing_id: int, body: AuctionIn, user=Depends(current_user)):
    auction_id = fetch_value(
        "SELECT hxy.create_auction(%s, %s, %s, %s, %s, make_interval(mins => %s), "
        "clock_timestamp() + make_interval(mins => %s))",
        (listing_id, user["user_id"], body.start_price, body.min_increment, body.reserve_price,
         body.duration_minutes, body.starts_in_minutes))
    return auction_detail_data(auction_id, user)


@router.post("/auctions/{auction_id}/cancel")
def cancel_auction(auction_id: int, user=Depends(current_user)):
    fetch_value("SELECT hxy.cancel_auction(%s, %s)", (auction_id, user["user_id"]))
    return auction_detail_data(auction_id, user)


@router.post("/auctions/{auction_id}/bids")
def place_bid(auction_id: int, body: BidIn, user=Depends(current_user)):
    bid_id = fetch_value("SELECT hxy.place_bid(%s, %s, %s)", (auction_id, user["user_id"], body.amount))
    data = auction_detail_data(auction_id, user)
    data["new_bid_id"] = bid_id
    return data


@router.get("/me/auctions")
def my_auctions(user=Depends(current_user)):
    uid = user["user_id"]
    return {
        "selling": fetch_all(
            "SELECT * FROM hxy.v_auction_card WHERE seller_id = %s ORDER BY created_at DESC", (uid,)),
        # 参与过的拍卖，附上自己的最高出价
        "bidding": fetch_all(
            "SELECT c.*, m.my_max_bid_points, m.my_bid_count FROM hxy.v_auction_card c "
            "JOIN (SELECT auction_id, max(amount_points) AS my_max_bid_points, COUNT(*) AS my_bid_count "
            "        FROM hxy.auction_bid WHERE bidder_id = %s GROUP BY auction_id) m "
            "  ON m.auction_id = c.auction_id "
            "ORDER BY (c.phase IN ('LIVE', 'CLOSING')) DESC, c.ends_at DESC", (uid,)),
    }


# ---------------------------------------------------------------- 单场拍卖的公开实时推送
# 只转发这一场拍卖的出价与状态变化，并去掉保留价等不公开字段；浏览器收到后刷新详情。
PUBLIC_AUCTION_FIELDS = ("auction_id", "status", "ends_at", "extension_count", "order_id")
PUBLIC_BID_FIELDS = ("bid_id", "auction_id", "amount_points", "placed_at", "status")


def public_auction_event(payload: str, auction_id: int) -> str | None:
    try:
        event = json.loads(payload)
    except ValueError:
        return None
    table, row = event.get("table"), event.get("row") or {}
    if table not in ("auction", "auction_bid") or row.get("auction_id") != auction_id:
        return None
    fields = PUBLIC_AUCTION_FIELDS if table == "auction" else PUBLIC_BID_FIELDS
    return json.dumps({"table": table, "op": event.get("op"), "txid": event.get("txid"),
                       "row": {k: row.get(k) for k in fields}}, ensure_ascii=False)


@router.get("/auctions/{auction_id}/stream")
async def auction_stream(auction_id: int, request: Request):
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
                public = public_auction_event(payload, auction_id)
                if public is not None:
                    yield f"data: {public}\n\n"
        finally:
            hub.unsubscribe(queue)

    return StreamingResponse(events(), media_type="text/event-stream",
                             headers={"Cache-Control": "no-cache", "X-Accel-Buffering": "no"})
