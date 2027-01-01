#!/usr/bin/env python3
"""Gives the usage plugin the conversations from before it was installed. Reads them through OpenCode's API and changes nothing else."""
import argparse, base64, json, os, time, urllib.error, urllib.parse, urllib.request


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", default="http://127.0.0.1:4096")
    parser.add_argument("--directory", required=True, help="a folder OpenCode already has open. Everything goes through it, so no other folder is started")
    parser.add_argument("--pause", type=float, default=0.1, help="seconds between requests, so the server stays responsive")
    options = parser.parse_args()
    login = base64.b64encode(f"opencode:{os.environ['OPENCODE_PASSWORD']}".encode()).decode()

    def call(path, body=None, **query):
        request = urllib.request.Request(f"{options.url}{path}?{urllib.parse.urlencode(query)}", data=None if body is None else json.dumps(body).encode(),
                                         headers={"content-type": "application/json", "authorization": "Basic " + login})
        with urllib.request.urlopen(request, timeout=60) as response: result = json.load(response)
        time.sleep(options.pause)
        return result

    def pages(path, **query):
        while True:
            page = call(path, **query)
            yield from page["data"]
            cursor = (page.get("cursor") or {}).get("next")
            if not cursor: return
            query = {key: value for key, value in query.items() if key != "order"} | {"cursor": cursor}

    keep = ("type", "model", "tokens", "time")
    done = steps = 0
    def exists(session):
        try: call(f"/api/session/{session['id']}"); return True
        except urllib.error.HTTPError as error: return error.code != 404

    for session in list(pages("/api/session", limit=100)):
        try:
            messages = [{key: item[key] for key in keep if key in item} for kind in ("assistant", "compaction")
                        for item in pages(f"/api/session/{session['id']}/message", type=kind, limit=50, order="asc") if item.get("tokens")]
            if not messages: continue
            answer = call("/api/rpc/unbound.usage/importHistory", {"input": {"sessionID": session["id"], "messages": messages}}, **{"location[directory]": options.directory})
            ok = answer["output"]["ok"]
        except urllib.error.HTTPError: ok = False
        if not ok:
            if not exists(session): continue  # Deleted in the meantime.
            raise SystemExit(f"{session['id']} could not be imported. Run this again.")
        done += 1; steps += len(messages)
        print(f"{done} conversations, {steps} steps", flush=True)


main()
