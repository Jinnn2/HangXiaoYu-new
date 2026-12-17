"""实时通知：数据库 NOTIFY 的内容与顺序，以及 SSE 推送接口。"""

import json
import os
import time

import psycopg

from app.live import hub


def _buy(lin, wang, title, price):
    cats = wang.get("/api/categories").json()
    lid = wang.post("/api/listings", json={
        "category_id": cats[0]["category_id"], "title": title, "condition_level": 3,
        "original_price_points": 100, "current_price_points": price}).json()["listing_id"]
    oid = lin.post("/api/orders", json={"listing_id": lid, "expected_price": price}).json()["order_id"]
    assert lin.post(f"/api/orders/{oid}/pay").status_code == 200
    return oid


def test_notify_groups_one_transaction(lin, wang):
    """付款这一个事务产生的通知：订单状态变化、一次 PAYMENT 转移、两条流水，txid 相同且合计为 0。"""
    with psycopg.connect(os.environ["HXY_DATABASE_URL"], autocommit=True) as conn:
        conn.execute("LISTEN hxy_live")
        oid = _buy(lin, wang, "通知测试商品", 33)
        events = [json.loads(n.payload) for n in conn.notifies(timeout=3.0)]

    order_events = [e for e in events if e["table"] == "trade_order" and e["row"]["order_id"] == oid]
    assert [e["op"] for e in order_events] == ["INSERT", "UPDATE"]
    paid = order_events[1]
    assert paid["old_status"] == "PENDING_PAYMENT" and paid["row"]["status"] == "PENDING_DELIVERY"

    pay_tx = [e for e in events if e["txid"] == paid["txid"]]
    transfers = [e for e in pay_tx if e["table"] == "point_transfer"]
    legs = [e for e in pay_tx if e["table"] == "balance_ledger"]
    assert len(transfers) == 1 and transfers[0]["row"]["event_type"] == "PAYMENT"
    assert len(legs) == 2 and sum(e["row"]["delta_points"] for e in legs) == 0
    assert all("password_hash" not in e["row"] and "description" not in e["row"] for e in events)


def test_rolled_back_transaction_sends_nothing(lin):
    """失败的付款整体回滚，不产生任何通知。"""
    with psycopg.connect(os.environ["HXY_DATABASE_URL"], autocommit=True) as conn:
        conn.execute("LISTEN hxy_live")
        assert lin.post("/api/orders/999999/pay").status_code == 400
        assert list(conn.notifies(timeout=1.0)) == []


def test_live_stream_requires_admin(anon, lin):
    assert anon.get("/api/live/stream").status_code == 401
    assert lin.get("/api/live/stream").status_code == 403


def test_live_stream_pushes_events(admin, lin, wang):
    assert hub.listening.wait(5), "后端未能执行 LISTEN"
    with admin.stream("GET", "/api/live/stream") as r:
        assert r.headers["content-type"].startswith("text/event-stream")
        oid = _buy(lin, wang, "推送测试商品", 21)
        deadline = time.monotonic() + 20
        found = False
        for line in r.iter_lines():
            if line.startswith("data: "):
                e = json.loads(line[6:])
                if e["table"] == "trade_order" and e["row"]["order_id"] == oid and e["op"] == "UPDATE":
                    found = True
                    break
            if time.monotonic() > deadline:
                break
    assert found, "SSE 未推送付款事件"
