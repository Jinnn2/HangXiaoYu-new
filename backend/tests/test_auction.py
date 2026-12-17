"""拍卖 API：发起、出价与冻结、权限、保留价保密、结拍生成订单、单场拍卖的公开推送。"""

import json
import os

import psycopg

from app.live import hub
from app.routers.auctions import public_auction_event
from conftest import login


def _expire(auction_id):
    """模拟拍卖时间已过：整体提前开始与结束时间（测试专用，临时关闭状态机触发器）。"""
    with psycopg.connect(os.environ["HXY_DATABASE_URL"]) as conn:
        conn.execute("ALTER TABLE hxy.auction DISABLE TRIGGER auction_state_machine")
        conn.execute("UPDATE hxy.auction SET starts_at = starts_at - interval '1 day', "
                     "original_ends_at = original_ends_at - interval '1 day', "
                     "ends_at = ends_at - interval '1 day', created_at = created_at - interval '1 day' "
                     "WHERE auction_id = %s", (auction_id,))
        conn.execute("ALTER TABLE hxy.auction ENABLE TRIGGER auction_state_machine")


def _new_auction(wang, title, **rule):
    cats = wang.get("/api/categories").json()
    lid = wang.post("/api/listings", json={
        "category_id": cats[0]["category_id"], "title": title, "condition_level": 4,
        "original_price_points": 300, "current_price_points": 150}).json()["listing_id"]
    body = {"start_price": 50, "min_increment": 10, "duration_minutes": 30, **rule}
    r = wang.post(f"/api/listings/{lid}/auction", json=body)
    assert r.status_code == 200, r.text
    return r.json()


def test_auction_bidding_flow(anon, lin, wang, client_factory):
    a = _new_auction(wang, "拍卖流程测试", reserve_price=80)
    aid = a["auction_id"]
    assert a["phase"] == "LIVE" and a["is_seller"] and a["reserve_price_points"] == 80
    # 保留价不公开：其他人只看到"设有保留价、是否已达到"
    pub = anon.get(f"/api/auctions/{aid}").json()
    assert "reserve_price_points" not in pub and pub["has_reserve"] and not pub["reserve_met"]
    assert any(x["auction_id"] == aid for x in anon.get("/api/auctions").json()["items"])

    assert anon.post(f"/api/auctions/{aid}/bids", json={"amount": 50}).status_code == 401
    r = wang.post(f"/api/auctions/{aid}/bids", json={"amount": 50})
    assert r.status_code == 400 and "卖家" in r.json()["detail"]
    r = lin.post(f"/api/auctions/{aid}/bids", json={"amount": 49})
    assert r.status_code == 400 and "至少为 50" in r.json()["detail"]

    before = lin.get("/api/auth/me").json()
    d = lin.post(f"/api/auctions/{aid}/bids", json={"amount": 60}).json()
    assert d["my_leading"] and d["current_price_points"] == 60 and d["next_min_bid_points"] == 70
    after = lin.get("/api/auth/me").json()
    assert after["spendable_points"] == before["spendable_points"] - 60
    assert after["frozen_points"] == before["frozen_points"] + 60

    chen = login(client_factory[0](), "23370003")
    d = chen.post(f"/api/auctions/{aid}/bids", json={"amount": 90}).json()
    assert d["reserve_met"] and d["bid_count"] == 2
    assert lin.get("/api/auth/me").json()["spendable_points"] == before["spendable_points"]  # 被超越即退回
    ledger = lin.get("/api/me/ledger").json()
    items = ledger if isinstance(ledger, list) else ledger["items"]
    assert any(i["event_type"] == "BID_RELEASE" and i["listing_title"] == "拍卖流程测试" for i in items)

    r = wang.post(f"/api/auctions/{aid}/cancel")
    assert r.status_code == 400 and "已有人出价" in r.json()["detail"]
    mine = chen.get("/api/me/auctions").json()
    assert any(x["auction_id"] == aid and x["my_max_bid_points"] == 90 for x in mine["bidding"])

    # 结拍：成交生成拍卖订单，之后与一口价订单同样交付、确认收货
    _expire(aid)
    with psycopg.connect(os.environ["HXY_DATABASE_URL"], autocommit=True) as conn:
        assert conn.execute("SELECT hxy.close_due_auctions()").fetchone()[0] == 1
    d = anon.get(f"/api/auctions/{aid}").json()
    assert d["status"] == "SOLD" and d["leading_bidder_name"] == "陈同学"
    order = chen.get(f"/api/orders/{d['order_id']}").json()
    assert order["origin"] == "AUCTION" and order["status"] == "PENDING_DELIVERY"
    assert order["price_snapshot_points"] == 90
    assert wang.post(f"/api/orders/{d['order_id']}/deliver").status_code == 200
    assert chen.post(f"/api/orders/{d['order_id']}/confirm").status_code == 200


def test_cancel_and_invalid_rules(wang, lin):
    r = wang.post("/api/listings/999999/auction", json={"start_price": 10, "min_increment": 1, "duration_minutes": 5})
    assert r.status_code == 400
    a = _new_auction(wang, "撤销测试")
    r = lin.post(f"/api/auctions/{a['auction_id']}/cancel")
    assert r.status_code == 400 and "只有卖家" in r.json()["detail"]
    d = wang.post(f"/api/auctions/{a['auction_id']}/cancel").json()
    assert d["status"] == "CANCELED"
    assert wang.get(f"/api/listings/{a['listing_id']}").json()["status"] == "OFF_SHELF"
    cats = wang.get("/api/categories").json()
    lid = wang.post("/api/listings", json={"category_id": cats[0]["category_id"], "title": "规则测试", "condition_level": 4,
                                            "current_price_points": 10}).json()["listing_id"]
    r = wang.post(f"/api/listings/{lid}/auction", json={"start_price": 50, "min_increment": 5,
                                                         "reserve_price": 40, "duration_minutes": 5})
    assert r.status_code == 400 and "保留价" in r.json()["detail"]
    d = wang.post(f"/api/listings/{lid}/auction", json={"start_price": 50, "min_increment": 5,
                                                         "duration_minutes": 5, "starts_in_minutes": 10}).json()
    assert d["phase"] == "UPCOMING"
    assert any(x["auction_id"] == d["auction_id"]
               for x in wang.get("/api/auctions", params={"phase": "upcoming"}).json()["items"])


def test_public_auction_event_filter():
    """单场拍卖的公开推送只转发这一场的事件，并去掉保留价。"""
    raw = json.dumps({"table": "auction", "op": "UPDATE", "txid": 1,
                      "row": {"auction_id": 7, "status": "OPEN", "reserve_price_points": 999, "ends_at": "x"}})
    out = json.loads(public_auction_event(raw, 7))
    assert out["row"]["ends_at"] == "x" and "reserve_price_points" not in out["row"]
    assert public_auction_event(raw, 8) is None
    ledger = json.dumps({"table": "balance_ledger", "op": "INSERT", "row": {"auction_id": 7}})
    assert public_auction_event(ledger, 7) is None


def test_auction_stream_pushes_bids(anon, lin, wang):
    a = _new_auction(wang, "推送测试")
    aid = a["auction_id"]
    assert hub.listening.wait(5)
    with anon.stream("GET", f"/api/auctions/{aid}/stream") as resp:
        assert resp.status_code == 200
        lin.post(f"/api/auctions/{aid}/bids", json={"amount": 55})
        seen = []
        for line in resp.iter_lines():
            if line.startswith("data: "):
                seen.append(json.loads(line[6:]))
                if any(e["table"] == "auction_bid" and e["row"]["amount_points"] == 55 for e in seen):
                    break
    assert all(e["row"]["auction_id"] == aid for e in seen)
