#!/usr/bin/env python3
"""Roam crash triage, analytics, diagnostics, and user admin CLI.

Talks only to the Roam backend using BACKEND_URL and CRASH_API_KEY, never a
Discord token.

    export BACKEND_URL=https://backend.roam.msd3.io
    export CRASH_API_KEY=...

    roam_crashes.py unreviewed
    roam_crashes.py unreviewed --app-version 1.50 --all-pages
    roam_crashes.py messages <thread_id> --limit 20
    roam_crashes.py download <thread_id> <message_id> --out ./reports
    roam_crashes.py reply <thread_id> --reply-to <message_id> --file body.md
    roam_crashes.py review <thread_id_or_device_id> --by scott --note "known issue"
    roam_crashes.py rules
    roam_crashes.py daily --since 2026-06-01
    roam_crashes.py records --app-version 1.58 --limit 20
    roam_crashes.py backfill
    roam_crashes.py overview --days 30
    roam_crashes.py dau --since 2026-11-01
    roam_crashes.py retention --days 30
    roam_crashes.py versions --days 7
    roam_crashes.py users --release-version 1.60 --limit 25
    roam_crashes.py user <device_id>
    roam_crashes.py reports --app-version 1.60
    roam_crashes.py report <report_id>
    roam_crashes.py crash-summary --limit 20
    roam_crashes.py diagnostics --device-id <device_id>
    roam_crashes.py diagnostic <upload_id> --raw --out diag.json
    roam_crashes.py logs --q "timeout" --level error --limit 50
"""

import argparse
from datetime import datetime, timezone
import json
import os
import shutil
import sys
import urllib.error
import urllib.parse
import urllib.request

TIMEOUT = 120


def _config():
    base = os.environ.get("BACKEND_URL")
    key = os.environ.get("CRASH_API_KEY")
    if not base or not key:
        sys.exit("Set BACKEND_URL and CRASH_API_KEY")
    return base.rstrip("/"), key


def _quote(value):
    return urllib.parse.quote(str(value), safe="")


def _request(path, method="GET", body=None, query=None):
    base, key = _config()
    url = base + path
    if query:
        clean = {k: v for k, v in query.items() if v is not None}
        if clean:
            url += "?" + urllib.parse.urlencode(clean)
    req = urllib.request.Request(url, method=method)
    req.add_header("x-api-key", key)
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        req.add_header("Content-Type", "application/json")
    try:
        return urllib.request.urlopen(req, data, timeout=TIMEOUT)
    except urllib.error.HTTPError as e:
        detail = e.read().decode("utf-8", "replace")[:500]
        sys.exit(f"HTTP {e.code} {method} {url}\n{detail}")


def _json(path, method="GET", body=None, query=None):
    with _request(path, method, body, query) as response:
        raw = response.read()
    return json.loads(raw) if raw else None


def _stream_to_target(path, query=None, out_path=None):
    with _request(path, query=query) as response:
        if out_path:
            parent = os.path.dirname(out_path)
            if parent:
                os.makedirs(parent, exist_ok=True)
            with open(out_path, "wb") as out:
                shutil.copyfileobj(response, out)
            print(f"wrote {out_path} ({os.path.getsize(out_path)} bytes)")
        else:
            shutil.copyfileobj(response, sys.stdout.buffer)
            sys.stdout.buffer.flush()


def _fmt_ms(ms):
    if ms is None:
        return "-"
    try:
        return datetime.fromtimestamp(ms / 1000, tz=timezone.utc).strftime("%Y-%m-%d %H:%M")
    except (OSError, OverflowError, TypeError, ValueError):
        return str(ms)


def _fmt_pct(numerator, denominator):
    if not denominator:
        return "-"
    return f"{(100.0 * numerator / denominator):5.1f}%"


def _review_label(review, fallback=None):
    if review.get("thread_id") is not None:
        return f"thread {review['thread_id']}"
    if review.get("device_id"):
        return f"device {review['device_id']}"
    if review.get("review_key"):
        return f"key {review['review_key']}"
    return str(fallback or "unknown")


def cmd_unreviewed(args):
    crashes, before_ms = [], args.before_ms
    while True:
        page = _json(
            "/v2/crashes",
            query={
                "unreviewed": "true" if not args.include_reviewed else "false",
                "app_version": args.app_version,
                "before_ms": before_ms,
                "limit": args.limit,
            },
        )
        crashes.extend(page["crashes"])
        before_ms = page.get("next_before_ms")
        if not args.all_pages or before_ms is None:
            break

    if args.json:
        print(json.dumps(crashes, indent=2))
        return
    if not crashes:
        print("Nothing outstanding.")
        return
    print(f"{len(crashes)} crash thread(s):\n")
    for c in crashes:
        flag = "UNREVIEWED" if _is_unreviewed(c) else f"reviewed by {c.get('reviewed_by')}"
        print(f"  {_review_label(c)}  [{flag}]")
        print(
            f"    v{c.get('app_version') or '?'}  {c.get('device_type') or '?'}"
            f"  {c.get('os_version') or '?'}"
        )
        print(
            f"    exceptionType={c.get('exception_type')} signal={c.get('signal')}"
            f" termination={c.get('termination_code') or '-'}"
        )
        if c.get("latest_report_id"):
            print(f"    report: {c['latest_report_id']}")
        if c.get("latest_crash_message_id"):
            print(f"    crash message: {c['latest_crash_message_id']}")
        print()


def _is_unreviewed(crash):
    reviewed_at = crash.get("reviewed_at_ms")
    return reviewed_at is None or reviewed_at < crash["latest_crash_at_ms"]


def cmd_messages(args):
    messages = _json(
        f"/v2/discord/threads/{_quote(args.thread_id)}/messages",
        query={"limit": args.limit, "before": args.before, "after": args.after},
    )
    if args.json:
        print(json.dumps(messages, indent=2))
        return
    for m in messages:
        stamp = (m.get("timestamp") or "")[:19]
        print(f"[{stamp}] {m['id']} (author {m['author']['id']})")
        content = (m.get("content") or "").strip()
        if content:
            for line in content.splitlines()[:6]:
                print(f"    {line}")
        for a in m.get("attachments", []):
            print(f"    * attachment {a['id']}  {a['filename']}")
        print()


def cmd_download(args):
    message = _json(
        f"/v2/discord/threads/{_quote(args.thread_id)}/messages/{_quote(args.message_id)}"
    )
    attachments = message.get("attachments", [])
    if args.attachment_id:
        attachments = [a for a in attachments if a["id"] == args.attachment_id]
    if not attachments:
        sys.exit("No matching attachments on that message")

    os.makedirs(args.out, exist_ok=True)
    for a in attachments:
        target = os.path.join(args.out, f"{args.thread_id}_{args.message_id}_{a['filename']}")
        path = (
            f"/v2/discord/threads/{_quote(args.thread_id)}/messages/{_quote(args.message_id)}"
            f"/attachments/{_quote(a['id'])}"
        )
        # Streamed straight to disk; reports can be hundreds of KB and there is
        # no reason to hold one in memory.
        with _request(path) as response, open(target, "wb") as out:
            shutil.copyfileobj(response, out)
        print(f"wrote {target} ({os.path.getsize(target)} bytes)")


def cmd_reply(args):
    content = open(args.file, encoding="utf-8").read() if args.file else args.content
    if not content:
        sys.exit("Provide --content or --file")
    posted = _json(
        f"/v2/discord/threads/{_quote(args.thread_id)}/messages",
        method="POST",
        body={
            "content": content,
            "reply_to_message_id": args.reply_to,
            "notify": args.notify,
        },
    )
    print(f"posted message {posted['id']} in thread {args.thread_id}")


def cmd_review(args):
    review = _json(
        f"/v2/crashes/{_quote(args.thread_id)}/review",
        method="POST",
        body={
            "reviewed_by": args.by,
            "reviewed_message_id": args.reviewed_message_id,
            "matched_rule_id": args.rule,
            "note": args.note,
        },
    )
    print(f"{_review_label(review, args.thread_id)} reviewed by {review.get('reviewed_by')}")


def cmd_unreview(args):
    review = _json(f"/v2/crashes/{_quote(args.thread_id)}/review", method="DELETE")
    print(f"{_review_label(review, args.thread_id)} reopened")


def cmd_rules(args):
    rules = _json("/v2/crashes/rules")
    if args.json:
        print(json.dumps(rules, indent=2))
        return
    for r in rules:
        print(f"{r['id']}\n    {r['title']}")
        conditions = []
        if r.get("exception_type") is not None:
            conditions.append(f"exceptionType={r['exception_type']}")
        if r.get("signal") is not None:
            conditions.append(f"signal={r['signal']}")
        if r.get("termination_code"):
            conditions.append(f"code={r['termination_code']}")
        if r.get("all_of"):
            conditions.append("contains " + ", ".join(r["all_of"]))
        print(f"    when: {'; '.join(conditions) or 'always'}\n")


def _record_query(args):
    return {
        "since": args.since,
        "app_version": args.app_version,
        "thread_id": args.thread_id,
        "include_dev": "true" if args.include_dev else None,
    }


def cmd_daily(args):
    days = _json("/v2/crashes/daily", query=_record_query(args))
    if args.json:
        print(json.dumps(days, indent=2))
        return
    if not days:
        print("No crash records.")
        return
    peak = max(d["crashes"] for d in days)
    for d in days:
        bar = "#" * max(1, round(40 * d["crashes"] / peak))
        print(f"  {d['day']}  {d['crashes']:5d} crashes  {d['devices']:3d} devices  {bar}")
    total = sum(d["crashes"] for d in days)
    print(f"\n  {total} crashes over {len(days)} day(s) with any crash")


def cmd_records(args):
    query = _record_query(args) | {"limit": args.limit, "before_id": args.before_id}
    page = _json("/v2/crashes/records", query=query)
    if args.json:
        print(json.dumps(page, indent=2))
        return
    for r in page["records"]:
        print(
            f"  {r['crash_day']}  v{r.get('app_version') or '?'}  {r.get('device_type') or '?'}"
            f"  exc={r.get('exception_type')} sig={r.get('signal')}"
            f"  rule={r.get('matched_rule_id') or '-'}  thread {r['thread_id']}"
        )
    if page.get("next_before_id") is not None:
        print(f"\n  more: --before-id {page['next_before_id']}")


def cmd_backfill(args):
    if args.thread_id:
        thread_ids = args.thread_id
    else:
        threads = _json("/v2/discord/threads", query={"archived_pages": args.archived_pages})
        thread_ids = [t["id"] for t in threads]
    total = 0
    for i, thread_id in enumerate(thread_ids, 1):
        result = _json(f"/v2/crashes/{_quote(thread_id)}/backfill", method="POST")
        total += result["crashes_inserted"]
        if result["reports"]:
            print(
                f"  [{i}/{len(thread_ids)}] thread {thread_id}: {result['reports']} report(s),"
                f" {result['crashes_inserted']} new crash(es)"
            )
    print(f"\n  {total} new crash record(s) across {len(thread_ids)} thread(s)")


def cmd_users(args):
    page = _json(
        "/v3/admin/users",
        query={
            "release_version": args.release_version,
            "build_version": args.build_version,
            "os_platform": args.os_platform,
            "os_version": args.os_version,
            "active_since_ms": args.active_since_ms,
            "has_thread": "true" if args.has_thread else None,
            "ai_disabled": "true" if args.ai_disabled else None,
            "developer_unlocked": "true" if args.unlocked else None,
            "search": args.search,
            "before_ms": args.before_ms,
            "limit": args.limit,
        },
    )
    if args.json:
        print(json.dumps(page, indent=2))
        return
    users = page.get("users", [])
    if not users:
        print("No matching users.")
        return
    for u in users:
        ver = u.get("release_version") or "?"
        if u.get("build_version"):
            ver = f"{ver} ({u['build_version']})"
        plat = " ".join(p for p in [u.get("os_platform"), u.get("os_version")] if p) or "?"
        flags = []
        if u.get("developer_unlocked"):
            flags.append("unlocked")
        if u.get("ai_disabled"):
            flags.append("ai-off")
        if u.get("thread_id"):
            flags.append(f"thread:{u['thread_id']}")
        flag_str = f"  [{', '.join(flags)}]" if flags else ""
        print(f"  {u['device_id']}  v{ver}  {plat}  seen {_fmt_ms(u.get('last_seen_at_ms'))}{flag_str}")
    if page.get("next_before_ms") is not None:
        print(f"\n  more: --before-ms {page['next_before_ms']}")


def cmd_user(args):
    detail = _json(f"/v3/admin/users/{_quote(args.device_id)}")
    if args.json:
        print(json.dumps(detail, indent=2))
        return
    u = detail.get("user", detail)
    ver = u.get("release_version") or "?"
    if u.get("build_version"):
        ver = f"{ver} ({u['build_version']})"
    plat = " ".join(p for p in [u.get("os_platform"), u.get("os_version")] if p) or "?"
    print(f"User {u.get('device_id', args.device_id)}")
    print(f"  version:    {ver}")
    print(f"  platform:   {plat}  locale={u.get('user_locale') or '-'}")
    print(f"  thread_id:  {u.get('thread_id') or '-'}")
    print(
        f"  seen:       first {_fmt_ms(u.get('first_seen_at_ms'))},"
        f" last {_fmt_ms(u.get('last_seen_at_ms'))}"
    )
    unlock_str = "yes" if u.get("developer_unlocked") else "no"
    if u.get("developer_unlocked") and u.get("unlocked_by"):
        unlock_str += f" (by {u['unlocked_by']} at {_fmt_ms(u.get('unlocked_at_ms'))})"
    print(f"  unlocked:   {unlock_str}")
    if "ai_disabled" in u:
        print(f"  ai:         {'disabled' if u['ai_disabled'] else 'enabled'}")
    print(
        f"  counts:     messages={detail.get('message_count', 0)}"
        f"  crashes_30d={detail.get('crashes_30d', 0)}"
    )

    history = detail.get("version_history") or []
    if history:
        print(f"\nVersion history ({len(history)}):")
        for h in history[:10]:
            print(
                f"  {_fmt_ms(h.get('seen_at_ms'))}  v{h.get('release_version') or '?'}"
                f" ({h.get('build_version') or '?'})  {h.get('os_platform') or '?'}"
                f" {h.get('os_version') or '?'}"
            )

    activity = detail.get("recent_activity") or []
    if activity:
        print(f"\nRecent activity ({len(activity)}):")
        for a in activity[:10]:
            print(
                f"  {a.get('activity_day', '-')}  requests={a.get('request_count', 0)}"
                f"  v{a.get('release_version') or '?'}"
            )

    crashes = detail.get("recent_crashes") or []
    if crashes:
        print(f"\nRecent crashes ({len(crashes)}):")
        for c in crashes[:10]:
            print(
                f"  {c.get('id', '-')}  {_fmt_ms(c.get('received_at_ms'))}"
                f"  v{c.get('app_version') or '?'}"
                f"  exc={c.get('exception_type')} sig={c.get('signal')}"
                f"  rule={c.get('matched_rule_id') or '-'}"
            )

    diagnostics = detail.get("recent_diagnostics") or []
    if diagnostics:
        print(f"\nRecent diagnostics ({len(diagnostics)}):")
        for d in diagnostics[:10]:
            print(
                f"  {d.get('id', '-')}  {_fmt_ms(d.get('received_at_ms'))}"
                f"  v{d.get('release_version') or '?'}"
                f"  payloads={d.get('payload_count', 0)} logs={d.get('log_count', 0)}"
                f"  errors={d.get('debug_error_count', 0)}"
            )


def cmd_ai(args):
    ai_disabled = args.disable
    user = _json(
        f"/v3/admin/users/{_quote(args.device_id)}/ai",
        method="POST",
        body={"ai_disabled": ai_disabled},
    )
    if args.json:
        print(json.dumps(user, indent=2))
        return
    state = "disabled" if ai_disabled else "enabled"
    print(f"device {user.get('device_id', args.device_id)}: AI responder {state}")


def cmd_unlock(args):
    unlocked = args.grant
    user = _json(
        f"/v3/admin/users/{_quote(args.device_id)}/unlock",
        method="POST",
        body={
            "unlocked": unlocked,
            "post_to_thread": not args.no_thread_post,
            "actor": args.by,
        },
    )
    if args.json:
        print(json.dumps(user, indent=2))
        return
    action = "granted" if unlocked else "revoked"
    print(f"device {user.get('device_id', args.device_id)}: developer unlock {action} (by {args.by})")


def cmd_versions(args):
    rows = _json(
        "/v3/admin/versions",
        query={
            "days": args.days,
            "since": args.since,
            "os_platform": args.os_platform,
        },
    )
    if args.json:
        print(json.dumps(rows, indent=2))
        return
    if not rows:
        print("No version data.")
        return
    for r in rows:
        ver = r.get("release_version") or "?"
        if r.get("build_version"):
            ver = f"{ver} ({r['build_version']})"
        plat = " ".join(p for p in [r.get("os_platform"), r.get("os_version")] if p) or "-"
        active = r.get("active_users", r.get("user_count", 0))
        extra = []
        if r.get("total_users") is not None:
            extra.append(f"total={r['total_users']}")
        if r.get("share") is not None:
            extra.append(f"{100.0 * r['share']:.1f}%")
        suffix = f"  ({', '.join(extra)})" if extra else ""
        print(f"  {ver:<20}  {plat:<18}  active={active:5d}{suffix}")


def cmd_overview(args):
    data = _json("/v3/admin/analytics/overview", query={"days": args.days})
    if args.json:
        print(json.dumps(data, indent=2))
        return
    new_1d = data.get("new_users_1d", data.get("new_users_today"))
    print(f"Analytics overview (window: {args.days}d):")
    print(
        f"  users:      total={data.get('total_users', 0)}"
        f"  with_threads={data.get('users_with_threads', 0)}"
        f"  unlocked={data.get('developer_unlocked_users', 0)}"
    )
    print(
        f"  active:     dau={data.get('dau', 0)}"
        f"  wau={data.get('wau', 0)}"
        f"  mau={data.get('mau', 0)}"
    )
    print(
        f"  new users:  1d={new_1d if new_1d is not None else '-'}"
        f"  7d={data.get('new_users_7d', '-')}"
        f"  30d={data.get('new_users_30d', '-')}"
    )
    crash_line = f"  crashes:    24h={data.get('crashes_24h', 0)}  7d={data.get('crashes_7d', 0)}"
    if data.get("unreviewed_crashes") is not None:
        crash_line += f"  unreviewed={data['unreviewed_crashes']}"
    print(crash_line)
    if data.get("crash_free_dau_pct") is not None or data.get("crash_free_wau_pct") is not None:
        dau_pct = data.get("crash_free_dau_pct")
        wau_pct = data.get("crash_free_wau_pct")
        dau_s = f"{dau_pct:.2f}%" if dau_pct is not None else "-"
        wau_s = f"{wau_pct:.2f}%" if wau_pct is not None else "-"
        print(f"  crash-free: dau={dau_s}  wau={wau_s}")
    if data.get("diagnostic_uploads_7d") is not None:
        print(f"  diagnostics: 7d={data['diagnostic_uploads_7d']}")


def cmd_dau(args):
    rows = _json(
        "/v3/admin/analytics/dau",
        query={
            "since": args.since,
            "until": args.until,
            "os_platform": args.os_platform,
            "release_version": args.release_version,
        },
    )
    if args.json:
        print(json.dumps(rows, indent=2))
        return
    if not rows:
        print("No DAU data.")
        return
    peak = max((r.get("active_users", 0) for r in rows), default=0)
    for r in rows:
        active = r.get("active_users", 0)
        new_u = r.get("new_users", 0)
        reqs = r.get("requests", r.get("total_requests", 0))
        bar = "#" * max(1, round(36 * active / peak)) if peak > 0 and active > 0 else ""
        print(f"  {r['day']}  {active:5d} active  {new_u:4d} new  {reqs:7d} reqs  {bar}")


def cmd_retention(args):
    rows = _json(
        "/v3/admin/analytics/retention",
        query={
            "since": args.since,
            "days": args.days,
            "os_platform": args.os_platform,
            "release_version": args.release_version,
        },
    )
    if args.json:
        print(json.dumps(rows, indent=2))
        return
    if not rows:
        print("No retention cohorts.")
        return
    has_d3 = any("d3_retained" in r for r in rows)
    header = "  cohort       size    D1      "
    if has_d3:
        header += "D3      "
    header += "D7      D14     D30"
    print(header)
    for r in rows:
        size = r.get("cohort_size", 0)
        cols = [_fmt_pct(r.get("d1_retained", 0), size)]
        if has_d3:
            cols.append(_fmt_pct(r.get("d3_retained", 0), size))
        cols.append(_fmt_pct(r.get("d7_retained", 0), size))
        cols.append(_fmt_pct(r.get("d14_retained", 0), size))
        cols.append(_fmt_pct(r.get("d30_retained", 0), size))
        joined = "  ".join(f"{c:>6}" for c in cols)
        print(f"  {r['cohort_day']}  {size:5d}  {joined}")


def cmd_events(args):
    data = _json(
        "/v3/admin/analytics/events",
        query={
            "event_name": args.name,
            "device_id": args.device_id,
            "since": args.since,
            "until": args.until,
            "release_version": args.release_version,
            "raw": "true" if args.raw else None,
            "limit": args.limit,
        },
    )
    if args.json:
        print(json.dumps(data, indent=2))
        return
    if args.raw:
        events = data.get("events", []) if isinstance(data, dict) else data
        if not events:
            print("No events.")
            return
        for e in events:
            props = e.get("properties_json") or ""
            if len(props) > 80:
                props = props[:77] + "..."
            print(
                f"  {_fmt_ms(e.get('occurred_at_ms'))}  {e.get('event_name', '?')}"
                f"  device={e.get('device_id', '?')}  v{e.get('release_version') or '?'}"
                f"  {props}"
            )
    else:
        summary = data.get("summary", []) if isinstance(data, dict) else data
        if not summary:
            print("No event summary rows.")
            return
        for s in summary:
            count = s.get("event_count", s.get("count", 0))
            users = s.get("unique_users", s.get("unique_devices", 0))
            ver = f"  v{s['release_version']}" if s.get("release_version") else ""
            print(
                f"  {s.get('event_day', '-')}  {s.get('event_name', '?'):<28}"
                f"  count={count:5d}  users={users:4d}{ver}"
            )


def cmd_audio(args):
    rows = _json(
        "/v3/admin/analytics/audio",
        query={
            "since": args.since,
            "until": args.until,
            "release_version": args.release_version,
            "os_platform": args.os_platform,
            "transport": args.transport,
            "include_dev": "true" if args.include_dev else None,
        },
    )
    if args.json:
        print(json.dumps(rows, indent=2))
        return
    if not rows:
        print("No audio sessions.")
        return

    def share(count, total):
        return f"{count} ({100 * count / total:.0f}%)" if total else str(count)

    def ms(value):
        return "-" if value is None else f"{value} ms"

    for r in rows:
        n = r["sessions"]
        gap = r["gap_ms_per_minute"]
        print(f"\n{r['release_version']}")
        print(f"  used by    {share(r['users'], r['active_users'])} of {r['active_users']} active users, {n} sessions, {r['listened_hours']:.1f} h")
        print(f"  healthy    {share(r['healthy'], n)}")
        print(f"  problems   no audio {share(r['no_audio'], n)}, failed {share(r['failed'], n)}, choppy {share(r['choppy'], n)}, silent {share(r['silent'], n)}, out of sync {share(r['out_of_sync'], n)}")
        print(f"  locked     {r['locked']} sessions, choppy {share(r['locked_choppy'], r['locked'])}")
        print(f"  other      fell back {share(r['fell_back'], n)}, app exited {share(r['app_exited'], n)}")
        print(f"  timing     first audio {ms(r['median_first_audio_ms'])}, latency {ms(r['median_latency_ms'])} (p90 {ms(r['p90_latency_ms'])}), user offset {ms(r['median_offset_ms'])}, gaps {'-' if gap is None else f'{gap:.0f} ms/min'}")
        print("  transport  " + ", ".join(f"{k} {v}" for k, v in r["transports"].items()))
        for error, count in sorted(r["errors"].items(), key=lambda e: -e[1])[:5]:
            print(f"  error      {count:4d}  {error}")


def cmd_reports(args):
    page = _json(
        "/v3/admin/crashes/reports",
        query={
            "device_id": args.device_id,
            "app_version": args.app_version,
            "installed_version": args.installed_version,
            "matched_rule_id": args.rule,
            "termination_code": args.termination_code,
            "since_ms": args.since_ms,
            "before_ms": args.before_ms,
            "limit": args.limit,
        },
    )
    if args.json:
        print(json.dumps(page, indent=2))
        return
    reports = page.get("reports", [])
    if not reports:
        print("No crash reports.")
        return
    for r in reports:
        ver = f"v{r.get('app_version') or '?'}"
        if r.get("installed_version") and r["installed_version"] != r.get("app_version"):
            ver += f" (inst {r['installed_version']})"
        print(
            f"  {r['id']}  {_fmt_ms(r.get('received_at_ms'))}  {ver}"
            f"  {r.get('device_type') or '?'}  {r.get('os_version') or '?'}"
        )
        print(
            f"    device={r.get('device_id')}  exc={r.get('exception_type')}"
            f" sig={r.get('signal')} code={r.get('termination_code') or '-'}"
            f"  rule={r.get('matched_rule_id') or '-'}  bytes={r.get('report_bytes', 0)}"
        )
    if page.get("next_before_ms") is not None:
        print(f"\n  more: --before-ms {page['next_before_ms']}")


def cmd_report(args):
    _stream_to_target(
        f"/v3/admin/crashes/reports/{_quote(args.report_id)}",
        out_path=args.out,
    )


def cmd_crash_summary(args):
    rows = _json(
        "/v3/admin/crashes/summary",
        query={
            "since_ms": args.since_ms,
            "app_version": args.app_version,
            "limit": args.limit,
        },
    )
    if args.json:
        print(json.dumps(rows, indent=2))
        return
    if not rows:
        print("No crash summary rows.")
        return
    for r in rows:
        latest = r.get("latest_at_ms", r.get("latest_received_at_ms"))
        print(
            f"  crashes={r.get('crash_count', 0):5d}  devices={r.get('affected_devices', 0):4d}"
            f"  v{r.get('app_version') or '?':<8}"
            f"  exc={r.get('exception_type')} sig={r.get('signal')}"
            f" code={r.get('termination_code') or '-'}"
            f"  rule={r.get('matched_rule_id') or '-'}"
            f"  latest={_fmt_ms(latest)}"
        )


def cmd_diagnostics(args):
    page = _json(
        "/v3/admin/diagnostics",
        query={
            "device_id": args.device_id,
            "release_version": args.release_version,
            "since_ms": args.since_ms,
            "before_ms": args.before_ms,
            "limit": args.limit,
        },
    )
    if args.json:
        print(json.dumps(page, indent=2))
        return
    uploads = page.get("uploads", [])
    if not uploads:
        print("No diagnostic uploads.")
        return
    for d in uploads:
        print(
            f"  {d['id']}  {_fmt_ms(d.get('received_at_ms'))}"
            f"  device={d.get('device_id')}  v{d.get('release_version') or '?'}"
            f"  {d.get('os_platform') or '?'} {d.get('os_version') or '?'}"
            f"  payloads={d.get('payload_count', 0)} logs={d.get('log_count', 0)}"
            f"  errors={d.get('debug_error_count', 0)}"
        )
    if page.get("next_before_ms") is not None:
        print(f"\n  more: --before-ms {page['next_before_ms']}")


def cmd_diagnostic(args):
    path = f"/v3/admin/diagnostics/{_quote(args.upload_id)}"
    if args.raw:
        _stream_to_target(path, query={"raw": "true"}, out_path=args.out)
        return
    d = _json(path)
    if args.out:
        parent = os.path.dirname(args.out)
        if parent:
            os.makedirs(parent, exist_ok=True)
        with open(args.out, "w", encoding="utf-8") as out:
            json.dump(d, out, indent=2)
            out.write("\n")
        print(f"wrote {args.out} ({os.path.getsize(args.out)} bytes)")
        return
    if args.json:
        print(json.dumps(d, indent=2))
        return
    print(f"Diagnostic upload {d.get('id', args.upload_id)}")
    print(f"  device_id:  {d.get('device_id')}")
    print(f"  thread_id:  {d.get('thread_id') or '-'}")
    print(f"  received:   {_fmt_ms(d.get('received_at_ms'))}")
    print(
        f"  version:    {d.get('release_version') or '?'}"
        f" ({d.get('build_version') or '?'})"
        f"  {d.get('os_platform') or '?'} {d.get('os_version') or '?'}"
    )
    print(
        f"  counts:     payloads={d.get('payload_count', 0)}"
        f"  logs={d.get('log_count', 0)}"
        f"  debug_errors={d.get('debug_error_count', 0)}"
        f"  devices={d.get('device_count', 0)}"
    )
    if d.get("diagnostics_path"):
        print(f"  path:       {d['diagnostics_path']}")


def cmd_logs(args):
    page = _json(
        "/v3/admin/logs",
        query={
            "q": args.q,
            "device_id": args.device_id,
            "upload_id": args.upload_id,
            "level": args.level,
            "category": args.category,
            "source": args.source,
            "release_version": args.release_version,
            "since_ms": args.since_ms,
            "until_ms": args.until_ms,
            "before_id": args.before_id,
            "limit": args.limit,
        },
    )
    if args.json:
        print(json.dumps(page, indent=2))
        return
    logs = page.get("logs", [])
    if not logs:
        print("No matching logs.")
        return
    for entry in logs:
        stamp = entry.get("logged_at") or _fmt_ms(entry.get("logged_at_ms"))
        level = entry.get("level") or "-"
        scope = "/".join(p for p in [entry.get("category"), entry.get("source")] if p) or "-"
        ver = entry.get("release_version") or "?"
        print(
            f"  [{stamp}] {level:<7} {scope} ({entry.get('device_id')} v{ver})"
            f"  {entry.get('message', '')}"
        )
    if page.get("next_before_id") is not None:
        print(f"\n  more: --before-id {page['next_before_id']}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    p = sub.add_parser("unreviewed", help="list crash threads needing attention")
    p.add_argument("--app-version")
    p.add_argument("--before-ms", type=int)
    p.add_argument("--limit", type=int, default=50)
    p.add_argument("--all-pages", action="store_true")
    p.add_argument("--include-reviewed", action="store_true")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_unreviewed)

    p = sub.add_parser("messages", help="list messages in a thread, newest first")
    p.add_argument("thread_id")
    p.add_argument("--limit", type=int, default=50)
    p.add_argument("--before", help="page backwards from this message id")
    p.add_argument("--after", help="page forwards from this message id")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_messages)

    p = sub.add_parser("download", help="stream a message's attachments to disk")
    p.add_argument("thread_id")
    p.add_argument("message_id")
    p.add_argument("--attachment-id")
    p.add_argument("--out", default="./reports")
    p.set_defaults(func=cmd_download)

    p = sub.add_parser("reply", help="post a reply into a thread")
    p.add_argument("thread_id")
    p.add_argument("--content")
    p.add_argument("--file", help="read the message body from this file")
    p.add_argument("--reply-to", help="message id to reply to")
    p.add_argument("--notify", action="store_true")
    p.set_defaults(func=cmd_reply)

    p = sub.add_parser("review", help="mark a thread or device reviewed")
    p.add_argument("thread_id")
    p.add_argument("--by", default="manual")
    p.add_argument("--reviewed-message-id")
    p.add_argument("--rule")
    p.add_argument("--note")
    p.set_defaults(func=cmd_review)

    p = sub.add_parser("unreview", help="reopen a thread or device for review")
    p.add_argument("thread_id")
    p.set_defaults(func=cmd_unreview)

    p = sub.add_parser("rules", help="list auto-review rules")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_rules)

    def record_filters(p):
        p.add_argument("--since", help="inclusive YYYY-MM-DD, device-local crash day")
        p.add_argument("--app-version")
        p.add_argument("--thread-id")
        p.add_argument("--include-dev", action="store_true", help="keep simulator/debug builds")
        p.add_argument("--json", action="store_true")

    p = sub.add_parser("daily", help="crashes per day from individual crash records")
    record_filters(p)
    p.set_defaults(func=cmd_daily)

    p = sub.add_parser("records", help="list individual crash records, newest first")
    record_filters(p)
    p.add_argument("--limit", type=int, default=50)
    p.add_argument("--before-id", type=int)
    p.set_defaults(func=cmd_records)

    p = sub.add_parser("backfill", help="load crash records from reports already in Discord")
    p.add_argument("thread_id", nargs="*", help="default: every support-forum thread")
    p.add_argument("--archived-pages", type=int, default=4)
    p.set_defaults(func=cmd_backfill)

    p = sub.add_parser("users", help="list and filter active users")
    p.add_argument("--release-version")
    p.add_argument("--build-version")
    p.add_argument("--os-platform")
    p.add_argument("--os-version")
    p.add_argument("--active-since-ms", type=int)
    p.add_argument("--search")
    p.add_argument("--has-thread", action="store_true")
    p.add_argument("--ai-disabled", action="store_true")
    p.add_argument("--unlocked", action="store_true")
    p.add_argument("--limit", type=int, default=50)
    p.add_argument("--before-ms", type=int)
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_users)

    p = sub.add_parser("user", help="inspect one user profile, history, crashes, and diagnostics")
    p.add_argument("device_id")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_user)

    p = sub.add_parser("ai", help="enable or disable the AI responder for a user")
    p.add_argument("device_id")
    group = p.add_mutually_exclusive_group(required=True)
    group.add_argument("--enable", action="store_true")
    group.add_argument("--disable", action="store_true")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_ai)

    p = sub.add_parser("unlock", help="grant or revoke developer unlock for a user")
    p.add_argument("device_id")
    group = p.add_mutually_exclusive_group(required=True)
    group.add_argument("--grant", action="store_true")
    group.add_argument("--revoke", action="store_true")
    p.add_argument("--no-thread-post", action="store_true", help="skip posting notice in Discord thread")
    p.add_argument("--by", default="cli", help="actor recorded on the unlock change")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_unlock)

    p = sub.add_parser("versions", help="version and platform breakdown")
    p.add_argument("--days", type=int, help="lookback window in days (server default: 7)")
    p.add_argument("--since", help="inclusive YYYY-MM-DD")
    p.add_argument("--os-platform")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_versions)

    p = sub.add_parser("overview", help="analytics overview metrics")
    p.add_argument("--days", type=int, default=30)
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_overview)

    p = sub.add_parser("dau", help="daily active and new users chart")
    p.add_argument("--since", help="inclusive YYYY-MM-DD")
    p.add_argument("--until", help="inclusive YYYY-MM-DD")
    p.add_argument("--os-platform")
    p.add_argument("--release-version")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_dau)

    p = sub.add_parser("retention", help="cohort retention table")
    p.add_argument("--since", help="inclusive YYYY-MM-DD")
    p.add_argument("--days", type=int, default=30)
    p.add_argument("--os-platform")
    p.add_argument("--release-version")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_retention)

    p = sub.add_parser("events", help="analytics events summary or raw event rows")
    p.add_argument("--name", help="filter by event_name")
    p.add_argument("--device-id")
    p.add_argument("--since", help="inclusive YYYY-MM-DD")
    p.add_argument("--until", help="inclusive YYYY-MM-DD")
    p.add_argument("--release-version")
    p.add_argument("--raw", action="store_true", help="return raw event rows instead of summary")
    p.add_argument("--limit", type=int)
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_events)

    p = sub.add_parser("audio", help="headphones mode health per app version")
    p.add_argument("--since", help="inclusive YYYY-MM-DD, default 30 days ago")
    p.add_argument("--until", help="inclusive YYYY-MM-DD")
    p.add_argument("--release-version")
    p.add_argument("--os-platform", help="iOS, macOS, watchOS or visionOS")
    p.add_argument("--transport", help="mobile-sas, datagram or watch-relay")
    p.add_argument("--include-dev", action="store_true", help="include debug builds")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_audio)

    p = sub.add_parser("reports", help="list local symbolicated crash reports")
    p.add_argument("--device-id")
    p.add_argument("--app-version")
    p.add_argument("--installed-version")
    p.add_argument("--rule", help="filter by matched_rule_id")
    p.add_argument("--termination-code")
    p.add_argument("--since-ms", type=int)
    p.add_argument("--before-ms", type=int)
    p.add_argument("--limit", type=int, default=50)
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_reports)

    p = sub.add_parser("report", help="stream a local symbolicated crash report")
    p.add_argument("report_id")
    p.add_argument("--out", help="write report to this file instead of stdout")
    p.set_defaults(func=cmd_report)

    p = sub.add_parser("crash-summary", help="top crash signatures")
    p.add_argument("--since-ms", type=int)
    p.add_argument("--app-version")
    p.add_argument("--limit", type=int, default=50)
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_crash_summary)

    p = sub.add_parser("diagnostics", help="list diagnostic uploads")
    p.add_argument("--device-id")
    p.add_argument("--release-version")
    p.add_argument("--since-ms", type=int)
    p.add_argument("--before-ms", type=int)
    p.add_argument("--limit", type=int, default=50)
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_diagnostics)

    p = sub.add_parser("diagnostic", help="inspect a diagnostic upload or stream raw Diagnostics.json")
    p.add_argument("upload_id")
    p.add_argument("--raw", action="store_true", help="stream raw Diagnostics.json")
    p.add_argument("--out", help="write output to this file")
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_diagnostic)

    p = sub.add_parser("logs", help="search indexed diagnostic and crash logs with FTS5")
    p.add_argument("--q", help="FTS5 full-text search query")
    p.add_argument("--device-id")
    p.add_argument("--upload-id")
    p.add_argument("--level")
    p.add_argument("--category")
    p.add_argument("--source")
    p.add_argument("--release-version")
    p.add_argument("--since-ms", type=int)
    p.add_argument("--until-ms", type=int)
    p.add_argument("--before-id", type=int)
    p.add_argument("--limit", type=int, default=100)
    p.add_argument("--json", action="store_true")
    p.set_defaults(func=cmd_logs)

    args = parser.parse_args()
    args.func(args)


if __name__ == "__main__":
    main()
