"""交易所 API：行情与盘口、下单撮合生成现货订单、撤单、权限、K 线、公开推送去除身份。"""

import json

from app.live import hub
from app.routers.exchange import public_exchange_event
from conftest import login


def test_market_data(anon):
    data = anon.get("/api/exchange/contracts").json()
    symbols = {c["symbol"] for c in data["items"]}
    assert {"SPORT", "GALA", "MATH1", "CET", "MERCH"} <= symbols
    sport = next(c for c in data["items"] if c["best_bid"] is not None and c["best_ask"] is not None)
    assert sport["best_bid"] < sport["best_ask"] and len(sport["spark"]) > 5
    d = anon.get(f"/api/exchange/contracts/{sport['symbol'].lower()}").json()
    assert d["book"]["bids"][0]["price"] == sport["best_bid"] and len(d["trades"]) > 10
    assert d["my_orders"] == [] and d["settlements"]
    k = anon.get(f"/api/exchange/contracts/{sport['symbol']}/candles", params={"interval": "1h"}).json()
    assert len(k) > 20 and all(c["low"] <= c["open"] <= c["high"] for c in k)
    assert anon.get("/api/exchange/contracts/NOPE").status_code == 404


def test_order_flow(anon, lin, client_factory):
    assert anon.post("/api/exchange/orders", json={"symbol": "GALA", "side": "BUY", "qty": 1, "price": 30}).status_code == 401
    d = lin.get("/api/exchange/contracts/GALA").json()
    ask = d["book"]["asks"][0]["price"]
    before = lin.get("/api/auth/me").json()["spendable_points"]
    # 以高于卖一的限价买入 1 张：按卖一价成交，差额退回，生成待交付的现货订单
    r = lin.post("/api/exchange/orders", json={"symbol": "GALA", "side": "BUY", "order_type": "LIMIT", "price": ask + 1, "qty": 1})
    assert r.status_code == 200, r.text
    o = r.json()
    assert o["status"] == "FILLED" and o["fills"][0]["price"] == ask
    assert lin.get("/api/auth/me").json()["spendable_points"] == before - ask
    order = lin.get(f"/api/orders/{o['fills'][0]['order_id']}").json()
    assert order["origin"] == "SPOT" and order["status"] == "PENDING_DELIVERY"

    # 远离盘口的限价买单挂在盘口，撤单后冻结退回
    bid = d["limit_down"]
    o = lin.post("/api/exchange/orders", json={"symbol": "GALA", "side": "BUY", "price": bid, "qty": 2}).json()
    assert o["status"] == "NEW"
    assert any(x["ex_order_id"] == o["ex_order_id"] for x in lin.get("/api/me/exchange/orders?status=open").json())
    chen = login(client_factory[0](), "23370003")
    r = chen.post(f"/api/exchange/orders/{o['ex_order_id']}/cancel")
    assert r.status_code == 400 and "自己" in r.json()["detail"]
    assert lin.post(f"/api/exchange/orders/{o['ex_order_id']}/cancel").json()["status"] == "CANCELED"
    assert lin.get("/api/auth/me").json()["spendable_points"] == before - ask

    r = lin.post("/api/exchange/orders", json={"symbol": "GALA", "side": "BUY", "price": d["limit_up"] + 1, "qty": 1})
    assert r.status_code == 400 and "涨跌停" in r.json()["detail"]
    r = lin.post("/api/exchange/orders", json={"symbol": "GALA", "side": "BUY", "order_type": "LIMIT", "qty": 1})
    assert r.status_code == 400


def test_admin_halt(admin, lin):
    cid = lin.get("/api/exchange/contracts/CET").json()["contract_id"]
    assert lin.post(f"/api/admin/exchange/contracts/{cid}/status", json={"status": "HALTED"}).status_code == 403
    assert admin.post(f"/api/admin/exchange/contracts/{cid}/status", json={"status": "HALTED"}).json()["status"] == "HALTED"
    r = lin.post("/api/exchange/orders", json={"symbol": "CET", "side": "SELL", "order_type": "MARKET", "qty": 1})
    assert r.status_code == 400 and "不可交易" in r.json()["detail"]
    assert admin.post(f"/api/admin/exchange/contracts/{cid}/status", json={"status": "TRADING"}).json()["status"] == "TRADING"


def test_public_event_strips_identity():
    raw = json.dumps({"table": "ex_order", "op": "INSERT", "txid": 1,
                      "row": {"ex_order_id": 3, "contract_id": 2, "user_id": 9, "side": "BUY", "price": 30, "status": "NEW"}})
    out = json.loads(public_exchange_event(raw))
    assert "user_id" not in out["row"] and out["row"]["price"] == 30
    assert public_exchange_event(json.dumps({"table": "balance_ledger", "row": {}})) is None


def test_exchange_stream_pushes_trades(anon, lin):
    assert hub.listening.wait(5)
    ask = lin.get("/api/exchange/contracts/MERCH").json()["book"]["asks"][0]["price"]
    with anon.stream("GET", "/api/exchange/stream") as resp:
        lin.post("/api/exchange/orders", json={"symbol": "MERCH", "side": "BUY", "order_type": "MARKET", "qty": 1})
        for line in resp.iter_lines():
            if line.startswith("data: "):
                e = json.loads(line[6:])
                if e["table"] == "ex_trade":
                    assert e["row"]["price"] == ask and "user_id" not in e["row"]
                    break
