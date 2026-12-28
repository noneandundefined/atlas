"""Synthetic Binance Spot wire format. No credentials or upstream traffic."""
from datetime import datetime, timezone
from decimal import Decimal
import os
import time
from urllib.parse import urlsplit, parse_qs

NOW = int(datetime(2026, 12, 23, 18, 30, tzinfo=timezone.utc).timestamp()) * 1000
WIDTH = {"15m": 900000, "1h": 3600000, "4h": 14400000}
PAIR = {"BTCUSDT": 9512345, "ETHUSDT": 338866}
TEST = {"SLOWUSDT", "FLATUSDT", "DOWNUSDT", "UPUSDT", "HALTUSDT", "GAPUSDT", "BADUSDT", "DUPUSDT", "LOSSUSDT",
        "STALEUSDT", "MISSUSDT", "SHORTUSDT", "CONFLICTUSDT", "OFFLINEUSDT", "OUTAGEUSDT"}
outage_checks = 0


def price(cents):
    return f"{Decimal(cents)/100:.8f}"


def quote(symbol, n):
    base = PAIR.get(symbol, 100000)
    if symbol == "FLATUSDT":
        return base
    if symbol == "DOWNUSDT":
        return base-50*n
    if symbol == "LOSSUSDT":
        return base+50*min(n, 41)
    if symbol == "UPUSDT":
        return base+50*n
    if symbol == "ETHUSDT":
        return base-182*n+130*((n*7) % 9)
    scale = base//10000
    pattern = (0, 4, 6, 2, 1, 7, 9, 6, 4, -1, -3, 5, 8, 3, 6, 2, 1, -3, -7, -4, 2, 6, 9, 12)
    return base+scale*(n//2+pattern[n % len(pattern)])


def candles(symbol, frame, instant=NOW):
    width = WIDTH[frame]
    start = instant-instant % width-100*width
    result = []
    for i in range(101):
        a, b = quote(symbol, i), quote(symbol, i+1)
        when = start+i*width
        wick = 0 if symbol == "FLATUSDT" else (2+i % 3)*(a//10000)
        high, low = max(a, b)+wick, min(a, b)-wick
        volume = None if symbol == "MISSUSDT" else str(i)
        result.append([when, price(a), price(high), price(low), price(b), volume, when+width-1,
                       price(i*b), i, "0", "0", "0"])
    if symbol == "GAPUSDT":
        result.pop(70)
    elif symbol == "BADUSDT":
        result[4][1] = "10.00000001"
    elif symbol in ("DUPUSDT", "CONFLICTUSDT"):
        result[100] = result[7].copy()
        if symbol == "CONFLICTUSDT":
            result[100][5] = "9"
        result.reverse()
    elif symbol == "STALEUSDT":
        result = result[:-2]
    elif symbol == "SHORTUSDT":
        result = result[-18:]
    return result


def handle(server):
    global outage_checks
    request = urlsplit(server.path)
    endpoint = request.path.removeprefix("/market/api/v3/")
    args = parse_qs(request.query)
    frame_id = args.get("frame", ["0"])[0]
    if not frame_id.isdigit() or len(frame_id)>10:
        return server.reply({"code": -1100}, 400)
    frame_id = int(frame_id)
    instant = NOW+frame_id*15000
    if endpoint == "time":
        return server.reply({"serverTime": instant})
    symbol = args.get("symbol", [""])[0]
    if symbol not in PAIR and not (os.getenv("ATLAS_TEST_UPLOADS") == "1" and symbol in TEST):
        return server.reply({"code": -1121}, 400)
    if symbol == "OFFLINEUSDT":
        return server.reply({}, 503)
    if symbol == "SLOWUSDT" and endpoint == "exchangeInfo":
        time.sleep(3)
    if symbol == "OUTAGEUSDT" and endpoint == "exchangeInfo":
        outage_checks += 1
        if outage_checks > 1:
            return server.reply({}, 503)
    if endpoint == "exchangeInfo":
        return server.reply({"timezone": "UTC", "symbols": [{
            "symbol": symbol, "baseAsset": symbol[:-4], "quoteAsset": "USDT",
            "status": "HALT" if symbol == "HALTUSDT" else "TRADING", "isSpotTradingAllowed": True,
            "filters": [{"filterType": "PRICE_FILTER", "tickSize": "0.01000000"},
                        {"filterType": "LOT_SIZE", "minQty": "0.00001", "maxQty": "100", "stepSize": "0.00001"},
                        {"filterType": "NOTIONAL", "minNotional": "5", "maxNotional": "10000000"}]}]})
    if endpoint == "ticker/bookTicker" and symbol != "MISSUSDT":
        mid = quote(symbol, 100)
        if frame_id:
            mid += mid*(0, 0, 90, -180, 0)[frame_id % 5]//10000
        return server.reply({"symbol": symbol, "bidPrice": price(mid-1), "askPrice": price(mid+2),
                             "bidQty": "0.52000000", "askQty": "0.74000000"})
    frame = args.get("interval", [""])[0]
    if endpoint == "klines" and frame in WIDTH and args.get("limit") == ["101"]:
        return server.reply(candles(symbol, frame, instant))
    if endpoint == "klines" and frame in WIDTH and args.get("limit") == ["100"]:
        end = int(args["endTime"][0])
        assert end % WIDTH[frame] == WIDTH[frame]-1
        if symbol == "LOSSUSDT":
            # The controlled loss series starts at the first public candle.
            return server.reply([])
        return server.reply(candles(symbol, frame, end+1)[:100])
    return server.reply({}, 404)
