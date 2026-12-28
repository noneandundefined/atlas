"""HTTP integration checks for the isolated Walt OAuth + MCP emulator."""

from copy import deepcopy
from decimal import Decimal
from urllib.request import urlopen
import json
import time


def fixture(**options):
    settings = dict(native_wallet=True, empty_positions=True, available='120.25')
    settings.update(options)
    with urlopen("http://emulator:8090/walt/test", json.dumps(settings).encode(), timeout=5) as response:
        return json.load(response)


def eventually(read, check, label):
    deadline = time.monotonic() + 35
    while time.monotonic() < deadline:
        value = read()
        if check(value):
            return value
        time.sleep(0.3)
    raise AssertionError(label)


def check_sizing(trade, side):
    check = trade["review"]["check"]
    args = check["arguments"]
    assert args["leverage"] == 1 and args["side"] == side
    assert trade["proposal"]["amount"] == args["margin"]
    assert Decimal(check["available_usdt"]) == Decimal("120.25")
    assert 0 < Decimal(args["margin"]) <= Decimal("12.025")
    assert 0 < Decimal(check["loss_at_stop_usdc"]) <= Decimal(check["risk_budget_usdc"]) <= Decimal("120.25") / 400
    price, sl, tp = map(Decimal, (args["price"], args["stopLoss"], args["takeProfit"]))
    assert (sl < price < tp) if side == "long" else (sl > price > tp)
    assert tp - price == 3 * (price - sl)
    assert sl % Decimal("0.1") == tp % Decimal("0.1") == 0


def check_signal_filters(post, sql):
    # All four trends pass the old EMA/RSI rule. Only two have a fresh, clean breakout.
    for symbol, side in (("ETH-USDC", "long"), ("AVAX-USDC", "short"),
                         ("XAU-USDC", None), ("AAPL-USDC", None)):
        result = eventually(lambda: post("/market/signal", {"symbol": symbol}),
                            lambda r: "decision" in r, "Fresh decision " + symbol)
        decision = result["decision"]
        assert decision["version"] == 2
        indicators = decision["indicators"]
        if side == "short":
            assert indicators["trend"] == -1 and indicators["rsi_bps"] <= 4500
        else:
            assert indicators["trend"] == 1 and indicators["rsi_bps"] >= 5500
        if side:
            assert decision["status"] == "candidate" and decision["levels"]["side"] == side
            assert decision["levels"]["entry"] == result["snapshot"]["candles"][-1][4]
        else:
            assert decision["status"] == "no_signal" and "levels" not in decision
    assert sql("SELECT count(*) FROM market_signals WHERE symbol IN ('XAU-USDC','AAPL-USDC')") == "0"
    print("Walt: fresh long and short setups, rejected wick and repeated breakout OK", flush=True)


def check_signal_alerts(get, sql):
    count = "SELECT count(*) FROM notifications WHERE kind='signal'"
    eventually(lambda: sql(count), lambda n: n == "2", "Both new signals queued")
    eventually(lambda: sql(count + " AND delivery='demo' AND receipt=91234"), lambda n: n == "2",
               "Confirmed signals delivered to the Telegram emulator")
    assert all(not item["expired"] for item in get("/market/signals")["items"])

    def repeat(minutes, expected):
        key = sql("INSERT INTO market_signals(symbol,data,expires_at) "
                  f"SELECT symbol,data,now()+interval '{minutes} minutes' FROM market_signals "
                  "WHERE symbol='ETH-USDC' ORDER BY id LIMIT 1 RETURNING id")
        assert key.isdigit()
        eventually(lambda: sql(f"SELECT notified FROM market_signals WHERE id={key}"),
                   lambda v: v == "t", "Repeat processed")
        assert sql(count + f" AND target='signal_{key}'") == expected

    # Check the symbol cooldown independently of the shorter global window.
    sql("UPDATE notifications SET created_at=now()-interval '61 minutes' WHERE kind='signal'")
    repeat(10, "0")
    sql("UPDATE notifications SET created_at=now()-interval '7 hours' WHERE kind='signal'")
    repeat(11, "1")
    sql("UPDATE notifications SET created_at=now()-interval '7 hours' WHERE kind='signal'")
    sql("INSERT INTO notifications(kind,summary,target,delivery) "
        "SELECT 'signal','Demo','signal_demo_'||n,'internal' FROM generate_series(1,2) n")
    repeat(12, "1")
    assert sql(count + " AND created_at>now()-interval '1 hour'") == "3"
    sql("UPDATE notifications SET created_at=now()-interval '7 hours' WHERE kind='signal' "
        "AND target NOT LIKE 'signal_demo_%'")
    sql("INSERT INTO notifications(kind,summary,target,delivery) VALUES('signal','Demo','signal_demo_3','internal')")
    repeat(13, "0")

    key = sql("INSERT INTO market_signals(symbol,data,expires_at,notified) "
              "SELECT symbol,jsonb_set(data,'{decision,version}','1'),now()+interval '14 minutes',true "
              "FROM market_signals WHERE symbol='ETH-USDC' ORDER BY id LIMIT 1 RETURNING id")
    assert key.isdigit()
    assert next(item for item in get("/market/signals")["items"] if item["id"] == key)["expired"]
    sql(f"INSERT INTO notifications(kind,summary,target) VALUES('signal','Demo','signal_{key}')")
    eventually(lambda: sql(f"SELECT delivery FROM notifications WHERE target='signal_{key}'"),
               lambda v: v == "internal", "Old decision not delivered")
    print("Walt: per-side cooldown, rolling hourly cap and old decisions OK", flush=True)


def check_lost_breakout(get, sql):
    def rescan(expected):
        sql("UPDATE market_contracts SET requested_at=now() WHERE symbol='ETH-USDC'")
        eventually(lambda: sql("SELECT analysis#>>'{decision,reason}' FROM market_contracts "
                               "WHERE symbol='ETH-USDC' AND requested_at IS NULL"),
                   lambda reason: reason == expected, "New quote: " + expected)

    # Same closed candles, but the live quote has moved back below the resistance.
    fixture(lost_breakout=True)
    rescan("price_moved")
    result = get("/market/asset?symbol=ETH-USDC")["analysis"]["decision"]
    assert result["status"] == "no_signal" and "levels" not in result
    affected = [row for row in get("/market/signals")["items"] if row["symbol"] == "ETH-USDC"]
    assert affected and all(row["expired"] for row in affected)
    fixture()
    rescan("trend_confirmed")
    print("Walt: failed breakout invalidates active cards on the same candle OK", flush=True)


def run(call, sql):
    assert sql("SELECT demo FROM installation") == "t"

    def get(path):
        return call("GET", path)

    def post(path, body, status=200, mini=True):
        return call("POST", path, body, status=status, mini=mini)

    def wait_trade(key, expected):
        def read():
            items = get("/trades?request_id=" + key)["items"]
            assert len(items) == 1
            if items[0]["state"] in {"rejected", "expired", "changed", "failed", "cancelled"}:
                assert items[0]["state"] == expected, (expected, items[0]["state"])
            return items[0]

        return eventually(read, lambda item: item["state"] == expected, "Order state " + expected)

    post("/walt/connect", {"trade": False, "url": "http://invalid.test"}, 400)
    post("/walt/connect", {"trade": False})
    eventually(lambda: get("/market/contracts"), lambda r: len(r["items"]) >= 2, "Read-only Walt login")
    order = dict(request_id="market-order-0001", symbol="ETH-USDC", side="long")
    post("/trades/preview", order, 409)
    post("/walt/connect", {"trade": True}, mini=False)
    post("/walt/connect", {"trade": True}, 409)
    markets = eventually(
        lambda: get("/market/contracts"),
        lambda r: len(r["items"]) >= 2 and all(m["scanned_at"] for m in r["items"]),
        "All-market scan without favorites",
    )
    assert markets["demo"] and not any(m["favorite"] for m in markets["items"])
    assert {m["symbol"] for m in markets["items"]} >= {"ETH-USDC", "AVAX-USDC", "XAU-USDC", "AAPL-USDC"}
    assert [m["quote"]["rate"] for m in markets["items"] if m["symbol"] == order["symbol"]] == ["3000"]
    assert "fixture_" not in json.dumps(get("/walt/status"))
    assert get("/walt/account")["accounts"][0]["currency"] == "USDT"
    stats = get("/trades/analytics")
    assert stats["closed"] == 4 and stats["positive"] == 1 and stats["negative"] == 2
    assert stats["unknown"] == 1 and Decimal(stats["known_net"]) == Decimal("0.063")
    assert len(stats["daily"]) == 4 and stats["repeated_losses"][0]["losses"] == 2
    post("/market/favorite", {"symbol": order["symbol"], "enabled": True})
    assert get("/market/favorites")["items"][0]["symbol"] == order["symbol"]
    asset = get("/market/asset?symbol=ETH-USDC")
    assert len(asset["analysis"]["snapshot"]["candles"]) >= 40 and asset["favorite"]
    assert asset["analysis"]["demo"] and isinstance(asset["news"], list)
    assert get("/market/asset?symbol=ETH-USDC")["cache_hit"]
    post("/market/signal", {"symbol": "../ETH"}, 400)
    check_signal_filters(post, sql)
    analysis = post("/market/analyze", {"symbol": "ETH-USDC"})
    assert analysis["commentary"] and post("/market/analyze", {"symbol": "ETH-USDC"}) == analysis
    signals = eventually(lambda: get("/market/signals"), lambda r: r["items"], "Signal")
    assert signals["items"][0]["data"]["source"].startswith("https://walt.io/")
    check_signal_alerts(get, sql)
    check_lost_breakout(get, sql)
    post("/trades/preview", dict(order, amount=1.20), 400)
    post("/trades/preview", dict(order, leverage=0), 400)
    post("/trades/preview", dict(order, amount="1.000000001"), 400)
    post("/trades/preview", dict(order, side="buy"), 400)
    post("/trades/preview", dict(order, stop_loss="3100"), 400)
    post("/trades/preview", dict(order, amount="10", leverage=2, stop_loss="2900", take_profit="3300"), 400)
    assert fixture(available="0.50")["executions"] == 0
    invalid = dict(order, request_id="market-order-0002")
    post("/trades/preview", invalid)
    wait_trade(invalid["request_id"], "rejected")

    assert fixture()["executions"] == 0
    cancelled = dict(order, request_id="market-order-0004", side="short")
    post("/trades/preview", cancelled)
    short = wait_trade(cancelled["request_id"], "review")
    check_sizing(short, "short")
    post("/trades/cancel", {"request_id": cancelled["request_id"]})
    wait_trade(cancelled["request_id"], "cancelled")

    stale = dict(order, request_id="market-order-0003")
    post("/trades/preview", stale)
    current = wait_trade(stale["request_id"], "review")
    sql("UPDATE market_trades SET expires_at=now()-interval '1 second' WHERE request_id='market-order-0003'")
    post("/trades/confirm", dict(request_id=stale["request_id"], review=current["review"]), 409)
    assert sql("SELECT count(*) FROM market_trades WHERE submitted_at IS NOT NULL") == "0"
    eventually(lambda: sql("SELECT state FROM market_trades WHERE request_id='market-order-0003'"),
               lambda state: state == "expired", "Expired order")

    assert fixture()["executions"] == 0
    volatile = dict(order, request_id="market-order-0005")
    post("/trades/preview", volatile)
    old = wait_trade(volatile["request_id"], "review")
    fixture(price="3001")
    decision = dict(request_id=volatile["request_id"], review=old["review"])
    post("/trades/confirm", decision)
    wait_trade(volatile["request_id"], "changed")
    post("/trades/confirm", decision, 409)

    assert fixture()["executions"] == 0
    reduced = dict(order, request_id="market-order-0006")
    post("/trades/preview", reduced, mini=False)
    old = wait_trade(reduced["request_id"], "review")
    fixture(available="90")
    post("/trades/confirm", dict(request_id=reduced["request_id"], review=old["review"]), mini=False)
    wait_trade(reduced["request_id"], "changed")
    assert fixture(app=True)["executions"] == 0

    first = post("/trades/preview", order)
    assert first["id"] == post("/trades/preview", order)["id"]
    post("/trades/preview", dict(order, side="short"), 409)
    pending = wait_trade(order["request_id"], "waiting_walt")
    assert pending["review"] is None
    post("/trades/confirm", dict(request_id=order["request_id"], review={}), 409)
    assert fixture(app=True, app_status="confirmed")["executions"] == 0
    trade = wait_trade(order["request_id"], "review")
    assert fixture()["executions"] == 0
    check_sizing(trade, "long")
    assert post("/trades/preview", order)["id"] == trade["id"]
    assert "confirmationToken" not in json.dumps(trade) and "fixture_" not in json.dumps(trade)
    approval = dict(request_id=order["request_id"], review=trade["review"])
    modified = deepcopy(approval)
    modified["review"]["check"]["arguments"]["margin"] = "1.25"
    post("/trades/confirm", modified, 409, mini=False)
    assert sql("SELECT count(*) FROM market_trades WHERE submitted_at IS NOT NULL") == "0"
    post("/trades/confirm", approval, mini=False)
    post("/trades/confirm", approval, 409)
    settled = wait_trade(order["request_id"], "filled")
    assert settled["protection"] is True
    assert settled["receipt"]["order"]["order_id"] == settled["order_id"]
    assert fixture()["executions"] == 1
    assert sql("SELECT count(*) FROM market_trades WHERE submitted_at IS NOT NULL") == "1"
    assert get("/trades/analytics")["open"] == 1
    post("/market/favorite", {"symbol": order["symbol"], "enabled": False})
    assert not get("/market/favorites")["items"]

    ledger = dict(request_id="capital-log-0001", currency="USDT", capital="100", target="1000",
                  infrastructure="1.25")
    assert post("/goals/record", ledger) == post("/goals/record", ledger)
    post("/goals/record", dict(ledger, capital="99"), 409)
    post("/goals/record", dict(ledger, request_id="capital-log-0002", capital="101.12345678"))
    history = get("/goals")["items"]
    assert history[0]["income"] is None and Decimal(history[0]["change"]) == Decimal("1.12345678")
    post("/walt/disconnect", {})
    assert get("/walt/status")["state"] == "disconnected"
