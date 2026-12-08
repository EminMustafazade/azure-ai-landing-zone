import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
import smoke_test as st  # noqa: E402

OK = st.Response(200, {"x-ratelimit-remaining-tokens": "5800"}, {"usage": {"total_tokens": 42}})


def test_direct_access_403_with_valid_token_passes(monkeypatch):
    seen = {}

    def fake_post(url, payload, headers=None):
        seen.update(headers or {})
        return st.Response(403, {}, {"error": {"code": "403", "message": "Public access is disabled."}})

    monkeypatch.setattr(st, "post", fake_post)
    r = st.Report()
    st.check_direct_access_blocked(r, "https://oai.openai.azure.com/", "m", token="tok")
    assert r.ok and seen["Authorization"] == "Bearer tok"
    assert "Public access is disabled" in r.results[0].detail


def test_direct_access_200_fails(monkeypatch):
    monkeypatch.setattr(st, "post", lambda *a, **k: OK)
    r = st.Report()
    st.check_direct_access_blocked(r, "https://oai.openai.azure.com/", "m", token="tok")
    assert not r.ok and "answered from the internet" in r.results[0].detail


def test_direct_access_401_is_not_proof(monkeypatch):
    monkeypatch.setattr(st, "post", lambda *a, **k: st.Response(401, {}, {"error": {"code": "PermissionDenied"}}))
    r = st.Report()
    st.check_direct_access_blocked(r, "https://oai.openai.azure.com/", "m", token="tok")
    assert not r.ok


def test_direct_access_without_token_fails_loudly(monkeypatch):
    r = st.Report()
    st.check_direct_access_blocked(r, "https://oai.openai.azure.com/", "m", token=None)
    assert not r.ok and "Entra token" in r.results[0].detail


def test_gateway_requires_key(monkeypatch):
    monkeypatch.setattr(st, "post", lambda *a, **k: st.Response(401, {}, {}))
    r = st.Report()
    st.check_gateway_requires_key(r, "https://gw", "m")
    assert r.ok


def test_team_access_reports_remaining_tokens(monkeypatch):
    monkeypatch.setattr(st, "post", lambda *a, **k: OK)
    r = st.Report()
    st.check_team_access(r, "https://gw", "m", "support-bot", "key")
    assert r.ok and "5800 tokens left" in r.results[0].detail


def test_team_access_retries_while_gateway_warms_up(monkeypatch):
    calls = iter([st.Response(503, {}, ""), st.Response(0, {}, ""), OK])
    monkeypatch.setattr(st, "post", lambda *a, **k: next(calls))
    monkeypatch.setattr(st.time, "sleep", lambda s: None)
    r = st.Report()
    st.check_team_access(r, "https://gw", "m", "t", "k")
    assert r.ok


def test_quota_enforced_when_429_appears():
    seq = iter([OK, OK, OK, st.Response(429, {"retry-after": "37"}, {})])
    r = st.Report()
    orig = st.post
    st.post = lambda *a, **k: next(seq)
    try:
        st.check_quota_enforced(r, "https://gw", "m", "finance", "k", 1500, sleep=lambda s: None)
    finally:
        st.post = orig
    assert r.ok
    assert "429 after 3 calls" in r.results[0].detail and "Retry-After 37s" in r.results[0].detail


def test_quota_not_enforced_fails(monkeypatch):
    monkeypatch.setattr(st, "post", lambda *a, **k: OK)
    r = st.Report()
    st.check_quota_enforced(r, "https://gw", "m", "finance", "k", 1500, sleep=lambda s: None)
    assert not r.ok


def test_value_handles_terraform_output_shape():
    assert st.value({"a": {"value": 1, "sensitive": False}}, "a") == 1
    assert st.value({"a": 2}, "a") == 2


def test_markdown_table():
    r = st.Report()
    r.add("x", True, "fine")
    r.add("y", False, "broken")
    md = r.markdown()
    assert "| x | pass | fine |" in md and "| y | FAIL | broken |" in md
    assert not r.ok
