"""Synthetic provider contracts. State exists only for this emulator's lifetime."""
import base64
import os
import threading

lock = threading.Lock()
issues, projects, pages, cards, events = {}, {}, {}, {}, {}


def handle(server, body):
    with lock:
        try:
            return dispatch(server, body)
        except (KeyError, ValueError, TypeError):
            return server.reply({}, 400)


def dispatch(server, body):
    path = server.path.removeprefix("/office/")
    reply = server.reply
    if server.headers.get("Authorization"):
        return reply({}, 403)
    if path == "test" and os.getenv("ATLAS_TEST_UPLOADS") == "1":
        if "stage" in body:
            projects[body["item"]] = body["stage"]
        return reply({"issues": len(issues), "projects": len(projects), "cards": len(cards),
                      "pages": len(pages), "events": len(events)})
    if path == "thumb":
        data = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")
        server.send_response(200)
        server.send_header("Content-Type", "image/png")
        server.send_header("Content-Length", str(len(data)))
        server.end_headers()
        return server.wfile.write(data)
    if path == "github/repos/atlas/demo/issues?state=all&per_page=100" and server.command == "GET":
        return reply(list(issues.values())[-100:])
    if path == "github/repos/atlas/demo/issues" and server.command == "POST":
        assert "Критерии готовности" in body["body"] and "Срок" in body["body"]
        key = str(len(issues)+1)
        issues[key] = dict(body, node_id="issue"+key, html_url="https://github.com/atlas/demo/issues/"+key)
        if body["title"] == "lost-response":
            return reply({}, 504)
        return reply(issues[key], 201)
    if path == "github/graphql":
        query, v = body["query"], body["variables"]
        if "addProjectV2ItemById" in query and v["project"] == "DEMO_PROJECT":
            item = "item"+v["issue"][5:]
            projects.setdefault(item, None)
            return reply({"data": {"addProjectV2ItemById": {"item": {"id": item}}}})
        item = v["item"]
        if "updateProjectV2ItemFieldValue" in query and v["field"] == "DEMO_FIELD":
            projects[item] = v["option"]
            return reply({"data": {"updateProjectV2ItemFieldValue": {"projectV2Item": {"id": item}}}})
        if "fieldValueByName" in query:
            status = {"optionId": projects[item]} if projects[item] else None
            return reply({"data": {"node": {"fieldValueByName": status}}})
    if path.startswith("notion/v1/pages") and server.headers.get("Notion-Version") == "2025-09-03":
        key = path.split("/")[-1]
        if server.command == "POST" and body["parent"]["data_source_id"] == "DEMO_SOURCE":
            key = "page"+str(len(pages)+1)
            pages[key] = dict(body, id=key, url="https://www.notion.so/"+key)
        elif server.command == "PATCH":
            pages[key]["properties"].update(body["properties"])
        return reply(pages[key])
    if path.startswith("trello/1/cards"):
        key = path.split("/")[-1]
        if server.command == "POST":
            key = "card"+str(len(cards)+1)
            cards[key] = dict(body, id=key, url="https://trello.com/c/"+key)
        elif server.command == "PUT":
            cards[key]["idList"] = body["idList"]
        return reply(cards[key])
    if path.startswith("calendar/calendars/primary/events"):
        key = path.split("/")[-1]
        if server.command == "POST":
            key = body["id"]
            if key in events:
                return reply({}, 409)
            events[key] = dict(body, htmlLink="https://www.google.com/calendar/event?eid="+key)
        return reply(events[key])
    if path == "sheets/v4/spreadsheets/example/values/A1:B2":
        return reply({"values": [["День", "Показатель"], ["Пн", "123456789012345678.01"]]})
    if path == "drive/files/demo?fields=id,name,webViewLink":
        return reply({"name": "Макет", "id": "demo", "webViewLink": "https://drive.google.com/open?id=demo"})
    if path == "figma/v1/files/demo?depth=1":
        return reply({"name": "Обложка", "thumbnailUrl": "http://emulator:8090/office/thumb"})
    return reply({}, 404)
