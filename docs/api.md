# Bridge HTTP API (v1)

Base URL: `http://<mac-lan-ip>:8765`. All responses are JSON (`Content-Type: application/json`).
If the server is started with `QD_TOKEN`, every request must send header `X-Token: <token>`.

Errors: HTTP 4xx/5xx with body `{"error": "<code>", "message": "<human text>"}`.
Codes: `agent_offline` (503, userscript not connected), `not_logged_in` (401), `not_found` (404), `locked` (402, chapter not subscribed),
`upstream` (502, qidian page changed / network), `busy` (503), `bad_request` (400).

## GET /health
`{"ok": true, "agent_online": bool, "busy": bool, "job_state": null|"queued"|"running"|"captcha", "version": "0.2.0"}`
`agent_online` = the userscript in the Mac browser has polled within the last ~12s.
`job_state="captcha"` means the site is showing a captcha in the Mac browser: a human must solve it there.

## Login
There is **no login endpoint**. The user logs into qidian in their own Mac browser;
the userscript runs inside that session. The Kindle plugin only shows `/health` status.

## GET /shelf
```json
{"books": [{"book_id": "1017281778", "title": "...", "author": "...", "category": "...",
  "latest_chapter": "...", "latest_chapter_id": "664525452",
  "read_chapter": "...|null", "read_chapter_id": "...|null", "is_vip": true}]}
```

## GET /books/{book_id}/toc
```json
{"book_id": "...", "title": "...",
 "volumes": [{"name": "...", "is_vip": true,
   "chapters": [{"chapter_id": "...", "title": "...", "is_vip": true, "subscribed": true}]}]}
```
`subscribed` is `true` for free chapters and for VIP chapters the user has bought.

## GET /books/{book_id}/chapters/{chapter_id}
```json
{"book_id": "...", "chapter_id": "...", "title": "...",
 "prev_chapter_id": "...|null", "next_chapter_id": "...|null",
 "paragraphs": [{"index": 1, "text": "...", "review_count": 3}],
 "total_reviews": 33}
```
`paragraphs[].review_count` = number of segment comments (0 if none). `index` is qidian's
segment id (used in the comments endpoint). Chapter title comments use segment `-1`.
Locked chapter -> 402 `locked`.

## GET /books/{book_id}/chapters/{chapter_id}/comments?segment=<int>&page=1
`segment=-1` = chapter-level comments. Returns
```json
{"segment": 9, "page": 1, "total": 19, "has_more": false,
 "comments": [{"id": "...", "root_id": "...", "level": 1, "user": "...", "content": "...",
   "quote": "...|null", "likes": 0, "reply_count": 0, "ip": "...|null", "time": "2026-01-01 12:00"}]}
```
Page size is fixed at 20 by the bridge. `page>1` is best-effort (loads more in the UI).

## Agent API (userscript only, header `X-Token` = agent token)
- `GET /agent/job` -> `{"idle": true}` or `{"idle": false, "job_id", "step": {"kind","url",...}, "state"}`. Doubles as heartbeat.
- `POST /agent/navigate {job_id}` -> `{"ok": true}` or `{"ok": false, "wait": secs}`. The bridge enforces >= 8s (+0-3s jitter) between page navigations.
- `POST /agent/status {job_id, state:"captcha"}` -> extends the job deadline so a human can solve it.
- `POST /agent/result {job_id, ok, payload|error}` -> payload per step kind:
  `shelf {html, booklist}`, `toc {html}`, `subscribe {html}`, `chapter {html, reviewsummary}`, `comments {reviewlists: [json...]}`.
