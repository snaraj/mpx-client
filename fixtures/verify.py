"""Verify the offline MPX #37 reference, proposal and listener exchanges separately."""

from base64 import b64decode
from hashlib import sha256
import json
from pathlib import Path


def require(condition, name):
    if not condition:
        raise ValueError(name)


def read_cases(file, count, pinned):
    data = Path(__file__).with_name(file).read_bytes()
    require(sha256(data).hexdigest() == pinned, f"reference changed in {file}")
    rows = [json.loads(line) for line in data.splitlines()]
    cases = {row["case"]: row for row in rows}
    require(len(cases) == len(rows) == count, f"missing or repeated case in {file}")
    return cases


def observed():
    cases = read_cases("alpha6.jsonl", 55,
                       "033280f2c492c1767907b9c2fe64b095fdb5f974cea3141c892f0047a9a6c2ad")

    def result(name):
        reply = cases[name]["reply"]
        require(reply["ok"] is True, name)
        return reply["result"]

    for name, case in cases.items():
        request, reply = case["request"], case["reply"]
        if reply["ok"] is False:
            require(set(reply) == {"ok", "error"} and "payload_hex" not in case, name)
        elif request["op"] in ("state", "control") and "session" in request:
            state = result(name)
            require(state["session"] == request["session"] and state["session_rev"], name)
            if request["op"] == "control":
                require(request["session_rev"] and "rev" not in request, name)

    require(result("audio") == "MPX1", "binary capability")
    page1, page2 = result("page1"), result("page2")
    a, b = page1["items"][0], page2["items"][0]
    require(cases["page2"]["request"]["after"] == page1["next"] == a["seq"], "cursor")
    require(a["catalog_generation"] == b["catalog_generation"] and page2["next"] is None,
            "page generation")
    require(page1 == result("other_page") and cases["other_page"]["source"] == "B",
            "colliding copies")
    art = b64decode(result("cover")["data"], validate=True)
    require(sha256(art).hexdigest() == cases["cover"]["request"]["hash"] == a["cover"],
            "artwork digest")

    track = result("prepare")
    request, trailer = cases["short_eof"]["request"], result("short_eof")
    require(request["track"] == trailer["track"] == track["id"] == a["id"], "copy")
    require(request["sha256"] == trailer["sha256"] == track["sha256"] == a["sha256"], "version")
    require(request["offset"] == trailer["offset"] and trailer["size"] == track["size"], "range")
    payload = bytes.fromhex(cases["short_eof"]["payload_hex"])
    require(payload == b"XA" and len(payload) == trailer["size"] - trailer["offset"]
            < request["count"], "short final range")

    for left, right in [("select", "observe"), ("paused_4", "observe_4"),
                        ("winner", "read_after_conflict"), ("advance_duplicate", "other_slot_stable"),
                        ("second_server", "same_id_other_store"), ("playlist_order", "playlist_persists")]:
        require(result(left) == result(right), right)
    winner = result("winner")
    require(winner["rev"] == 5 and winner["position_ms"] == 500 and not winner["playing"]
            and winner["owner"] == result("paused_4")["owner"], "paused seek")
    for name in ("loser", "wrong_server", "wrong_slot", "old_occurrence", "stale_list",
                 "old_generation_same_rev", "nonowner_progress", "old_checkpoint"):
        require(cases[name]["reply"] == {"ok": False, "error": "changed"}, name)
    require(result("playlist_order")["lists"][0]["tracks"] == [a["id"], a["id"]]
            and result("playlist_isolation")["lists"] == [], "playlist isolation")
    return cases


def proposed(reference):
    cases = read_cases("listener-v1-proposal.jsonl", 7,
                       "b7cf5ba0884ec86cb8b094caae7a0cad69e56a907fedd4a6d9f2523da1d0c3db")
    grant = cases["capabilities"]["expect"]["result"]
    require(grant["protocol"] == 1 and grant["scopes"] == cases["revoke_one"]["operations"],
            "proposal scope coverage")
    require(cases["ungranted_playlist_write"]["operation"] not in grant["scopes"],
            "proposal write scope")
    other = reference[cases["other_grant"]["expect_same_reply_as"]]
    require(other["reply"]["result"]["session"] == grant["session"], "independent grant")
    require(cases["expired"]["returned_media_bytes"] == cases["revoke_one"]["returned_media_bytes"]
            == cases["late_or_truncated_range"]["expect_published_bytes"] == 0, "denied bytes")


def listener():
    data = Path(__file__).with_name("listener-v1.jsonl").read_bytes()
    require(sha256(data).hexdigest() ==
            "71cdba2a63ef8a91016394916eb0d4807475a247d0e53d11f893b6be5f58d8e1",
            "listener v1 reference changed")
    rows = {n: json.loads(line) for n, line in enumerate(data.splitlines(), 1)}
    require(len(rows) == 50, "listener count")
    for n, row in rows.items():
        request, reply = row["request"], row["reply"]
        if request.get("protocol") != 1:
            require(reply == {"ok": False, "error": "unsupported_version"}, "version")
        if not reply["ok"]:
            require(set(reply) == {"ok", "error"} and not row["payload_hex"], "denied data")
        elif request["op"] in ("state", "control"):
            state = reply["result"]
            require(request["session"] == state["session"] == 2 and state["session_rev"], "slot")
            require({"grant", "client", "rev", "library"}.isdisjoint(request), "authority")
        if row["payload_hex"]:
            require(n in (18, 28) and bytes.fromhex(row["payload_hex"]) == b"fLaC", "payload")

    def result(n):
        return rows[n]["reply"]["result"]

    require(result(3)["controller"] != result(4)["controller"] and
            result(5)["controller"] is None and "session.control" not in result(5)["scopes"],
            "grant identities")
    require(result(12) == result(13) and result(14) == result(17) == result(27),
            "paused seek conflict")
    require(rows[15]["reply"]["error"] == "changed" and
            rows[16]["reply"]["error"] == "probe_required", "stale control")
    require(all(rows[n]["reply"]["error"] == "revoked" for n in range(20, 27)) and
            result(29) == result(30) and result(29)["owner"] == result(4)["controller"] and
            not result(29)["playing"], "revocation and takeover")
    require(all(rows[n]["reply"]["error"] == "expired" for n in (31, 32, 50)), "expiry")
    require(all(rows[n]["reply"]["error"] == "forbidden" for n in range(35, 46))
            and result(34) == result(46), "forbidden operations")


if __name__ == "__main__":
    proposed(observed())
    listener()
    print("Checked 55 Alpha 6 examples, 7 proposals and 50 local listener v1 exchanges")
