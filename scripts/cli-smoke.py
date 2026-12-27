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
assert len(catalog) == 17 and len({model["id"] for model in catalog}) == 17
assert sum(model["recommended"] for model in catalog) == 4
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

print("CLI smoke passed: JSON/JSONL, recorded replay, isolated history export, ID-aligned eval, structured failures, local-only missing-model result, MCP stdio.")
