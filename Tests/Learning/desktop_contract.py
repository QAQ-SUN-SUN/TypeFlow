"""Generate non-personal learning fixtures via a temporary loopback TypeFlow host."""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import sys
import tempfile
from threading import Thread
from urllib.error import HTTPError
from urllib.parse import urlencode
from urllib.request import build_opener, ProxyHandler, Request
from uuid import uuid4


def generate(server_dir: Path, output: Path) -> None:
    sys.path.insert(0, str(server_dir.resolve()))
    import typeflow_server as host

    with tempfile.TemporaryDirectory() as tmp:
        config = Path(tmp) / "config.json"
        token = uuid4().hex
        config.write_text(json.dumps({"access_token": token, "profiles": [], "logging": {"enabled": False}}))
        state = host.ServerState(config, pinyin_completer=lambda _: "")
        server = host.ThreadingHTTPServer(("127.0.0.1", 0), host.make_handler(state))
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            client = build_opener(ProxyHandler({}))

            def call(path, body=None, method=None):
                req = Request(f"http://127.0.0.1:{server.server_port}/v1/" + path,
                              data=json.dumps(body).encode() if body is not None else None,
                              headers={"Authorization": "Bearer " + token, "Content-Type": "application/json"},
                              method=method)
                with client.open(req, timeout=5) as response:
                    return json.load(response)

            ids = [str(uuid4()), str(uuid4())]
            for event_id, device in zip(ids, ["windows", "macos"]):
                ev = dict(type="commit", event_id=event_id, code="da", rank=2, text="打", prev_text="准备")
                for attempt in range(2):
                    result = call("learning/events", {"events": [ev], "device_id": device})
                    assert result["acked_ids"] == [event_id]
                    assert result["accepted"] == 1 - attempt
            before = call("learning/bundle")
            assert before["unigram_boost"]["da"] == [["打", 3.0]]
            call("memory", {"term": "词语", "pinyin": "ciyu"})
            after = call("learning/bundle?since=" + str(before["version"]))
            assert after["version"] > before["version"] and "词语" in after["rime_user_dict_yaml"]
            try:
                call("learning/bundle?since=" + str(after["version"]))
            except HTTPError as error:
                assert error.code == 304
            else:
                raise AssertionError("unchanged bundle must return HTTP 304")
            overview = call("learning/overview")
            assert len(overview["devices"]) == 2
            assert {row["kind"]: row["count"] for row in overview["items"]} == {"word": 2, "context": 2}
            block = {"code": "", "text": "打"}
            call("learning/item?" + urlencode(block), method="DELETE")
            hidden = call("learning/overview")
            assert [item["kind"] for item in hidden["items"]] == ["blocked"]
            assert "打" in call("learning/bundle")["deleted_ids"]
            call("learning/unblock", block)
            assert not call("learning/overview")["items"]
            assert "打" not in call("learning/bundle")["deleted_ids"]
            output.mkdir(parents=True, exist_ok=True)
            for name, value in (("overview", overview), ("blocked", hidden),
                                ("memory", call("memory")), ("entries", call("lexicon/entries"))):
                (output / (name + ".json")).write_text(json.dumps(value, ensure_ascii=False), encoding="utf-8")

            def export_bundle(stage):
                bundle = call("learning/bundle")
                (output / f"phrase_{stage}.json").write_text(
                    json.dumps(bundle, ensure_ascii=False), encoding="utf-8")

            for round_index in range(3):
                events = [
                    dict(type="commit", event_id=str(uuid4()), code="zhuji", text="主机", rank=1),
                    dict(type="commit", event_id=str(uuid4()), code="dizhi", text="地址", rank=1, prev_text="主机"),
                ]
                result = call("learning/events", {"events": events, "device_id": "windows"})
                assert result["accepted"] == 2
                if round_index == 0:
                    export_bundle("before")
            export_bundle("after")
            call("learning/item?" + urlencode({"code": "", "text": "主机地址"}), method="DELETE")
            export_bundle("blocked")
        finally:
            server.shutdown()
            server.server_close()
            thread.join()
            state.close()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--server", type=Path, default=Path(__file__).resolve().parents[2] / "server")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    generate(args.server, args.output)
