"""Isolated OAuth public client and Streamable HTTP fixture, synthetic balances only."""
from decimal import Decimal, ROUND_DOWN
from datetime import datetime, timezone
from uuid import uuid4
import base64
import hashlib
import json
import os
import secrets
import time
from urllib.parse import parse_qs

ROOT = "http://emulator:8090/walt"
READ = "perps.readonly"
TRADE = "perps.trade"
clients = set()
codes = {}
access = {}
refresh = {}
sessions = {}
calls = []
options = {}
server_demo = os.getenv("ATLAS_SERVER_WALT_DEMO") == "1"
if server_demo:
    options.update(native_wallet=True, empty_positions=True)
previews = {}
intents = {}
orders = {}
protection = {}
closed = []
stats = dict(discoveries=0, registrations=0, refreshes=0, revocations=0, executions=0)
contracts = {0: "AVAX-USDC", 1: "BTC-USDC", 2: "ETH-USDC", 3: "UP-USDC", 4: "AVAX-USDC"}
if server_demo:
    contracts.update({5: "XAU-USDC", 6: "AAPL-USDC"})
    closed.extend(dict(id=f"demo-history-{i}", contract_name="ETH-USDC", side="long",
                       status="closed", value_base="0.001", avg_entry_price="3000",
                       funding_paid_quote="-0.001", closed_at=f"2026-10-0{i+1}T00:00:00Z")
                  for i in range(4))


def available_contracts():
    if options.get("native_wallet"):
        return [0, 2, 5, 6] if server_demo else [0, 2]
    ids = [4, 2, 1] if options.get("wallet") else [1, 2]
    if options.get("extra_contract"):
        ids.append(3)
    if options.get("many_contracts"):
        ids.extend(range(5, 25))
    return ids


def latest_price(contract):
    defaults = {0: "25.00", 1: "100000", 2: "3000", 3: "3000", 4: "25.00"}
    return str(options.get("price", defaults.get(contract, "100.00")))


def contract_spec(i):
    if options.get("native_wallet"):
        spec = dict(contract_id=i, contract_name=contracts[i], base_asset=contracts[i].split("-")[0],
                    min_size_base="0.001" if i == 0 else "0.00001", min_size_quote="1",
                    max_size_quote="10000", max_leverage=10, step_size="0.000001", size_decimals=6,
                    tick_size="0.01" if i == 0 else "0.1", tpsl_buffer_pct="0.001")
        if not options.get("missing_fee"):
            spec["taker_fee_pct"] = options.get("fee", "0.0005")
        return spec
    wallet = options.get("wallet")
    spec = dict(contract_id=i, contract_name=contracts.get(i, f"FIX{i}-USDC"),
                max_leverage=options.get("max_leverage", 10),
                min_margin_quote=options.get("min_margin", "1" if wallet else "2"),
                tick_size="0.01" if i == 4 else "0.1", taker_fee_rate="0.0005")
    if wallet:
        lot = {1: "0.000001", 2: "0.00001", 4: "0.001"}.get(i, "0.0001")
        spec.update(min_size=options.get("min_size", lot), step_size=options.get("step_size", "0.000001"),
                    min_notional=options.get("min_notional", "0.10"),
                    maintenance_margin_rate=options.get("maintenance_margin_rate", "0.005"))
        if options.get("compact_market"):
            return {key: spec[key] for key in ("contract_id", "contract_name", "step_size", "tick_size", "max_leverage")}
    if options.get("alias_limits"):
        for field in ("max_leverage", "min_size", "min_margin_quote", "step_size", "min_notional",
                      "maintenance_margin_rate"):
            if field in spec:
                first, *rest = field.split("_")
                spec[first + "".join(word.title() for word in rest)] = spec.pop(field)
    if options.get("conflicting_limits"):
        spec["minSize"] = "0.080"
    return {k: v for k, v in spec.items() if v is not None}


def distance_ticks(ago):
    """Distance from the final close, measured in whole ticks before applying direction."""
    # Walking backwards keeps open/close continuous for any requested history length.
    # A rising swing gains six ticks over eight bars, then consolidates before a breakout.
    recent = (0, 5, 3, 6, 3, 5)
    if ago < len(recent):
        return recent[ago]
    waves, phase = divmod(ago - len(recent), 8)
    return 6 * waves + (8, 6, 9, 12, 10, 14, 11, 15)[phase]


def candles(args, now):
    frame = args["interval"]
    native = options.get("native_wallet")
    width = {"15m": 900000, "1h": 3600000, "4h": 14400000}.get(frame)
    if native and frame == "1m":
        width = 60000
    contract = args["contractId"]
    limit = args.get("limit", 50)
    if not width or contract not in available_contracts() or not 1 <= limit <= (200 if native else 120):
        return None
    latest = now - now % width - width
    if options.get("stale"):
        latest -= width
    if options.get("old_quote_history") and limit == 2:
        latest -= 4 * width
    close = Decimal(latest_price(contract))
    if frame == "1m" and options.get("wrong_close"):
        close *= 2
    step = Decimal("0.01" if contract in (0, 4) else "0.1")
    direction = -step if contract in (0, 4) else step
    if options.get("flat") or contract == 1:
        direction = Decimal(0)

    def mark(ago):
        # AAPL already broke resistance one candle earlier and did not retest it.
        distance = distance_ticks(ago) + (6 if contract == 6 and ago >= 2 else 0)
        return close - direction * distance

    history = []
    for i in range(limit-2, -2, -1):
        if (i == 5 and options.get("gap")) or (i == -1 and options.get("stale") and not native):
            continue
        opening = mark(i + 1)
        end = mark(i) if i >= 0 else close
        if i == -1 and native:
            end = close + step if frame == "1m" and options.get("moving_mark") else close
        elif i == -1:
            end *= 3  # Unfinished mark must never change a signal.
        # XAU breaks the level but closes well below its high.
        wick = 4 if contract == 5 and i == 0 and direction else 1
        history.append(dict(open_time_ms=latest-i*width, open=str(opening), close=str(end),
                            high=str(max(end, opening)+wick*step), low=str(min(opening, end)-step)))
    if options.get("reverse_candles"):
        history.reverse()
    if native:
        market = (2000 if frame == "1m" and options.get("wrong_market") else 1000) + contract
        return dict(market_id=market, interval=frame, candles=[
            dict(t=row["open_time_ms"] // 1000, o=row["open"], h=row["high"], l=row["low"], c=row["close"])
            for row in history])
    return dict(candles=history, interval=frame, contract_id=contract)


def tool(name, fields=None):
    properties = fields or {}
    optional = {"cursor", "statuses"}
    return {"name": name, "inputSchema": {"type": "object", "required": [k for k in properties if k not in optional],
                                           "properties": {k: {"type": v} for k, v in properties.items()}}}


def native_tools(scope):
    def schema(name, required=(), **properties):
        return dict(name=name, inputSchema=dict(type="object", required=list(required), properties={
            key: dict(type=value) if isinstance(value, str) else value for key, value in properties.items()}))

    frames = ["15m", "1h", "4h"] if options.get("no_minute") else ["1m", "15m", "1h", "4h"]
    tools = [
        schema("get_server_time"),
        schema("perps_list_contracts", symbols=dict(type="array", items=dict(type="string")), contractId="integer"),
        schema("perps_latest_rate", ["contractId"], contractId="integer"),
        schema("perps_market_overview"),
        schema("perps_candles", ["contractId", "interval"], contractId="integer",
               interval=dict(type="string", enum=frames), limit="integer"),
        schema("perps_list_positions", statuses="array", contractId="integer"),
        schema("perps_list_orders", contractId="integer", cursor="string", statuses="array", limit="integer"),
        schema("perps_trade_results", days="integer", tradesLimit="integer"),
    ]
    if scope == TRADE:
        if server_demo:
            tools.append(schema("perps_get_trading_intent", ["intentId"], intentId="string"))
        leg = dict(type="object", required=["priceQuote"], properties=dict(priceQuote=dict(type="string")))
        protection = dict(type="object", required=[], properties=dict(stopLoss=leg, takeProfit=leg))
        tools.append(schema("perps_prepare_order_place", ["contractId", "side", "type", "leverage", "amount", "price"],
                            contractId="integer", side=dict(type="string", enum=["long", "short"]),
                            type=dict(type="string", enum=["market"]), leverage="integer", amount="string",
                            price="string", autoClose=protection))
        tools.append(schema("perps_execute_operation", ["confirmationToken", "summary"],
                            confirmationToken="string", summary="string"))
    return tools


def native_summary(args):
    if set(args) != {"contractId", "side", "type", "leverage", "amount", "price", "autoClose"}:
        return None
    contract = args["contractId"]
    legs = args["autoClose"]
    if (type(contract) is not int or contract not in available_contracts() or args["type"] != "market"
            or args["side"] not in ("long", "short") or type(args["leverage"]) is not int
            or not 1 <= args["leverage"] <= 10 or not isinstance(args["amount"], str)
            or not 1 <= Decimal(args["amount"]) <= 10000 or not isinstance(args["price"], str)
            or Decimal(args["price"]) != Decimal(latest_price(contract))
            or not isinstance(legs, dict) or set(legs) != {"stopLoss", "takeProfit"}
            or any(not isinstance(leg, dict) or set(leg) != {"priceQuote"}
                   or not isinstance(leg["priceQuote"], str) for leg in legs.values())):
        return None
    target = Decimal(legs["takeProfit"]["priceQuote"])
    stop = Decimal(legs["stopLoss"]["priceQuote"])
    price = Decimal(args["price"])
    if not (stop < price < target if args["side"] == "long" else target < price < stop):
        return None
    return (f"Walt {args['side']} {contracts[contract]} {args['amount']} USDT {args['leverage']}x "
            f"at {price} USDC, TP {target}, SL {stop}")


def token(server, data):
    if data.get("grant_type") == "authorization_code":
        stats["exchanges"] = stats.get("exchanges", 0) + 1
        code = codes.pop(data.get("code"), None)
        challenge = base64.urlsafe_b64encode(hashlib.sha256(data["code_verifier"].encode()).digest()).decode().rstrip("=")
        if not code or challenge != code["code_challenge"] or any(
                data.get(k) != code[k] for k in ("client_id", "resource", "redirect_uri")):
            return server.reply({"error": "invalid_grant"}, 400)
        scope = code["scope"]
    else:
        stats["refreshes"] += 1
        if options.pop("unavailable_refresh_once", False):
            return server.reply({}, 503)
        entry = refresh.pop(data.get("refresh_token"), None)
        if (set(data) != {"client_id", "grant_type", "refresh_token"} or not entry
                or data.get("grant_type") != "refresh_token" or entry[0] != data["client_id"]
                or options.get("revoked")):
            return server.reply({"error": "invalid_grant"}, 400)
        scope = entry[1]
    bearer = "fixture_bearer_"+secrets.token_urlsafe(24)
    renewal = "fixture_refresh_"+secrets.token_urlsafe(24)
    access[bearer] = scope
    refresh[renewal] = (data["client_id"], scope)
    wrong = READ if scope == TRADE else TRADE
    return server.reply(dict(access_token=bearer, refresh_token=renewal, token_type="Bearer",
                             scope=wrong if options.get("wrong_scope") else options.get("grant", scope),
                             expires_in=1 if options.get("short") else 900))


def preview(args, now):
    capability = "fixture_confirm_"+secrets.token_urlsafe(24)
    order_id = str(uuid4())
    expires = now+(-1000 if options.get("expired") else 90000)
    summary = dict(args, price="0") if options.get("mismatch") else args
    if options.get("native_wallet"):
        summary = native_summary(args)
        if not summary:
            return None
    previews[capability] = (args, order_id, expires, summary if options.get("native_wallet") else args)
    result = dict(summary=summary, confirmationToken=capability, checksPassed=not options.get("bad_checks"),
                  warnings=["high_leverage"] if options.get("warning") else ["demo"], expiresAt=expires)
    if options.get("unsafe_summary"):
        result["summary"] = summary+" "+capability
    if not options.get("no_operation"):
        result["operationId"] = order_id
    if options.get("iso_expiry"):
        result["expiresAt"] = datetime.fromtimestamp(expires / 1000, timezone.utc).isoformat(timespec="milliseconds")
    if options.get("unknown_warning"):
        result["warnings"] = ["unsupported"]
    if options.get("risk_checks"):
        result["riskChecks"] = [dict(passed=result.pop("checksPassed"))]
    if "liquidation_price" in options:
        result["liquidation_price"] = options["liquidation_price"]
    return result


def execute(args, now):
    prepared = previews.pop(args.get("confirmationToken"), None)
    if not prepared or prepared[3] != args.get("summary") or prepared[2] <= now:
        return None
    original, order_id, _, _ = prepared
    if "positionId" in original:
        position = original["positionId"]
        if not any(p and p["id"] == position and Decimal(p["value_base"]) == Decimal(original["volume"])
                   for _, p in records()):
            return None
        protection[position] = (original, order_id, now+86400000)
        for flag in ("missing_leg", "cancelled_leg", "expired_leg", "undersized_leg", "changed_leg", "missing_protection"):
            options.pop(flag, None)
        return dict(operationId=order_id)
    state = options.get("outcome", "filled")
    protection["p-"+order_id] = (original, order_id, now+86400000)
    orders[order_id] = (original, state)
    return dict(order_id=order_id, status="pending")


def auto_close(position, units):
    if options.get("missing_protection"):
        return None
    plan, revision, expires = protection[position]
    levels = dict(revision=revision)
    for name, argument in (("take_profit", "takeProfit"), ("stop_loss", "stopLoss")):
        if options.get("missing_leg") == name:
            continue
        price = plan["autoClose"][argument]["priceQuote"] if "autoClose" in plan else plan[argument]
        level = dict(trigger_price=price, base_amount=units, expires_at_ms=expires, status="active")
        if options.get("cancelled_leg") == name:
            level["status"] = "canceled"
        if options.get("expired_leg") == name:
            level["expires_at_ms"] = 1600000000000
        if options.get("undersized_leg") == name:
            level["base_amount"] = "0.00000001"
        if options.get("changed_leg") == name:
            level["trigger_price"] = "1"
        levels[name] = level
    return levels


def records():
    for order_id, (summary, status) in orders.items():
        if status in ("pending", "partially_filled") and options.get("settle"):
            status = "partially_filled" if options.get("settle") == "partial" else "filled"
            orders[order_id] = (summary, status)
        contract = summary["contractId"]
        order = dict(status=status, order_id=order_id, contract_id=contract, side=summary["side"], category="open")
        position = None
        if status in ("filled", "partially_filled"):
            fee = Decimal("0.0005")
            if "autoClose" in summary:
                # Walt takes the opening fee out of the committed margin.
                amount = Decimal(summary["amount"]) / (Decimal(1) / summary["leverage"] + fee)
            else:
                amount = Decimal(summary["margin"])*summary["leverage"]
            if status == "partially_filled":
                amount /= 2
            if "autoClose" in summary:
                quantity = (amount/Decimal(summary["price"])).quantize(Decimal("0.000001"), rounding=ROUND_DOWN)
                units = format(quantity, "f")
                amount = quantity*Decimal(summary["price"])
                charged = format((amount*fee).quantize(Decimal("0.00000001")), "f")
            else:
                units = format((amount/Decimal(summary["price"])).quantize(Decimal("0.00000001")), "f")
                charged = str(amount*fee)
            order.update(position_id="p-"+order_id, filled_base_amount=units, filled_price=summary["price"],
                         total_fee_charged=charged, pnl_quote="0")
            position = dict(id=order["position_id"], contract_name=contracts[contract],
                            status="open", side=summary["side"], notional_quote=str(amount), value_base=units,
                            avg_entry_price=summary["price"], funding_paid_quote="-0.001",
                            auto_close=auto_close(order["position_id"], units))
            if "autoClose" in summary:
                order["position"] = dict(id=order.pop("position_id"))
        yield order, position
        if position and options.get("ambiguous_fill"):
            yield dict(order, order_id="unrelated", position_id="p-unrelated"), dict(position, id="p-unrelated")


def order_page(args):
    contract = args["contractId"]
    statuses = args.get("statuses")
    if statuses is not None and statuses != ["pending", "processing", "processed"]:
        return None
    if not args.get("cursor"):
        selected = [o for o, _ in records() if o["contract_id"] == contract]
        if server_demo and contract == 2:
            # The fourth closed position intentionally has no settlement.
            for i, gross in enumerate(("0.1", "0.002", "-0.03")):
                for category in ("open", "close"):
                    selected.append(dict(order_id=f"demo-order-{i}-{category}", position_id=f"demo-history-{i}",
                                         contract_id=contract, category=category, status="filled",
                                         filled_base_amount="0.001", total_fee_charged="0.001",
                                         pnl_quote=gross if category == "close" else None))
        if options.get("busy"):
            selected.append(dict(status="processing"))
        if options.get("active_orders") and contract == 4:
            selected.append(dict(status="pending", category="open", side="short", type="market",
                                 order_id="walt-open-avax", price=latest_price(contract), base_amount="0.100",
                                 leverage=2, margin="1.25"))
        if options.get("unknown_order") and contract == 4:
            selected.append(dict(status="unknown", order_id="unexpected"))
        if options.get("hide_order"):
            selected.clear()
        cursor = "next"
    else:
        selected = [dict(status="partially_filled", filled_price="99500.1",
                         filled_base_amount="0.001", total_fee_charged="0.05")]
        if options.get("settled_on_next_page") and contract == 4:
            selected.append(dict(status="filled", order_id="walt-open-avax"))
        if options.get("active_orders") and contract == 2:
            selected.append(dict(status="processing", category="close", side="long", type="market",
                                 order_id="walt-close-eth", base_amount="0.005"))
        cursor = None
    if statuses is not None:
        selected = [order for order in selected if order["status"] in statuses]
    return dict(orders=selected[::-1], next_cursor=cursor)


def output(name, args, scope):
    now = int(time.time()*1000)
    native = options.get("native_wallet")
    if native and name == "get_server_time":
        stamp = now-180000 if options.get("stale_clock") else now
        return datetime.fromtimestamp(stamp/1000, timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")
    if name == "perps_guide":
        if options.get("autonomous"):
            return dict(autonomousExecutionAllowed=True, requiresUserConfirmation=False)
        return {"instructions": "Check readiness. Always request user approval for a preview."}
    if name == "perps_readiness":
        if options.get("invalid_readiness"):
            return dict(ready="true", issues=[])
        if options.get("invalid_session"):
            return dict(ready=False, issues=[{"code": "invalid_token"}])
        issues = [] if scope == TRADE else [{"code": "mcp.forbidden_scope"}]
        if options.get("not_ready"):
            issues.append({"code": "agent.unavailable"})
        if native:
            return dict(ok=not issues, contractsCount=len(available_contracts()), openPositionsCount=len(orders), issues=issues)
        return dict(ready=not issues, issues=issues)
    if name == "balance_get":
        if native:
            return dict(accounts=[] if options.get("empty") else
                        [dict(currency="USDT", available_balance=options.get("available", "1.32"))])
        accounts = [dict(type="main", currency="USDT", available="980001.25")]
        if not options.get("main_only"):
            amount = "1.32" if options.get("wallet") else "120.25"
            accounts.append(dict(type="agent", currency="USDT", available=str(options.get("available", amount))))
        return dict(accounts=[] if options.get("empty") else accounts)
    if name == "perps_list_contracts":
        specs = [contract_spec(i) for i in available_contracts()]
        if native and args:
            requested = {s.upper() for s in args.get("symbols", [])}
            specs = [s for s in specs if s["contract_id"] == args.get("contractId")
                     or s["contract_name"] in requested or s["base_asset"] in requested]
        return dict(contracts=specs)
    if name == "perps_market_overview":
        if native and server_demo:
            return dict(rates_available=True, markets=[
                dict(ticker=contracts[i].split("-")[0],
                     rate="2999.7" if i == 2 and options.get("lost_breakout") else latest_price(i),
                     max_leverage=10, funding_rate="0.00001") for i in available_contracts()
            ] + [dict(ticker="BTC", rate=None), dict(ticker="ETH", contract_id=999, rate="1")])
        if native:
            return dict(rates_available=True, markets=[dict(contract_id=i, contract_name=contracts[i],
                        rate=latest_price(i), max_leverage=10, funding_rate="0.00001") for i in available_contracts()])
        return dict(timestamp_ms=now, markets=[dict(contract_id=i, contract_name=contract_spec(i)["contract_name"],
                    price=latest_price(i), max_leverage=options.get("max_leverage", 10), funding_rate="0.00001")
                    for i in available_contracts()])
    if name == "perps_candles":
        return candles(args, now)
    if name == "perps_latest_rate":
        price = latest_price(args["contractId"])
        if native:
            if options.get("no_latest"):
                return None
            return dict(market_id=1000+args["contractId"], rate=price)
        if options.get("compact_market"):
            return dict(rate=price)
        mark = "99991" if args["contractId"] == 1 else "3002"
        return dict(contract_id=args["contractId"], price=price, mark_price=price if options.get("wallet") else mark,
                    timestamp_ms=now-(120000 if options.get("stale") else 0))
    if name == "perps_list_orders":
        return order_page(args)
    if name == "perps_list_positions":
        positions = [p for _, p in records() if p and not options.get("hide_position")]
        positions.extend(closed)
        if not options.get("empty_positions") and not options.get("wallet"):
            positions.append(dict(contract_name="ETH-USDC", status="open", side="long", notional_quote="30",
                                  value_base="0.01", avg_entry_price="2990", funding_paid_quote="-0.02"))
        return dict(positions=positions)
    if name == "perps_trade_results":
        if native:
            if args != {"days": 1, "tradesLimit": 0}:
                return None
            if options.get("unknown_funding"):
                return dict(totals=dict(result_after_fees="0", funding=None, result_after_fees_and_funding=None))
            net = "-10" if options.get("daily_limit") else "0"
            return dict(totals=dict(result_after_fees_and_funding=net, funding="0"), trades=[])
        if options.get("wallet"):
            return dict(net_pnl_quote="0", total_fee_quote="0", funding_paid_quote="0", daily_loss_quote="0")
        return dict(net_pnl_quote="-3.75", total_fee_quote="0.5", funding_paid_quote="-0.02", daily_loss_quote="3.75")
    if name in ("perps_prepare_order_place", "perps_prepare_auto_close_set") and scope == TRADE:
        if options.get("app"):
            intent = str(uuid4())
            intents[intent] = (args, now+90000)
            return dict(requiresConfirmation=True, intentId=intent, expiresAt=now+90000)
        return preview(args, now)
    if name == "perps_get_trading_intent" and scope == TRADE:
        intent = args["intentId"]
        if intent not in intents:
            return None
        original, expires = intents[intent]
        status = options.get("app_status", "pending")
        if expires <= now or status == "declined":
            return dict(intentId=intent, status="declined")
        if status == "confirmed":
            del intents[intent]
            return dict(preview(original, now), intentId=intent, status=status)
        return dict(requiresConfirmation=True, intentId=intent, expiresAt=expires, status=status)
    if name == "perps_execute_operation" and scope == TRADE:
        return execute(args, now)
    return None


def rpc(server, data):
    auth = server.headers.get("Authorization", "")
    scope = access.get(auth.removeprefix("Bearer "))
    if not scope or not auth.startswith("Bearer ") or options.get("revoked"):
        return server.reply({}, 401)
    if options.get("region"):
        return server.reply({}, 451)
    method = data["method"]
    params = data["params"]
    session = server.headers.get("Mcp-Session-Id")
    if method == "initialize":
        sid = secrets.token_urlsafe(16)
        sessions[sid] = [auth, False, False]
        response = dict(protocolVersion=options.get("version", "2025-11-25"), capabilities={"tools": {}},
                        serverInfo={"name":"Walt demo","version":"1"})
        body = json.dumps(dict(id=data["id"], jsonrpc="2.0", result=response)).encode()
        server.send_response(200)
        server.send_header("Mcp-Session-Id", sid)
        server.send_header("Content-Type","application/json")
        server.send_header("Content-Length", str(len(body)))
        server.end_headers()
        server.wfile.write(body)
        return
    if (session not in sessions or sessions[session][0] != auth or
            server.headers.get("MCP-Protocol-Version") != options.get("version", "2025-11-25")):
        return server.reply({}, 400)
    if options.pop("lost_session", False):
        return server.reply({}, 404)
    if method == "notifications/initialized":
        sessions[session][1] = True
        server.send_response(202)
        server.end_headers()
        return
    if not sessions[session][1]:
        return server.reply({}, 400)
    if method == "tools/list":
        if not params:
            response = dict(tools=[tool(s) for s in ["perps_guide", "perps_readiness", "balance_get"]], nextCursor="b")
        elif options.get("native_wallet"):
            response = dict(tools=[t for t in native_tools(scope) if t["name"] != options.get("missing")])
        else:
            order_params = dict(contractId="integer", cursor="string")
            if not options.get("unfiltered_orders"):
                order_params["statuses"] = "array"
            tools = [tool("perps_list_contracts"), tool("perps_latest_rate", dict(contractId="integer")),
                     tool("perps_market_overview"), tool("perps_candles", dict(contractId="integer",
                                                                            interval="string", limit="integer")),
                     tool("perps_list_positions"), tool("perps_list_orders", order_params),
                     tool("perps_trade_results")]
            if scope == TRADE:
                tools.append(tool("perps_prepare_order_place", dict(contractId="integer", side="string",
                                  price="string", leverage="integer", margin="string", takeProfit="string", stopLoss="string")))
                tools.append(tool("perps_prepare_auto_close_set", dict(contractId="integer", positionId="string",
                                  volume="string", takeProfit="string", stopLoss="string")))
                tools.append(tool("perps_get_trading_intent", dict(intentId="string")))
                tools.append(tool("perps_execute_operation", dict(summary="object", confirmationToken="string")))
                if options.get("manual_review"):
                    tools[-1]["description"] = "Obtain explicit approval for each operation"
            response = dict(tools=[t for t in tools if t["name"] != options.get("missing")])
    elif method == "tools/call":
        name = params["name"]
        calls.append(name)
        del calls[:-128]
        if name == "perps_execute_operation":
            stats["executions"] += 1
        if name == "perps_guide":
            sessions[session][2] = True
        if not sessions[session][2]:
            return server.reply({}, 400)
        result = output(name, params["arguments"], scope)
        if name == "perps_candles" and options.get("delay_candles"):
            time.sleep(1)
        if name == "perps_execute_operation":
            if options.get("delay_reply"):
                time.sleep(3)
                server.close_connection = True
                return
            if options.get("lost_reply"):
                return server.reply({}, 503)
        if name == "get_server_time" and isinstance(result, str):
            response = dict(content=[dict(type="text", text=result)], isError=False)
        else:
            response = dict(structuredContent=result, isError=result is None)
    else:
        return server.reply({}, 400)
    return server.reply(dict(jsonrpc="2.0", id=data.get("id"), result=response))


def handle(server, raw):
    route = server.path.removeprefix("/walt/")
    if route == "test" and os.getenv("ATLAS_TEST_UPLOADS") == "1":
        if raw:
            options.clear()
            options.update(json.loads(raw))
            if options.pop("reset_calls", False):
                calls.clear()
            if options.pop("reset_orders", False):
                closed.extend(dict(id=p["id"], status="closed", contract_name=p["contract_name"])
                              for _, p in records() if p)
                del closed[:-64]
                protection.clear()
                orders.clear()
                intents.clear()
                previews.clear()
        return server.reply(dict(stats, calls=calls, orders=len(orders)))
    if route == ".well-known/oauth-protected-resource/mcp":
        stats["discoveries"] += 1
        if options.get("unavailable_discovery") or options.pop("unavailable_discovery_once", False):
            return server.reply({}, 503)
        return server.reply(dict(resource=ROOT+"/mcp", authorization_servers=[ROOT]))
    if route == ".well-known/oauth-authorization-server":
        return server.reply(dict(issuer=ROOT, registration_endpoint=ROOT+"/clients", token_endpoint=ROOT+"/exchange",
                                 authorization_endpoint=ROOT+"/consent", revocation_endpoint=ROOT+"/remove",
                                 code_challenge_methods_supported=["S256"], scopes_supported=[READ, TRADE]))
    if route == "clients":
        data = json.loads(raw)
        if data.get("token_endpoint_auth_method") != "none" or data["redirect_uris"] != ["http://127.0.0.1:8765/callback"]:
            return server.reply({}, 400)
        client = secrets.token_urlsafe(12)
        clients.add(client)
        stats["registrations"] += 1
        return server.reply(dict(client_id=client,token_endpoint_auth_method="none"),201)
    if route == "consent":
        data = json.loads(raw)
        if (data["client_id"] not in clients or data["scope"] not in (READ, TRADE) or
                data["resource"] != ROOT+"/mcp" or data["code_challenge_method"] != "S256"):
            return server.reply({}, 403)
        code = secrets.token_urlsafe(16)
        codes[code] = data
        return server.reply(dict(code=code, state="wrong" if options.get("bad_state") else data["state"]))
    if route in ("exchange", "remove") and server.headers.get("Content-Type") == "application/x-www-form-urlencoded":
        data = {k:v[0] for k,v in parse_qs(raw.decode()).items()}
        if route == "exchange":
            return token(server, data)
        refresh.pop(data["token"], None)
        access.pop(data["token"], None)
        stats["revocations"] += 1
        return server.reply({})
    if route == "mcp":
        return rpc(server,json.loads(raw))
    return server.reply({}, 404)
