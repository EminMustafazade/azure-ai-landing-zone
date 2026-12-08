#!/usr/bin/env python3
"""Live smoke test for a deployed AI landing zone.

Proves the four things the design promises:
  1. The model cannot be called directly from the internet.
  2. The gateway rejects callers without a team key.
  3. Every team can call the model through the gateway.
  4. A team that burns through its token budget gets 429 from the gateway.

Usage:
  terraform -chdir=infra output -json > outputs.json
  python scripts/smoke_test.py outputs.json

Standard library only.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass, field

TIMEOUT = 60
QUOTA_MAX_CALLS = 30


@dataclass
class Result:
    name: str
    passed: bool
    detail: str


@dataclass
class Report:
    results: list[Result] = field(default_factory=list)

    def add(self, name: str, passed: bool, detail: str) -> None:
        self.results.append(Result(name, passed, detail))
        print(f"[{'PASS' if passed else 'FAIL'}] {name}: {detail}", flush=True)

    @property
    def ok(self) -> bool:
        return bool(self.results) and all(r.passed for r in self.results)

    def markdown(self) -> str:
        lines = ["## AI landing zone smoke test", "", "| Check | Result | Detail |", "|---|---|---|"]
        for r in self.results:
            lines.append(f"| {r.name} | {'pass' if r.passed else 'FAIL'} | {r.detail} |")
        return "\n".join(lines) + "\n"


# --------------------------------------------------------------------------- #
# HTTP
# --------------------------------------------------------------------------- #
@dataclass
class Response:
    status: int
    headers: dict
    body: dict | str


def post(url: str, payload: dict, headers: dict | None = None) -> Response:
    req = urllib.request.Request(url, data=json.dumps(payload).encode(), method="POST")
    req.add_header("Content-Type", "application/json")
    for k, v in (headers or {}).items():
        req.add_header(k, v)
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT) as r:
            raw = r.read().decode("utf-8", "replace")
            status, hdrs = r.status, {k.lower(): v for k, v in r.headers.items()}
    except urllib.error.HTTPError as e:
        raw = e.read().decode("utf-8", "replace") if e.fp else ""
        status, hdrs = e.code, {k.lower(): v for k, v in (e.headers or {}).items()}
    except (urllib.error.URLError, TimeoutError) as e:
        return Response(0, {}, f"connection error: {e}")
    try:
        body: dict | str = json.loads(raw)
    except json.JSONDecodeError:
        body = raw
    return Response(status, hdrs, body)


def chat_payload(model: str, prompt: str, max_tokens: int = 200) -> dict:
    return {
        "model": model,
        "messages": [{"role": "user", "content": prompt}],
        "max_completion_tokens": max_tokens,
        "reasoning_effort": "minimal",
    }


def usage_tokens(resp: Response) -> int:
    if isinstance(resp.body, dict):
        return int((resp.body.get("usage") or {}).get("total_tokens") or 0)
    return 0


# --------------------------------------------------------------------------- #
# Checks
# --------------------------------------------------------------------------- #
def entra_token() -> str | None:
    """Data-plane token for the current az login (the pipeline identity), if available."""
    try:
        out = subprocess.run(
            ["az", "account", "get-access-token", "--resource", "https://cognitiveservices.azure.com",
             "--query", "accessToken", "-o", "tsv"],
            capture_output=True, text=True, timeout=60, check=True)
        return out.stdout.strip() or None
    except (OSError, subprocess.SubprocessError):
        return None


def error_text(resp: "Response") -> str:
    if isinstance(resp.body, dict):
        err = resp.body.get("error") or {}
        if isinstance(err, dict):
            return f"{err.get('code', '')} {err.get('message', '')}".strip()
    return str(resp.body)[:200]


def check_direct_access_blocked(report: Report, openai_endpoint: str, model: str,
                                token: str | None = None) -> None:
    """Call the model straight from the internet with a VALID Entra token.

    Without credentials Azure answers 401 before it looks at network rules, which proves
    nothing. With a token for an identity that holds the OpenAI User role, the only thing
    left that can stop the call is the network: expect 403.
    """
    url = openai_endpoint.rstrip("/") + "/openai/v1/chat/completions"
    headers = {"Authorization": f"Bearer {token}"} if token else {}
    resp = post(url, chat_payload(model, "ping", 5), headers)
    detail = f"authorized direct call returned {resp.status or 'no connection'}"
    if not token:
        report.add("Model not reachable from internet", False, "could not get an Entra token to test with")
        return
    if resp.status in (0, 403):
        msg = error_text(resp)
        report.add("Model not reachable from internet", True, detail + (f" ({msg[:90]})" if msg else ""))
    elif resp.status == 200:
        report.add("Model not reachable from internet", False, detail + ": the model answered from the internet")
    else:
        report.add("Model not reachable from internet", False, f"{detail}: {error_text(resp)[:120]}")


def check_gateway_requires_key(report: Report, gateway: str, model: str) -> None:
    resp = post(f"{gateway}/openai/v1/chat/completions", chat_payload(model, "ping", 5))
    report.add("Gateway rejects calls without a key", resp.status == 401, f"no-key call returned {resp.status}")


def call_with_retry(url: str, payload: dict, key: str, attempts: int = 8, wait: float = 20) -> Response:
    """A new APIM instance can need a few minutes before VNet routing and DNS settle."""
    resp = Response(0, {}, "")
    for i in range(attempts):
        resp = post(url, payload, {"api-key": key})
        if resp.status not in (0, 500, 502, 503, 504):
            return resp
        if i < attempts - 1:
            print(f"  gateway returned {resp.status}, retrying in {wait:.0f}s ({i + 1}/{attempts})", flush=True)
            time.sleep(wait)
    return resp


def check_team_access(report: Report, gateway: str, model: str, team: str, key: str) -> None:
    resp = call_with_retry(f"{gateway}/openai/v1/chat/completions", chat_payload(model, "Reply with the word ok."), key)
    remaining = resp.headers.get("x-ratelimit-remaining-tokens")
    passed = resp.status == 200 and usage_tokens(resp) > 0
    detail = f"HTTP {resp.status}, {usage_tokens(resp)} tokens"
    if remaining is not None:
        detail += f", {remaining} tokens left this minute"
    if not passed and isinstance(resp.body, dict):
        detail += f", error: {json.dumps(resp.body)[:160]}"
    report.add(f"Team `{team}` can call the model", passed, detail)


def check_quota_enforced(report: Report, gateway: str, model: str, team: str, key: str, tpm: int,
                         sleep=time.sleep) -> None:
    prompt = "Write about 150 words on why platform teams set budgets for shared services."
    used = 0
    for n in range(1, QUOTA_MAX_CALLS + 1):
        resp = post(f"{gateway}/openai/v1/chat/completions", chat_payload(model, prompt, 400), {"api-key": key})
        if resp.status == 429:
            retry = resp.headers.get("retry-after", "?")
            report.add(f"Token budget enforced for `{team}` ({tpm} TPM)", True,
                       f"429 after {n - 1} calls and ~{used} tokens, Retry-After {retry}s")
            return
        if resp.status != 200:
            report.add(f"Token budget enforced for `{team}` ({tpm} TPM)", False, f"unexpected HTTP {resp.status} on call {n}")
            return
        used += usage_tokens(resp)
        sleep(0.2)
    report.add(f"Token budget enforced for `{team}` ({tpm} TPM)", False,
               f"no 429 after {QUOTA_MAX_CALLS} calls and ~{used} tokens")


def value(outputs: dict, key: str):
    v = outputs[key]
    return v["value"] if isinstance(v, dict) and "value" in v else v


def run(outputs: dict) -> Report:
    report = Report()
    gateway = value(outputs, "gateway_url").rstrip("/")
    openai_endpoint = value(outputs, "openai_endpoint")
    model = value(outputs, "model_deployment")
    keys: dict = value(outputs, "team_keys")
    teams: dict = value(outputs, "teams")

    check_direct_access_blocked(report, openai_endpoint, model, entra_token())
    check_gateway_requires_key(report, gateway, model)
    for team, key in keys.items():
        check_team_access(report, gateway, model, team, key)

    smallest = min(teams, key=lambda t: teams[t]["tokens_per_minute"])
    print(f"Waiting 60s so {smallest}'s token window resets before the quota test...", flush=True)
    time.sleep(60)
    check_quota_enforced(report, gateway, model, smallest, keys[smallest], teams[smallest]["tokens_per_minute"])
    return report


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(__doc__)
        return 2
    with open(argv[1], encoding="utf-8") as fh:
        outputs = json.load(fh)
    report = run(outputs)
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a", encoding="utf-8") as fh:
            fh.write(report.markdown())
    print()
    print(report.markdown())
    return 0 if report.ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
