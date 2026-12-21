#!/usr/bin/env python3
"""Build the success / failure notification for the CI/CD pipeline.

Runs as the last step of .github/workflows/ci-cd.yml (``if: always()``).
Reads the outcome of every pipeline step from environment variables, works out
which stage failed (if any), and writes:

  reports/email.html, reports/email.txt   bodies for the email step
  $GITHUB_OUTPUT                           subject, status, failed_stage, attachments, priority
  $GITHUB_STEP_SUMMARY                     the same report on the run's summary page

Standard library only, so it also works if dependency installation failed.
"""
from __future__ import annotations

import html
import json
import os
import re
from datetime import datetime, timezone
from pathlib import Path

REPORTS = Path(os.getenv("REPORTS_DIR", "reports"))

# (stage label, step-outcome env vars, log files, what a failure here means)
STAGES = [
    ("Checkout", ["O_CHECKOUT"], [],
     "The repository could not be checked out. Nothing was built or deployed."),
    ("Install dependencies", ["O_SETUP_PYTHON", "O_INSTALL"], [],
     "pip could not install requirements.txt / requirements-dev.txt. Tests did not run; "
     "nothing was built or deployed."),
    ("Test", ["O_TEST"], ["pytest.log"],
     "One or more pytest tests failed. The pipeline stopped at the test gate: Build, Push and "
     "Deploy were skipped, so EC2 is still running the previous version."),
    ("Build", ["O_BUILD", "O_SMOKE"], ["build.log", "smoke.log"],
     "The Docker image failed to build or failed its local smoke test (/health). Nothing was "
     "pushed to ECR or deployed."),
    ("Push to ECR", ["O_AWS_CREDS", "O_ECR_LOGIN", "O_PUSH"], ["push.log"],
     "Could not authenticate to AWS/ECR or push the image. EC2 is still running the previous "
     "version."),
    ("Deploy to EC2", ["O_SG_OPEN", "O_DEPLOY"], ["deploy.log"],
     "The deploy over SSH failed, or the new container did not pass the on-instance /health "
     "check (deploy gate)."),
    ("Verify (/health)", ["O_VERIFY"], ["verify.log"],
     "The container was started but /health was not healthy for this commit when called from "
     "the pipeline (check the security group / app port and the container logs)."),
]

ICON = {"success": "✅", "failure": "❌", "skipped": "⏭️", "cancelled": "⚠️", "not run": "–"}
COLOR = {"success": "#1a7f37", "failure": "#cf222e", "cancelled": "#9a6700"}


def env(name: str, default: str = "") -> str:
    return os.getenv(name, default) or default


def stage_status(outcome_vars: list[str]) -> str:
    outcomes = [env(v) for v in outcome_vars]
    if "failure" in outcomes:
        return "failure"
    if "cancelled" in outcomes:
        return "cancelled"
    if "success" in outcomes:
        return "success"
    if outcomes and all(o == "skipped" for o in outcomes):
        return "skipped"
    return "not run"


def read_log(name: str) -> str:
    path = REPORTS / name
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""


def tail(text: str, lines: int = 40) -> str:
    return "\n".join(text.rstrip().splitlines()[-lines:])


def strip_ansi(text: str) -> str:
    return re.sub(r"\x1b\[[0-9;]*[A-Za-z]", "", text)


def write_output(key: str, value: str) -> None:
    out = os.getenv("GITHUB_OUTPUT")
    if not out:
        print(f"{key}={value}")
        return
    with open(out, "a", encoding="utf-8") as fh:
        if "\n" in value:
            fh.write(f"{key}<<__EOF__\n{value}\n__EOF__\n")
        else:
            fh.write(f"{key}={value}\n")


def main() -> None:
    REPORTS.mkdir(parents=True, exist_ok=True)

    job_status = env("JOB_STATUS", "failure")
    repo = env("REPO", "unknown/repo")
    repo_name = repo.split("/")[-1]
    branch = env("BRANCH", "unknown")
    sha = env("SHA", "unknown")
    sha7 = sha[:7]
    server = env("SERVER_URL", "https://github.com")
    run_url = env("RUN_URL") or f"{server}/{repo}/actions/runs/{env('RUN_ID')}"
    commit_url = f"{server}/{repo}/commit/{sha}"
    commit_msg = env("COMMIT_MSG", "(no commit message - manual run)").strip()
    actor = env("ACTOR", "unknown")
    event = env("EVENT", "push")
    run_label = f"#{env('RUN_NUMBER', '?')} (attempt {env('RUN_ATTEMPT', '1')})"
    image_tag = env("IMAGE_TAG", sha)
    image_uri = env("IMAGE_URI")
    ec2_host = env("EC2_HOST", "(EC2_HOST secret not set)")
    app_port = env("APP_PORT", "5000")
    app_url = f"http://{ec2_host}:{app_port}/" if env("EC2_HOST") else "n/a"
    health = env("HEALTH")
    now = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")

    deploy_log = strip_ansi(read_log("deploy.log"))
    instance_id = env("INSTANCE_ID")
    if not instance_id or instance_id == "unknown":
        m = re.findall(r"^DEPLOY_INSTANCE_ID=(\S+)", deploy_log, re.M)
        instance_id = m[-1] if m else "unknown"
    rolled_back = re.findall(r"^DEPLOY_ROLLED_BACK_TO=(\S+)", deploy_log, re.M)

    statuses = [(label, stage_status(vars_), logs, why) for label, vars_, logs, why in STAGES]
    by_label = {label: st for label, st, _, _ in statuses}

    if not env("IMAGE_URI"):
        image_uri = f"{env('ECR_REPOSITORY', '?')}:{image_tag} - NOT pushed to ECR"
    if by_label["Deploy to EC2"] in ("skipped", "not run"):
        ec2_target = f"{ec2_host} - not touched (deploy did not run; previous version still live)"
    elif rolled_back:
        ec2_target = f"{ec2_host} (instance {instance_id}) - rolled back to the previous image"
    else:
        ec2_target = f"{ec2_host} (instance {instance_id})"
    failed = next((s for s in statuses if s[1] == "failure"), None)

    if failed is None and job_status == "success" and statuses[-1][1] == "success":
        status = "success"
    elif failed is None and job_status == "cancelled":
        status = "cancelled"
    else:
        status = "failure"

    failed_stage = failed[0] if failed else ("Cancelled" if status == "cancelled" else "")
    if status == "failure" and not failed_stage:
        failed_stage = "Unknown (see run logs)"

    # ---------------- subject ----------------
    if status == "success":
        subject = f"✅ SUCCESS | {repo_name} deployed to EC2 | {branch}@{sha7}"
    elif status == "cancelled":
        subject = f"⚠️ CANCELLED | {repo_name} pipeline | {branch}@{sha7}"
    else:
        subject = f"❌ FAILED at {failed_stage} stage | {repo_name} | {branch}@{sha7}"

    # ---------------- failure details ----------------
    attachments: list[str] = []
    failure_reason = ""
    failing_tests: list[str] = []
    log_excerpt = ""
    if failed:
        failure_reason = failed[3]
        for name in failed[2]:
            text = strip_ansi(read_log(name))
            if text:
                attachments.append(str(REPORTS / name))
                log_excerpt = text  # last existing log of the stage wins
        if failed[0] == "Test":
            log_excerpt = strip_ansi(read_log("pytest.log"))
            # only pytest's result lines ("FAILED test_app.py::test_x - ..."), not log output
            failing_tests = [
                line.strip() if len(line.strip()) <= 240 else line.strip()[:240] + " ..."
                for line in log_excerpt.splitlines()
                if re.match(r"^(FAILED|ERROR) \S+::\S+", line)
            ]
        if failed[0] == "Deploy to EC2" and rolled_back:
            failure_reason += f" The previous version was restored automatically ({rolled_back[-1]})."
        log_excerpt = tail(log_excerpt, 40)

    # ---------------- details table ----------------
    rows: list[tuple[str, str, str | None]] = [  # (label, text, link)
        ("Result", {"success": "SUCCESS - new version deployed and healthy",
                    "failure": f"FAILED at stage: {failed_stage}",
                    "cancelled": "CANCELLED"}[status], None),
    ]
    if status == "failure":
        rows.append(("Failed stage", failed_stage, None))
    rows += [
        ("Repository", repo, f"{server}/{repo}"),
        ("Branch", branch, f"{server}/{repo}/tree/{branch}"),
        ("Commit SHA", sha, commit_url),
        ("Commit message", commit_msg.splitlines()[0] if commit_msg else "", None),
        ("Triggered by", f"{actor} ({event})", None),
        ("Docker image (ECR)", image_uri, None),
        ("Image tag", image_tag, None),
        ("EC2 target", ec2_target, None),
    ]
    if status == "success":
        rows.append(("Application URL", app_url, app_url if app_url != "n/a" else None))
        if health:
            rows.append(("Health check", health, None))
    rows += [
        ("Pipeline run", f"{run_label} - open run & logs", run_url),
        ("Finished", now, None),
    ]

    # ---------------- HTML email ----------------
    color = COLOR[status]
    headline = {
        "success": f"Deployment succeeded: {repo_name} @ {sha7}",
        "failure": f"Pipeline FAILED at the {failed_stage} stage",
        "cancelled": "Pipeline run was cancelled",
    }[status]
    td = 'style="padding:6px 10px;border-bottom:1px solid #eee;vertical-align:top;'

    def cell(text: str, link: str | None) -> str:
        t = html.escape(text)
        return f'<a href="{html.escape(link)}" style="color:#0969da">{t}</a>' if link else t

    detail_rows = "\n".join(
        f'<tr><td {td}color:#57606a;white-space:nowrap"><b>{html.escape(k)}</b></td>'
        f'<td {td}font-family:Consolas,Menlo,monospace;font-size:13px;word-break:break-all;'
        f'overflow-wrap:anywhere">{cell(v, link)}</td></tr>'
        for k, v, link in rows
    )
    stage_rows = "\n".join(
        f'<tr><td {td}">{ICON[st]}</td><td {td}">{html.escape(label)}</td>'
        f'<td {td}color:{COLOR.get(st, "#57606a")}">{st}</td></tr>'
        for label, st, _, _ in statuses
    )
    failure_html = ""
    if status == "failure":
        failure_html = (
            f'<h3 style="color:{color};margin:20px 0 6px">What went wrong</h3>'
            f'<p style="margin:0 0 10px">{html.escape(failure_reason or "See the run logs.")}</p>'
        )
        if failing_tests:
            items = "".join(f"<li><code>{html.escape(t)}</code></li>" for t in failing_tests)
            failure_html += f'<p style="margin:0"><b>Failing tests:</b></p><ul>{items}</ul>'
        if log_excerpt:
            failure_html += (
                '<p style="margin:10px 0 4px"><b>Last lines of the stage log</b> '
                '(full log attached):</p><pre style="background:#f6f8fa;border:1px solid #d0d7de;'
                'padding:10px;font-size:12px;white-space:pre-wrap;word-break:break-all">'
                f"{html.escape(log_excerpt)}</pre>"
            )
    button_text = "Investigate the failure in the pipeline logs" if status == "failure" else "View pipeline run"
    html_body = f"""<!doctype html>
<html><body style="margin:0;padding:0;background:#f6f8fa;font-family:-apple-system,Segoe UI,Helvetica,Arial,sans-serif;color:#24292f">
<div style="max-width:720px;margin:20px auto;background:#fff;border:1px solid #d0d7de;border-radius:8px;overflow:hidden">
  <div style="background:{color};color:#fff;padding:18px 22px">
    <div style="font-size:13px;opacity:.9">GitHub Actions CI/CD &middot; {html.escape(repo)}</div>
    <div style="font-size:21px;font-weight:600;margin-top:4px">{ICON[status]} {html.escape(headline)}</div>
  </div>
  <div style="padding:18px 22px">
    <table style="border-collapse:collapse;width:100%;font-size:14px">{detail_rows}</table>
    {failure_html}
    <h3 style="margin:20px 0 6px">Pipeline stages</h3>
    <table style="border-collapse:collapse;font-size:14px">{stage_rows}</table>
    <p style="margin:22px 0 6px"><a href="{html.escape(run_url)}" style="background:{color};color:#fff;
       padding:10px 16px;border-radius:6px;text-decoration:none;font-weight:600">{button_text} &rarr;</a></p>
  </div>
</div></body></html>"""

    # ---------------- plain-text email ----------------
    text_lines = [headline, "=" * len(headline), ""]
    text_lines += [f"{k:<20} {v}" + (f"  <{link}>" if link and link != v else "") for k, v, link in rows]
    if status == "failure":
        text_lines += ["", "What went wrong:", failure_reason]
        if failing_tests:
            text_lines += ["", "Failing tests:"] + [f"  - {t}" for t in failing_tests]
        if log_excerpt:
            text_lines += ["", "Last lines of the stage log:", log_excerpt]
    text_lines += ["", "Pipeline stages:"] + [f"  {ICON[st]} {label}: {st}" for label, st, _, _ in statuses]
    text_lines += ["", f"Run & logs: {run_url}"]
    text_body = "\n".join(text_lines) + "\n"

    (REPORTS / "email.html").write_text(html_body, encoding="utf-8")
    (REPORTS / "email.txt").write_text(text_body, encoding="utf-8")

    # ---------------- job summary ----------------
    summary_path = os.getenv("GITHUB_STEP_SUMMARY")
    if summary_path:
        md = [f"## {ICON[status]} {headline}", "", "| | |", "|---|---|"]
        md += [f"| **{k}** | {f'[{v}]({link})' if link else v.replace('|', '/')} |" for k, v, link in rows]
        md += ["", "### Stages", "", "| Stage | Result |", "|---|---|"]
        md += [f"| {ICON[st]} {label} | {st} |" for label, st, _, _ in statuses]
        if status == "failure":
            md += ["", f"**What went wrong:** {failure_reason}"]
            if failing_tests:
                md += [""] + [f"- `{t}`" for t in failing_tests]
        with open(summary_path, "a", encoding="utf-8") as fh:
            fh.write("\n".join(md) + "\n")

    write_output("status", status)
    write_output("failed_stage", failed_stage)
    write_output("subject", subject)
    write_output("attachments", ",".join(attachments))
    write_output("priority", "high" if status == "failure" else "normal")

    print(json.dumps({"status": status, "failed_stage": failed_stage, "subject": subject,
                      "attachments": attachments}, ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
