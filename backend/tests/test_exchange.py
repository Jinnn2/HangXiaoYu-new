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
    # （种子行情是随机走出来的，卖一可能正好在涨停价上，所以限价封顶在涨停价）
    r = lin.post("/api/exchange/orders", json={"symbol": "GALA", "side": "BUY", "order_type": "LIMIT", "price": min(ask + 1, d["limit_up"]), "qty": 1})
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


def test_futures_flow(anon, lin):
    items = anon.get("/api/exchange/contracts").json()["items"]
    futures = {c["symbol"]: c for c in items if c["kind"] == "FUTURES"}
    assert {"SPORT-2704", "GALA-2709", "CET-2706", "GOWN-2706", "MERCH-2701"} <= set(futures)
    assert sum(c["open_interest"] for c in futures.values()) > 0
    d = anon.get("/api/exchange/contracts/SPORT-2704").json()
    assert d["delivery_at"] and d["initial_margin_pct"] == 20 and d["my_position"] is None
    assert all(f["net_points"] == 0 for f in d["settlement_flows"])  # 每次盯市划转合计为 0

    d = lin.get("/api/exchange/contracts/SPORT-2704").json()
    ask = d["book"]["asks"][0]["price"]
    before_net = (d["my_position"] or {}).get("net_qty", 0)
    before_points = lin.get("/api/auth/me").json()["spendable_points"]
    r = lin.post("/api/exchange/orders", json={"symbol": "SPORT-2704", "side": "BUY", "price": ask, "qty": 1})
    assert r.status_code == 200, r.text
    o = r.json()
    assert o["status"] == "FILLED" and o["fills"][0]["order_id"] is None  # 期货成交不生成实物订单
    me = lin.get("/api/me/exchange/positions").json()
    pos = next(p for p in me["positions"] if p["symbol"] == "SPORT-2704")
    assert pos["net_qty"] == before_net + 1
    assert me["margin"]["margin_points"] == me["margin"]["need_points"] > 0
    # 只调整保证金占用（开仓补足、减仓退回），不支付全款
    spent = before_points - lin.get("/api/auth/me").json()["spendable_points"]
    assert abs(spent) < ask


def test_futures_event_is_public():
    out = json.loads(public_exchange_event(json.dumps({
        "table": "ex_settlement", "op": "INSERT", "txid": 1,
        "row": {"settlement_id": 9, "contract_id": 3, "price": 50, "volume": 4, "settled_at": "x"}})))
    assert out["row"]["price"] == 50
    assert public_exchange_event(json.dumps({"table": "ex_position", "op": "UPDATE",
                                             "row": {"user_id": 5, "net_qty": 3}})) is None


def test_dashboard_assets(lin):
    a = lin.get("/api/me/dashboard").json()["assets"]
    parts = ("available_points", "escrow_points", "auction_hold_points", "spot_hold_points", "margin_points", "unsettled_pnl")
    assert a["total_points"] == sum(a[k] for k in parts)
    assert a["available_points"] == lin.get("/api/auth/me").json()["spendable_points"]


def test_overview_assets_and_bridges(anon, lin):
    ov = anon.get("/api/exchange/overview").json()
    assert ov["stats"]["spot_count"] >= 5 and ov["stats"]["futures_count"] >= 5
    assert ov["recent_trades"] and ov["stats"]["insurance_points"] > 0
    assert anon.get("/api/me/assets").status_code == 401
    a = lin.get("/api/me/assets").json()
    assert a["total_points"] >= a["available_points"]
    # 市场 → 交易所：教材商品带 MATH1 参考价；交易所 → 市场：MATH1 给出在售件数与最低价
    items = anon.get("/api/listings", params={"q": "高等数学", "page_size": 60}).json()["items"]
    refs = [i["exchange_ref"] for i in items if i["exchange_ref"]]
    assert refs and refs[0]["spot_symbol"] == "MATH1"
    m = anon.get("/api/exchange/contracts/MATH1").json()["market_ref"]
    assert m is None or m["on_sale_count"] >= 1
