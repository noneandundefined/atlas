"""Isolated OAuth public client and Streamable HTTP fixture, synthetic balances only."""
from decimal import Decimal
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
previews = {}
intents = {}
orders = {}
protection = {}
closed = []
stats = dict(registrations=0, refreshes=0, revocations=0, executions=0)


def tool(name, fields=None):
    properties = fields or {}
    return {"name": name, "inputSchema": {"type": "object", "required": [k for k in properties if k != "cursor"],
                                           "properties": {k: {"type": v} for k, v in properties.items()}}}


def token(server, data):
    if data.get("grant_type") == "authorization_code":
        code = codes.pop(data.get("code"), None)
        challenge = base64.urlsafe_b64encode(hashlib.sha256(data["code_verifier"].encode()).digest()).decode().rstrip("=")
        if not code or challenge != code["code_challenge"] or any(
                data.get(k) != code[k] for k in ("client_id", "resource", "redirect_uri")):
            return server.reply({"error": "invalid_grant"}, 400)
        scope = code["scope"]
    else:
        stats["refreshes"] += 1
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
    return server.reply(dict(access_token=bearer, refresh_token=renewal, token_type="Bearer",
                             scope=TRADE if options.get("wrong_scope") else scope,
                             expires_in=1 if options.get("short") else 900))


def preview(args, now):
    capability = "fixture_confirm_"+secrets.token_urlsafe(24)
    order_id = str(uuid4())
    expires = now+(-1000 if options.get("expired") else 90000)
    previews[capability] = (args, order_id, expires)
    summary = dict(args, price="0") if options.get("mismatch") else args
    return dict(summary=summary, confirmationToken=capability, checksPassed=True,
                operationId=order_id, warnings=["demo"], expiresAt=expires)


def execute(args, now):
    prepared = previews.pop(args.get("confirmationToken"), None)
    if not prepared or prepared[0] != args.get("summary") or prepared[2] <= now:
        return None
    original, order_id, _ = prepared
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
        level = dict(trigger_price=plan[argument], base_amount=units, expires_at_ms=expires, status="active")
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
        if status == "pending" and options.get("settle"):
            status = "filled"
            orders[order_id] = (summary, status)
        contract = summary["contractId"]
        order = dict(status=status, order_id=order_id, contract_id=contract)
        position = None
        if status in ("filled", "partially_filled"):
            amount = Decimal(summary["margin"])*summary["leverage"]
            if status == "partially_filled":
                amount /= 2
            units = format((amount/Decimal(summary["price"])).quantize(Decimal("0.00000001")), "f")
            order.update(position_id="p-"+order_id, filled_base_amount=units, filled_price=summary["price"],
                         total_fee_charged=str(amount*Decimal("0.0005")), pnl_quote="0")
            position = dict(id=order["position_id"], contract_name="BTC-USDC" if contract == 1 else "ETH-USDC",
                            status="open", side=summary["side"], notional_quote=str(amount), value_base=units,
                            avg_entry_price=summary["price"], funding_paid_quote="-0.001",
                            auto_close=auto_close(order["position_id"], units))
        yield order, position


def output(name, args, scope):
    now = int(time.time()*1000)
    if name == "perps_guide":
        return {"instructions": "Check readiness. Always request user approval for a preview."}
    if name == "perps_readiness":
        issues = [] if scope == TRADE else [{"code": "mcp.forbidden_scope"}]
        return dict(ready=not issues, issues=issues)
    if name == "balance_get":
        accounts = [dict(type="main", currency="USDT", available="980001.25")]
        if not options.get("main_only"):
            accounts.append(dict(type="agent", currency="USDT", available="120.25"))
        return dict(accounts=[] if options.get("empty") else accounts)
    if name == "perps_list_contracts":
        return dict(contracts=[dict(contract_id=i+1, contract_name=symbol, max_leverage=10,
                                    min_margin_quote="2", tick_size="0.1", taker_fee_rate="0.0005")
                               for i, symbol in enumerate(["BTC-USDC", "ETH-USDC"])])
    if name == "perps_latest_rate":
        price = str(options.get("price", "100000" if args["contractId"] == 1 else "3000"))
        return dict(contract_id=args["contractId"], price=price, mark_price="99991" if args["contractId"] == 1 else "3002",
                    timestamp_ms=now-(120000 if options.get("stale") else 0))
    if name == "perps_list_orders":
        if not args.get("cursor"):
            selected = [o for o, _ in records() if o["contract_id"] == args["contractId"]]
            if options.get("busy"):
                selected.append(dict(status="processing"))
            return dict(orders=[] if options.get("hide_order") else selected[::-1], next_cursor="next")
        return dict(orders=[dict(status="partially_filled", filled_price="99500.1",
                                 filled_base_amount="0.001", total_fee_charged="0.05")], next_cursor=None)
    if name == "perps_list_positions":
        positions = [p for _, p in records() if p and not options.get("hide_position")]
        positions.extend(closed)
        positions.append(dict(contract_name="ETH-USDC", status="open", side="long", notional_quote="30",
                              value_base="0.01", avg_entry_price="2990", funding_paid_quote="-0.02"))
        return dict(positions=positions)
    if name == "perps_trade_results":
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
        response = dict(protocolVersion="2025-11-25", capabilities={"tools": {}}, serverInfo={"name":"Walt demo","version":"1"})
        body = json.dumps(dict(id=data["id"], jsonrpc="2.0", result=response)).encode()
        server.send_response(200)
        server.send_header("Mcp-Session-Id", sid)
        server.send_header("Content-Type","application/json")
        server.send_header("Content-Length", str(len(body)))
        server.end_headers()
        server.wfile.write(body)
        return
    if (session not in sessions or sessions[session][0] != auth or
            server.headers.get("MCP-Protocol-Version") != "2025-11-25"):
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
        else:
            tools = [tool("perps_list_contracts"), tool("perps_latest_rate", dict(contractId="integer")),
                     tool("perps_list_positions"), tool("perps_list_orders", dict(contractId="integer",cursor="string")),
                     tool("perps_trade_results")]
            if scope == TRADE:
                tools.append(tool("perps_prepare_order_place", dict(contractId="integer", side="string",
                                  price="string", leverage="integer", margin="string", takeProfit="string", stopLoss="string")))
                tools.append(tool("perps_prepare_auto_close_set", dict(contractId="integer", positionId="string",
                                  volume="string", takeProfit="string", stopLoss="string")))
                tools.append(tool("perps_get_trading_intent", dict(intentId="string")))
                tools.append(tool("perps_execute_operation", dict(summary="object", confirmationToken="string")))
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
        if name == "perps_execute_operation":
            if options.get("delay_reply"):
                time.sleep(3)
                server.close_connection = True
                return
            if options.get("lost_reply"):
                return server.reply({}, 503)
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
