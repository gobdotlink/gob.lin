#!/usr/bin/env python3
"""Exercise the CLI protocol using synthetic fixtures and an isolated data root."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import wave

root = Path(__file__).resolve().parent.parent
binary_directory = Path(sys.argv[1]).resolve()
binary = binary_directory / "goblin"
fixtures = root / "Tests/EvaluationSmoke/fixtures"


def run(*arguments, status=0, input=None):
    result = subprocess.run([str(binary), *map(str, arguments)], input=input, capture_output=True, text=True, timeout=20)
    assert result.returncode == status, (arguments, result.returncode, result.stderr)
    return result


report = json.loads(run("eval", fixtures / "A.jsonl", fixtures / "B.jsonl", "--json").stdout)
assert report["alignedRecords"] == 2
assert report["a"]["wordErrorRate"] == 0.1 and report["b"]["wordErrorRate"] == 0.2
assert report["b"]["ordinaryWordFalseCorrections"] == 2
assert "-like +lisa" in run("eval", fixtures / "A.jsonl", fixtures / "B.jsonl").stdout

catalog = json.loads(run("models").stdout)
assert len(catalog) == 18 and len({model["id"] for model in catalog}) == 18
assert sum(model["recommended"] for model in catalog) == 5
assert sum(model["default"] for model in catalog) == 1
assert all(model["downloadBytes"] > 0 and model["languages"] for model in catalog)
assert all(model["id"] != "cohere-transcribe" for model in catalog)
assert all(model["customVocabulary"] == model["id"].startswith("whisper-") for model in catalog)
assert all("dictionaryCorrection" not in model for model in catalog)
assert "Unknown speech model" in run("models", "--model", "unknown", status=2).stderr
assert "Usage: goblin prepare-model" in run("prepare-model", "--vocabulary-support", status=2).stderr
assert "requires one value" in run("models", "--language", status=2).stderr
assert "does not support language" in run("models", "--model", "parakeet-tdt-v3", "--language", "ja", status=2).stderr
assert "Unknown speech model" in run("transcribe", "missing.wav", "--model", "cohere-transcribe", status=2).stderr
assert "does not support language" in run("models", "--model", "whisper-tiny-en", "--language", "ja", status=2).stderr
assert "does not support language" in run("models", "--model", "nemotron-3.5", "--language", "th", status=2).stderr

with tempfile.TemporaryDirectory(prefix="goblin-cli-smoke-") as temporary:
    scratch = Path(temporary)
    records_directory = scratch / "records"
    records_directory.mkdir()
    (records_directory / "clips.jsonl").write_bytes((fixtures / "A.jsonl").read_bytes())
    replay = [json.loads(line) for line in run("replay", records_directory, "--recorded").stdout.splitlines()]
    assert {record["id"] for record in replay} == {"ordinary", "jargon"}
    assert all(record["source"] == "recorded_transcript" for record in replay)
    assert replay[0]["rawText"] == "run day review after commit"
    dictionary = scratch / "dictionary.json"
    dictionary.write_text(json.dumps({"version": 1, "entries": [{"id": "00000000-0000-0000-0000-000000000001", "spelling": "Dev review", "aliases": ["day review"]}]}))
    processed = [json.loads(line) for line in run("replay", records_directory, "--recorded", "--process", "--dictionary", dictionary, "--tone", "formal").stdout.splitlines()]
    assert all(record["source"] == "recorded_postprocessing" for record in processed)
    by_id = {record["id"]: record for record in processed}
    assert by_id["jargon"]["rawText"] == "run day review after commit"
    assert by_id["jargon"]["finalText"] == "Run Dev review after commit."
    assert by_id["ordinary"]["finalText"] == "I like it at home."
    assert all(record["timings"]["asrMilliseconds"] == 0 for record in processed)
    # Use the same clips with and without context. Input screen text must stay out of the report.
    contexts = scratch / "contexts.json"
    contexts.write_text(json.dumps({"jargon": {"text_before_cursor": "Private draft ", "text_after_cursor": ", please"}}))
    replay_args = ("replay", records_directory, "--recorded", "--dictionary", dictionary, "--tone", "formal", "--context", contexts)
    joined = run(*replay_args).stdout
    assert "Private draft" not in joined and "please" not in joined
    assert {row["id"]: row["finalText"] for row in map(json.loads, joined.splitlines())} == {
        "jargon": "run Dev review after commit", "ordinary": "I like it at home."
    }
    contexts.write_text(json.dumps({"unknown": {"app": "Mail"}}))
    assert "No context IDs match" in run(*replay_args, status=2).stderr
    contexts.write_text(json.dumps({"jargon": {"unexpected": "Private draft"}}))
    assert "Invalid screen context" in run(*replay_args, status=2).stderr
    assert "requires --rewrite" in run("replay", "history", "--recorded", "--saved-context", status=2).stderr
    (records_directory / "duplicate.jsonl").write_bytes((fixtures / "A.jsonl").read_bytes())
    assert run("replay", records_directory, "--recorded", status=1).stdout == ""

    history = scratch / "history"
    subprocess.run([str(binary_directory / "EvaluationSmoke"), "--history-fixture", str(history)], check=True, capture_output=True, timeout=20)
    exported = [json.loads(line) for line in run("replay", "history", "--recorded", "--history-dir", history).stdout.splitlines()]
    assert len(exported) == 2 and all(record["source"] == "recorded_transcript" for record in exported)
    assert {record["finalText"] for record in exported} == {"run day review after commit", "i like it at home"}

    audio = scratch / "synthetic-silence.wav"
    with wave.open(str(audio), "wb") as writer:
        writer.setnchannels(1)
        writer.setsampwidth(2)
        writer.setframerate(16000)
        writer.writeframes(bytes(640))
    unavailable = run("transcribe", audio, "--model-dir", scratch / "missing-model", status=3)
    assert unavailable.stdout == "" and json.loads(unavailable.stderr)["error"]["code"] == "model_not_installed"
    fixed = run("transcribe", audio, "--model", "whisper-tiny-en", "--model-dir", scratch / "missing-english", status=3)
    assert "requires --language" not in fixed.stderr
    for model in catalog:
        failure = run("transcribe", audio, "--model", model["id"], "--language", "en",
                      "--model-dir", scratch / "missing" / model["id"], status=3)
        assert json.loads(failure.stderr)["error"]["code"] == "model_not_installed"
    assert json.loads(run("replay", scratch, "--model-dir", scratch / "missing-model", status=3).stderr)["error"]["code"] == "model_not_installed"

    for flags in [("--repeat", "0"), ("--windows", "NaN"), ("--windows", "16"), ("--cadence-ms", "inf")]:
        assert json.loads(run("benchmark", audio, *flags, status=2).stderr)["error"]["code"] == "usage"
    assert json.loads(run("--model-dir", "--help", status=2).stderr)["error"]["code"] == "usage"

    meetings = scratch / "meetings"
    meetings.mkdir()
    assert json.loads(run("meetings", "list", "--root", meetings).stdout) == []
    assert json.loads(run("meetings", "show", "missing", "--root", meetings, status=1).stderr)["error"]["code"] == "operation_failed"
    assert json.loads(run("meetings", "list", "--frob", status=2).stderr)["error"]["code"] == "usage"
    assert json.loads(run("meetings", "process", scratch, "--preset", "slow", status=2).stderr)["error"]["code"] == "usage"
    assert json.loads(run("meetings", "process", scratch, status=2).stderr)["error"]["code"] == "usage"
    assert json.loads(run("meetings", "simulate", "--system", scratch / "missing.wav", status=2).stderr)["error"]["code"] == "usage"

    recordings = scratch / "recordings"
    recordings.mkdir()
    assert json.loads(run("recordings", "list", "--root", recordings).stdout) == []
    assert json.loads(run("recordings", "show", "missing", "--root", recordings, status=1).stderr)["error"]["code"] == "operation_failed"
    for command in ("import", "summarize"):
        error = json.loads(run("recordings", command, "missing", status=2).stderr)["error"]
        assert error["code"] == "usage" and f"{command} needs --root" in error["message"]
    assert json.loads(run("recordings", "list", "--root", audio, status=1).stderr)["error"]["code"] == "operation_failed"
    # Refused before anything is fetched, for what the link on stdin says.
    assert "isn't secure" in run("recordings", "import", "-", "--root", recordings, status=1, input="http://example.com/a.mp4\n").stderr
    # A stage that fails fails the command, and what was saved is still printed.
    broken = scratch / "broken.mov"
    broken.write_text("not a movie")
    failed = run("recordings", "import", broken, "--root", recordings, "--one-voice", status=1)
    assert json.loads(failed.stdout)["recording"]["transcript"]["status"] == "failed"
    assert "broken.mov" in failed.stderr

    invalid = scratch / "invalid.jsonl"
    invalid.write_text("{not json}\n")
    failure = json.loads(run("eval", invalid, fixtures / "B.jsonl", status=1).stderr)
    assert "line 1" in failure["error"]["message"]

assert json.loads(run("--unknown", status=2).stderr)["error"]["code"] == "usage"

# The MCP server: every stdout line is one JSON-RPC answer, and a notification gets none. It reads only the folders it's given.
# The app's opt-in for signed videos adds no tool here, where nothing could be added.
os.environ["GOBLIN_AUTOMATIC_IMPORTS"] = "1"
with tempfile.TemporaryDirectory(prefix="goblin-mcp-smoke-") as temporary:
    requests = [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-06-18", "capabilities": {}}},
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
        *({"jsonrpc": "2.0", "id": 3 + index, "method": "tools/call", "params": {"name": name, "arguments": arguments}}
          for index, (name, arguments) in enumerate([("list_meetings", {}), ("list_recordings", {}),
                                                     ("import_recording", {"url": "https://example.com/talk.mp4"}),
                                                     ("search_library", {"query": "kestrel"})])),
    ]

    def mcp(*folders):
        lines = run("mcp", *folders, input="".join(json.dumps(r) + "\n" for r in requests)).stdout.splitlines()
        answers = [json.loads(line) for line in lines]
        assert [answer["id"] for answer in answers] == [1, 2, 3, 4, 5, 6], lines
        return answers, [(answer["result"]["isError"], answer["result"]["content"][0]["text"]) for answer in answers[2:]]

    # Apart, so each has to be read from the folder that was named for it.
    root, library = Path(temporary, "meetings"), Path(temporary, "recordings")
    root.mkdir()
    broken = Path(temporary, "kestrel.mov")
    broken.write_text("not a movie")
    run("recordings", "import", broken, "--root", library, "--one-voice", status=1)

    answers, (meetings, recordings, added, found) = mcp("--root", root)
    assert answers[0]["result"]["serverInfo"]["name"] == "goblin"
    assert [tool["name"] for tool in answers[1]["result"]["tools"]] == [
        "list_meetings", "search_meetings", "get_transcript", "get_notes", "search_library", "list_recordings", "get_recording",
        "get_recording_transcript", "get_key_pictures", "import_recording", "get_import_status"]
    assert meetings == (False, "No meetings match.")
    assert recordings[0] and "--recordings-root" in recordings[1]
    assert added[0] and "--recordings-root" in added[1]
    # A refusal here names an option, never a switch in the app's Settings.
    assert not found[0] and "--recordings-root" in found[1] and "Settings" not in "".join(text for _, text in (recordings, added, found))

    # A recordings folder alone never brings the person's own meetings, and nothing is ever added from here.
    _, (meetings, recordings, added, found) = mcp("--recordings-root", library)
    assert meetings[0] and "--root" in meetings[1]
    assert not recordings[0] and "# kestrel\n" in recordings[1]
    assert added == (True, "Only the gob.lin app can add recordings for an AI app.")
    assert not found[0] and "--root" in found[1] and "Settings" not in found[1]
    for flags in [("--root",), ("--root", "--recordings-root"), ("--root", temporary, "--root", temporary), ("--frob", temporary)]:
        assert json.loads(run("mcp", *flags, status=2).stderr)["error"]["code"] == "usage"

# Real GoblinApp executable on isolated synthetic storage (export + mcp).
app_binary = binary_directory / "GoblinApp"
ran_app_smoke = app_binary.is_file()
if ran_app_smoke:
    import hashlib
    import plistlib

    def run_app(*arguments, env_dir, status=0, input=None, extra_env=None):
        env = dict(os.environ)
        env["GOBLIN_DATA_DIR"] = str(env_dir)
        if extra_env:
            env.update(extra_env)
        result = subprocess.run([str(app_binary), *map(str, arguments)], input=input, env=env, capture_output=True, text=True, timeout=20)
        assert result.returncode == status, (arguments, result.returncode, result.stdout, result.stderr)
        return result

    with tempfile.TemporaryDirectory(prefix="goblin-app-export-smoke-") as temporary:
        data_dir = Path(temporary)
        meetings_dir = data_dir / "Meetings"
        recordings_dir = data_dir / "Recordings"
        meetings_dir.mkdir()
        recordings_dir.mkdir()

        # Seed a ready synced meeting (Sync Meetings ON, Record meetings OFF).
        meeting_folder = "2027-01-15 080000 Synced standup"
        meeting_id = hashlib.sha256(meeting_folder.encode("utf-8")).hexdigest()
        m_dir = meetings_dir / meeting_folder
        m_dir.mkdir()
        (m_dir / "session.json").write_text(json.dumps({
            "title": "Synced standup", "kind": "call", "source": "Zoom", "target": "Zoom",
            "startedAt": "2027-01-15T08:00:00Z", "endedAt": "2027-01-15T08:15:00Z",
            "maximumBacklog": 0, "decodeMilliseconds": []
        }))
        (m_dir / "microphone.wav").write_bytes(b"RIFF0000WAVE")
        (m_dir / "transcript.json").write_text(json.dumps([
            {"id": "22222222-2222-4222-8222-222222222222", "speaker": "Sam", "label": "Speaker 2", "track": "system", "start": 2.0, "end": 6.0, "text": "Ready for launch.", "words": []}
        ]))
        (meetings_dir / ".sync.json").write_text(json.dumps({"enabled": True}))

        # Seed a core-ready X /video/2 recording with a verified frame and summary running.
        rec_id = "11111111-2222-4333-8444-555555555555"
        r_dir = recordings_dir / rec_id
        (r_dir / "frames").mkdir(parents=True)
        (r_dir / "frames" / "frame1.heic").write_bytes(b"synthetic-heic")
        (r_dir / "media.mp4").write_bytes(b"synthetic-video")
        (r_dir / "recording.json").write_text(json.dumps({
            "id": rec_id, "title": "Clip two", "addedAt": 1800000000, "titled": False,
            "source": {"name": "x.com", "link": {
                "identity": "https://x.com/demo/status/777/video/2",
                "page": "https://x.com/demo/status/777/video/2",
                "needsFreshLink": False, "automatic": True, "channel": "demo"
            }},
            "media": {"duration": 45, "hasAudio": True, "hasVideo": True, "width": 720, "height": 1280},
            "download": {"status": "done"}, "transcript": {"status": "done"},
            "pictures": {"status": "done"}, "summary": {"status": "running"}
        }))
        (r_dir / "transcript.json").write_text(json.dumps({
            "turns": [{"id": "33333333-3333-4333-8333-333333333333", "speaker": "Speaker 1", "label": "Speaker 1", "track": "system", "start": 1.0, "end": 4.0, "text": "Clip two speech.", "words": []}],
            "engine": "test", "hasWordTimes": True, "createdAt": 1800000001
        }))
        (r_dir / "moments.json").write_text(json.dumps([
            {"id": 1, "file": "frame1.heic", "at": 5.0, "spans": [{"start": 5.0, "end": 10.0}], "width": 720, "height": 1280, "reason": "scene", "text": "On slide"}
        ]))

        # With Sync Meetings ON alone (no opt-in, Record meetings OFF, recordings OFF): nothing is exposed!
        lines0 = [json.loads(l) for l in run_app("export", env_dir=data_dir).stdout.splitlines()]
        assert [r["op"] for r in lines0] == ["checkpoint"]
        assert lines0[0]["sources"] == {"meetings": False, "recordings": False}
        mcp_denied_reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25", "capabilities": {}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "list_meetings", "arguments": {}}},
        ]
        mcp_denied = [json.loads(l) for l in run_app(
            "mcp", env_dir=data_dir, input="".join(json.dumps(r) + "\n" for r in mcp_denied_reqs)
        ).stdout.splitlines()]
        assert mcp_denied[1]["result"]["isError"] is True
        assert "Let AI apps read meetings" in mcp_denied[1]["result"]["content"][0]["text"]

        # Opt into synced meetings only: meeting exports with opaque sha256 ID; recordings stay off.
        with (data_dir / "preferences.plist").open("wb") as handle:
            plistlib.dump({"mcpSyncedMeetingsEnabled": True}, handle)
        lines1 = [json.loads(l) for l in run_app("export", "--since", lines0[0]["nextCursor"], env_dir=data_dir).stdout.splitlines()]
        assert [r["op"] for r in lines1] == ["upsert", "checkpoint"]
        assert lines1[0]["id"] == meeting_id and lines1[0]["kind"] == "meeting"
        assert lines1[1]["sources"] == {"meetings": True, "recordings": False}
        assert not lines1[1]["more"]
        marker = json.loads((data_dir / "export.rev").read_text())
        assert f"{marker['epoch']}:{marker['seq']}" == lines1[1]["nextCursor"]

        # Enable recordings + imports in synthetic preferences.plist: recording exports incrementally!
        with (data_dir / "preferences.plist").open("wb") as handle:
            plistlib.dump({"mcpSyncedMeetingsEnabled": True, "mcpRecordingsEnabled": True, "mcpImportsEnabled": True}, handle)
        lines2 = [json.loads(l) for l in run_app("export", "--since", lines1[1]["nextCursor"], env_dir=data_dir).stdout.splitlines()]
        assert [r["op"] for r in lines2] == ["upsert", "checkpoint"]
        assert lines2[0]["id"] == rec_id and lines2[0]["kind"] == "recording"
        assert lines2[0]["url"] == "https://x.com/demo/status/777/video/2"
        assert any(p.get("imagePath", "").endswith("/frames/frame1.heic") for p in lines2[0]["passages"])

        # Expiring raw meeting audio and recording fetched media causes zero export churn.
        (m_dir / "microphone.wav").unlink()
        (r_dir / "media.mp4").unlink()
        lines_no_churn = [json.loads(l) for l in run_app("export", "--since", lines2[1]["nextCursor"], env_dir=data_dir).stdout.splitlines()]
        assert lines_no_churn == [lines2[1]], lines_no_churn

        # Foreign cursor returns sole resync_required; bad args exit 2 with empty stdout.
        resync = [json.loads(l) for l in run_app("export", "--since", "other:0", env_dir=data_dir).stdout.splitlines()]
        assert resync == [{"op": "resync_required", "v": 1}]
        bad = run_app("export", "--limit", "0", env_dir=data_dir, status=2)
        assert bad.stdout == ""

        # Delete meeting & verify opaque delete tombstone on incremental pull, zero deletes on fresh backfill,
        # zero deleted title stored in export-ledger.json, and automatic repair of missing export.rev.
        import shutil
        shutil.rmtree(m_dir)
        (data_dir / "export.rev").unlink()
        lines3 = [json.loads(l) for l in run_app("export", "--since", lines2[1]["nextCursor"], env_dir=data_dir).stdout.splitlines()]
        assert [r["op"] for r in lines3] == ["delete", "checkpoint"]
        assert lines3[0]["id"] == meeting_id and lines3[0]["kind"] == "meeting"
        assert "Synced standup" not in (data_dir / "export-ledger.json").read_text()
        assert (data_dir / "export.rev").is_file()
        fresh_after_delete = [json.loads(l) for l in run_app("export", env_dir=data_dir).stdout.splitlines()]
        assert [r["op"] for r in fresh_after_delete] == ["upsert", "checkpoint"] and fresh_after_delete[0]["id"] == rec_id

        # Storage error (Meetings is a file, not a directory) exits nonzero with empty stdout.
        broken_dir = data_dir / "broken-env"
        broken_dir.mkdir()
        (broken_dir / "Meetings").write_text("not a dir")
        with (broken_dir / "preferences.plist").open("wb") as handle:
            plistlib.dump({"meetings.enabled": True}, handle)
        err = run_app("export", env_dir=broken_dir, status=1)
        assert err.stdout == "" and err.stderr != ""

        # Real GoblinApp mcp honors sync-only opt-in and returns structuredContent on get_import_status & import_automatic_recording!
        (m_dir).mkdir()
        (m_dir / "session.json").write_text(json.dumps({
            "title": "Synced standup", "kind": "call", "source": "Zoom", "target": "Zoom",
            "startedAt": "2027-01-15T08:00:00Z", "endedAt": "2027-01-15T08:15:00Z",
            "maximumBacklog": 0, "decodeMilliseconds": []
        }))
        (m_dir / "transcript.json").write_text(json.dumps([
            {"id": "22222222-2222-4222-8222-222222222222", "speaker": "Sam", "label": "Speaker 2", "track": "system", "start": 2.0, "end": 6.0, "text": "Ready for launch.", "words": []}
        ]))
        mcp_reqs = [
            {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-11-25", "capabilities": {}}},
            {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": "list_meetings", "arguments": {}}},
            {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "get_import_status", "arguments": {"recording_id": rec_id}}},
            {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "import_automatic_recording", "arguments": {
                "job_id": "aaaa0000-0000-4000-8000-000000000001", "url": "https://x.com/demo/status/777/video/2", "signature": "invalid"
            }}},
        ]
        mcp_out = [json.loads(l) for l in run_app(
            "mcp", env_dir=data_dir, extra_env={"GOBLIN_AUTOMATIC_IMPORTS": "1"},
            input="".join(json.dumps(r) + "\n" for r in mcp_reqs)
        ).stdout.splitlines()]
        assert not mcp_out[1]["result"]["isError"] and "Synced standup" in mcp_out[1]["result"]["content"][0]["text"]
        status_sc = mcp_out[2]["result"]["structuredContent"]
        assert status_sc["status"] == "ready" and status_sc["ready"] is True
        assert status_sc["summary_status"] == "running" and status_sc["url"] == "https://x.com/demo/status/777/video/2"
        auto_sc = mcp_out[3]["result"]["structuredContent"]
        assert mcp_out[3]["result"]["isError"] is True and auto_sc["status"] == "app_unavailable"
        assert auto_sc["failure"] == {"code": "app_not_running", "retryable": True, "stage": "import"}

app_status = "GoblinApp export" if ran_app_smoke else "GoblinApp export skipped (not built)"
print(f"CLI smoke passed: JSON/JSONL, recorded replay, isolated history export, ID-aligned eval, structured failures, local-only missing-model result, MCP stdio, {app_status}.")
