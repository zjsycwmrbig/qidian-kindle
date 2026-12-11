// ==UserScript==
// @name         Qidian → Kindle Bridge Agent
// @namespace    https://github.com/zjsycwmrbig/qidian-kindle
// @version      0.10.0
// @description  单页请求复用极速评论引擎 + 单章复合字体与 YWQD 混合节点解析 + 书城/加入书架与受保护的两阶段单章 VIP 订阅中继；Web Worker、两阶段预抓与实时进度条。
// @license      MIT
// @homepageURL  https://github.com/zjsycwmrbig/qidian-kindle
// @supportURL   https://github.com/zjsycwmrbig/qidian-kindle/issues
// @updateURL    https://raw.githubusercontent.com/zjsycwmrbig/qidian-kindle/main/userscript/qidian-kindle-agent.user.js
// @downloadURL  https://raw.githubusercontent.com/zjsycwmrbig/qidian-kindle/main/userscript/qidian-kindle-agent.user.js
// @match        https://www.qidian.com/*
// @match        https://my.qidian.com/*
// @match        https://book.qidian.com/*
// @run-at       document-start
// @grant        GM_xmlhttpRequest
// @grant        GM_getValue
// @grant        GM_setValue
// @grant        GM_registerMenuCommand
// @grant        GM_openInTab
// @grant        unsafeWindow
// @connect      *
// ==/UserScript==

(function () {
  'use strict';

  const POLL_MS = 2500;
  const READY_TIMEOUT_MS = 30000;

  // Per-tab persistent worker_id (survives navigation within the same tab so multi-tab leases stay bound).
  let WORKER_ID = '';
  try {
    WORKER_ID = sessionStorage.getItem('qdk_wid') || '';
    if (!WORKER_ID) {
      WORKER_ID = 'w' + Math.random().toString(36).slice(2, 6);
      sessionStorage.setItem('qdk_wid', WORKER_ID);
    }
  } catch (e) {
    WORKER_ID = 'w' + Math.random().toString(36).slice(2, 6);
  }

  // Legacy simulate-click mode is disabled/deprecated in favor of single-tab request replay (code retained below).
  const SIMULATE_MODE_DISABLED = true;

  const cfg = {
    get base() { return GM_getValue('bridge', 'http://127.0.0.1:8765'); },
    get token() { return GM_getValue('token', ''); },
    get commentMode() {
      if (SIMULATE_MODE_DISABLED) return 'replay';
      const saved = GM_getValue('comment_fetch_mode', '');
      if (saved === 'replay' || saved === 'simulate') return saved;
      return GM_getValue('experimental_segment_replay', false) === true ? 'replay' : 'simulate';
    },
    get replaySegments() { return this.commentMode === 'replay'; },
    get modeTag() { return this.replaySegments ? '[复用]' : '[模拟]'; },
    get idlePrefetch() { return GM_getValue('idle_prefetch', true) !== false; },
    get simulateIntervalMs() {
      const v = Number(GM_getValue('idle_interval_ms', 2800));
      return Number.isFinite(v) ? Math.min(30000, Math.max(800, Math.round(v))) : 2800;
    },
    get replayIntervalMs() {
      const v = Number(GM_getValue('replay_interval_ms', 300));
      return Number.isFinite(v) ? Math.min(30000, Math.max(100, Math.round(v))) : 300;
    },
    get idleIntervalMs() {
      return this.replaySegments ? this.replayIntervalMs : this.simulateIntervalMs;
    },
    get prefetchPageSize() {
      const v = Number(GM_getValue('prefetch_page_size', 50));
      return Number.isInteger(v) && v >= 0 && v <= 100 ? v : 50;
    },
    get idleOrder() {
      return GM_getValue('idle_order', 'count_desc') === 'seg_asc' ? 'seg_asc' : 'count_desc';
    },
  };
  function setCommentMode(mode) {
    const next = SIMULATE_MODE_DISABLED ? 'replay' : (mode === 'replay' ? 'replay' : 'simulate');
    GM_setValue('comment_fetch_mode', next);
    GM_setValue('experimental_segment_replay', next === 'replay');
    if (next !== 'replay') {
      segmentTemplate = null;
      replyTemplate = null;
      releaseReplayLeader();
    }
    isStandby = false;
    ensureBadgeMounted();
  }
  GM_registerMenuCommand('设置桥接地址', () => {
    const v = prompt('桥接服务地址(Mac 局域网 IP:端口)', cfg.base);
    if (v) GM_setValue('bridge', v.replace(/\/+$/, ''));
  });
  GM_registerMenuCommand('设置 Token', () => {
    const v = prompt('Token(与服务端 QD_AGENT_TOKEN/QD_TOKEN 一致,没有则留空)', cfg.token);
    if (v !== null) GM_setValue('token', v);
  });
  GM_registerMenuCommand('切换评论获取模式 (当前锁定请求复用)', () => {
    if (SIMULATE_MODE_DISABLED) {
      alert(`原【模拟点击】模式已禁用（代码已保留）。\n当前固定使用【请求复用】单页模式（间隔 ${(cfg.replayIntervalMs / 1000).toFixed(1)}s，单次条数 ${cfg.prefetchPageSize || '原值'}）。`);
      return;
    }
    const next = cfg.replaySegments ? 'simulate' : 'replay';
    setCommentMode(next);
    alog('info', 'mode_switch', `mode=${next} interval=${cfg.idleIntervalMs}ms pageSize=${cfg.prefetchPageSize}`, true);
    if (cfg.idlePrefetch && !busy && bridgeConnected) scheduleIdlePrefetch(cfg.idleIntervalMs);
    if (!busy && bridgeConnected) setBadge(`${cfg.modeTag} 在线 · 空闲 (${(cfg.idleIntervalMs / 1000).toFixed(1)}s)`);
    alert(next === 'replay'
      ? `已切换为【请求复用】模式（仅允许单页面运行，当前间隔 ${(cfg.replayIntervalMs / 1000).toFixed(1)}s，单次条数 ${cfg.prefetchPageSize || '原值'}）`
      : `已切换为【模拟点击】模式（支持多页并行，当前间隔 ${(cfg.simulateIntervalMs / 1000).toFixed(1)}s）`);
  });
  GM_registerMenuCommand('切换空闲自动预抓评论 (开/关)', () => {
    const next = !cfg.idlePrefetch;
    GM_setValue('idle_prefetch', next);
    alog('info', 'idle_toggle', `mode=${cfg.commentMode} enabled=${next} interval=${cfg.idleIntervalMs}ms`, true);
    if (!next && idleTimer) { fastClearTimeout(idleTimer); idleTimer = null; }
    if (next && !busy && bridgeConnected && !isStandby) scheduleIdlePrefetch(cfg.idleIntervalMs);
    if (!busy && bridgeConnected && !isStandby) setBadge(next ? `${cfg.modeTag} 在线 · 空闲 (${(cfg.idleIntervalMs / 1000).toFixed(1)}s)` : `${cfg.modeTag} 在线 · 空闲 (预抓关)`);
    alert(`空闲自动预抓评论已${next ? '开启' : '关闭'}（${cfg.modeTag} 当前间隔 ${(cfg.idleIntervalMs / 1000).toFixed(1)} 秒）`);
  });
  GM_registerMenuCommand('设置空闲预抓间隔 (秒)', () => {
    const isReplay = cfg.replaySegments;
    const minSec = isReplay ? 0.1 : 0.8;
    const curSec = (cfg.idleIntervalMs / 1000).toFixed(1);
    const v = prompt(
      isReplay
        ? `【请求复用】间隔时间（秒，范围 ${minSec} ~ 30，建议 0.1 ~ 2.0）`
        : `【模拟点击】空闲预抓间隔（秒，范围 ${minSec} ~ 30，建议 1.5 ~ 10）`,
      curSec
    );
    if (v === null) return;
    const sec = parseFloat(v);
    if (!Number.isFinite(sec) || sec < minSec || sec > 30) {
      alert(`请输入 ${minSec} ~ 30 之间的数字（秒）`);
      return;
    }
    const ms = Math.round(sec * 1000);
    GM_setValue(isReplay ? 'replay_interval_ms' : 'idle_interval_ms', ms);
    alog('info', 'idle_rate', `mode=${cfg.commentMode} interval=${ms}ms enabled=${cfg.idlePrefetch}`, true);
    if (cfg.idlePrefetch && !busy && bridgeConnected && !isStandby) scheduleIdlePrefetch(ms);
    alert(`${cfg.modeTag} 预抓间隔已更新为 ${(ms / 1000).toFixed(1)} 秒`);
  });
  GM_registerMenuCommand('切换空闲预抓顺序 (高评优先/从前到后)', () => {
    const next = cfg.idleOrder === 'seg_asc' ? 'count_desc' : 'seg_asc';
    GM_setValue('idle_order', next);
    alog('info', 'idle_order', `order=${next}`, true);
    alert(`空闲预抓顺序已切换为：${next === 'seg_asc' ? '从前到后（按段落顺序）' : '高评优先（评论数从高到低）'}`);
  });
  GM_registerMenuCommand('设置复用单次评论条数', () => {
    const value = prompt('【请求复用】模式单次拉取评论条数（1～100，0 表示使用网页原值）', cfg.prefetchPageSize);
    if (value === null) return;
    const size = Number(value);
    if (!value.trim() || !Number.isInteger(size) || size < 0 || size > 100) return alert('请输入 0～100 的整数');
    GM_setValue('prefetch_page_size', size);
    segmentTemplate = null;
    alog('info', 'size_probe_config', 'prefetch_page_size=' + (size || 'original'), true);
  });
  GM_registerMenuCommand('打开插件设置面板', () => showSettingsModal());
  function openWorkerTab() {
    if (cfg.replaySegments) {
      alert('当前为【请求复用】模式，仅允许单页面运行，不可开启并行工作页。\n如需多标签页并行，请先在「设置」中切换为【模拟点击】模式。');
      return;
    }
    if (typeof GM_openInTab === 'function') {
      GM_openInTab('https://www.qidian.com/', { active: false, insert: true });
    } else {
      window.open('https://www.qidian.com/', '_blank');
    }
  }
  GM_registerMenuCommand('新建并行工作标签页 (+1)', openWorkerTab);

  // ---- capture the page's own XHR/fetch responses + event-driven waiters
  const norm = (u) => { const a = new URL(u, location.href); return a.host + a.pathname.replace(/\/+$/, ''); };
  const captured = { url: norm(location.href), booklist: null, reviewsummary: null, reviewlists: new Map(), replylists: new Map() };
  const capturedFonts = [];     // [{ family, bytes: Uint8Array|null, src: string, descriptors }]
  const capturedBlobUrls = new Map(); // blobUrl -> Blob (capped at 12, <= 2MB)
  const segWaiters = new Map(); // seg -> [resolveFn, ...]
  const replyWaiters = [];      // [{ matchId, resolve }, ...]
  const shelfActionWaiters = []; // [{ resolve }, ...] active only during add_to_shelf
  const isShelfActionUrl = (u) => /bookshelf\/add|addtobookshelf|addbook|ajax\/book\/add|bookcase\/add/i.test(String(u || ''));
  const notifyShelfAction = (url, text, httpStatus) => {
    if (!shelfActionWaiters.length) return;
    let json = null;
    try { if (text) json = JSON.parse(text); } catch (e) { /* noop */ }
    const ev = { url, status: httpStatus, text: String(text || '').slice(0, 600), json };
    const list = shelfActionWaiters.splice(0, shelfActionWaiters.length);
    for (const w of list) {
      try { w.resolve(ev); } catch (e) { /* noop */ }
    }
  };
  const waitShelfAction = (ms = 6000) => new Promise((resolve) => {
    const waiter = { resolve: null };
    const timer = setTimeout(() => {
      const idx = shelfActionWaiters.indexOf(waiter);
      if (idx >= 0) shelfActionWaiters.splice(idx, 1);
      resolve(null);
    }, ms);
    waiter.resolve = (ev) => { clearTimeout(timer); resolve(ev); };
    shelfActionWaiters.push(waiter);
  });
  const subscribeActionWaiters = []; // [{ resolve }, ...] active only during subscribe_confirm
  const isSubscribeActionUrl = (u) => {
    const s = String(u || '');
    if (!/qidian\.com|yuewen\.com/i.test(s) && !s.startsWith('/')) return false;
    return /ajax\/subscribe|subscribechapter|buychapter|paychapter|order\/subscribe|\/subscribe\/(?:buy|pay|submit|chapter)/i.test(s);
  };
  const notifySubscribeAction = (url, text, httpStatus) => {
    if (!subscribeActionWaiters.length) return;
    let json = null;
    try { if (text) json = JSON.parse(text); } catch (e) { /* noop */ }
    const ev = { url, status: httpStatus, text: String(text || '').slice(0, 800), json };
    const list = subscribeActionWaiters.splice(0, subscribeActionWaiters.length);
    for (const w of list) {
      try { w.resolve(ev); } catch (e) { /* noop */ }
    }
  };
  const waitSubscribeAction = (ms = 8000) => new Promise((resolve) => {
    const waiter = { resolve: null };
    const timer = setTimeout(() => {
      const idx = subscribeActionWaiters.indexOf(waiter);
      if (idx >= 0) subscribeActionWaiters.splice(idx, 1);
      resolve(null);
    }, ms);
    waiter.resolve = (ev) => { clearTimeout(timer); resolve(ev); };
    subscribeActionWaiters.push(waiter);
  });
  const shouldCaptureUrl = (u) => u.includes('chapterreview')
    || u.includes('booklist')
    || (shelfActionWaiters.length > 0 && isShelfActionUrl(u))
    || (subscribeActionWaiters.length > 0 && isSubscribeActionUrl(u));
  const summaryWaiters = [];    // [resolveFn, ...]
  const idleTried = new Set();  // segments already attempted by idle prefetcher on current URL
  let idleDoneForUrl = '';
  let idleFailStreak = 0;
  let idleInFlight = false;
  let idleTimer = null;
  let idleDoneWaiters = [];
  let isStandby = false;
  let lastProgressSnap = null; // { text, ratio, url }

  // Unthrottled Web Worker timer: bypasses Chrome/Edge 1000ms background-tab setTimeout throttling!
  const timerWorker = (() => {
    try {
      const src = 'const m=new Map();self.onmessage=e=>{const d=e.data;if(d.op==="s"){m.set(d.id,setTimeout(()=>{m.delete(d.id);self.postMessage(d.id);},d.ms));}else if(d.op==="c"){clearTimeout(m.get(d.id));m.delete(d.id);}};';
      const u = URL.createObjectURL(new Blob([src], { type: 'application/javascript' }));
      const w = new Worker(u);
      URL.revokeObjectURL(u);
      const cbs = new Map();
      let seq = 0;
      w.onmessage = (e) => {
        const cb = cbs.get(e.data);
        if (cb) { cbs.delete(e.data); try { cb(); } catch (err) { /* noop */ } }
      };
      return {
        set(fn, ms) { const id = ++seq; cbs.set(id, fn); w.postMessage({ op: 's', id, ms }); return id; },
        clear(id) { if (!id) return; cbs.delete(id); w.postMessage({ op: 'c', id }); },
      };
    } catch (e) { return null; }
  })();
  const fastSetTimeout = (fn, ms) => (timerWorker ? { w: true, id: timerWorker.set(fn, ms) } : { w: false, id: setTimeout(fn, ms) });
  const fastClearTimeout = (h) => { if (!h) return; if (h.w && timerWorker) timerWorker.clear(h.id); else clearTimeout(h.id); };
  const fastSleep = (ms) => new Promise((r) => fastSetTimeout(r, ms));

  // Per-chapter two-phase prefetch state (Phase 1: all level-1 comments -> Phase 2: page-1 sub-comments)
  let idleChapterState = null;
  function getIdleChapterState(url) {
    if (!idleChapterState || idleChapterState.url !== url) {
      idleChapterState = {
        url,
        synced: false,
        cachedSegs: new Set(),
        cachedReplies: new Set(),
        replyQueue: [],     // [{ seg, rootId }]
        replyQueuedSet: new Set(),
        replyDone: 0,
        phase1DoneLogged: false,
      };
    }
    return idleChapterState;
  }

  // Non-blocking background batch uploader (max 1 HTTP request in flight, never stalls Qidian replay loop!)
  let uploadPending = null; // { bookId, chapterId, comments: [], replies: [] }
  let uploadInFlight = false;
  let uploadTimer = null;

  function enqueuePrefetchUpload(ids, kind, item) {
    if (!ids) return;
    if (uploadPending && (uploadPending.bookId !== ids.bookId || uploadPending.chapterId !== ids.chapterId)) {
      flushPrefetchUploads(true);
    }
    if (!uploadPending) {
      uploadPending = { bookId: ids.bookId, chapterId: ids.chapterId, comments: [], replies: [] };
    }
    if (kind === 'comment') uploadPending.comments.push(item);
    else uploadPending.replies.push(item);
    const totalPending = uploadPending.comments.length + uploadPending.replies.length;
    if (totalPending >= 4) {
      flushPrefetchUploads(false);
    } else if (!uploadTimer) {
      uploadTimer = fastSetTimeout(() => { uploadTimer = null; flushPrefetchUploads(false); }, 1200);
    }
  }

  function flushPrefetchUploads(force = false) {
    if (uploadTimer) { fastClearTimeout(uploadTimer); uploadTimer = null; }
    if (!uploadPending || (uploadInFlight && !force)) return;
    if (uploadPending.comments.length === 0 && uploadPending.replies.length === 0) {
      uploadPending = null;
      return;
    }
    const batch = uploadPending;
    uploadPending = null;
    uploadInFlight = true;
    api('POST', '/agent/prefetch_batch', {
      worker_id: WORKER_ID,
      book_id: batch.bookId,
      chapter_id: batch.chapterId,
      comments: batch.comments,
      replies: batch.replies,
    }, 12000).catch((err) => {
      alog('warn', 'prefetch_batch_err', `c=${batch.comments.length} r=${batch.replies.length} err=${String(err && err.message || err)}`);
    }).finally(() => {
      uploadInFlight = false;
      if (uploadPending && (uploadPending.comments.length + uploadPending.replies.length) > 0) {
        flushPrefetchUploads(false);
      }
    });
  }

  function releaseReplayLeader() {
    try {
      GM_xmlhttpRequest({
        method: 'POST', url: cfg.base + '/agent/release_leader', timeout: 2000, nocache: true,
        headers: { 'Content-Type': 'application/json', 'X-Token': cfg.token, 'Cache-Control': 'no-store' },
        data: JSON.stringify({ worker_id: WORKER_ID }),
      });
    } catch (e) { /* noop */ }
  }

  function waitIdleDone(maxMs = 2000) {
    if (!idleInFlight) return Promise.resolve(true);
    return new Promise((resolve) => {
      const done = (v) => { clearTimeout(t); resolve(v); };
      const t = setTimeout(() => {
        idleDoneWaiters = idleDoneWaiters.filter((f) => f !== done);
        resolve(false);
      }, maxMs);
      idleDoneWaiters.push(done);
    });
  }

  // ---- detailed ring-buffer + batched bridge log shipper (persisted to server/logs/bridge.log, <= 1MB)
  const LOG_MAX = 250;
  let logBuf = [];
  let pendingShip = [];
  let shipTimer = null;
  let bridgeConnected = false;
  let busy = false;
  try { logBuf = JSON.parse(sessionStorage.getItem('qdk_logs') || '[]') || []; } catch (e) { logBuf = []; }

  function nowTs() {
    const d = new Date();
    return `${String(d.getHours()).padStart(2, '0')}:${String(d.getMinutes()).padStart(2, '0')}:${String(d.getSeconds()).padStart(2, '0')}.${String(d.getMilliseconds()).padStart(3, '0')}`;
  }

  function flushLogs() {
    if (shipTimer) { clearTimeout(shipTimer); shipTimer = null; }
    if (pendingShip.length === 0) return;
    const batch = pendingShip.splice(0, 100);
    try {
      GM_xmlhttpRequest({
        method: 'POST', url: cfg.base + '/agent/logs', timeout: 5000, nocache: true,
        headers: { 'Content-Type': 'application/json', 'X-Token': cfg.token, 'Cache-Control': 'no-store' },
        data: JSON.stringify({ worker_id: WORKER_ID, items: batch }),
        onload: (r) => {
          if (r && r.status === 401) {
            bridgeConnected = false;
            setBadge('Token 错误(401)，请在油猴菜单设置 Token', true);
          } else if (r && r.status >= 200 && r.status < 300 && !bridgeConnected && !busy) {
            bridgeConnected = true;
            setBadge('在线 · 空闲');
          }
        },
        onerror: () => {
          if (!bridgeConnected && !busy) setBadge('未连上桥接服务', true);
        },
      });
    } catch (e) { /* noop */ }
  }

  function alog(level, event, msg, immediate = false) {
    const ts = nowTs();
    const line = `${ts} [${WORKER_ID}] ${level.toUpperCase()} ${event}: ${msg}`;
    logBuf.push(line);
    if (logBuf.length > LOG_MAX) logBuf = logBuf.slice(-LOG_MAX);
    try { sessionStorage.setItem('qdk_logs', JSON.stringify(logBuf)); } catch (e) { /* noop */ }

    pendingShip.push({ worker_id: WORKER_ID, level, event, msg, url: location.pathname, ts });
    if (immediate || level === 'warn' || level === 'error' || pendingShip.length >= 15) {
      flushLogs();
    } else if (!shipTimer) {
      shipTimer = setTimeout(flushLogs, 1200);
    }
  }

  function memInfo() {
    try {
      const m = performance && performance.memory;
      if (m && m.usedJSHeapSize) return `${(m.usedJSHeapSize / 1048576).toFixed(1)}MB`;
    } catch (e) { /* noop */ }
    return 'na';
  }

  function drawerDiag() {
    try {
      const items = document.querySelectorAll('[class*="drawer"] li, [class*="comment"] li, [class*="review"] li').length;
      const headings = Array.from(document.querySelectorAll('h2, h3')).filter((h) => (h.textContent || '').includes('评论') && isVisible(h)).length;
      return `drawerVis=${headings > 0} items=${items}`;
    } catch (e) { return 'drawer=err'; }
  }

  try {
    window.addEventListener('pagehide', () => { flushPrefetchUploads(true); flushLogs(); if (cfg.replaySegments) releaseReplayLeader(); });
    window.addEventListener('beforeunload', () => { flushPrefetchUploads(true); flushLogs(); if (cfg.replaySegments) releaseReplayLeader(); });
  } catch (e) { /* noop */ }
  function showLogViewer() {
    if (!document.body) return;
    let ov = document.getElementById('qdk-log-modal');
    if (ov) { ov.remove(); return; }
    ov = document.createElement('div');
    ov.id = 'qdk-log-modal';
    ov.style.cssText = 'position:fixed;right:12px;bottom:48px;width:540px;max-width:92vw;max-height:60vh;z-index:2147483647;background:#161616;color:#eee;border:1px solid #444;border-radius:8px;padding:10px;font:12px/1.45 monospace;display:flex;flex-direction:column;gap:8px;box-shadow:0 4px 18px rgba(0,0,0,0.45);';
    const bar = document.createElement('div');
    bar.style.cssText = 'display:flex;justify-content:space-between;align-items:center;';
    bar.innerHTML = `<span>插件诊断日志 (${logBuf.length})</span>`;
    const btns = document.createElement('div');
    btns.style.cssText = 'display:flex;gap:6px;';
    const mkBtn = (txt, fn) => {
      const b = document.createElement('button');
      b.textContent = txt;
      b.style.cssText = 'padding:2px 8px;border:1px solid #666;border-radius:4px;background:#2a2a2a;color:#fff;cursor:pointer;font-size:11px;';
      b.onclick = fn;
      return b;
    };
    const pre = document.createElement('pre');
    pre.style.cssText = 'margin:0;overflow:auto;flex:1;white-space:pre-wrap;word-break:break-all;background:#0d0d0d;padding:8px;border-radius:4px;';
    pre.textContent = logBuf.slice().reverse().join('\n') || '暂无日志';
    btns.appendChild(mkBtn('复制', () => {
      try { navigator.clipboard.writeText(logBuf.join('\n')); } catch (e) { /* noop */ }
    }));
    btns.appendChild(mkBtn('清空', () => {
      logBuf = [];
      try { sessionStorage.removeItem('qdk_logs'); } catch (e) { /* noop */ }
      pre.textContent = '已清空';
    }));
    btns.appendChild(mkBtn('关闭', () => ov.remove()));
    bar.appendChild(btns);
    ov.appendChild(bar);
    ov.appendChild(pre);
    document.body.appendChild(ov);
  }
  GM_registerMenuCommand('查看/复制插件日志', showLogViewer);

  function showSettingsModal() {
    if (!document.body) return;
    let ov = document.getElementById('qdk-cfg-modal');
    if (ov) { ov.remove(); return; }
    ov = document.createElement('div');
    ov.id = 'qdk-cfg-modal';
    ov.style.cssText = 'position:fixed;right:12px;bottom:48px;width:340px;max-width:92vw;z-index:2147483647;background:#181818;color:#eee;border:1px solid #444;border-radius:8px;padding:12px;font:12px/1.5 sans-serif;display:flex;flex-direction:column;gap:10px;box-shadow:0 4px 18px rgba(0,0,0,0.48);';

    const hdr = document.createElement('div');
    hdr.style.cssText = 'display:flex;justify-content:space-between;align-items:center;font-weight:600;font-size:13px;';
    hdr.innerHTML = '<span>Qidian-Kindle 插件设置</span>';
    const closeX = document.createElement('button');
    closeX.textContent = '×';
    closeX.style.cssText = 'border:none;background:transparent;color:#aaa;font-size:16px;cursor:pointer;padding:0 4px;';
    closeX.onclick = () => ov.remove();
    hdr.appendChild(closeX);
    ov.appendChild(hdr);

    const rowStyle = 'display:flex;flex-direction:column;gap:4px;';
    const inpStyle = 'width:100%;box-sizing:border-box;padding:5px 8px;border:1px solid #555;border-radius:4px;background:#101010;color:#fff;font-size:12px;';

    // Comment fetch mode (formal two-engine selector: simulate vs single-tab replay)
    const modeRow = document.createElement('div');
    modeRow.style.cssText = rowStyle;
    const modeLbl = document.createElement('span');
    modeLbl.textContent = '评论获取机制';
    modeLbl.style.color = '#ccc';
    const modeSel = document.createElement('select');
    modeSel.style.cssText = inpStyle;
    for (const [val, label] of [
      ['replay', '请求复用（单页高速，最低 0.1s + 条数改写）'],
      ['simulate', '模拟点击（已禁用，仅保留旧逻辑）'],
    ]) {
      const opt = document.createElement('option');
      opt.value = val;
      opt.textContent = label;
      if (SIMULATE_MODE_DISABLED && val === 'simulate') opt.disabled = true;
      if (cfg.commentMode === val) opt.selected = true;
      modeSel.appendChild(opt);
    }
    const modeHint = document.createElement('div');
    modeHint.style.cssText = 'font-size:11px;color:#9ae6b4;';
    modeRow.appendChild(modeLbl);
    modeRow.appendChild(modeSel);
    modeRow.appendChild(modeHint);
    ov.appendChild(modeRow);

    // Idle prefetch switch
    const swRow = document.createElement('label');
    swRow.style.cssText = 'display:flex;align-items:center;justify-content:space-between;cursor:pointer;padding:2px 0;';
    const swTxt = document.createElement('span');
    swTxt.textContent = '空闲自动预抓评论';
    const swChk = document.createElement('input');
    swChk.type = 'checkbox';
    swChk.checked = cfg.idlePrefetch;
    swChk.style.cssText = 'width:16px;height:16px;cursor:pointer;';
    swRow.appendChild(swTxt);
    swRow.appendChild(swChk);
    ov.appendChild(swRow);

    // Idle prefetch order (high-to-low vs front-to-back)
    const ordRow = document.createElement('div');
    ordRow.style.cssText = rowStyle;
    const ordLbl = document.createElement('span');
    ordLbl.textContent = '空闲预抓顺序';
    ordLbl.style.color = '#ccc';
    const ordSel = document.createElement('select');
    ordSel.style.cssText = inpStyle;
    for (const [val, label] of [
      ['count_desc', '高评优先（评论数从高到低）'],
      ['seg_asc', '从前到后（按章节段落顺序）'],
    ]) {
      const opt = document.createElement('option');
      opt.value = val;
      opt.textContent = label;
      if (cfg.idleOrder === val) opt.selected = true;
      ordSel.appendChild(opt);
    }
    ordRow.appendChild(ordLbl);
    ordRow.appendChild(ordSel);
    ov.appendChild(ordRow);

    // Idle prefetch interval (seconds) + dynamic mode presets
    const rateRow = document.createElement('div');
    rateRow.style.cssText = rowStyle;
    const rateLbl = document.createElement('div');
    rateLbl.style.cssText = 'display:flex;justify-content:space-between;color:#ccc;';
    const rateLblTxt = document.createElement('span');
    const rateLblSub = document.createElement('span');
    rateLblSub.style.cssText = 'color:#888;font-size:11px;';
    rateLblSub.textContent = '越小越快';
    rateLbl.appendChild(rateLblTxt);
    rateLbl.appendChild(rateLblSub);
    const rateInp = document.createElement('input');
    rateInp.type = 'number';
    rateInp.step = '0.1';
    rateInp.max = '30';
    rateInp.style.cssText = inpStyle;
    const presets = document.createElement('div');
    presets.style.cssText = 'display:flex;gap:6px;margin-top:2px;';
    rateRow.appendChild(rateLbl);
    rateRow.appendChild(rateInp);
    rateRow.appendChild(presets);
    ov.appendChild(rateRow);

    // Replay pageSize (visible in replay mode)
    const sizeRow = document.createElement('div');
    sizeRow.style.cssText = rowStyle;
    const sizeLbl = document.createElement('span');
    sizeLbl.textContent = '复用单次评论条数（1 ~ 100，0=网页原值）';
    sizeLbl.style.color = '#ccc';
    const sizeInp = document.createElement('input');
    sizeInp.type = 'number';
    sizeInp.min = '0';
    sizeInp.max = '100';
    sizeInp.step = '1';
    sizeInp.value = String(cfg.prefetchPageSize);
    sizeInp.style.cssText = inpStyle;
    sizeRow.appendChild(sizeLbl);
    sizeRow.appendChild(sizeInp);
    ov.appendChild(sizeRow);

    function syncModeUi(mode) {
      const isReplay = mode === 'replay';
      modeHint.textContent = isReplay
        ? '单页模式：自动锁定 1 个主控页，其他标签页自动待命不并行。'
        : '模拟模式：可点右下角 +工作页 开启多页协同加速。';
      rateLblTxt.textContent = isReplay ? '请求复用间隔（秒，0.1 ~ 30）' : '模拟预抓间隔（秒，0.8 ~ 30）';
      rateInp.min = isReplay ? '0.1' : '0.8';
      rateInp.value = ((isReplay ? cfg.replayIntervalMs : cfg.simulateIntervalMs) / 1000).toFixed(1);
      sizeRow.style.display = isReplay ? 'flex' : 'none';
      presets.innerHTML = '';
      const opts = isReplay
        ? [['极速 0.1s', '0.1'], ['快速 0.3s', '0.3'], ['均衡 0.8s', '0.8'], ['温和 2.0s', '2.0']]
        : [['较快 1.5s', '1.5'], ['均衡 2.8s', '2.8'], ['温和 5.0s', '5.0'], ['极慢 10s', '10.0']];
      for (const [label, val] of opts) {
        const b = document.createElement('button');
        b.type = 'button';
        b.textContent = label;
        b.style.cssText = 'flex:1;padding:2px 4px;border:1px solid #555;border-radius:4px;background:#262626;color:#ddd;cursor:pointer;font-size:11px;';
        b.onclick = () => { rateInp.value = val; };
        presets.appendChild(b);
      }
    }
    syncModeUi(cfg.commentMode);
    modeSel.onchange = () => syncModeUi(modeSel.value);

    // Bridge URL
    const baseRow = document.createElement('div');
    baseRow.style.cssText = rowStyle;
    const baseLbl = document.createElement('span');
    baseLbl.textContent = '桥接服务地址';
    baseLbl.style.color = '#ccc';
    const baseInp = document.createElement('input');
    baseInp.type = 'text';
    baseInp.value = cfg.base;
    baseInp.style.cssText = inpStyle;
    baseRow.appendChild(baseLbl);
    baseRow.appendChild(baseInp);
    ov.appendChild(baseRow);

    // Token
    const tokRow = document.createElement('div');
    tokRow.style.cssText = rowStyle;
    const tokLbl = document.createElement('span');
    tokLbl.textContent = 'Token';
    tokLbl.style.color = '#ccc';
    const tokInp = document.createElement('input');
    tokInp.type = 'text';
    tokInp.value = cfg.token;
    tokInp.style.cssText = inpStyle;
    tokRow.appendChild(tokLbl);
    tokRow.appendChild(tokInp);
    ov.appendChild(tokRow);

    // Action bar
    const act = document.createElement('div');
    act.style.cssText = 'display:flex;justify-content:flex-end;gap:8px;margin-top:2px;';
    const cancelBtn = document.createElement('button');
    cancelBtn.textContent = '取消';
    cancelBtn.style.cssText = 'padding:4px 12px;border:1px solid #555;border-radius:4px;background:#2a2a2a;color:#ddd;cursor:pointer;font-size:12px;';
    cancelBtn.onclick = () => ov.remove();
    const saveBtn = document.createElement('button');
    saveBtn.textContent = '保存';
    saveBtn.style.cssText = 'padding:4px 14px;border:1px solid #2f855a;border-radius:4px;background:#2f855a;color:#fff;cursor:pointer;font-size:12px;font-weight:600;';
    saveBtn.onclick = () => {
      const mode = modeSel.value === 'replay' ? 'replay' : 'simulate';
      const minSec = mode === 'replay' ? 0.1 : 0.8;
      const sec = parseFloat(rateInp.value);
      if (!Number.isFinite(sec) || sec < minSec || sec > 30) {
        alert(`间隔时间请输入 ${minSec} ~ 30 之间的秒数`);
        return;
      }
      const psize = Number(sizeInp.value);
      if (mode === 'replay' && (!Number.isInteger(psize) || psize < 0 || psize > 100)) {
        alert('单次评论条数请输入 0 ~ 100 的整数');
        return;
      }
      const nextBase = (baseInp.value || '').trim().replace(/\/+$/, '');
      if (nextBase) GM_setValue('bridge', nextBase);
      GM_setValue('token', tokInp.value || '');
      GM_setValue('idle_prefetch', !!swChk.checked);
      setCommentMode(mode);
      if (mode === 'replay') {
        if (cfg.prefetchPageSize !== psize) segmentTemplate = null;
        GM_setValue('prefetch_page_size', psize);
      }
      GM_setValue('idle_order', ordSel.value === 'seg_asc' ? 'seg_asc' : 'count_desc');
      const ms = Math.round(sec * 1000);
      GM_setValue(mode === 'replay' ? 'replay_interval_ms' : 'idle_interval_ms', ms);
      alog('info', 'cfg_save', `mode=${mode} idlePrefetch=${!!swChk.checked} order=${cfg.idleOrder} idleMs=${ms} pageSize=${cfg.prefetchPageSize}`, true);
      if (!swChk.checked && idleTimer) { fastClearTimeout(idleTimer); idleTimer = null; }
      if (swChk.checked && !busy && bridgeConnected && !isStandby) scheduleIdlePrefetch(ms);
      if (!busy && bridgeConnected && !isStandby) {
        setBadge(swChk.checked ? `${cfg.modeTag} 在线 · 空闲 (${(ms / 1000).toFixed(1)}s)` : `${cfg.modeTag} 在线 · 空闲 (预抓关)`);
      }
      ov.remove();
    };
    act.appendChild(cancelBtn);
    act.appendChild(saveBtn);
    ov.appendChild(act);

    document.body.appendChild(ov);
  }

  function resetCapturedIfNavigated() {
    const cur = norm(location.href);
    if (captured.url !== cur) {
      segmentTemplate = null;
      replyTemplate = null;
      replySeedFailedUrl = '';
      flushPrefetchUploads(true);
      idleChapterState = null;
      lastProgressSnap = null;
      captured.url = cur;
      captured.booklist = null;
      captured.reviewsummary = null;
      captured.reviewlists.clear();
      captured.replylists.clear();
      capturedFonts.length = 0;
      capturedBlobUrls.clear();
      segWaiters.clear();
      replyWaiters.length = 0;
      summaryWaiters.length = 0;
      idleTried.clear();
      idleDoneForUrl = '';
      idleFailStreak = 0;
    }
  }

  function notifySummary(summary) {
    while (summaryWaiters.length > 0) {
      const fn = summaryWaiters.shift();
      try { fn(summary); } catch (e) { /* noop */ }
    }
  }

  function waitSummary(timeoutMs = 4500) {
    if (captured.reviewsummary) return Promise.resolve(captured.reviewsummary);
    return new Promise((resolve) => {
      let done = false;
      const timer = setTimeout(() => {
        if (done) return;
        done = true;
        resolve(captured.reviewsummary);
      }, timeoutMs);
      summaryWaiters.push((s) => {
        if (done) return;
        done = true;
        clearTimeout(timer);
        resolve(s);
      });
    });
  }

  function notifySeg(seg, res) {
    const q = segWaiters.get(seg);
    if (!q || q.length === 0) return;
    segWaiters.delete(seg);
    for (const fn of q) { try { fn(res); } catch (e) { /* noop */ } }
  }

  function waitSeg(seg, timeoutMs = 8000) {
    const hit = captured.reviewlists.get(seg);
    if (hit && hit.length > 0) return Promise.resolve({ ok: true, json: hit[0] });
    return new Promise((resolve) => {
      let done = false;
      const timer = setTimeout(() => {
        if (done) return;
        done = true;
        resolve({ ok: false, reason: 'timeout' });
      }, timeoutMs);
      const cb = (res) => {
        if (done) return;
        done = true;
        clearTimeout(timer);
        resolve(res);
      };
      if (!segWaiters.has(seg)) segWaiters.set(seg, []);
      segWaiters.get(seg).push(cb);
    });
  }

  const clickTimes = new Map(); // seg -> last click timestamp for exact XHR latency measurement

  let segmentTemplate = null;
  let replyTemplate = null;
  let replySeedFailedUrl = '';
  let probeSequence = 0;
  let pendingSizeProbe = null;
  let pendingReplyProbe = null;

  function replaceQueryParam(search, key, val) {
    const clean = String(search || '').replace(/^\?/, '');
    const fields = clean ? clean.split('&').filter(Boolean) : [];
    let replaced = false;
    for (let i = 0; i < fields.length; i++) {
      const eq = fields[i].indexOf('=');
      const k = eq >= 0 ? decodeURIComponent(fields[i].slice(0, eq)) : decodeURIComponent(fields[i]);
      if (k === key) {
        fields[i] = `${encodeURIComponent(key)}=${encodeURIComponent(String(val))}`;
        replaced = true;
      }
    }
    if (!replaced) fields.push(`${encodeURIComponent(key)}=${encodeURIComponent(String(val))}`);
    return '?' + fields.join('&');
  }

  function extractReplyRows(json) {
    const data = json && json.data;
    if (!data) return null;
    const rows = data.list || data.replyList || data.quoteReviewList || data.subList;
    return Array.isArray(rows) ? rows : null;
  }

  function parseReplyUrlMeta(rawUrl) {
    if (!rawUrl || !rawUrl.includes('chapterreview') || rawUrl.includes('/reviewsummary')) return null;
    let url;
    try { url = new URL(rawUrl, document.baseURI); } catch (e) { return null; }
    if (!/(^|\.)qidian\.com$/i.test(url.hostname)) return null;
    const params = url.searchParams;
    const idParam = ['rootReviewId', 'rootId', 'parentReviewId', 'parentId', 'replyReviewId', 'reviewId'].find(k => params.has(k));
    const isNonReviewList = !/\/chapterreview\/reviewlist\/?$/i.test(url.pathname);
    if (!idParam && !isNonReviewList) return null;
    const pageParam = ['page', 'pageIndex', 'pageNum', 'pageNo'].find(k => params.has(k)) || 'page';
    const sizeParam = ['pageSize', 'page_size', 'pagesize', 'limit'].find(k => params.has(k)) || 'pageSize';
    const rootId = idParam ? String(params.get(idParam) || '') : '';
    const page = Number(params.get(pageParam) || 1) || 1;
    return { url, params, idParam, pageParam, sizeParam, rootId, page };
  }

  function notifyReply(rootId, page, result) {
    for (let i = replyWaiters.length - 1; i >= 0; i--) {
      const w = replyWaiters[i];
      if (!w.matchId || w.matchId === '*' || String(w.matchId) === String(rootId)) {
        if (!w.matchPage || w.matchPage === page) {
          replyWaiters.splice(i, 1);
          try { w.resolve(result); } catch (e) { /* noop */ }
        }
      }
    }
  }

  function waitReply(matchId, timeoutMs = 5500, matchPage = 1) {
    if (matchId && matchId !== '*') {
      const hit = captured.replylists.get(`${matchId}:${matchPage}`);
      if (hit) return Promise.resolve({ ok: true, json: hit, rootId: String(matchId), layer: 'cache' });
    }
    return new Promise((resolve) => {
      let done = false;
      const entry = {
        matchId: matchId || '*',
        matchPage,
        resolve: (res) => {
          if (done) return;
          done = true;
          clearTimeout(timer);
          resolve(res);
        },
      };
      const timer = setTimeout(() => {
        if (done) return;
        done = true;
        const idx = replyWaiters.indexOf(entry);
        if (idx >= 0) replyWaiters.splice(idx, 1);
        resolve({ ok: false, reason: 'timeout' });
      }, timeoutMs);
      replyWaiters.push(entry);
    });
  }

  async function prefetchClick(el, seg, source, timeout) {
    // Only rewrite pageSize / seed template in replay mode; simulate mode keeps pure unmodified page clicks.
    const probe = cfg.replaySegments
      ? { id: ++probeSequence, seg, source, chapter: location.pathname, size: cfg.prefetchPageSize, matched: false }
      : null;
    if (probe) pendingSizeProbe = probe;
    try {
      const waiting = waitSeg(seg, timeout);
      triggerClick(el);
      const result = await waiting;
      if (probe && (!probe.matched || !result.ok)) {
        alog('warn', 'size_probe_wait', `source=${source} seg=${seg} matched=${probe.matched} result=${result.reason || 'captured'}`);
      }
      return result;
    } finally {
      if (probe && pendingSizeProbe === probe) pendingSizeProbe = null;
    }
  }

  function prepareSizeProbe(rawUrl, method, layer) {
    if (String(method).toUpperCase() !== 'GET') return null;

    // 1) Level-1 reviewlist template + pageSize probe
    const probe = pendingSizeProbe;
    if (probe && !probe.matched && probe.chapter === location.pathname && rawUrl.includes('/chapterreview/reviewlist')) {
      const url = new URL(rawUrl, document.baseURI);
      const params = url.searchParams;
      if (/(^|\.)qidian\.com$/i.test(url.hostname) && /\/chapterreview\/reviewlist\/?$/.test(url.pathname)
          && params.get('segmentId') === String(probe.seg) && (params.get('page') || '1') === '1') {
        const key = ['pageSize', 'page_size', 'pagesize', 'limit'].find(k => params.has(k)) || 'pageSize';
        const old = params.get(key);
        const details = `id=${probe.id} source=${probe.source} seg=${probe.seg} layer=${layer} page=1 key=${key} original=${old ?? 'absent'} requested=${probe.size || 'original'}`;
        probe.matched = true;
        alog('info', 'size_probe_request', details);
        if (probe.size && old !== String(probe.size)) {
          url.search = replaceQueryParam(url.search, key, probe.size);
        }
        const effectiveUrl = probe.size && old !== String(probe.size) ? url.href : rawUrl;
        const candidate = cfg.replaySegments && probe.seg >= -1 && url.protocol === 'https:' &&
          params.getAll('segmentId').length === 1 && /[?&]segmentId=\d+(?:&|$)/.test(url.search)
          ? { chapter: probe.chapter, seg: probe.seg, url: url.href, size: probe.size, headers: new Headers() } : null;
        return { kind: 'segment', url: effectiveUrl, details, candidate };
      }
    }

    // 2) Sub-comment (reply) request auto-discovery + template capture (both seeded and manual clicks!)
    const rmeta = parseReplyUrlMeta(rawUrl);
    if (rmeta && cfg.replaySegments && rmeta.url.protocol === 'https:') {
      const size = cfg.prefetchPageSize;
      const old = rmeta.params.get(rmeta.sizeParam);
      let effectiveUrl = rawUrl;
      if (pendingReplyProbe && size && rmeta.page === 1 && old !== String(size)) {
        rmeta.url.search = replaceQueryParam(rmeta.url.search, rmeta.sizeParam, size);
        effectiveUrl = rmeta.url.href;
      }
      const candidate = rmeta.idParam && rmeta.rootId ? {
        chapter: location.pathname,
        url: rmeta.url.href,
        idParam: rmeta.idParam,
        pageParam: rmeta.pageParam,
        sizeParam: rmeta.sizeParam,
        size,
        rootId: rmeta.rootId,
        headers: new Headers(),
      } : null;
      return {
        kind: 'reply',
        url: effectiveUrl,
        details: `reply path=${rmeta.url.pathname} rootId=${rmeta.rootId || '?'} page=${rmeta.page} layer=${layer}`,
        candidate,
      };
    }
    return null;
  }

  function logSizeResponse(probe, status, body) {
    if (!probe) return;
    let json;
    try { json = JSON.parse(body); } catch (e) { /* network or non-JSON response */ }
    if (probe.kind === 'reply') {
      const rows = extractReplyRows(json);
      if (probe.candidate && cfg.replaySegments && probe.candidate.chapter === location.pathname &&
          status === 200 && json?.code === 0 && Array.isArray(rows)) {
        replyTemplate = probe.candidate;
        replyTemplate.ids = new Set(rows.map(c => String(c?.reviewId || c?.replyId || '')).filter(Boolean));
        replySeedFailedUrl = '';
        const uObj = new URL(replyTemplate.url);
        const qKeys = Array.from(uObj.searchParams.keys()).join(',');
        alog('info', 'reply_template', `path=${uObj.pathname} idParam=${replyTemplate.idParam} pageParam=${replyTemplate.pageParam} keys=[${qKeys}] rootId=${replyTemplate.rootId} rows=${rows.length}`, true);
      }
      return;
    }
    const data = json && json.data;
    const rows = data && Array.isArray(data.list) ? data.list : null;
    if (probe.candidate && cfg.replaySegments && probe.candidate.chapter === location.pathname &&
        status === 200 && json?.code === 0 && rows?.length && rows.every(c => c?.reviewId != null)) {
      segmentTemplate = probe.candidate;
      segmentTemplate.ids = new Set(rows.map(c => String(c.reviewId)));
      alog('info', 'segment_template', 'seg=' + segmentTemplate.seg);
    }
    const unique = rows && new Set(rows.map(c => c && c.reviewId).filter(id => id != null).map(String)).size;
    alog('info', 'size_probe_response', `${probe.details} status=${status} code=${json?.code ?? '?'} rows=${rows?.length ?? '?'} unique=${unique ?? '?'} total=${data?.total ?? '?'} isEnd=${data?.isEnd ?? '?'}`);
  }

  function record(url, text, httpStatus = 200, layer = 'unknown') {
    resetCapturedIfNavigated();
    try {
      if (shelfActionWaiters.length > 0 && isShelfActionUrl(url)) {
        alog('info', 'hook_shelf_add', `layer=${layer} status=${httpStatus} bytes=${(text || '').length}`);
        notifyShelfAction(url, text, httpStatus);
      }
      if (subscribeActionWaiters.length > 0 && isSubscribeActionUrl(url)) {
        alog('info', 'hook_subscribe', `layer=${layer} status=${httpStatus} bytes=${(text || '').length}`);
        notifySubscribeAction(url, text, httpStatus);
      }
      if (url.includes('/webcommon/bookshelf/booklist')) {
        if (text) {
          captured.booklist = JSON.parse(text);
          const n = ((captured.booklist.data || {}).listInfo || []).length;
          alog('info', 'hook_shelf', `layer=${layer} status=${httpStatus} books=${n} bytes=${text.length}`);
        }
      } else if (url.includes('/chapterreview/reviewsummary')) {
        if (text) {
          captured.reviewsummary = JSON.parse(text);
          const list = ((captured.reviewsummary.data || {}).list) || [];
          const hotN = list.filter((x) => x.isHotSegment || x.isHotComment).length;
          alog('info', 'hook_summary', `layer=${layer} status=${httpStatus} segs=${list.length} hot=${hotN} total=${(captured.reviewsummary.data || {}).total || 0} bytes=${text.length}`);
          notifySummary(captured.reviewsummary);
          scheduleIdlePrefetch(3000);
        }
      } else if (parseReplyUrlMeta(url)) {
        const rm = parseReplyUrlMeta(url);
        if (httpStatus === 0 || httpStatus >= 400) {
          alog('warn', 'reply_http_err', `layer=${layer} rootId=${rm.rootId} status=${httpStatus}`, true);
          notifyReply(rm.rootId, rm.page, { ok: false, reason: `http_${httpStatus}` });
          return;
        }
        const json = JSON.parse(text);
        if (json && typeof json.code === 'number' && json.code !== 0) {
          alog('warn', 'reply_api_err', `layer=${layer} rootId=${rm.rootId} code=${json.code}`, true);
          notifyReply(rm.rootId, rm.page, { ok: false, reason: `api_${json.code}` });
          return;
        }
        const rows = extractReplyRows(json) || [];
        if (rm.rootId) captured.replylists.set(`${rm.rootId}:${rm.page}`, json);
        alog('info', 'hook_reply', `layer=${layer} rootId=${rm.rootId} p=${rm.page} rows=${rows.length} total=${(json.data || {}).total ?? '?'} isEnd=${(json.data || {}).isEnd ?? '?'}`);
        notifyReply(rm.rootId, rm.page, { ok: true, json, rootId: rm.rootId, page: rm.page, layer });
      } else if (url.includes('/chapterreview/reviewlist')) {
        const m = /segmentId=(-?\d+)/.exec(url);
        const seg = m ? +m[1] : null;
        if (httpStatus === 0 || httpStatus >= 400) {
          alog('warn', 'xhr_http_err', `layer=${layer} seg=${seg} status=${httpStatus} url=${url.slice(0, 140)}`, true);
          if (seg !== null) notifySeg(seg, { ok: false, reason: `http_${httpStatus}` });
          return;
        }
        const json = JSON.parse(text);
        if (json && typeof json.code === 'number' && json.code !== 0) {
          alog('warn', 'xhr_api_err', `layer=${layer} seg=${seg} code=${json.code} msg=${json.msg || ''}`, true);
          if (seg !== null) notifySeg(seg, { ok: false, reason: `api_${json.code}:${json.msg || ''}` });
          return;
        }
        if (seg !== null) {
          const pm = /[?&]page=(\d+)/.exec(url);
          const pno = pm ? +pm[1] : 1;
          if (!captured.reviewlists.has(seg)) captured.reviewlists.set(seg, []);
          const arr = captured.reviewlists.get(seg);
          arr[pno - 1] = json;
          const listLen = ((json.data || {}).list || []).length;
          const total = (json.data || {}).total || 0;
          const lat = clickTimes.has(seg) ? `${Date.now() - clickTimes.get(seg)}ms` : 'na';
          const waited = segWaiters.has(seg);
          alog('info', 'hook_cmt', `layer=${layer} seg=${seg} p=${pno} status=${httpStatus} list=${listLen}/${total} bytes=${text.length} lat=${lat} waited=${waited}`);
          notifySeg(seg, { ok: true, json, layer });
        }
      }
    } catch (e) {
      if (url.includes('/chapterreview/reviewlist')) {
        const m = /segmentId=(-?\d+)/.exec(url);
        alog('warn', 'xhr_parse_err', `layer=${layer} seg=${m ? m[1] : '?'} status=${httpStatus} len=${(text || '').length} err=${String(e && e.message || e)}`, true);
        if (m) notifySeg(+m[1], { ok: false, reason: 'parse_error' });
      }
    }
  }

  function readXhrText(xhr) {
    try {
      if (xhr.responseType === '' || xhr.responseType === 'text') return xhr.responseText || '';
      if (xhr.responseType === 'json' && xhr.response) return JSON.stringify(xhr.response);
    } catch (e) { /* noop */ }
    return '';
  }

  const W = typeof unsafeWindow !== 'undefined' ? unsafeWindow : window;
  const hookedXhr = new WeakSet();
  const hookStats = { xhrOpen: 0, xhrSend: 0, fetch: 0, respProto: 0, matched: 0 };

  function attachXhrListeners(xhr, fallbackUrl, srcLayer) {
    if (hookedXhr.has(xhr)) return;
    hookedXhr.add(xhr);
    const getUrl = () => String(xhr.responseURL || xhr._qdkUrl || fallbackUrl || '');
    xhr.addEventListener('load', () => {
      const u = getUrl();
      if (shouldCaptureUrl(u)) {
        hookStats.matched++;
        const body = readXhrText(xhr);
        if (xhr._qdkProbe?.candidate) xhr._qdkProbe.candidate.credentials = xhr.withCredentials ? 'include' : 'same-origin';
        logSizeResponse(xhr._qdkProbe, xhr.status, body);
        record(u, body, xhr.status || 200, srcLayer);
      }
    });
    xhr.addEventListener('abort', () => {
      logSizeResponse(xhr._qdkProbe, 0, '');
      const u = getUrl();
      if (u.includes('/chapterreview/reviewlist')) record(u, '', 0, srcLayer + ':abort');
    });
    xhr.addEventListener('error', () => {
      logSizeResponse(xhr._qdkProbe, 0, '');
      const u = getUrl();
      if (u.includes('/chapterreview/reviewlist')) record(u, '', 599, srcLayer + ':err');
    });
  }

  // Layer 1: XHR open + send with defensive install & automatic re-attach if early prototype is missing/replaced
  const hookState = { open: false, send: false, reattached: 0 };
  function installXhrHooks(reason = 'boot') {
    let installedNow = false;
    const targets = [];
    try {
      if (W && W.XMLHttpRequest && W.XMLHttpRequest.prototype) targets.push(W.XMLHttpRequest.prototype);
    } catch (e) { /* noop */ }
    try {
      if (window && window.XMLHttpRequest && window.XMLHttpRequest.prototype &&
          !targets.includes(window.XMLHttpRequest.prototype)) {
        targets.push(window.XMLHttpRequest.prototype);
      }
    } catch (e) { /* noop */ }

    for (const proto of targets) {
      try {
        const curOpen = proto.open;
        if (typeof curOpen === 'function' && !curOpen._qdkHooked) {
          const wrappedOpen = function (method, url, ...rest) {
            hookStats.xhrOpen++;
            const probe = prepareSizeProbe(String(url), method, 'xhr');
            this._qdkUrl = probe ? probe.url : String(url);
            attachXhrListeners(this, this._qdkUrl, 'xhr_open');
            const result = curOpen.call(this, method, probe ? probe.url : url, ...rest);
            this._qdkProbe = probe;
            return result;
          };
          wrappedOpen._qdkHooked = true;
          proto.open = wrappedOpen;
          hookState.open = true;
          installedNow = true;
        } else if (curOpen && curOpen._qdkHooked) {
          hookState.open = true;
        }
      } catch (e) { /* noop */ }
      try {
        const setHeader = proto.setRequestHeader;
        if (setHeader && !setHeader._qdkHooked) {
          const wrappedHeader = function (key, value) {
            const result = setHeader.call(this, key, value);
            this._qdkProbe?.candidate?.headers.append(key, value);
            return result;
          };
          wrappedHeader._qdkHooked = true;
          proto.setRequestHeader = wrappedHeader;
        }
        const curSend = proto.send;
        if (typeof curSend === 'function' && !curSend._qdkHooked) {
          const wrappedSend = function () {
            hookStats.xhrSend++;
            attachXhrListeners(this, this._qdkUrl || '', 'xhr_send');
            return curSend.apply(this, arguments);
          };
          wrappedSend._qdkHooked = true;
          proto.send = wrappedSend;
          hookState.send = true;
          installedNow = true;
        } else if (curSend && curSend._qdkHooked) {
          hookState.send = true;
        }
      } catch (e) { /* noop */ }
    }
    if (installedNow && reason !== 'boot') {
      hookState.reattached++;
      alog('info', 'xhr_rehook', `reason=${reason} open=${hookState.open} send=${hookState.send} count=${hookState.reattached}`, true);
    }
    return hookState.open || hookState.send;
  }
  installXhrHooks('boot');
  try {
    document.addEventListener('DOMContentLoaded', () => installXhrHooks('dcl'), { once: true });
    window.addEventListener('load', () => installXhrHooks('load'), { once: true });
  } catch (e) { /* noop */ }

  // ---- Dynamic @font-face / FontFace capture for Qidian r-font-encrypt chapters (pass-through to CREngine)
  function copyFontSourceBytes(source) {
    if (!source || typeof source === 'string') return null;
    try {
      if (ArrayBuffer.isView(source) || (source.buffer && typeof source.byteLength === 'number')) {
        return new Uint8Array(source.buffer, source.byteOffset || 0, source.byteLength).slice();
      }
      if (typeof source.byteLength === 'number' && typeof source.slice === 'function') {
        return new Uint8Array(source.slice(0));
      }
    } catch (e) { /* noop */ }
    return null;
  }

  function cleanFontFamily(fam) {
    return String(fam || '').trim().replace(/^['"]+|['"]+$/g, '');
  }

  function installFontHooks() {
    const targets = [];
    try { if (W && W.FontFace) targets.push(W); } catch (e) { /* noop */ }
    try { if (window && window.FontFace && window !== W) targets.push(window); } catch (e) { /* noop */ }
    for (const host of targets) {
      try {
        const OrigFF = host.FontFace;
        if (typeof OrigFF === 'function' && !OrigFF._qdkHooked) {
          const ProxiedFF = new Proxy(OrigFF, {
            construct(target, args) {
              try {
                resetCapturedIfNavigated();
                const fam = cleanFontFamily(args[0]);
                const src = args[1];
                const bytes = copyFontSourceBytes(src);
                const srcStr = typeof src === 'string' ? src : '';
                if (fam && (bytes || srcStr)) {
                  const rec = {
                    family: fam,
                    bytes,
                    src: srcStr,
                    descriptors: args[2] && typeof args[2] === 'object' ? { ...args[2] } : {},
                  };
                  const urKey = String((rec.descriptors && rec.descriptors.unicodeRange) || '').trim();
                  const idx = capturedFonts.findIndex((x) =>
                    x.family === fam
                    && String((x.descriptors && x.descriptors.unicodeRange) || '').trim() === urKey
                    && (x.src || '') === (rec.src || '')
                  );
                  if (idx >= 0) capturedFonts[idx] = rec;
                  else capturedFonts.push(rec);
                  alog('info', 'hook_fontface', `family=${fam} bytes=${bytes ? bytes.byteLength : 0} src=${srcStr.slice(0, 120)}`);
                }
              } catch (e) { /* noop */ }
              return Reflect.construct(target, args, target);
            },
          });
          ProxiedFF._qdkHooked = true;
          host.FontFace = ProxiedFF;
        }
      } catch (e) { /* noop */ }
      try {
        if (host.URL && typeof host.URL.createObjectURL === 'function' && !host.URL.createObjectURL._qdkHooked) {
          const origCreate = host.URL.createObjectURL;
          const wrappedCreate = function (obj) {
            const url = origCreate.apply(this, arguments);
            try {
              if (obj && typeof obj.size === 'number' && obj.size > 256 && obj.size <= 2 * 1024 * 1024 && typeof obj.arrayBuffer === 'function') {
                const t = String(obj.type || '').toLowerCase();
                if (!t || t.includes('font') || t.includes('octet-stream') || t.includes('woff') || t.includes('ttf')) {
                  capturedBlobUrls.set(String(url), obj);
                  while (capturedBlobUrls.size > 12) {
                    const firstKey = capturedBlobUrls.keys().next().value;
                    capturedBlobUrls.delete(firstKey);
                  }
                }
              }
            } catch (e) { /* noop */ }
            return url;
          };
          wrappedCreate._qdkHooked = true;
          host.URL.createObjectURL = wrappedCreate;
        }
      } catch (e) { /* noop */ }
    }
  }
  installFontHooks();

  // Layer 2: fetch wrapper
  const origFetch = W.fetch;
  // Read experimental responses before the generic Response hooks can publish them to the cache.
  const readResponseText = W.Response?.prototype.text;
  if (origFetch) {
    W.fetch = function (input, init) {
      hookStats.fetch++;
      const url = typeof input === 'string' ? input : (input && (input.url || input.href)) || '';
      const probe = prepareSizeProbe(url, init?.method || input?.method || 'GET', 'fetch');
      if (probe?.candidate) {
        probe.candidate.headers = new Headers(init?.headers ?? input?.headers);
        probe.candidate.credentials = init?.credentials ?? input?.credentials ?? 'same-origin';
      }
      let target = input;
      if (probe && probe.url !== url) {
        target = input?.url ? new W.Request(probe.url, input) : probe.url;
      }
      return origFetch.call(this, target, init).then((resp) => {
        try {
          const u = (resp && resp.url) || url;
          if (shouldCaptureUrl(u)) {
            hookStats.matched++;
            resp.clone().text().then((body) => {
              logSizeResponse(probe, resp.status, body);
              record(u, body, resp.status, 'fetch');
            }).catch(() => logSizeResponse(probe, resp.status, ''));
          }
        } catch (e) { /* noop */ }
        return resp;
      }, (err) => {
        logSizeResponse(probe, 0, '');
        if (url.includes('/chapterreview/reviewlist')) record(url, '', 0, 'fetch:err');
        throw err;
      });
    };
  }

  // Layer 3: Response.prototype.json / text (survives even if window.fetch is replaced after document-start!)
  if (W.Response && W.Response.prototype) {
    const origRespJson = W.Response.prototype.json;
    if (origRespJson) {
      W.Response.prototype.json = function () {
        const u = String(this.url || '');
        const st = this.status || 200;
        const p = origRespJson.apply(this, arguments);
        if (shouldCaptureUrl(u)) {
          hookStats.respProto++;
          p.then((data) => {
            try { record(u, JSON.stringify(data), st, 'resp_json'); } catch (e) { /* noop */ }
          }, () => {});
        }
        return p;
      };
    }
    const origRespText = W.Response.prototype.text;
    if (origRespText) {
      W.Response.prototype.text = function () {
        const u = String(this.url || '');
        const st = this.status || 200;
        const p = origRespText.apply(this, arguments);
        if (shouldCaptureUrl(u)) {
          hookStats.respProto++;
          p.then((txt) => {
            try { record(u, txt, st, 'resp_text'); } catch (e) { /* noop */ }
          }, () => {});
        }
        return p;
      };
    }
  }

  // ---- bridge HTTP (nocache + short requests so Edge/Tampermonkey single keep-alive socket never HOL-blocks)
  function api(method, path, body, timeout = 15000) {
    return new Promise((resolve, reject) => {
      GM_xmlhttpRequest({
        method, url: cfg.base + path, timeout, nocache: true,
        headers: { 'Content-Type': 'application/json', 'X-Token': cfg.token, 'Cache-Control': 'no-store' },
        data: body ? JSON.stringify(body) : undefined,
        onload: (r) => {
          if (r.status === 401) { reject(new Error('Token 错误(401)，请在油猴菜单设置 Token')); return; }
          if (r.status >= 400) { reject(new Error('HTTP ' + r.status)); return; }
          try { resolve(JSON.parse(r.responseText)); } catch (e) { reject(e); }
        },
        onerror: () => reject(new Error('未连上桥接服务')),
        ontimeout: () => reject(new Error('连接桥接超时')),
      });
    });
  }

  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const nextFrame = () => new Promise((r) => {
    if (typeof requestAnimationFrame === 'function') requestAnimationFrame(() => setTimeout(r, 0));
    else setTimeout(r, 16);
  });
  const onTarget = (stepUrl) => {
    if (norm(stepUrl) !== norm(location.href)) return false;
    try {
      const want = new URL(stepUrl, location.href);
      if (!want.search) return true;
      const cur = new URL(location.href);
      for (const [k, v] of want.searchParams.entries()) {
        if (cur.searchParams.get(k) !== v) return false;
      }
      return true;
    } catch (e) { return true; }
  };

  const isVisible = (el) => {
    if (!el) return false;
    const st = getComputedStyle(el);
    if (st.display === 'none' || st.visibility === 'hidden' || parseFloat(st.opacity) === 0) return false;
    const r = el.getBoundingClientRect();
    return r.width > 50 && r.height > 50;
  };

  const hasCaptcha = () => {
    if (document.readyState === 'loading') return false;
    if (document.querySelector('#shelfTable, .catalog-volume, .chapter-checkbox, .subscribe-wrap, #j-subscribeWrap, main p, header, .header, .nav-wrap, .book-img-text, .rank-view-list, .all-img-list, #result-list, #bookName, .book-info')) return false;
    const txt = (document.body && document.body.innerText || '').trim();
    if (txt.includes('拖动下方滑块完成拼图') || txt.includes('安全验证')) return true;
    if (txt.length > 300) return false;
    const el = document.querySelector('iframe[src*="captcha"], #tcaptcha_iframe');
    return isVisible(el);
  };

  // Lightweight CSS mode injected only during bulk comment capture to stop drawer animations,
  // avatar decoding, and backdrop-filter/box-shadow GPU thrashing that freezes tabs.
  let batchStyleEl = null;
  function setBatchLiteMode(on) {
    if (on) {
      if (batchStyleEl || !document.head) return;
      batchStyleEl = document.createElement('style');
      batchStyleEl.id = 'qdk-batch-lite';
      batchStyleEl.textContent = [
        '*, *::before, *::after { transition: none !important; animation: none !important; scroll-behavior: auto !important; }',
        '[class*="drawer"] img, [class*="review"] img, [class*="comment"] img, [class*="avatar"] { display: none !important; }',
        '[class*="drawer"], [class*="modal"], [class*="popup"] { backdrop-filter: none !important; box-shadow: none !important; }',
      ].join('\n');
      document.head.appendChild(batchStyleEl);
    } else if (batchStyleEl) {
      batchStyleEl.remove();
      batchStyleEl = null;
    }
  }

  let badgeWrap = null;
  let badgeTxt = null;
  let badgeAddBtn = null;
  let badgeBar = null;
  let lastBadge = { text: '连接中…', warn: false, progress: null };

  function ensureBadgeMounted() {
    if (!document.body) return false;
    if (!badgeWrap) {
      badgeWrap = document.createElement('div');
      badgeWrap.style.cssText = 'position:fixed;right:12px;bottom:12px;z-index:2147483647;display:flex;align-items:center;gap:8px;padding:5px 10px 7px;border-radius:6px;font:12px/1.4 sans-serif;color:#fff;background:rgba(20,20,20,0.84);overflow:hidden;box-shadow:0 2px 10px rgba(0,0,0,0.28);';
      badgeTxt = document.createElement('span');
      badgeAddBtn = document.createElement('button');
      badgeAddBtn.textContent = '+工作页';
      badgeAddBtn.title = '打开一个并行工作标签页以加速批量缓存（仅模拟模式可用）';
      badgeAddBtn.style.cssText = 'padding:1px 6px;border:1px solid rgba(255,255,255,0.5);border-radius:4px;background:transparent;color:#fff;font-size:11px;cursor:pointer;';
      badgeAddBtn.onclick = openWorkerTab;
      const cfgBtn = document.createElement('button');
      cfgBtn.textContent = '设置';
      cfgBtn.title = '切换评论获取机制（模拟点击/请求复用）、预抓速率与桥接配置';
      cfgBtn.style.cssText = 'padding:1px 6px;border:1px solid rgba(255,255,255,0.4);border-radius:4px;background:transparent;color:#fff;font-size:11px;cursor:pointer;';
      cfgBtn.onclick = showSettingsModal;
      const logBtn = document.createElement('button');
      logBtn.textContent = '日志';
      logBtn.title = '查看或复制插件诊断日志（无需开控制台）';
      logBtn.style.cssText = 'padding:1px 6px;border:1px solid rgba(255,255,255,0.4);border-radius:4px;background:transparent;color:#fff;font-size:11px;cursor:pointer;';
      logBtn.onclick = showLogViewer;
      badgeBar = document.createElement('div');
      badgeBar.style.cssText = 'position:absolute;left:0;bottom:0;height:2px;width:0%;background:#48bb78;transition:width 0.15s ease;pointer-events:none;display:none;';
      badgeWrap.appendChild(badgeTxt);
      badgeWrap.appendChild(badgeAddBtn);
      badgeWrap.appendChild(cfgBtn);
      badgeWrap.appendChild(logBtn);
      badgeWrap.appendChild(badgeBar);
      document.body.appendChild(badgeWrap);
    }
    badgeTxt.textContent = `Kindle[${WORKER_ID}]: ${lastBadge.text}`;
    badgeWrap.style.background = lastBadge.warn ? 'rgba(200,40,40,0.92)' : 'rgba(20,20,20,0.84)';
    if (badgeAddBtn) badgeAddBtn.style.display = cfg.replaySegments ? 'none' : '';
    if (badgeBar) {
      if (typeof lastBadge.progress === 'number' && Number.isFinite(lastBadge.progress)) {
        const pct = Math.max(0, Math.min(100, Math.round(lastBadge.progress * 100)));
        badgeBar.style.display = 'block';
        badgeBar.style.width = `${pct}%`;
      } else {
        badgeBar.style.display = 'none';
        badgeBar.style.width = '0%';
      }
    }
    return true;
  }

  function setBadge(text, warn = false, progress = null) {
    lastBadge = { text, warn: !!warn, progress: typeof progress === 'number' ? progress : null };
    ensureBadgeMounted();
  }

  // Mount badge immediately as soon as document.body appears (no waiting for 25s long-poll).
  if (!ensureBadgeMounted()) {
    const mountCheck = () => { if (ensureBadgeMounted()) return true; return false; };
    document.addEventListener('DOMContentLoaded', mountCheck, { once: true });
    const mountTimer = setInterval(() => {
      if (mountCheck()) clearInterval(mountTimer);
    }, 100);
    setTimeout(() => clearInterval(mountTimer), 10000);
  }

  // Event-driven DOM wait: uses MutationObserver + DOMContentLoaded so background tabs
  // wake up immediately (0ms) instead of suffering Chrome's 1000ms setTimeout throttle.
  function waitFor(pred, timeout = READY_TIMEOUT_MS) {
    const immediate = pred();
    if (immediate) return Promise.resolve(immediate);
    return new Promise((resolve) => {
      let done = false;
      let obs = null;
      let fallback = null;
      const finish = (val) => {
        if (done) return;
        done = true;
        if (obs) { try { obs.disconnect(); } catch (e) { /* noop */ } obs = null; }
        if (fallback) { clearInterval(fallback); fallback = null; }
        clearTimeout(timer);
        document.removeEventListener('DOMContentLoaded', check);
        resolve(val);
      };
      const check = () => {
        try {
          const v = pred();
          if (v) finish(v);
        } catch (e) { /* noop */ }
      };
      const timer = setTimeout(() => finish(pred()), timeout);
      document.addEventListener('DOMContentLoaded', check, { once: true });
      if (typeof MutationObserver === 'function' && document.documentElement) {
        try {
          obs = new MutationObserver(check);
          obs.observe(document.documentElement, { childList: true, subtree: true, attributes: true, attributeFilter: ['class', 'data-index'] });
        } catch (e) { /* noop */ }
      }
      fallback = setInterval(check, 250);
    });
  }
  const html = () => document.documentElement.outerHTML;
  function findCommentBubble(seg) {
    if (seg === -1) {
      const direct = document.querySelector(
        '[data-index="0"].review, [data-index="-1"], [class*="chapter-review"], [class*="chapterReview"], main h1 [class*="review"], main h1 + [class*="review"]'
      );
      if (direct) return direct;
      const main = document.querySelector('main');
      if (main) {
        const h1 = main.querySelector('h1');
        if (h1) {
          // 1) Badge embedded inside <h1> (e.g. <h1>第一千五百四十二章 一界<span>104</span></h1>)
          for (const el of h1.querySelectorAll('span, a, button')) {
            const t = (el.textContent || '').trim();
            if (/^(\d+\+?|章评\d*)$/.test(t)) return el;
          }
          // 2) Sibling / parent container near <h1>
          const scope = (h1.parentElement && h1.parentElement.parentElement) || h1.parentElement || main;
          for (const el of scope.querySelectorAll('a, button, span, div')) {
            if (el === h1 || el.contains(h1)) continue;
            const t = (el.textContent || '').trim();
            if (/^(\d+\+?|章评\d*|讨论热烈.*)$/.test(t)) {
              const cur = getComputedStyle(el).cursor;
              if (cur === 'pointer' || el.tagName === 'BUTTON' || el.tagName === 'A' || el.closest('a, button')) {
                return el;
              }
            }
          }
        }
      }
      return null;
    }
    const direct = document.querySelector(
      `main p span.review[data-index="${seg}"], main p [class*="review"][data-index="${seg}"], main p span.content-text[data-index="${seg}"] ~ span.review, main p span.content-text[data-index="${seg}"] ~ [class*="review"], [data-index="${seg}"].review`
    );
    if (direct) return direct;
    const anchor = document.querySelector(`main p [data-index="${seg}"], [data-index="${seg}"]`);
    if (anchor) {
      const box = anchor.closest('p') || anchor.parentElement;
      if (box) {
        const sib = box.querySelector('[class*="review"], span:not(.content-text)');
        if (sib && sib !== anchor) return sib;
      }
    }
    return null;
  }

  // Close open Qidian drawer or guide popup ("指南") so it never intercepts clicks or accumulates DOM nodes.
  function dismissOverlays() {
    try {
      const closeBtn = document.querySelector('[class*="drawer"] button[class*="close"], [class*="comment"] button[class*="close"], button[aria-label="Close"], button[aria-label="关闭"]');
      if (closeBtn && isVisible(closeBtn)) {
        closeBtn.click();
        return;
      }
      document.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', keyCode: 27, bubbles: true }));
    } catch (e) { /* noop */ }
  }

  function triggerClick(el) {
    if (!el) return;
    try {
      el.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, view: W }));
    } catch (e) {
      el.click();
    }
  }

  function pickFilteredSegments(summary, filter) {
    if (!filter || filter.mode === 'none') return [];
    const mode = filter.mode || 'hot_or_count';
    const minCount = Number(filter.min_count || 10);
    const list = (summary && summary.data && summary.data.list) || [];
    const picked = [];
    for (const item of list) {
      const seg = Number(item.segmentId);
      const cnt = Number(item.reviewNum || 0);
      const isHot = Boolean(item.isHotSegment || item.isHotComment);
      if (cnt <= 0) continue;
      const ok = mode === 'all'
        || (mode === 'hot' && isHot)
        || (mode === 'count' && cnt >= minCount)
        || (mode === 'hot_or_count' && (isHot || cnt >= minCount));
      if (ok) picked.push({ seg, cnt });
    }
    picked.sort((a, b) => (a.seg === -1 ? -1 : b.seg === -1 ? 1 : b.cnt - a.cnt));
    return picked.map((x) => x.seg);
  }

  async function clickAndCaptureComments(seg, maxPage) {
    resetCapturedIfNavigated();
    const requestSeg = Number(seg);
    const cached = () => (captured.reviewlists.get(requestSeg) || captured.reviewlists.get(seg) || []).filter(Boolean);
    if (cached().length === 0) {
      // In replay mode, try fast template replay first before touching the DOM!
      if (cfg.replaySegments) {
        setBadge(`${cfg.modeTag} 拉评 #${seg}…`);
        const rep = await replaySegment(requestSeg, 'fg');
        if (rep && rep.ok && cached().length > 0) {
          alog('info', 'cmt_ok', `seg=${seg} attempt=1 layer=replay`);
          return cached();
        }
      }
      const tFind = Date.now();
      const el = await waitFor(() => findCommentBubble(seg), 6000);
      if (!el) {
        const pN = document.querySelectorAll('main p').length;
        const revN = document.querySelectorAll('main [class*="review"], main span.review').length;
        let extra = '';
        if (seg === -1) {
          const h1 = document.querySelector('main h1');
          extra = h1 ? ` h1=${h1.outerHTML.slice(0, 160)}` : ' h1=none';
        } else {
          const p0 = document.querySelector('main p');
          extra = p0 ? ` sampleP=${p0.outerHTML.slice(0, 140)}` : '';
        }
        const msg = `未找到评论气泡 seg=${seg} wait=${Date.now() - tFind}ms p=${pN} rev=${revN} sum=${!!captured.reviewsummary} rs=${document.readyState} hidden=${document.hidden}${extra}`;
        alog('warn', 'bubble_miss', msg, true);
        throw new Error(msg);
      }
      const r = el.getBoundingClientRect ? el.getBoundingClientRect() : { x: 0, y: 0, width: 0, height: 0 };
      alog('info', 'bubble_find', `seg=${seg} wait=${Date.now() - tFind}ms tag=${el.tagName}.${el.className} txt="${(el.textContent || '').trim().slice(0, 16)}" rect=${Math.round(r.x)},${Math.round(r.y)},${Math.round(r.width)}x${Math.round(r.height)} ${drawerDiag()}`);
      let res = null;
      let curEl = el;
      for (let attempt = 0; attempt < 2; attempt++) {
        if (attempt > 0) {
          dismissOverlays();
          await sleep(280);
          curEl = findCommentBubble(seg) || curEl;
          try { curEl.scrollIntoView({ block: 'center', behavior: 'instant' }); } catch (e) { /* noop */ }
        }
        const t0 = Date.now();
        clickTimes.set(requestSeg, t0);
        if (attempt === 0) {
          res = await prefetchClick(curEl, requestSeg, 'fg', 6500);
        } else {
          const p = waitSeg(requestSeg, 6500);
          try { curEl.click(); } catch (e) { triggerClick(curEl); }
          res = await p;
        }
        if (res && res.ok) {
          alog('info', 'cmt_ok', `seg=${seg} ms=${Date.now() - t0} attempt=${attempt + 1} layer=${res.layer || 'cache'} ${drawerDiag()}`);
          break;
        }
        alog('warn', 'cmt_retry', `seg=${seg} attempt=${attempt + 1} ms=${Date.now() - t0} reason=${res ? res.reason : 'none'} tag=${curEl.tagName}.${curEl.className} hooks=${hookStats.xhrOpen}/${hookStats.xhrSend}/${hookStats.fetch}/${hookStats.respProto}/m=${hookStats.matched} hidden=${document.hidden} ${drawerDiag()}`, true);
        if (res && res.reason && res.reason.startsWith('api_')) {
          throw new Error(`评论接口返回 ${res.reason} segment=${seg}`);
        }
      }
      if (!res || !res.ok) {
        throw new Error(`未获取到评论 segment=${seg} (${res ? res.reason : 'unknown'})`);
      }
    } else {
      alog('info', 'cmt_cache_hit', `seg=${seg} pages=${cached().length}`);
    }
    for (let p = 2; p <= (maxPage || 1); p++) {
      const n = cached().length;
      for (const e of document.querySelectorAll('[class*="drawer"], [class*="comment"], [class*="review"]')) {
        if (e.scrollHeight > e.clientHeight + 40 && /auto|scroll/.test(getComputedStyle(e).overflowY)) {
          e.scrollTo(0, e.scrollHeight);
        }
      }
      if (!(await waitFor(() => cached().length > n, 4500))) break;
    }
    return cached();
  }

  async function replaySegment(seg, source, page = 1) {
    const template = segmentTemplate;
    const pno = Math.max(1, Number(page) || 1);
    if (!cfg.replaySegments || !origFetch || !readResponseText || !template || template.chapter !== location.pathname ||
        seg < -1 || (pno === 1 && seg === template.seg) || template.size !== cfg.prefetchPageSize) return null;
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 5500);
    try {
      const url = new URL(template.url);
      url.search = replaceQueryParam(url.search, 'segmentId', seg);
      url.search = replaceQueryParam(url.search, 'page', pno);
      alog('info', 'segment_replay_request', `source=${source} from=${template.seg} to=${seg} page=${pno} pageSize=${template.size || 'original'}`);
      const response = await origFetch.call(W, url.href, {
        headers: template.headers, credentials: template.credentials, signal: controller.signal, redirect: 'error', cache: 'no-store',
      });
      if (!response.ok) throw new Error('HTTP ' + response.status);
      const json = JSON.parse(await readResponseText.call(response));
      const rows = json?.data?.list;
      if (json?.code !== 0 || !Array.isArray(rows)) throw new Error('invalid list or code=' + json?.code);
      if (pno === 1) {
        if (!rows.length) throw new Error('empty page 1');
        if (rows.some(c => c?.reviewId == null || template.ids.has(String(c.reviewId)) ||
            (c.segmentId != null && Number(c.segmentId) !== seg))) throw new Error('segment mismatch');
      } else if (rows.length > 0) {
        const p1Rows = ((captured.reviewlists.get(seg) || [])[0]?.data?.list) || [];
        const p1Ids = new Set(p1Rows.map(c => String(c?.reviewId || '')).filter(Boolean));
        if (p1Ids.size > 0 && rows.every(c => p1Ids.has(String(c?.reviewId || '')))) {
          throw new Error('page duplicate mismatch');
        }
      }
      if (template.chapter !== location.pathname || !cfg.replaySegments || hasCaptcha()) return null;
      const pages = captured.reviewlists.get(seg) || [];
      pages[pno - 1] = json;
      captured.reviewlists.set(seg, pages);
      alog('info', 'segment_replay_ok', `source=${source} from=${template.seg} to=${seg} page=${pno} rows=${rows.length} total=${json.data.total ?? '?'} isEnd=${json.data.isEnd ?? '?'}`);
      return { ok: true, json };
    } catch (err) {
      if (pno === 1 && segmentTemplate === template) segmentTemplate = null;
      alog('warn', 'segment_replay_fallback', `source=${source} seg=${seg} page=${pno} reason=${err.message}`);
      return null;
    } finally { clearTimeout(timeout); }
  }

  function getCommentListItems() {
    const out = [];
    const seen = new Set();
    for (const a of document.querySelectorAll('li a[href*="my.qidian.com/user/"]')) {
      const li = a.closest('li');
      if (li && !seen.has(li)) {
        seen.add(li);
        out.push(li);
      }
    }
    return out;
  }

  function findReplyTrigger(targetRootId) {
    const items = getCommentListItems();
    const targetRe = /(\d+\s*条回复|查看.*回复|展开.*回复|全部.*回复|共\s*\d+\s*条|更多回复|回复\s*\(\s*\d+\s*\))/;
    const scope = items.length ? items : [document.body];
    let firstAny = null;
    for (const root of scope) {
      if (!root) continue;
      const nodes = root.querySelectorAll('a, button, span, div, p');
      for (const el of nodes) {
        if (el.children && el.children.length > 4) continue;
        const txt = (el.textContent || '').replace(/\s+/g, ' ').trim();
        if (!txt || txt.length > 32) continue;
        if (!targetRe.test(txt)) continue;
        const r = el.getBoundingClientRect();
        if (r.width < 10 || r.height < 8) continue;
        if (targetRootId) {
          const card = el.closest('[data-review-id], [data-id], li');
          const cardId = card && (card.getAttribute('data-review-id') || card.getAttribute('data-id') || '');
          if (cardId && String(cardId) === String(targetRootId)) return el;
        }
        if (!firstAny) firstAny = el;
      }
    }
    return firstAny;
  }

  function sampleDrawerDiag() {
    const items = getCommentListItems();
    const samples = items.slice(0, 3).map((li) => {
      const btns = Array.from(li.querySelectorAll('button, a, span, div'))
        .filter((e) => e.children.length <= 2)
        .map((e) => (e.textContent || '').replace(/\s+/g, ' ').trim())
        .filter((t) => t && t.length <= 28)
        .slice(0, 10);
      return `[${btns.join('|')}]`;
    });
    return `li=${items.length} sample=${samples.join(' ; ').slice(0, 320)}`;
  }

  async function seedReplyTemplate(seg, targetRootId) {
    if (replyTemplate && replyTemplate.chapter === location.pathname) return true;
    const chapter = location.pathname;
    // Open the segment drawer cleanly (avoid toggling an already-open drawer closed!).
    if (seg >= 0) {
      if (getCommentListItems().length > 0 && !findReplyTrigger(targetRootId)) {
        dismissOverlays();
        await sleep(250);
      }
      if (getCommentListItems().length === 0) {
        const bubble = findCommentBubble(seg);
        if (bubble) {
          triggerClick(bubble);
          await waitFor(() => getCommentListItems().length > 0, 3500);
          await sleep(180);
        }
      }
    }
    const trigger = await waitFor(() => findReplyTrigger(targetRootId), 2600);
    if (!trigger || location.pathname !== chapter) {
      replySeedFailedUrl = captured.url;
      alog('warn', 'reply_seed_miss', `seg=${seg} target=${targetRootId || '-'} ${sampleDrawerDiag()}`, true);
      return false;
    }
    pendingReplyProbe = { chapter, targetRootId };
    try {
      const w = waitReply('*', 5000, 1);
      alog('info', 'reply_seed_click', `seg=${seg} tag=${trigger.tagName} txt="${(trigger.textContent || '').trim().slice(0, 24)}"`);
      triggerClick(trigger);
      const res = await w;
      if (res && res.ok && replyTemplate && replyTemplate.chapter === chapter) {
        alog('info', 'reply_seed_ok', `seg=${seg} rootId=${res.rootId || '-'}`);
        return true;
      }
      replySeedFailedUrl = captured.url;
      alog('warn', 'reply_seed_timeout', `seg=${seg} reason=${res ? res.reason : 'none'} txt="${(trigger.textContent || '').trim().slice(0, 24)}"`, true);
      return false;
    } finally {
      pendingReplyProbe = null;
      dismissOverlays();
    }
  }

  function buildDerivedReplyTemplate() {
    const base = segmentTemplate;
    if (!base || base.chapter !== location.pathname) return null;
    try {
      const u = new URL(base.url);
      if (!/\/chapterreview\/reviewlist\/?$/i.test(u.pathname)) return null;
      u.pathname = u.pathname.replace(/\/reviewlist\/?$/i, '/quotereviewlist');
      // Remove segmentId (quotereviewlist keys by reviewId); preserve bookId, chapterId, _csrfToken, etc.
      const clean = u.search.replace(/^\?/, '').split('&').filter((f) => {
        if (!f) return false;
        const eq = f.indexOf('=');
        const k = eq >= 0 ? decodeURIComponent(f.slice(0, eq)) : decodeURIComponent(f);
        return k !== 'segmentId';
      });
      u.search = clean.length ? '?' + clean.join('&') : '';
      return {
        chapter: base.chapter,
        url: u.href,
        idParam: 'reviewId',
        pageParam: 'page',
        sizeParam: 'pageSize',
        size: cfg.prefetchPageSize,
        rootId: '',
        headers: base.headers,
        credentials: base.credentials,
        derived: true,
      };
    } catch (e) {
      return null;
    }
  }

  async function replayReplies(rootId, seg, page = 1, source = 'reply') {
    const direct = replyTemplate && replyTemplate.chapter === location.pathname ? replyTemplate : null;
    const template = direct || buildDerivedReplyTemplate();
    const rid = String(rootId || '');
    const pno = Math.max(1, Number(page) || 1);
    if (!cfg.replaySegments || !origFetch || !readResponseText || !template || template.chapter !== location.pathname || !rid) {
      return null;
    }
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 5500);
    try {
      const url = new URL(template.url);
      url.search = replaceQueryParam(url.search, template.idParam || 'reviewId', rid);
      url.search = replaceQueryParam(url.search, template.pageParam || 'page', pno);
      if (cfg.prefetchPageSize > 0) {
        url.search = replaceQueryParam(url.search, template.sizeParam || 'pageSize', cfg.prefetchPageSize);
      }
      if (url.searchParams.has('segmentId') && seg >= 0) {
        url.search = replaceQueryParam(url.search, 'segmentId', seg);
      }
      alog('info', 'reply_replay_request', `source=${source} derived=${!!template.derived} rootId=${rid} page=${pno} pageSize=${cfg.prefetchPageSize || 'orig'}`);
      const response = await origFetch.call(W, url.href, {
        headers: template.headers, credentials: template.credentials, signal: controller.signal, redirect: 'error', cache: 'no-store',
      });
      if (!response.ok) throw new Error('HTTP ' + response.status);
      const json = JSON.parse(await readResponseText.call(response));
      const rows = extractReplyRows(json);
      if (json?.code !== 0 || !Array.isArray(rows)) throw new Error('invalid reply list or code=' + json?.code);
      if (pno > 1 && rows.length > 0) {
        const p1Rows = extractReplyRows(captured.replylists.get(`${rid}:1`)) || [];
        const p1Ids = new Set(p1Rows.map(c => String(c?.reviewId || c?.replyId || '')).filter(Boolean));
        if (p1Ids.size > 0 && rows.every(c => p1Ids.has(String(c?.reviewId || c?.replyId || '')))) {
          throw new Error('reply page duplicate mismatch');
        }
      }
      if (template.chapter !== location.pathname || hasCaptcha()) return null;
      captured.replylists.set(`${rid}:${pno}`, json);
      // Promote derived template to active replyTemplate once proven working on this chapter!
      if (template.derived && !replyTemplate) {
        replyTemplate = { ...template, derived: false, rootId: rid };
      }
      alog('info', 'reply_replay_ok', `source=${source} derived=${!!template.derived} rootId=${rid} page=${pno} rows=${rows.length} total=${(json.data || {}).total ?? '?'} isEnd=${(json.data || {}).isEnd ?? '?'}`);
      return { ok: true, json };
    } catch (err) {
      if (pno === 1 && !template.derived && replyTemplate === template) replyTemplate = null;
      alog('warn', 'reply_replay_err', `source=${source} derived=${!!template.derived} rootId=${rid} page=${pno} reason=${err.message}`);
      return null;
    } finally { clearTimeout(timeout); }
  }

  // Requirement 3: Prefetch ONLY the first batch (page=1) of sub-comments for level-1 comments with reply_count > 0.
  // Never fetches page 2+ and never recurses!
  async function prefetchSegmentRepliesPage1(ids, seg, level1Json, cachedReplyIds, source, collectMap = null) {
    const chapter = location.pathname;
    const rows = (level1Json && level1Json.data && Array.isArray(level1Json.data.list)) ? level1Json.data.list : [];
    const skip = new Set((cachedReplyIds || []).map(String));
    const todo = [];
    for (const c of rows) {
      const rc = Number(c && c.rootReviewReplyCount || 0);
      const rid = String(c && (c.rootReviewId || c.reviewId) || '');
      if (rc > 0 && rid && !skip.has(rid)) {
        skip.add(rid);
        todo.push(rid);
      }
    }
    if (todo.length === 0) return 0;

    // Can replay directly via replyTemplate OR derived from segmentTemplate (zero extra DOM clicks!).
    const hasTemplate = (replyTemplate && replyTemplate.chapter === chapter) || (segmentTemplate && segmentTemplate.chapter === chapter);
    if (!hasTemplate) {
      if (replySeedFailedUrl === captured.url) return 0;
      if ((source === 'idle_reply' && busy) || hasCaptcha() || location.pathname !== chapter) return 0;
      const seeded = await seedReplyTemplate(seg, todo[0]);
      if (!seeded || location.pathname !== chapter) return 0;
    }

    let fetched = 0;
    for (let i = 0; i < todo.length; i++) {
      if ((source === 'idle_reply' && busy) || hasCaptcha() || location.pathname !== chapter) break;
      const rid = todo[i];
      let rjson = captured.replylists.get(`${rid}:1`) || null;
      if (!rjson) {
        const res = await replayReplies(rid, seg, 1, source);
        rjson = res && res.ok ? res.json : null;
      }
      if (rjson) {
        fetched++;
        if (collectMap) {
          collectMap[rid] = rjson;
        } else if (ids) {
          try {
            await api('POST', '/agent/prefetch_reply', {
              worker_id: WORKER_ID,
              book_id: ids.bookId,
              chapter_id: ids.chapterId,
              root_id: rid,
              payload: rjson,
            }, 8000);
          } catch (e) { /* ignore transient upload err */ }
        }
      }
      if (i + 1 < todo.length) await fastSleep(cfg.replayIntervalMs);
    }
    return fetched;
  }

  // Smooth paced sequential capture: 1 segment at a time with lightweight CSS (no animations/avatars),
  // yielding an animation frame + short cooldown so the browser never stalls, aborts XHRs, or crashes.
  async function captureSegmentsFast(segs, jobId) {
    const out = {};
    if (!segs || segs.length === 0) return out;
    const batchChapter = location.pathname;
    const tBatch = Date.now();
    setBatchLiteMode(true);
    let consecutiveFail = 0;
    let missBubbles = 0, missXhr = 0, okCnt = 0;
    alog('info', 'batch_start', `jid=${jobId || '-'} segs=${segs.length} dom=${document.getElementsByTagName('*').length} heap=${memInfo()} hidden=${document.hidden}`);
    try {
      for (let i = 0; i < segs.length; i++) {
        if (hasCaptcha()) {
          alog('warn', 'batch_captcha_abort', `jid=${jobId || '-'} at=${i + 1}/${segs.length}`, true);
          break;
        }
        const seg = segs[i];
        const requestSeg = Number(seg);
        const ratio = (i + 1) / segs.length;
        setBadge(`${cfg.modeTag} 批量 ${i + 1}/${segs.length} (#${seg})`, false, ratio);

        // Reuse if already captured on this chapter URL
        const existing = captured.reviewlists.get(requestSeg) || captured.reviewlists.get(seg);
        if (existing && existing[0]) {
          out[String(seg)] = [existing[0]];
          okCnt++;
          continue;
        }

        const tSeg = Date.now();
        let usedReplay = false;
        let res = cfg.replaySegments ? await replaySegment(requestSeg, 'batch') : null;
        if (res && res.ok) usedReplay = true;
        if (location.pathname !== batchChapter) throw new Error('批量缓存期间章节已切换');
        if (!res) {
          if (hasCaptcha()) break;
          const el = findCommentBubble(seg);
          if (!el) {
            missBubbles++;
            alog('warn', 'batch_bubble_miss', `seg=${seg} idx=${i + 1}/${segs.length}`);
            continue;
          }

          clickTimes.set(requestSeg, tSeg);
          res = await prefetchClick(el, requestSeg, 'batch', 6500);

          // If aborted/timed out once (e.g. Qidian overlay/UI state), dismiss & retry gently once
          if ((!res || !res.ok) && (!res || !String(res.reason || '').startsWith('api_'))) {
            alog('warn', 'batch_seg_retry', `seg=${seg} ms=${Date.now() - tSeg} reason=${res ? res.reason : 'none'} ${drawerDiag()}`);
            dismissOverlays();
            await sleep(300);
            clickTimes.set(requestSeg, Date.now());
            res = await prefetchClick(el, requestSeg, 'batch_retry', 6500);
          }
        }

        if (res && res.ok && res.json) {
          out[String(seg)] = [res.json];
          okCnt++;
          consecutiveFail = 0;
        } else {
          missXhr++;
          consecutiveFail++;
          alog('warn', 'batch_seg_fail', `seg=${seg} ms=${Date.now() - tSeg} reason=${res ? res.reason : 'none'} streak=${consecutiveFail} hooks=${hookStats.xhrOpen}/${hookStats.xhrSend}/${hookStats.fetch}/${hookStats.respProto}/m=${hookStats.matched}`, true);
          if (consecutiveFail >= 3) await sleep(1500);
          if (consecutiveFail >= 6) {
            alog('error', 'batch_abort_streak', `jid=${jobId || '-'} at=${i + 1}/${segs.length} streak=${consecutiveFail}`, true);
            break;
          }
        }

        // Send a lightweight heartbeat & progress snapshot every 10 segments
        if ((i + 1) % 10 === 0) {
          const elapsed = Date.now() - tBatch;
          alog('info', 'batch_progress', `jid=${jobId || '-'} mode=${cfg.commentMode} ${i + 1}/${segs.length} ok=${okCnt} missB=${missBubbles} missX=${missXhr} avg=${Math.round(elapsed / (i + 1))}ms dom=${document.getElementsByTagName('*').length} heap=${memInfo()} hidden=${document.hidden}`);
          if (jobId) {
            api('POST', '/agent/status', {
              job_id: jobId, state: 'working', worker_id: WORKER_ID,
              detail: `cmt ${i + 1}/${segs.length}`,
            }, 5000).catch(() => {});
          }
        }

        // Pace: replay mode respects replayIntervalMs (down to 100ms via unthrottled Worker timer); simulate yields to paint/GC.
        if (usedReplay) {
          await fastSleep(cfg.replayIntervalMs);
        } else {
          await nextFrame();
          await sleep(180);
          if ((i + 1) % 15 === 0) {
            dismissOverlays();
            await sleep(120);
          }
        }
      }
      dismissOverlays();
    } finally {
      setBatchLiteMode(false);
    }
    alog(missBubbles > 0 || missXhr > 0 ? 'warn' : 'info', 'batch_done', `jid=${jobId || '-'} got=${Object.keys(out).length}/${segs.length} ms=${Date.now() - tBatch} missB=${missBubbles} missX=${missXhr} dom=${document.getElementsByTagName('*').length} heap=${memInfo()}`, true);
    return out;
  }

  // ---- Gentle idle-time comment prefetcher (multi-tab shared via bridge claim, strictly yields to real requests)
  function currentChapterIds() {
    const m = /\/chapter\/(\d+)\/(\d+)/.exec(location.pathname);
    return m ? { bookId: m[1], chapterId: m[2] } : null;
  }

  function listIdleCandidates() {
    const list = (captured.reviewsummary && captured.reviewsummary.data && captured.reviewsummary.data.list) || [];
    const all = [];
    const cntBySeg = new Map();
    for (const item of list) {
      const seg = Number(item.segmentId);
      const cnt = Number(item.reviewNum || 0);
      if (seg < 0 || cnt <= 0) continue;
      cntBySeg.set(seg, cnt);
      all.push({ seg, cnt });
    }
    if (cfg.idleOrder === 'seg_asc') {
      all.sort((a, b) => a.seg - b.seg);
    } else {
      all.sort((a, b) => (b.cnt - a.cnt) || (a.seg - b.seg));
    }
    const candidates = all.filter((x) => !idleTried.has(x.seg)).map((x) => x.seg);
    return { candidates, cntBySeg, totalEligible: all.length };
  }

  function scheduleIdlePrefetch(delayMs = cfg.idleIntervalMs) {
    if (idleTimer) { fastClearTimeout(idleTimer); idleTimer = null; }
    if (!cfg.idlePrefetch || isStandby) return;
    const minMs = cfg.replaySegments ? 100 : 800;
    const base = Math.max(minMs, Number(delayMs) || cfg.idleIntervalMs);
    const maxJitter = cfg.replaySegments ? Math.min(80, Math.round(base * 0.15)) : Math.min(800, Math.round(base * 0.25));
    const jitter = maxJitter > 0 ? Math.floor(Math.random() * maxJitter) : 0;
    idleTimer = fastSetTimeout(runIdlePrefetchStep, base + jitter);
  }

  function collectLevel1Replies(st, seg, level1Json) {
    const rows = (level1Json && level1Json.data && Array.isArray(level1Json.data.list)) ? level1Json.data.list : [];
    for (const c of rows) {
      const rc = Number(c && c.rootReviewReplyCount || 0);
      const rid = String(c && (c.rootReviewId || c.reviewId) || '');
      if (rc > 0 && rid && !st.cachedReplies.has(rid) && !st.replyQueuedSet.has(rid)) {
        st.replyQueuedSet.add(rid);
        st.replyQueue.push({ seg, rootId: rid });
      }
    }
  }

  async function runIdlePrefetchStep() {
    idleTimer = null;
    resetCapturedIfNavigated();
    if (!cfg.idlePrefetch || !bridgeConnected || busy || idleInFlight || isStandby) return;
    if (hasCaptcha()) return;
    const idleChapter = location.pathname;
    const ids = currentChapterIds();
    if (!ids || !captured.reviewsummary) return;
    if (idleDoneForUrl === captured.url || idleFailStreak >= 3) return;

    const { candidates, cntBySeg, totalEligible } = listIdleCandidates();
    if (totalEligible === 0) {
      idleDoneForUrl = captured.url;
      return;
    }

    // Lock BEFORE any async call so tick() / timers can NEVER spawn overlapping coroutines on this tab!
    idleInFlight = true;
    let shouldReschedule = true;
    let nextDelay = cfg.idleIntervalMs;
    try {
      const st = getIdleChapterState(captured.url);

      // 1) One-shot sync of already-cached segments & replies from bridge on entering chapter (eliminates 100+ claim RTTs!)
      if (!st.synced) {
        try {
          const snap = await api(
            'GET',
            `/agent/chapter_cache_state?book_id=${encodeURIComponent(ids.bookId)}&chapter_id=${encodeURIComponent(ids.chapterId)}&worker_id=${encodeURIComponent(WORKER_ID)}&mode=${encodeURIComponent(cfg.commentMode)}`,
            null,
            8000
          );
          if (snap && snap.standby) {
            isStandby = true;
            shouldReschedule = false;
            setBadge(`[复用] 单页待命 (主控: ${snap.leader || '?'})`);
            return;
          }
          for (const s of (snap.cached_segments || [])) st.cachedSegs.add(Number(s));
          for (const r of (snap.cached_replies || [])) st.cachedReplies.add(String(r));
          st.synced = true;
          alog('info', 'idle_sync', `ch=${ids.chapterId} cachedSegs=${st.cachedSegs.size}/${totalEligible} cachedReplies=${st.cachedReplies.size}`);
        } catch (e) {
          // Graceful fallback if bridge unreachable/older
          st.synced = true;
        }
      }

      if (location.pathname !== idleChapter || busy || !cfg.idlePrefetch || hasCaptcha() || isStandby) {
        shouldReschedule = false;
        return;
      }

      // 2) PHASE 1: Prefetch ALL uncached level-1 comments FIRST (fast sweep across entire chapter!)
      const nextSeg = candidates.find((s) => !st.cachedSegs.has(s));
      if (nextSeg !== undefined) {
        const cnt = cntBySeg.get(nextSeg) || 0;
        const doneCnt = Math.min(totalEligible, st.cachedSegs.size + 1);
        const ratio = totalEligible > 0 ? doneCnt / totalEligible : 0;
        const pct = Math.round(ratio * 100);
        const t0 = Date.now();
        let payloadJson = null;

        setBadge(`${cfg.modeTag} 一级预缓 ${doneCnt}/${totalEligible} (${pct}%) #${nextSeg}:${cnt}评`, false, ratio);

        const localList = captured.reviewlists.get(nextSeg);
        if (localList && localList[0]) {
          payloadJson = localList[0];
        } else if (cfg.replaySegments) {
          const replay = await replaySegment(nextSeg, 'idle', 1);
          payloadJson = replay?.json;
        }
        if (location.pathname !== idleChapter) return;
        if (!payloadJson) {
          const el = findCommentBubble(nextSeg);
          if (!el) {
            idleTried.add(nextSeg);
            nextDelay = cfg.replaySegments ? Math.max(100, cfg.replayIntervalMs) : 1000;
            return;
          }
          if (busy || hasCaptcha()) {
            shouldReschedule = false;
            return;
          }
          clickTimes.set(nextSeg, t0);
          const res = await prefetchClick(el, nextSeg, 'idle', 5500);
          if (res && res.ok && res.json) {
            payloadJson = res.json;
          } else {
            idleFailStreak++;
            idleTried.add(nextSeg);
            alog('warn', 'idle_prefetch_miss', `mode=${cfg.commentMode} seg=${nextSeg} reason=${res ? res.reason : 'none'} streak=${idleFailStreak}`);
            return;
          }
        }

        // Queue non-blocking batch upload (0ms wait — does NOT stall the next Qidian request!)
        idleFailStreak = 0;
        st.cachedSegs.add(nextSeg);
        collectLevel1Replies(st, nextSeg, payloadJson);
        enqueuePrefetchUpload(ids, 'comment', { segment: nextSeg, payload: payloadJson });

        const text = `${cfg.modeTag} 一级预缓 ${st.cachedSegs.size}/${totalEligible} (${pct}%)`;
        lastProgressSnap = { text, ratio, url: captured.url };
        if (!busy) setBadge(text, false, ratio);
        alog('info', 'idle_prefetch_ok', `phase=1 seg=${nextSeg} cnt=${cnt} ms=${Date.now() - t0} prog=${st.cachedSegs.size}/${totalEligible} qReplies=${st.replyQueue.length}`);
        return;
      }

      // Phase 1 finished! Flush level-1 batch right away and log milestone.
      if (!st.phase1DoneLogged) {
        st.phase1DoneLogged = true;
        flushPrefetchUploads(false);
        alog('info', 'idle_phase1_done', `ch=${ids.chapterId} segs=${st.cachedSegs.size}/${totalEligible} pendingReplies=${st.replyQueue.length}`);
      }

      // 3) PHASE 2: Prefetch ONLY page-1 sub-comments for queued level-1 comments (non-recursive!)
      while (st.replyQueue.length > 0 && st.cachedReplies.has(st.replyQueue[0].rootId)) {
        st.replyQueue.shift();
      }
      if (st.replyQueue.length > 0 && cfg.replaySegments) {
        const item = st.replyQueue.shift();
        const totalR = st.replyDone + 1 + st.replyQueue.length;
        const doneR = st.replyDone + 1;
        const ratio = totalR > 0 ? doneR / totalR : 1;
        const pct = Math.round(ratio * 100);
        const t0 = Date.now();

        setBadge(`${cfg.modeTag} 子评预缓 ${doneR}/${totalR} (${pct}%)`, false, ratio);

        let rjson = captured.replylists.get(`${item.rootId}:1`) || null;
        if (!rjson) {
          const hasTpl = (replyTemplate && replyTemplate.chapter === idleChapter) || (segmentTemplate && segmentTemplate.chapter === idleChapter);
          if (!hasTpl && replySeedFailedUrl !== captured.url) {
            await seedReplyTemplate(item.seg, item.rootId);
          }
          if (location.pathname !== idleChapter) return;
          rjson = captured.replylists.get(`${item.rootId}:1`) || null;
          if (!rjson) {
            const rep = await replayReplies(item.rootId, item.seg, 1, 'idle_reply');
            rjson = rep && rep.ok ? rep.json : null;
          }
        }
        if (location.pathname !== idleChapter) return;
        if (rjson) {
          idleFailStreak = 0;
          st.cachedReplies.add(item.rootId);
          st.replyDone++;
          enqueuePrefetchUpload(ids, 'reply', { root_id: item.rootId, payload: rjson });
          const text = `${cfg.modeTag} 子评预缓 ${st.replyDone}/${totalR} (${pct}%)`;
          lastProgressSnap = { text, ratio, url: captured.url };
          if (!busy) setBadge(text, false, ratio);
          alog('info', 'idle_reply_ok', `phase=2 seg=${item.seg} rootId=${item.rootId} ms=${Date.now() - t0} prog=${st.replyDone}/${totalR}`);
        } else {
          idleFailStreak++;
        }
        return;
      }

      // Both Phase 1 and Phase 2 complete!
      flushPrefetchUploads(true);
      idleDoneForUrl = captured.url;
      shouldReschedule = false;
      const doneTxt = st.replyDone > 0
        ? `${cfg.modeTag} 本章全缓 ${st.cachedSegs.size}段+${st.replyDone}子评 (100%)`
        : `${cfg.modeTag} 本章已缓 ${st.cachedSegs.size}/${totalEligible} (100%)`;
      lastProgressSnap = { text: doneTxt, ratio: 1, url: captured.url };
      alog('info', 'idle_prefetch_done', `ch=${ids.chapterId} segs=${st.cachedSegs.size}/${totalEligible} replies=${st.replyDone}`);
      if (!busy) setBadge(doneTxt, false, 1);
    } finally {
      idleInFlight = false;
      if (idleDoneWaiters.length) {
        const ws = idleDoneWaiters.splice(0);
        for (const fn of ws) { try { fn(true); } catch (e) { /* noop */ } }
      }
      if (shouldReschedule && !busy && bridgeConnected && cfg.idlePrefetch && !isStandby && idleFailStreak < 3 && idleDoneForUrl !== captured.url) {
        scheduleIdlePrefetch(nextDelay);
      }
    }
  }

  // ---- Collect dynamic fonts & CSSOM rules for r-font-encrypt chapters
  function bytesToBase64(u8) {
    let bin = '';
    const chunk = 0x8000;
    for (let i = 0; i < u8.length; i += chunk) {
      bin += String.fromCharCode.apply(null, u8.subarray(i, i + chunk));
    }
    return btoa(bin);
  }

  function detectFontFormat(u8, urlHint = '') {
    if (u8 && u8.length >= 4) {
      if (u8[0] === 0x77 && u8[1] === 0x4F && u8[2] === 0x46 && u8[3] === 0x32) return 'woff2';
      if (u8[0] === 0x77 && u8[1] === 0x4F && u8[2] === 0x46 && u8[3] === 0x46) return 'woff';
      if (u8[0] === 0x4F && u8[1] === 0x54 && u8[2] === 0x54 && u8[3] === 0x4F) return 'otf';
      if ((u8[0] === 0x00 && u8[1] === 0x01 && u8[2] === 0x00 && u8[3] === 0x00)
        || (u8[0] === 0x74 && u8[1] === 0x72 && u8[2] === 0x75 && u8[3] === 0x65)) return 'ttf';
    }
    const m = /\.(woff2|woff|ttf|otf)(?:[?#]|$)/i.exec(String(urlHint || ''));
    return m ? m[1].toLowerCase() : 'bin';
  }

  function extractCssUrls(srcStr) {
    const out = [];
    const re = /url\(\s*(['"]?)([^)'"]+)\1\s*\)/gi;
    let m;
    while ((m = re.exec(String(srcStr || ''))) !== null) {
      if (m[2]) out.push(m[2].trim());
    }
    return out;
  }

  async function fetchFontBytes(rawUrl) {
    const u = String(rawUrl || '').trim();
    if (!u) return null;
    if (u.startsWith('data:')) {
      const idx = u.indexOf('base64,');
      if (idx < 0) return null;
      const bin = atob(u.slice(idx + 7).replace(/\s+/g, ''));
      const out = new Uint8Array(bin.length);
      for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
      return out;
    }
    if (u.startsWith('blob:') && capturedBlobUrls.has(u)) {
      try {
        const ab = await capturedBlobUrls.get(u).arrayBuffer();
        return new Uint8Array(ab);
      } catch (e) { /* fall through */ }
    }
    let href = u;
    try { href = new URL(u, location.href).href; } catch (e) { /* noop */ }
    if (origFetch) {
      try {
        const resp = await origFetch.call(W, href, { credentials: 'include' });
        if (resp && resp.ok) {
          const ab = await resp.arrayBuffer();
          if (ab && ab.byteLength > 0) return new Uint8Array(ab);
        }
      } catch (e) { /* try GM_xmlhttpRequest */ }
    }
    if (!href.startsWith('blob:') && typeof GM_xmlhttpRequest === 'function') {
      return await new Promise((resolve) => {
        GM_xmlhttpRequest({
          method: 'GET',
          url: href,
          responseType: 'arraybuffer',
          timeout: 10000,
          onload: (r) => {
            if (r.status >= 200 && r.status < 300 && r.response) {
              try { resolve(new Uint8Array(r.response)); return; } catch (e) { /* noop */ }
            }
            resolve(null);
          },
          onerror: () => resolve(null),
          ontimeout: () => resolve(null),
        });
      });
    }
    return null;
  }

  function unquoteCssContent(raw) {
    const s = String(raw || '').trim();
    if (!s || s === 'none' || s === 'normal' || s === '""' || s === "''") return '';
    if ((s.startsWith('"') && s.endsWith('"')) || (s.startsWith("'") && s.endsWith("'"))) {
      const inner = s.slice(1, -1);
      return inner.replace(/\\([0-9a-fA-F]{1,6})\s?|\\(.)/g, (_, hex, ch) => {
        if (hex) {
          try { return String.fromCodePoint(parseInt(hex, 16)); } catch (e) { return ''; }
        }
        return ch || '';
      });
    }
    return '';
  }

  function readPseudoRun(el, pseudo, inheritedFlip = false) {
    try {
      const cs = W.getComputedStyle(el, pseudo);
      if (!cs) return null;
      if (cs.display === 'none' || cs.visibility === 'hidden') return null;
      if (parseFloat(cs.opacity) === 0 || parseFloat(cs.fontSize) === 0) return null;
      const text = unquoteCssContent(cs.content);
      if (!text) return null;
      const families = String(cs.fontFamily || '').split(',').map(cleanFontFamily).filter(Boolean);
      const localFlip = isFlippedTransform(cs.transform);
      return {
        text,
        families: families.length > 0 ? families : cssFamilies(el),
        flipX: inheritedFlip !== localFlip,
      };
    } catch (e) {
      return null;
    }
  }

  function pseudoFontSize(el, pseudo) {
    try {
      const cs = W.getComputedStyle(el, pseudo);
      return cs ? parseFloat(cs.fontSize) : NaN;
    } catch (e) {
      return NaN;
    }
  }

  function isFlippedTransform(transform) {
    const text = String(transform || '');
    if (!text || text === 'none') return false;
    const m = /^matrix\(\s*([^,]+)/.exec(text);
    if (m) {
      const a = Number(m[1]);
      return Number.isFinite(a) && a < 0;
    }
    return /scaleX\(\s*-/i.test(text);
  }

  function cssFamilies(el) {
    try {
      return String(W.getComputedStyle(el).fontFamily || '')
        .split(',')
        .map(cleanFontFamily)
        .filter(Boolean);
    } catch (e) {
      return [];
    }
  }

  function appendTextRun(out, text, families, flipX = false) {
    if (!text) return;
    const famKey = families.join('\n') + (flipX ? '\u0001flip' : '');
    const prev = out.length > 0 ? out[out.length - 1] : null;
    if (prev && prev._famKey === famKey) {
      prev.text += text;
      return;
    }
    out.push({ text, families: families.slice(), flip_x: !!flipX, _famKey: famKey });
  }

  function extractVisibleOrderedRuns(node, parentEl, inheritedFlip = false) {
    if (!node) return [];
    if (node.nodeType === 3) {
      const fams = parentEl ? cssFamilies(parentEl) : [];
      return node.nodeValue ? [{ text: node.nodeValue, families: fams, flip_x: inheritedFlip }] : [];
    }
    if (node.nodeType !== 1) return [];
    if (node.classList && (
      node.classList.contains('review')
      || node.classList.contains('review-icon')
      || node.classList.contains('review-count')
    )) return [];
    let cs;
    try { cs = W.getComputedStyle(node); } catch (e) { cs = null; }
    if (cs) {
      if (cs.display === 'none' || cs.visibility === 'hidden') return [];
      if (parseFloat(cs.opacity) === 0) return [];
      if (cs.width === '0px' && cs.overflow === 'hidden') return [];
    }
    const families = cssFamilies(node);
    const localFlip = cs ? isFlippedTransform(cs.transform) : false;
    const flipX = inheritedFlip !== localFlip;
    const ownSizeZero = cs ? parseFloat(cs.fontSize) === 0 : false;
    // ::first-letter only applies to block/inline-block/flex containers and only hides the 1st character
    const displayVal = cs ? String(cs.display || '') : '';
    const firstLetterApplies = displayVal === 'block' || displayVal === 'inline-block' || displayVal === 'flex' || displayVal === 'inline-flex';
    let hideFirstPending = !ownSizeZero && firstLetterApplies && pseudoFontSize(node, '::first-letter') === 0;
    const out = [];
    const beforeRun = readPseudoRun(node, '::before', flipX);
    if (beforeRun) appendTextRun(out, beforeRun.text, beforeRun.families, beforeRun.flipX);
    let children = Array.from(node.childNodes || []);
    if (cs && (cs.display === 'flex' || cs.display === 'inline-flex')) {
      const decorated = children.map((ch, idx) => {
        let ord = 0;
        if (ch.nodeType === 1) {
          try { ord = Number(W.getComputedStyle(ch).order) || 0; } catch (e) { ord = 0; }
        }
        return { ch, idx, ord };
      });
      decorated.sort((a, b) => (a.ord - b.ord) || (a.idx - b.idx));
      if (cs.flexDirection === 'row-reverse') decorated.reverse();
      children = decorated.map((x) => x.ch);
    }
    for (const ch of children) {
      if (ch.nodeType === 3) {
        if (!ownSizeZero) {
          let txt = ch.nodeValue || '';
          if (hideFirstPending && txt) {
            const chars = Array.from(txt);
            const firstNonWs = chars.findIndex((c) => !/\s/.test(c));
            if (firstNonWs >= 0) {
              chars.splice(firstNonWs, 1);
              txt = chars.join('');
              hideFirstPending = false;
            }
          }
          if (txt) appendTextRun(out, txt, families, flipX);
        }
      } else if (ch.nodeType === 1) {
        for (const run of extractVisibleOrderedRuns(ch, node, flipX)) {
          appendTextRun(out, run.text, run.families, run.flip_x);
        }
      }
    }
    const afterRun = readPseudoRun(node, '::after', flipX);
    if (afterRun) appendTextRun(out, afterRun.text, afterRun.families, afterRun.flipX);
    return out;
  }

  function normalizeParagraphRuns(runs) {
    const out = [];
    for (const run of runs || []) {
      appendTextRun(
        out,
        String(run.text || '').replace(/[\r\n\t]+/g, ' '),
        run.families || [],
        run.flip_x === true,
      );
    }
    let trimmingStart = true;
    for (const run of out) {
      if (trimmingStart) run.text = run.text.replace(/^[\s\u3000]+/, '');
      if (run.text) trimmingStart = false;
    }
    let trimmingEnd = true;
    for (let i = out.length - 1; i >= 0; i--) {
      if (trimmingEnd) out[i].text = out[i].text.replace(/[\s\u3000]+$/, '');
      if (out[i].text) trimmingEnd = false;
    }
    for (const run of out) delete run._famKey;
    return out.filter((run) => run.text);
  }

  function visibleParagraphText(p) {
    let text = '';
    try { text = String(p.innerText || ''); } catch (e) { text = ''; }
    if (!text) return '';
    for (const marker of p.querySelectorAll('.review, .review-icon, .review-count')) {
      let label = '';
      try { label = String(marker.innerText || marker.textContent || '').trim(); } catch (e) { label = ''; }
      if (!label) continue;
      const trimmed = text.replace(/[\s\u3000]+$/, '');
      if (trimmed.endsWith(label)) {
        text = trimmed.slice(0, -label.length).replace(/[\s\u3000]+$/, '');
      }
    }
    return text.replace(/[\r\n\t]+/g, ' ').replace(/^[\s\u3000]+|[\s\u3000]+$/g, '');
  }

  function extractEncryptedParagraphs(mainEl) {
    if (!mainEl) return [];
    const out = [];
    const ps = mainEl.querySelectorAll('p');
    let i = 0;
    for (const p of ps) {
      i++;
      const span = p.querySelector('.content-text');
      const idxRaw = p.getAttribute('data-index') ?? (span && span.getAttribute('data-index'));
      const cntRaw = p.getAttribute('data-count') ?? (span && span.getAttribute('data-count'));
      const index = (idxRaw !== null && idxRaw !== '' && Number.isFinite(Number(idxRaw))) ? Number(idxRaw) : i;
      const reviewCount = (cntRaw !== null && cntRaw !== '' && Number.isFinite(Number(cntRaw))) ? Number(cntRaw) : 0;
      const target = (span && span.tagName !== 'P') ? span : p;
      const runs = normalizeParagraphRuns(extractVisibleOrderedRuns(target, p));
      const text = runs.map((run) => run.text).join('');
      const visibleText = visibleParagraphText(p);
      if (text) out.push({
        index,
        text,
        visible_text: visibleText,
        review_count: reviewCount,
        runs,
      });
    }
    return out;
  }

  async function collectChapterFontAssets(mainEl) {
    const t0 = Date.now();
    const fontsByFamily = new Map(); // family -> Array<{ family, bytes, src, unicodeRange, from }>
    const pushFontEntry = (fam, entry) => {
      if (!fam) return;
      let list = fontsByFamily.get(fam);
      if (!list) {
        list = [];
        fontsByFamily.set(fam, list);
      }
      const ur = String(entry.unicodeRange || '').trim();
      const existing = list.find((item) => String(item.unicodeRange || '').trim() === ur && (!entry.src || !item.src || item.src === entry.src));
      if (existing) {
        if (entry.bytes && !existing.bytes) existing.bytes = entry.bytes;
        if (ur && !existing.unicodeRange) existing.unicodeRange = ur;
        if (entry.src && !existing.src) existing.src = entry.src;
      } else {
        list.push(entry);
      }
    };
    for (const f of capturedFonts) {
      if (f && f.family) {
        pushFontEntry(f.family, {
          ...f,
          unicodeRange: String((f.descriptors && f.descriptors.unicodeRange) || ''),
          from: 'FontFace',
        });
      }
    }

    // Determine font-family priority order actually applied to <main>, <p>, descendants (<y>, <samp>, <span>), and pseudos
    const usedFamilies = [];
    const addFamilyList = (ffStr) => {
      for (const part of String(ffStr || '').split(',')) {
        const fam = cleanFontFamily(part);
        if (fam && !usedFamilies.includes(fam)) usedFamilies.push(fam);
      }
    };
    if (mainEl) {
      try { addFamilyList(W.getComputedStyle(mainEl).fontFamily); } catch (e) { /* noop */ }
      try {
        for (const el of Array.from(mainEl.querySelectorAll('p, p *'))) {
          addFamilyList(W.getComputedStyle(el).fontFamily);
          for (const pseudo of ['::before', '::after']) {
            try {
              const pcs = W.getComputedStyle(el, pseudo);
              if (pcs && pcs.content && pcs.content !== 'none' && pcs.content !== 'normal') {
                addFamilyList(pcs.fontFamily);
              }
            } catch (e) { /* noop */ }
          }
        }
      } catch (e) { /* noop */ }
    }

    const sheets = [];
    try { for (const s of Array.from(document.styleSheets || [])) sheets.push({ sheet: s, kind: 'styleSheet' }); } catch (e) { /* noop */ }
    try { for (const s of Array.from(document.adoptedStyleSheets || [])) sheets.push({ sheet: s, kind: 'adopted' }); } catch (e) { /* noop */ }

    for (const { sheet, kind } of sheets) {
      let rules;
      try { rules = sheet.cssRules; } catch (e) { continue; }
      if (!rules) continue;
      for (const r of Array.from(rules)) {
        const txt = String(r.cssText || '');
        if (!txt || (r.type !== 5 && !/^@font-face\b/i.test(txt))) continue;
        const fm = /font-family\s*:\s*([^;]+)/i.exec(txt);
        const fam = fm ? cleanFontFamily(fm[1]) : '';
        if (!fam) continue;
        const urm = /unicode-range\s*:\s*([^;]+)/i.exec(txt);
        const ur = urm ? urm[1].trim() : '';
        pushFontEntry(fam, { family: fam, bytes: null, src: txt, unicodeRange: ur, from: kind });
      }
    }

    // Order & filter to families actively used on <main>/descendants, falling back to captured non-trivial fonts
    const orderedKeys = usedFamilies.filter((fam) => fontsByFamily.has(fam));
    if (orderedKeys.length === 0) {
      for (const [fam, list] of fontsByFamily.entries()) {
        if (list.some((info) => (info.bytes && info.bytes.byteLength > 1024) || info.unicodeRange)) {
          orderedKeys.push(fam);
        }
      }
    }

    const fonts = [];
    for (const fam of orderedKeys) {
      const list = fontsByFamily.get(fam) || [];
      for (const info of list) {
        let bytes = info.bytes;
        let chosenUrl = '';
        if (!bytes && info.src) {
          const urls = extractCssUrls(info.src);
          urls.sort((a, b) => {
            const score = (u) => /ttf|otf/i.test(u) ? 0 : (/woff2/i.test(u) ? 1 : (/woff/i.test(u) ? 2 : (/^data:|^blob:/i.test(u) ? 1 : 5)));
            return score(a) - score(b);
          });
          for (const u of urls) {
            const got = await fetchFontBytes(u);
            if (got && got.byteLength > 0) {
              bytes = got;
              chosenUrl = u.slice(0, 180);
              break;
            }
          }
        }
        if (bytes && bytes.byteLength > 0) {
          const format = detectFontFormat(bytes, chosenUrl || info.src);
          fonts.push({
            family: fam,
            format,
            bytes: bytes.byteLength,
            b64: bytesToBase64(bytes),
            unicode_range: info.unicodeRange || '',
            from: info.from,
          });
        }
      }
    }

    const paragraphs = extractEncryptedParagraphs(mainEl);
    const res = {
      encrypted: fonts.length > 0,
      fonts,
      families: usedFamilies,
      paragraphs,
      ms: Date.now() - t0,
    };
    const runCount = paragraphs.reduce((n, p) => n + ((p.runs && p.runs.length) || 0), 0);
    alog('info', 'font_collect', `fonts=${fonts.map((f) => `${f.family}:${f.format}:${f.bytes}B[${f.unicode_range || '*'}]`).join(',')} paras=${paragraphs.length} runs=${runCount} ms=${res.ms}`, true);
    return res;
  }

  // ---- bookstore DOM helpers
  const STORE_BOOK_RE = /\/book\/(\d{4,12})(?:\/|\?|#|$)/;
  const STORE_CHAPTER_RE = /\/chapter\/\d+\/(\d{4,14})(?:\/|\?|#|$)/;
  const STORE_PUA_RE = /[\uE000-\uF8FF]/g;
  const cleanStoreText = (s, maxLen = 0) => {
    const t = String(s || '').replace(STORE_PUA_RE, '').replace(/\s+/g, ' ').trim();
    return maxLen > 0 ? t.slice(0, maxLen) : t;
  };
  const pickImgUrl = (img) => {
    if (!img) return '';
    const attrs = ['data-original', 'data-src', 'data-lazy', 'src'];
    for (const a of attrs) {
      const raw = (img.getAttribute && img.getAttribute(a)) || '';
      if (raw && !raw.startsWith('data:') && !/spacer|blank|placeholder|loading/i.test(raw)) {
        if (raw.startsWith('//')) return 'https:' + raw;
        if (/^https?:\/\//i.test(raw)) return raw;
      }
    }
    const cur = img.currentSrc || '';
    if (cur && /^https?:\/\//i.test(cur)) return cur;
    return '';
  };
  const extractStorePaginationFromDom = (page) => {
    const p = Math.max(1, Number(page) || 1);
    const pager = document.querySelector('#page-container, .pagination, .lbf-pagination, [data-pagemax]');
    let total = p;
    let hasMore = false;
    if (pager) {
      const attrMax = Number(pager.getAttribute('data-pagemax') || pager.getAttribute('data-totalpage') || 0);
      if (attrMax >= 1) total = Math.max(total, Math.min(20, attrMax));
      const nums = pager.querySelectorAll('a, button, span, li');
      for (const el of nums) {
        const txt = cleanStoreText(el.textContent);
        if (/^\d{1,3}$/.test(txt)) {
          const n = Number(txt);
          if (n <= 100) total = Math.max(total, Math.min(20, n));
        }
        if (/下一页|下页|›|»/.test(txt) && !/disabled|disable/i.test(el.className || '') && !el.hasAttribute('disabled')) {
          hasMore = true;
        }
      }
      if (pager.querySelector('.lbf-pagination-next:not(.lbf-pagination-disabled)')) hasMore = true;
    }
    if (total > p) hasMore = true;
    return { total_pages: total, has_more: hasMore };
  };
  const extractStoreBooksFromDom = (channel, page) => {
    const isRank = ['hotsales', 'yuepiao', 'readindex', 'recom'].includes(channel);
    const cardSelectors = [
      '.rank-view-list .book-img-text > ul > li',
      '#book-img-text .book-img-text > ul > li',
      '#result-list .book-img-text > ul > li',
      '.book-img-text > ul > li',
      '.all-img-list > li',
      'li[data-rid]',
      '.res-book-item',
      '.book-list-item',
      '.rank-list .book-list li',
    ];
    const items = [];
    const seen = new Set();
    const baseRank = isRank ? (Math.max(1, Number(page) || 1) - 1) * 20 : 0;

    for (const sel of cardSelectors) {
      const nodes = document.querySelectorAll(sel);
      if (!nodes || nodes.length === 0) continue;
      for (const card of nodes) {
        const titleLinkSels = ['h2 a[href*="/book/"]', 'h3 a[href*="/book/"]', 'h4 a[href*="/book/"]', '.book-mid-info a[href*="/book/"]', 'a[href*="/book/"]'];
        let bookId = '';
        let title = '';
        for (const tsel of titleLinkSels) {
          for (const cand of card.querySelectorAll(tsel)) {
            const cm = (cand.getAttribute('href') || '').match(STORE_BOOK_RE);
            if (!cm) continue;
            const ct = cleanStoreText(cand.getAttribute('title') || cand.textContent || '', 80);
            if (ct && !/^(书籍详情|立即阅读|免费试读|加入书架|已在书架|查看详情)$/.test(ct)) {
              bookId = cm[1];
              title = ct;
              break;
            }
          }
          if (bookId) break;
        }
        if (!bookId || seen.has(bookId)) continue;
        seen.add(bookId);

        const authorEl = card.querySelector('a.name, .author a[href*="author"], .author a, [class*="author"] a');
        const author = cleanStoreText(authorEl ? authorEl.textContent : '', 40);
        const catLinks = Array.from(card.querySelectorAll('.author a[href*="chanId"], .author a[href*="all"], .author a.go-sub-type, .book-mid-info .author a'));
        const cats = catLinks.map((a) => cleanStoreText(a.textContent, 24)).filter((t) => t && t !== author && !/^(连载|完本|完结|签约|VIP)$/.test(t));
        const metaText = cleanStoreText((card.querySelector('.author, .book-meta, .state, .tag') || {}).textContent || '');
        const statusMatch = metaText.match(/(连载中?|完本|完结)/);
        const wordsSource = cleanStoreText((card.querySelector('.total, .update, .book-right-info, .author') || card).textContent || '');
        const wordsMatch = wordsSource.match(/(\d+(?:\.\d+)?\s*万字|\d{3,}\s*字)/);
        const introEl = card.querySelector('p.intro, .intro, .book-intro, [class*="intro"]');
        const latestEl = card.querySelector('.update a[href*="/chapter/"], .update a');
        const latestHref = (latestEl && latestEl.getAttribute('href')) || '';
        const latestMatch = latestHref.match(STORE_CHAPTER_RE);
        const updateTimeEl = card.querySelector('.update span, .update em');
        const imgEl = card.querySelector('.book-img-box img, img[src*="bookcover"], img[data-original*="bookcover"], img');
        const rankEl = card.querySelector('.rank-tag, .num-box span, .rank-num');
        const rankRaw = cleanStoreText(rankEl ? rankEl.textContent : '');
        const rankNum = /^\d{1,3}$/.test(rankRaw) ? Number(rankRaw) : (isRank ? baseRank + items.length + 1 : null);
        const cardText = cleanStoreText(card.textContent || '');
        const shelfBtn = card.querySelector('.add-book, .in-shelf, .blue-btn');
        const shelfTxt = cleanStoreText(shelfBtn ? shelfBtn.textContent : '');

        items.push({
          book_id: bookId,
          title,
          author,
          category: cats[0] || '',
          sub_category: cats[1] || '',
          status: statusMatch ? (statusMatch[1].startsWith('完') ? '完本' : '连载') : '',
          words: wordsMatch ? wordsMatch[1].replace(/\s+/g, '') : '',
          intro: cleanStoreText(introEl ? introEl.textContent : '', 260),
          latest_chapter: cleanStoreText(latestEl ? latestEl.textContent : '', 80).replace(/^最新更新\s*/, ''),
          latest_chapter_id: latestMatch ? latestMatch[1] : '',
          latest_update: cleanStoreText(updateTimeEl ? updateTimeEl.textContent : '', 32),
          cover_url: pickImgUrl(imgEl),
          rank: rankNum,
          is_vip: /(?:^|[^A-Za-z])VIP(?:[^A-Za-z]|$)|VIP作品/i.test(cardText),
          in_shelf: /已在书架|移出书架/.test(shelfTxt),
        });
        if (items.length >= 60) break;
      }
      if (items.length >= 3) break;
    }

    if (items.length < 3) {
      const anchors = document.querySelectorAll('a[href*="/book/"]');
      for (const a of anchors) {
        const m = (a.getAttribute('href') || '').match(STORE_BOOK_RE);
        if (!m) continue;
        const bookId = m[1];
        if (seen.has(bookId)) continue;
        const title = cleanStoreText(a.getAttribute('title') || a.textContent || '', 80);
        if (!title || title.length < 2 || /^(书籍详情|立即阅读|免费试读|加入书架|已在书架|查看详情)$/.test(title)) continue;
        seen.add(bookId);
        let cover = pickImgUrl(a.querySelector('img'));
        if (!cover) {
          const box = a.closest('li, .book-item, .res-book-item, .item, article, div');
          if (box) cover = pickImgUrl(box.querySelector('img'));
        }
        items.push({ book_id: bookId, title, cover_url: cover });
        if (items.length >= 60) break;
      }
    }
    const pg = channel === 'home' ? { total_pages: 1, has_more: false } : extractStorePaginationFromDom(page);
    return { extracted: items, ...pg };
  };
  const buttonIndicatesInShelf = (el) => {
    if (!el) return false;
    const txt = cleanStoreText(el.textContent || el.value || '');
    const cls = String(el.className || '');
    return /已在书架|已加入书架|移出书架/.test(txt) || /\bin-shelf\b|\badded-shelf\b/i.test(cls) || el.getAttribute('data-in-shelf') === '1';
  };
  const findAddToShelfButton = () => {
    const selectors = [
      '#addBookBtn',
      '.J-getJumpUrl#addBookBtn',
      '.book-info a.add-book',
      '.book-info button.add-book',
      '.book-info .in-shelf',
      '.book-information a.add-book',
      '.book-information button.add-book',
      '.book-op a.add-book',
      '.book-op button',
      'a[data-eid*="addBook"]',
      'button[data-eid*="addBook"]',
    ];
    for (const sel of selectors) {
      const el = document.querySelector(sel);
      if (el) return el;
    }
    const candidates = document.querySelectorAll('.book-info a, .book-info button, .book-information a, .book-information button, main a, main button, a, button');
    for (const el of candidates) {
      const txt = cleanStoreText(el.textContent || '');
      if (/^(加入书架|\+?\s*加入书架|已在书架|已加入书架|移出书架)$/.test(txt)) return el;
    }
    return null;
  };
  const isLoginGateVisible = () => {
    if (/passport\.(?:yuewen|qidian)\.com/i.test(location.hostname)) return true;
    const iframe = document.querySelector('iframe[src*="passport.yuewen.com"], iframe[src*="login"]');
    if (isVisible(iframe)) return true;
    const modal = document.querySelector('.login-box, .yw-login-modal, #j-login-wrap, [class*="login-dialog"]');
    return isVisible(modal);
  };
  const extractBookDetailFromDom = (bookId) => {
    const titleEl = ['#bookName em', '.book-info h1 em', '#bookName', '.book-info h1', '.book-information h1'].map((s) => document.querySelector(s)).find(Boolean);
    const authorEl = document.querySelector('.book-info .writer, .book-info h1 .writer, .writer-name, a.writer, .author-info a[href*="author"]');
    const infoRoot = document.querySelector('.book-info, .book-information, .book-detail-wrap') || document.body;
    const rawTags = Array.from(document.querySelectorAll('.book-info .tag a, .book-info .tag span, .book-attribute a, .book-attribute span, .intro-honor-label a, .tag-wrap a'))
      .map((el) => cleanStoreText(el.textContent, 16))
      .filter(Boolean);
    const tags = [];
    for (const t of rawTags) {
      if (!tags.includes(t) && tags.length < 12) tags.push(t);
    }
    let status = '';
    let isVip = false;
    const cats = [];
    for (const t of tags) {
      if (/^连载/.test(t)) status = '连载';
      else if (/^(完本|完结)/.test(t)) status = '完本';
      else if (/VIP/i.test(t)) isVip = true;
      else if (!/^(签约|免费|新书)$/.test(t) && cats.length < 2) cats.push(t);
    }
    const infoText = cleanStoreText(infoRoot ? infoRoot.textContent : '');
    const wordsMatch = infoText.match(/(\d+(?:\.\d+)?\s*万字|\d{3,}\s*字)/);
    const introEl = document.querySelector('#book-intro-detail, .book-content-wrap .book-intro, .book-intro');
    let intro = '';
    if (introEl) {
      intro = String(introEl.innerText || introEl.textContent || '')
        .replace(STORE_PUA_RE, '')
        .split(/\r?\n/)
        .map((ln) => ln.replace(/\s+/g, ' ').trim())
        .filter(Boolean)
        .join('\n')
        .slice(0, 1500);
    }
    const firstEl = document.querySelector('#readBtn, a[data-eid*="read"], .catalog-volume a[href*="/chapter/"], a[href*="/chapter/"]');
    const firstMatch = ((firstEl && firstEl.getAttribute('href')) || '').match(STORE_CHAPTER_RE);
    const latestEl = document.querySelector('.update .detail a[href*="/chapter/"], .book-state .detail a[href*="/chapter/"], .latest-chapter a[href*="/chapter/"], .detail a.blue[href*="/chapter/"]');
    const latestMatch = ((latestEl && latestEl.getAttribute('href')) || '').match(STORE_CHAPTER_RE);
    const updateTimeEl = document.querySelector('.update .detail .time, .book-state .detail .time, .latest-chapter .time');
    const coverEl = document.querySelector('#bookImg img, .book-img img, .book-information img[src*="bookcover"], img[src*="bookcover"]');
    const shelfBtn = findAddToShelfButton();
    return {
      book_id: String(bookId || ''),
      title: cleanStoreText(titleEl ? titleEl.textContent : '', 80),
      author: cleanStoreText(authorEl ? authorEl.textContent : '', 40).replace(/\s*著$/, ''),
      category: cats[0] || '',
      sub_category: cats[1] || '',
      status,
      words: wordsMatch ? wordsMatch[1].replace(/\s+/g, '') : '',
      intro,
      tags: tags.filter((t) => !/^(连载中?|完本|完结|签约|VIP)$/.test(t)).slice(0, 8),
      latest_chapter: cleanStoreText(latestEl ? latestEl.textContent : '', 80),
      latest_chapter_id: latestMatch ? latestMatch[1] : '',
      latest_update: cleanStoreText(updateTimeEl ? updateTimeEl.textContent : '', 32),
      first_chapter_id: firstMatch ? firstMatch[1] : '',
      cover_url: pickImgUrl(coverEl),
      is_vip: isVip,
      in_shelf: buttonIndicatesInShelf(shelfBtn),
    };
  };

  // ---- step handlers
  const executedSubTxIds = new Set();
  const hasSubTxExecuted = (txId) => {
    const key = String(txId || '');
    if (!key) return false;
    if (executedSubTxIds.has(key)) return true;
    try { return sessionStorage.getItem('qdk_sub_tx_' + key) === '1'; } catch (e) { return false; }
  };
  const markSubTxExecuted = (txId) => {
    const key = String(txId || '');
    if (!key) return;
    executedSubTxIds.add(key);
    try { sessionStorage.setItem('qdk_sub_tx_' + key, '1'); } catch (e) { /* noop */ }
  };
  const firstMatch = (root, selectors) => {
    if (!root) return null;
    for (const sel of selectors) {
      const el = root.querySelector(sel);
      if (el) return el;
    }
    return null;
  };
  const isBtnVisible = (el) => {
    if (!el) return false;
    const st = getComputedStyle(el);
    if (st.display === 'none' || st.visibility === 'hidden' || parseFloat(st.opacity) === 0) return false;
    const r = el.getBoundingClientRect();
    return r.width > 12 && r.height > 12;
  };
  const firstVisibleMatch = (root, selectors) => {
    if (!root) return null;
    for (const sel of selectors) {
      const list = root.querySelectorAll(sel);
      for (const el of list) {
        if (isBtnVisible(el)) return el;
      }
    }
    return null;
  };
  const parseStrictCoins = (raw) => {
    if (raw === null || raw === undefined || typeof raw === 'boolean') return null;
    const s = String(raw).trim();
    if (!s) return null;
    const m = s.match(/-?\d[\d,]*(?:\.\d+)?/);
    if (!m) return null;
    const tok = m[0].replace(/,/g, '');
    if (tok.startsWith('-')) return null;
    if (tok.includes('.')) {
      const parts = tok.split('.');
      if (/[1-9]/.test(parts[1] || '')) return null;
      return parseInt(parts[0], 10);
    }
    const n = parseInt(tok, 10);
    return Number.isFinite(n) && n >= 0 ? n : null;
  };
  const hasSecondaryVerifyModal = () => {
    const capFrame = firstMatch(document, [
      'iframe[src*="captcha"]',
      '#tcaptcha_iframe',
      'iframe[src*="verify"]',
      'iframe[src*="aq.qq.com"]',
    ]);
    if (capFrame && isVisible(capFrame)) return 'captcha_modal';
    const pwd = firstVisibleMatch(document, [
      '.pay-dialog input[type="password"]',
      '.modal input[type="password"]',
      '[class*="verify"] input[type="password"]',
      '[class*="pay"] input[type="password"]',
    ]);
    if (pwd) return 'pay_password';
    const modals = document.querySelectorAll('.lbf-panel, .modal, .dialog, [class*="verify-dialog"], [class*="safe-dialog"], [class*="captcha"], [class*="pay-modal"], [role="dialog"]');
    for (const m of modals) {
      if (!isVisible(m)) continue;
      const t = (m.innerText || '').trim();
      if (!t || t.length > 800) continue;
      if (/滑块|拼图|安全验证/.test(t)) return 'captcha_modal';
      if (/短信验证|手机验证|验证码/.test(t)) return 'sms_verify';
      if (/支付密码|输入密码/.test(t)) return 'pay_password';
      if (/扫码支付|微信支付|支付宝/.test(t)) return 'qr_payment';
    }
    return null;
  };
  const findAllChapterCheckboxes = () => {
    const set = new Set();
    for (const sel of [
      'input.chapter-checkbox',
      'input[type="checkbox"][chapter-id]',
      'input[type="checkbox"][data-chapterid]',
      'input[type="checkbox"][data-chapter-id]',
    ]) {
      for (const el of document.querySelectorAll(sel)) set.add(el);
    }
    return Array.from(set);
  };
  const findChapterCheckbox = (chapterId) => {
    const cid = String(chapterId || '').replace(/[^0-9]/g, '');
    if (!cid) return { inp: null, row: null };
    const inp = firstMatch(document, [
      `input.chapter-checkbox[chapter-id="${cid}"]`,
      `input[type="checkbox"][chapter-id="${cid}"]`,
      `input[type="checkbox"][data-chapterid="${cid}"]`,
      `input[type="checkbox"][data-chapter-id="${cid}"]`,
      `input[type="checkbox"][data-cid="${cid}"]`,
    ]);
    if (inp) {
      return { inp, row: inp.closest('li, tr') || inp.parentElement };
    }
    const row = firstMatch(document, [
      `li[chapter-id="${cid}"]`,
      `li[data-chapterid="${cid}"]`,
      `li[data-chapter-id="${cid}"]`,
      `tr[chapter-id="${cid}"]`,
    ]);
    return { inp: row ? row.querySelector('input[type="checkbox"]') : null, row };
  };
  const isChapterRowSubscribed = (inp, row) => {
    if (inp && (inp.disabled || inp.getAttribute('disabled') !== null)) return true;
    if (!row) return false;
    const cls = String(row.className || '').toLowerCase();
    if (cls.includes('subscribed')) return true;
    return /已订阅/.test(row.textContent || '');
  };
  const readChapterRowPrice = (inp, row) => {
    for (const node of [inp, row]) {
      if (!node) continue;
      for (const attr of ['chapter-price', 'data-actual-price', 'data-pay-price', 'data-price', 'data-coins', 'data-coin']) {
        if (node.hasAttribute(attr)) {
          return parseStrictCoins(node.getAttribute(attr));
        }
      }
    }
    if (row) {
      const pEl = firstMatch(row, ['.actual-price', '.vip-price', '.chapter-price', '.price']);
      if (pEl) return parseStrictCoins(pEl.textContent);
      const m = (row.textContent || '').match(/(\d[\d,]*(?:\.\d+)?)\s*(?:起点币|点币|币)/);
      if (m) return parseStrictCoins(m[1]);
    }
    return null;
  };
  const findAutoSubscribeCheckbox = () => {
    const direct = firstMatch(document, [
      'input[type="checkbox"]#autoSub',
      'input[type="checkbox"]#j-autoSub',
      'input[type="checkbox"]#auto-sub',
      'input[type="checkbox"]#autoSubscribe',
      'input[type="checkbox"][id*="autoSub" i]',
      'input[type="checkbox"][name*="autoSub" i]',
    ]);
    if (direct) return direct;
    for (const label of document.querySelectorAll('label')) {
      if (/自动订阅/.test(label.textContent || '')) {
        const box = label.querySelector('input[type="checkbox"]') || (label.htmlFor ? document.getElementById(label.htmlFor) : null);
        if (box && box.type === 'checkbox') return box;
      }
    }
    return null;
  };
  const setCheckboxState = async (box, wantChecked) => {
    if (!box || box.disabled) return false;
    if (!!box.checked === wantChecked) return true;
    box.click();
    await sleep(60);
    if (!!box.checked === wantChecked) return true;
    const label = box.closest('label') || (box.id ? document.querySelector(`label[for="${box.id}"]`) : null);
    if (label) {
      label.click();
      await sleep(60);
    }
    return !!box.checked === wantChecked;
  };
  const findSubscribeSubmitButton = () => {
    const direct = firstVisibleMatch(document, [
      '#j-subscribeBtn',
      '#subscribeBtn',
      '.subscribe-btn',
      '.j-subscribe-btn',
      '.btn-subscribe',
      '.pay-btn',
      '.j-pay-btn',
      'a.red-btn',
      'button.red-btn',
    ]);
    if (direct) return direct;
    const cands = document.querySelectorAll('a, button, input[type="button"], input[type="submit"]');
    for (const el of cands) {
      if (!isBtnVisible(el)) continue;
      const t = (el.innerText || el.value || '').trim();
      if (!t || t.length > 24) continue;
      if (/自动订阅|全部订阅|批量订阅|充值/.test(t)) continue;
      if (/^(?:确认订阅|立即订阅|订阅|确认支付|立即购买)/.test(t)) return el;
    }
    return null;
  };
  const readSummaryTotalPrice = (payBtn) => {
    const el = firstVisibleMatch(document, [
      '#j-totalPrice',
      '#totalPrice',
      '#j-needPay',
      '.subscribe-bar .total-price',
      '.subscribe-footer .total-price',
      '.total-price em',
      '.total-price',
      '.need-pay em',
      '.need-pay',
      '.pay-price em',
      '.pay-price',
    ]);
    if (el) {
      const n = parseStrictCoins(el.textContent);
      if (n !== null) return n;
    }
    if (payBtn) {
      const m = (payBtn.innerText || payBtn.value || '').match(/(\d[\d,]*(?:\.\d+)?)\s*(?:起点币|点币|币)/);
      if (m) return parseStrictCoins(m[1]);
    }
    return null;
  };
  const extractSubscribeQuoteFromDom = (chapterId) => {
    const { inp, row } = findChapterCheckbox(chapterId);
    const balEl = firstMatch(document, ['#j-balance', '#j-userBalance', '#balance', '.balance-num', '.user-balance', '.account-balance', '.my-coin']);
    let balance = balEl ? parseStrictCoins(balEl.textContent) : null;
    if (balance === null) {
      const bm = ((document.body && document.body.innerText) || '').match(/(?:账户余额|当前余额|可用余额|余额)[：:\s]*([\d,]+)\s*(?:起点币|点币|币)/);
      if (bm) balance = parseStrictCoins(bm[1]);
    }
    const giftEl = firstMatch(document, ['#j-giftBalance', '.gift-balance', '.gift-coin']);
    let giftBalance = giftEl ? parseStrictCoins(giftEl.textContent) : null;
    if (giftBalance === null) {
      const gm = ((document.body && document.body.innerText) || '').match(/赠币[：:\s]*([\d,]+)/);
      if (gm) giftBalance = parseStrictCoins(gm[1]);
    }
    const autoBox = findAutoSubscribeCheckbox();
    if (!row) {
      return {
        found: false,
        already_subscribed: false,
        chapter_title: '',
        price: null,
        currency: '起点币',
        balance,
        gift_balance: giftBalance,
        auto_subscribe_checked: autoBox ? !!autoBox.checked : null,
      };
    }
    const titleEl = firstMatch(row, ['.chapter-name', '.cname', 'a', 'label']);
    const rawTitle = (titleEl ? titleEl.textContent : (inp ? (inp.getAttribute('data-title') || inp.getAttribute('title') || '') : ''))
      .replace(/\s*(?:\d[\d,]*\s*(?:起点币|点币|币)|已订阅)\s*$/, '')
      .trim();
    return {
      found: true,
      already_subscribed: isChapterRowSubscribed(inp, row),
      chapter_title: rawTitle.slice(0, 120),
      price: readChapterRowPrice(inp, row),
      currency: '起点币',
      balance,
      gift_balance: giftBalance,
      auto_subscribe_checked: autoBox ? !!autoBox.checked : null,
    };
  };
  const readVisibleToast = () => {
    const el = firstVisibleMatch(document, [
      '.lbf-light-tip',
      '.lbf-tip',
      '.toast',
      '.qd-toast',
      '.subscribe-tip',
      '.error-tip',
      '[class*="message-box"]',
      '[class*="toast"]',
    ]);
    return el ? (el.innerText || '').trim().slice(0, 160) : '';
  };
  const handlers = {
    async shelf() {
      if (!(await waitFor(() => document.querySelector('#shelfTable')))) throw new Error('等待书架超时');
      await waitFor(() => captured.booklist, 2000);
      return { html: html(), booklist: captured.booklist };
    },
    async toc() {
      if (!(await waitFor(() => document.querySelector('.catalog-volume')))) throw new Error('等待目录超时');
      return { html: html() };
    },
    async subscribe() {
      if (!(await waitFor(() => document.querySelector('.chapter-checkbox')))) throw new Error('等待订阅页超时');
      return { html: html() };
    },
    async subscribe_quote(step) {
      const cid = String(step.chapter_id || '');
      const ok = await waitFor(() => (
        isLoginGateVisible()
        || document.querySelector('.chapter-checkbox, input[chapter-id], input[data-chapterid], .no-subscribe, .empty-wrap')
        || (document.readyState === 'complete' && /请先登录|已全部订阅|暂无可订阅/.test((document.body && document.body.innerText) || ''))
      ), 10000);
      if (!ok && document.readyState !== 'complete') throw new Error('等待订阅页加载超时');
      await sleep(200);
      if (isLoginGateVisible()) {
        return { not_logged_in: true, html: '' };
      }
      const quote = extractSubscribeQuoteFromDom(cid);
      alog('info', 'sub_quote_done', `book=${step.book_id} ch=${cid} found=${quote.found} bought=${quote.already_subscribed} price=${quote.price} bal=${quote.balance} auto=${quote.auto_subscribe_checked}`);
      return { html: html(), quote, not_logged_in: false };
    },
    async subscribe_confirm(step) {
      const bid = String(step.book_id || '');
      const cid = String(step.chapter_id || '');
      const txId = String(step.tx_id || '');
      const expectedPrice = parseStrictCoins(step.expected_price);
      if (!txId || expectedPrice === null || expectedPrice <= 0) {
        return { status: 'failed', reason: 'invalid_step', aborted_before_click: true, message: '订阅指令参数无效，已中止' };
      }
      const ok = await waitFor(() => (
        isLoginGateVisible()
        || hasSecondaryVerifyModal()
        || findChapterCheckbox(cid).row
        || document.querySelector('.chapter-checkbox, input[chapter-id], input[data-chapterid]')
      ), 10000);
      if (!ok) {
        return hasSubTxExecuted(txId)
          ? { status: 'unknown', reason: 'reload_wait_timeout', aborted_before_click: false, message: '提交后页面刷新超时，请核对订阅状态' }
          : { status: 'failed', reason: 'page_timeout', aborted_before_click: true, message: '等待订阅页超时，未触发扣费' };
      }
      if (hasSubTxExecuted(txId)) {
        const { inp: rInp, row: rRow } = findChapterCheckbox(cid);
        if (rRow && isChapterRowSubscribed(rInp, rRow)) {
          return { status: 'confirmed', already_subscribed: false, message: '页面刷新后确认该章节已订阅' };
        }
        return { status: 'unknown', reason: 'duplicate_blocked', aborted_before_click: false, message: '检测到该笔交易已执行过点击，已拦截重复提交，请核对订阅状态' };
      }
      if (isLoginGateVisible()) {
        return { status: 'not_logged_in', aborted_before_click: true, message: '起点未登录，请在浏览器登录后重试' };
      }
      const preVerify = hasSecondaryVerifyModal();
      if (preVerify) {
        return { status: 'needs_browser_action', reason: preVerify, aborted_before_click: true, message: '订阅页出现安全验证弹窗，未点击扣费，请在浏览器完成验证后重试' };
      }
      const { inp, row } = findChapterCheckbox(cid);
      if (!row) {
        return { status: 'not_found', aborted_before_click: true, message: '订阅页未找到目标章节，未触发扣费' };
      }
      if (isChapterRowSubscribed(inp, row)) {
        return { status: 'already_subscribed', already_subscribed: true, aborted_before_click: true, message: '该章节已订阅，未重复扣费' };
      }
      if (!inp) {
        return { status: 'checkbox_mismatch', aborted_before_click: true, message: '未找到章节勾选框，已中止扣费' };
      }

      // Uncheck every other enabled chapter checkbox and select ONLY the requested chapter.
      const allBoxes = findAllChapterCheckboxes();
      for (const box of allBoxes) {
        if (box !== inp && !box.disabled && box.checked) {
          await setCheckboxState(box, false);
        }
      }
      await setCheckboxState(inp, true);
      await sleep(120);
      const checkedEnabled = findAllChapterCheckboxes().filter((b) => !b.disabled && b.checked);
      if (checkedEnabled.length !== 1 || checkedEnabled[0] !== inp) {
        return {
          status: 'checkbox_mismatch',
          aborted_before_click: true,
          message: `已选章节校验未通过（当前勾选 ${checkedEnabled.length} 章），已中止扣费`,
        };
      }

      // Guard against auto-subscribe: keep unchecked; abort if unable to turn off.
      const autoBox = findAutoSubscribeCheckbox();
      if (autoBox && autoBox.checked) {
        const turnedOff = await setCheckboxState(autoBox, false);
        if (!turnedOff || autoBox.checked) {
          return {
            status: 'auto_sub_guard',
            aborted_before_click: true,
            auto_subscribe_checked: true,
            message: '检测到“自动订阅”勾选且无法取消，已中止提交以防后续自动扣费',
          };
        }
      }
      await sleep(150);

      // Re-verify BOTH row unit price and visible total checkout price right before clicking.
      const unitPrice = readChapterRowPrice(inp, row);
      if (unitPrice === null || unitPrice !== expectedPrice) {
        return {
          status: 'price_changed',
          aborted_before_click: true,
          message: `单章价格校验不一致（报价 ${expectedPrice}，页面 ${unitPrice === null ? '未知' : unitPrice}），已中止扣费`,
        };
      }
      const payBtn = findSubscribeSubmitButton();
      if (!payBtn) {
        return { status: 'failed', reason: 'pay_button_missing', aborted_before_click: true, message: '未找到“订阅”提交按钮，已中止扣费' };
      }
      const btnText = (payBtn.innerText || payBtn.value || '').trim();
      if (/余额不足|充值|去充值/.test(btnText)) {
        return { status: 'insufficient_balance', aborted_before_click: true, message: '账户余额不足（按钮提示充值），已中止扣费' };
      }
      const totalPrice = readSummaryTotalPrice(payBtn);
      if (totalPrice === null || totalPrice !== expectedPrice) {
        return {
          status: 'price_changed',
          aborted_before_click: true,
          message: `合计金额校验不一致（报价 ${expectedPrice}，合计 ${totalPrice === null ? '无法读取' : totalPrice}），已中止扣费`,
        };
      }

      // Final checkbox & verification check immediately before single-shot click.
      const finalChecked = findAllChapterCheckboxes().filter((b) => !b.disabled && b.checked);
      if (finalChecked.length !== 1 || finalChecked[0] !== inp) {
        return { status: 'checkbox_mismatch', aborted_before_click: true, message: '提交前勾选状态发生变化，已中止扣费' };
      }
      const postGuardVerify = hasSecondaryVerifyModal();
      if (postGuardVerify) {
        return { status: 'needs_browser_action', reason: postGuardVerify, aborted_before_click: true, message: '提交前出现安全验证，未点击扣费' };
      }

      markSubTxExecuted(txId);
      const netPromise = waitSubscribeAction(8000);
      let netEv = null;
      netPromise.then((ev) => { netEv = ev; });
      alog('info', 'sub_confirm_click', `tx=${txId} book=${bid} ch=${cid} price=${expectedPrice}`, true);
      payBtn.click();

      const deadline = Date.now() + 8500;
      while (Date.now() < deadline) {
        const curVerify = hasSecondaryVerifyModal();
        if (curVerify) {
          return {
            status: 'needs_browser_action',
            reason: curVerify,
            aborted_before_click: false,
            message: '已触发订阅，浏览器弹出安全验证/支付确认，请在 Mac 浏览器完成操作后核对状态',
          };
        }
        if (isLoginGateVisible()) {
          return { status: 'not_logged_in', aborted_before_click: false, message: '登录状态已失效，请在浏览器重新登录并核对状态' };
        }
        const latest = findChapterCheckbox(cid);
        if (latest.row && isChapterRowSubscribed(latest.inp, latest.row)) {
          alog('info', 'sub_confirm_ok', `tx=${txId} via=dom`, true);
          return { status: 'confirmed', already_subscribed: false, message: `订阅成功（${expectedPrice} 起点币）` };
        }
        if (netEv) {
          const j = netEv.json || {};
          const code = typeof j.code === 'number' ? j.code : (typeof j.ret === 'number' ? j.ret : null);
          const msg = String(j.msg || j.message || (j.data && j.data.msg) || '');
          if (netEv.status >= 200 && netEv.status < 300 && code === 0) {
            alog('info', 'sub_confirm_ok', `tx=${txId} via=net`, true);
            return { status: 'confirmed', already_subscribed: /已订阅|已购/.test(msg), message: msg || `订阅成功（${expectedPrice} 起点币）` };
          }
          if (/验证|滑块|短信|密码|扫码/.test(msg)) {
            return { status: 'needs_browser_action', reason: 'verify_response', aborted_before_click: false, message: msg || '需要在浏览器完成二次验证' };
          }
          if (/余额不足|点币不足|起点币不足/.test(msg)) {
            return { status: 'insufficient_balance', definitive_failure: true, message: msg || '账户余额不足' };
          }
          if (/未登录|请登录/.test(msg)) {
            return { status: 'not_logged_in', definitive_failure: true, message: msg || '起点未登录' };
          }
          if (/已订阅|已购|重复订阅/.test(msg)) {
            return { status: 'already_subscribed', already_subscribed: true, message: msg || '该章节已订阅' };
          }
          if (code !== null && code !== 0 && msg) {
            return { status: 'unknown', reason: `net_code_${code}`, aborted_before_click: false, message: `订阅接口返回异常（${msg}），请核对订阅状态确认是否扣费` };
          }
          netEv = null;
        }
        const toast = readVisibleToast();
        if (toast) {
          if (/订阅成功|购买成功/.test(toast)) {
            return { status: 'confirmed', already_subscribed: false, message: toast };
          }
          if (/余额不足|点币不足|起点币不足/.test(toast)) {
            return { status: 'insufficient_balance', definitive_failure: true, message: toast };
          }
          if (/验证|短信|支付密码/.test(toast)) {
            return { status: 'needs_browser_action', reason: 'verify_toast', aborted_before_click: false, message: toast };
          }
        }
        await sleep(250);
      }
      return { status: 'unknown', reason: 'confirm_observe_timeout', aborted_before_click: false, message: '已点击订阅按钮，但 8.5 秒内未观察到明确结果，请点击“核对订阅状态”' };
    },
    async chapter(step, jobId) {
      if (!(await waitFor(() => document.querySelector('main p')))) throw new Error('等待正文超时');
      await waitSummary(4500);
      if (!captured.reviewsummary) {
        alog('warn', 'summary_miss', `hooks=${hookStats.xhrOpen}/${hookStats.xhrSend}/${hookStats.fetch}/${hookStats.respProto}/m=${hookStats.matched}`, true);
      }
      const out = { html: html(), reviewsummary: captured.reviewsummary };
      const mainEl = document.querySelector('main');
      const isEncrypted = !!(mainEl && (
        (mainEl.className || '').includes('r-font-encrypt')
        || mainEl.querySelector('y, samp')
      )) || capturedFonts.length > 0;
      if (isEncrypted) {
        try {
          if (document.fonts && document.fonts.ready) {
            await Promise.race([document.fonts.ready, sleep(2500)]);
          }
        } catch (e) { /* noop */ }
        try {
          out.font_assets = await collectChapterFontAssets(mainEl);
        } catch (e) {
          alog('warn', 'font_collect_err', String(e && e.message || e), true);
        }
      }
      if (step.comment_filter && step.comment_filter.mode !== 'none' && captured.reviewsummary) {
        const segs = pickFilteredSegments(captured.reviewsummary, step.comment_filter);
        out.comments_expected = segs.length;
        out.comments = await captureSegmentsFast(segs, jobId);
        // Also bundle page-1 sub-comments for cached level-1 comments (non-recursive).
        const repliesOut = {};
        if (cfg.replaySegments && !hasCaptcha()) {
          for (const [segK, lists] of Object.entries(out.comments || {})) {
            if (hasCaptcha()) break;
            if (lists && lists[0]) {
              await prefetchSegmentRepliesPage1(null, Number(segK), lists[0], [], 'batch_reply', repliesOut);
            }
          }
        }
        if (Object.keys(repliesOut).length > 0) out.replies = repliesOut;
      }
      return out;
    },
    async comments(step) {
      if (!(await waitFor(() => document.querySelector('main p')))) throw new Error('等待正文超时');
      const seg = Number(step.segment);
      const requestSeg = seg;
      const page = Math.max(1, Number(step.page) || 1);
      if (!captured.reviewsummary && !findCommentBubble(seg)) {
        await Promise.race([waitSummary(4500), waitFor(() => findCommentBubble(seg), 4500)]);
      }
      // Fast single-page replay path (works for BOTH page=1 and page>=2!)
      const arr = captured.reviewlists.get(requestSeg) || captured.reviewlists.get(seg) || [];
      if (arr[page - 1]) return { reviewlist: arr[page - 1] };
      if (cfg.replaySegments) {
        setBadge(`${cfg.modeTag} 拉评 #${seg} P${page}…`);
        if (segmentTemplate && segmentTemplate.chapter === location.pathname) {
          const rep = await replaySegment(requestSeg, page > 1 ? 'fg_page' : 'fg', page);
          if (rep && rep.ok && rep.json) return { reviewlist: rep.json };
        }
        // Seed template via 1 click on this segment if not seeded yet
        const el = await waitFor(() => findCommentBubble(seg), 5000);
        if (el) {
          const seedRes = await prefetchClick(el, requestSeg, 'fg_seed', 6500);
          if (page === 1 && seedRes && seedRes.ok && seedRes.json) return { reviewlist: seedRes.json };
          if (page > 1 && segmentTemplate && segmentTemplate.chapter === location.pathname) {
            const rep2 = await replaySegment(requestSeg, 'fg_page', page);
            if (rep2 && rep2.ok && rep2.json) return { reviewlist: rep2.json };
          }
        }
      }
      // Preserved legacy fallback path (in case seg=-1 or replay page mismatch)
      const lists = await clickAndCaptureComments(seg, page);
      return lists[page - 1] ? { reviewlist: lists[page - 1] } : { reviewlists: lists };
    },
    async replies(step) {
      if (!(await waitFor(() => document.querySelector('main p')))) throw new Error('等待正文超时');
      const seg = Number(step.segment);
      const rid = String(step.root_id || '');
      const page = Math.max(1, Number(step.page) || 1);
      if (!rid) throw new Error('缺少 root_id');
      const hit = captured.replylists.get(`${rid}:${page}`);
      if (hit) return { replylist: hit };
      setBadge(`${cfg.modeTag} 拉子评 P${page}…`);

      // 1) Try direct replay via replyTemplate OR derived directly from segmentTemplate (/reviewlist -> /quotereviewlist)!
      let rep = await replayReplies(rid, seg, page, 'fg_reply');
      if (rep && rep.ok && rep.json) return { replylist: rep.json };

      // 2) If segmentTemplate isn't seeded yet on this chapter, 1 bubble click seeds segmentTemplate -> derive quotereviewlist!
      if ((!segmentTemplate || segmentTemplate.chapter !== location.pathname) && seg >= 0) {
        const bubble = await waitFor(() => findCommentBubble(seg), 5000);
        if (bubble) {
          await prefetchClick(bubble, seg, 'fg_reply_seg_seed', 6500);
          rep = await replayReplies(rid, seg, page, 'fg_reply_derived');
          if (rep && rep.ok && rep.json) return { replylist: rep.json };
        }
      }

      // 3) Final fallback: seed replyTemplate via clicking reply trigger inside drawer
      const seeded = await seedReplyTemplate(seg, rid);
      const afterSeed = captured.replylists.get(`${rid}:${page}`);
      if (afterSeed) return { replylist: afterSeed };
      if (seeded) {
        rep = await replayReplies(rid, seg, page, 'fg_reply_seeded');
        if (rep && rep.ok && rep.json) return { replylist: rep.json };
      }
      throw new Error(`获取子评论失败 root_id=${rid} page=${page}`);
    },
    async store(step) {
      const ch = String(step.channel || 'hotsales');
      const pg = Math.max(1, Number(step.page) || 1);
      const ok = await waitFor(() => {
        if (document.querySelector('.book-img-text li a[href*="/book/"], .rank-view-list a[href*="/book/"], .all-img-list a[href*="/book/"], #result-list a[href*="/book/"], .res-book-item a[href*="/book/"]')) return true;
        if (document.querySelector('.no-result-wrap, .no-data, .empty-result')) return true;
        return document.readyState === 'complete' && document.querySelectorAll('a[href*="/book/"]').length >= 3;
      }, 10000);
      if (!ok && document.readyState !== 'complete') {
        throw new Error('等待书城页面加载超时');
      }
      await sleep(250);
      const dom = extractStoreBooksFromDom(ch, pg);
      alog('info', 'store_done', `channel=${ch} page=${pg} extracted=${dom.extracted.length} totalPages=${dom.total_pages}`);
      return { html: html(), extracted: dom.extracted, page: pg, total_pages: dom.total_pages, has_more: dom.has_more };
    },
    async book_detail(step) {
      const bid = String(step.book_id || '');
      const ok = await waitFor(() => document.querySelector('#bookName, .book-info h1, .book-information h1'), 10000);
      if (!ok) throw new Error('等待书籍详情超时');
      await waitFor(() => document.querySelector('.catalog-volume'), 1500);
      const detail = extractBookDetailFromDom(bid);
      alog('info', 'detail_done', `book=${bid} title=${detail.title} inShelf=${detail.in_shelf}`);
      return { html: html(), detail };
    },
    async add_to_shelf(step) {
      const bid = String(step.book_id || '');
      const ok = await waitFor(() => isLoginGateVisible() || findAddToShelfButton() || document.querySelector('#bookName, .book-info h1'), 10000);
      if (!ok) throw new Error('等待书籍详情页超时');
      if (isLoginGateVisible()) {
        return { ok: false, not_logged_in: true, message: '起点未登录' };
      }
      const btn = await waitFor(() => findAddToShelfButton(), 3000);
      if (!btn) {
        return { ok: false, message: '未找到“加入书架”按钮' };
      }
      if (buttonIndicatesInShelf(btn)) {
        return { ok: true, in_shelf: true, already_in_shelf: true, message: '本书已在书架中' };
      }
      const netPromise = waitShelfAction(6000);
      let netEv = null;
      netPromise.then((ev) => { netEv = ev; });
      btn.click();
      const deadline = Date.now() + 6500;
      while (Date.now() < deadline) {
        if (isLoginGateVisible()) {
          return { ok: false, not_logged_in: true, message: '请先在浏览器登录起点账号' };
        }
        const curBtn = findAddToShelfButton();
        if (buttonIndicatesInShelf(curBtn)) {
          alog('info', 'shelf_add_ok', `book=${bid} via=dom`);
          return { ok: true, in_shelf: true, already_in_shelf: false, message: '已加入书架' };
        }
        const toastEl = document.querySelector('.lbf-tip, .lbf-panel, .el-message, .toast, [class*="toast"]');
        const toastTxt = cleanStoreText(toastEl ? toastEl.textContent : '', 100);
        if (/已在书架|已加入书架/.test(toastTxt)) {
          return { ok: true, in_shelf: true, already_in_shelf: toastTxt.includes('已在'), message: toastTxt };
        }
        if (/加入书架成功|收藏成功/.test(toastTxt)) {
          return { ok: true, in_shelf: true, already_in_shelf: false, message: toastTxt };
        }
        if (/请先登录|未登录|登录后/.test(toastTxt)) {
          return { ok: false, not_logged_in: true, message: toastTxt };
        }
        if (netEv) {
          const j = netEv.json;
          const code = j && (j.code !== undefined ? Number(j.code) : (j.status !== undefined ? Number(j.status) : null));
          const msg = cleanStoreText((j && (j.msg || j.message)) || '', 120);
          if (netEv.status === 401 || code === 1000 || code === -1001 || /未登录|请登录|登录/.test(msg)) {
            return { ok: false, not_logged_in: true, message: msg || '起点未登录' };
          }
          if (/已在书架|重复/.test(msg)) {
            return { ok: true, in_shelf: true, already_in_shelf: true, message: msg };
          }
          if (netEv.status >= 200 && netEv.status < 300 && code === 0) {
            alog('info', 'shelf_add_ok', `book=${bid} via=net`);
            return { ok: true, in_shelf: true, already_in_shelf: false, message: msg || '已加入书架' };
          }
          if (code !== null && code !== 0) {
            return { ok: false, message: msg || `加入书架失败 (code=${code})` };
          }
          netEv = null;
        }
        await sleep(200);
      }
      const finalBtn = findAddToShelfButton();
      if (buttonIndicatesInShelf(finalBtn)) {
        return { ok: true, in_shelf: true, already_in_shelf: false, message: '已加入书架' };
      }
      return { ok: false, message: '已点击加入书架，但未检测到状态变更，请检查浏览器登录状态' };
    },
  };

  // ---- main worker loop
  let reportedCaptcha = null;

  async function tick() {
    if (busy) return false;
    resetCapturedIfNavigated();
    let job;
    try {
      // wait=0 returns in ~1ms and releases the socket immediately, eliminating multi-tab HOL blocking on Edge/Tampermonkey!
      job = await api(
        'GET',
        `/agent/job?wait=0&worker_id=${encodeURIComponent(WORKER_ID)}&url=${encodeURIComponent(location.href)}&mode=${encodeURIComponent(cfg.commentMode)}`,
        null,
        8000
      );
      bridgeConnected = true;
    } catch (e) {
      bridgeConnected = false;
      setBadge((e && e.message) || '未连上桥接服务', true);
      await sleep(2000);
      return false;
    }
    if (job.standby) {
      isStandby = true;
      if (idleTimer) { fastClearTimeout(idleTimer); idleTimer = null; }
      setBadge(`[复用] 单页待命 (主控: ${job.leader || '?'})`);
      await sleep(1500);
      return false;
    }
    isStandby = false;
    if (job.idle) {
      if (job.warm_url && !onTarget(job.warm_url) && !hasCaptcha()) {
        if (job.nav_ok) {
          flushPrefetchUploads(true);
          setBadge(`${cfg.modeTag} 预热当前阅读章…`);
          alog('info', 'warm_nav', `to=${job.warm_url}`, true);
          location.href = job.warm_url;
          await sleep(2000);
          return false;
        }
        await sleep(Math.min((job.nav_wait || 1) * 1000, 3000));
        return false;
      }
      if (!idleInFlight) {
        const snap = lastProgressSnap && lastProgressSnap.url === captured.url ? lastProgressSnap : null;
        if (snap && snap.text) {
          setBadge(snap.text, false, snap.ratio);
        } else {
          setBadge(cfg.idlePrefetch ? `${cfg.modeTag} 在线 · 空闲` : `${cfg.modeTag} 在线 · 空闲 (预抓关)`);
        }
      }
      if (!idleInFlight && !idleTimer) scheduleIdlePrefetch(cfg.idleIntervalMs);
      await fastSleep(document.hidden ? 900 : 450);
      return true;
    }
    if (idleTimer) { fastClearTimeout(idleTimer); idleTimer = null; }
    flushPrefetchUploads(false);
    busy = true;
    try {
      installXhrHooks('job');
      const step = job.step;
      alog('info', 'job_recv', `jid=${job.job_id} kind=${step.kind} seg=${step.segment !== undefined ? step.segment : '-'} onTarget=${onTarget(step.url)} navOk=${job.nav_ok} rs=${document.readyState} hidden=${document.hidden} idleInFlight=${idleInFlight}`);
      if (idleInFlight) {
        pendingSizeProbe = null;
        const tYield = Date.now();
        await waitIdleDone(2000);
        await sleep(150);
        alog('info', 'idle_yield', `jid=${job.job_id} waited=${Date.now() - tYield}ms`);
      }
      if (!onTarget(step.url)) {
        setBadge('跳转 ' + step.kind + '…');
        let navOk = job.nav_ok;
        let navWait = job.nav_wait;
        if (navOk === undefined) {
          const nav = await api('POST', '/agent/navigate', { job_id: job.job_id, worker_id: WORKER_ID });
          navOk = nav.ok;
          navWait = nav.wait;
        }
        if (navOk) {
          alog('info', 'nav_go', `jid=${job.job_id} kind=${step.kind} to=${step.url}`, true);
          location.href = step.url;
        } else {
          alog('info', 'nav_wait', `jid=${job.job_id} wait=${navWait || 1}s`);
          await sleep(Math.min((navWait || 1) * 1000, 3000));
        }
        return false;
      }
      if (hasCaptcha()) {
        if (step.kind === 'subscribe_confirm') {
          const capPayload = { status: 'needs_browser_action', reason: 'captcha_before_click', aborted_before_click: true, message: '订阅页出现安全验证，已取消点击扣费，请在 Mac 浏览器完成验证后重试' };
          await api('POST', '/agent/result', { job_id: job.job_id, ok: true, payload: capPayload, worker_id: WORKER_ID }, 25000);
          setBadge('订阅因安全验证已中止', true);
          return false;
        }
        setBadge('出现验证码，请手动完成', true);
        if (reportedCaptcha !== job.job_id) {
          reportedCaptcha = job.job_id;
          await api('POST', '/agent/status', { job_id: job.job_id, state: 'captcha', worker_id: WORKER_ID });
        }
        await sleep(POLL_MS);
        return false;
      }
      setBadge('抓取 ' + step.kind + '…');
      const fn = handlers[step.kind];
      const t0 = Date.now();
      let payload, error;
      try { payload = await fn(step, job.job_id); } catch (e) { error = String(e && e.message || e); }
      if (error) alog('error', 'step_err', `jid=${job.job_id} kind=${step.kind} ms=${Date.now() - t0} hidden=${document.hidden} dom=${document.getElementsByTagName('*').length} heap=${memInfo()} err=${error}`, true);
      else alog('info', 'step_ok', `jid=${job.job_id} kind=${step.kind} ms=${Date.now() - t0} sum=${!!(payload && payload.reviewsummary)} cmt=${payload && payload.comments ? Object.keys(payload.comments).length : (payload && payload.reviewlists ? payload.reviewlists.length : 0)} heap=${memInfo()}`, true);
      if (!error && step.kind !== 'subscribe_confirm' && hasCaptcha()) {
        setBadge('出现验证码，请手动完成', true);
        if (reportedCaptcha !== job.job_id) {
          reportedCaptcha = job.job_id;
          await api('POST', '/agent/status', { job_id: job.job_id, state: 'captcha', worker_id: WORKER_ID });
        }
        await sleep(POLL_MS);
        return false;
      }
      await api('POST', '/agent/result', error
        ? { job_id: job.job_id, ok: false, error, worker_id: WORKER_ID }
        : { job_id: job.job_id, ok: true, payload, worker_id: WORKER_ID }, 25000);
      setBadge(error ? ('失败: ' + error) : ('完成 ' + step.kind), !!error);
      scheduleIdlePrefetch(cfg.idleIntervalMs);
      return true;
    } finally { busy = false; }
  }

  alog('info', 'boot', `v0.10.0 mode=${cfg.commentMode} simDisabled=${SIMULATE_MODE_DISABLED} timerWorker=${!!timerWorker} rs=${document.readyState} vis=${document.visibilityState || 'na'} idlePrefetch=${cfg.idlePrefetch} order=${cfg.idleOrder} idleMs=${cfg.idleIntervalMs} pageSize=${cfg.prefetchPageSize || 'original'} hooks=open:${hookState.open}/send:${hookState.send}/fetch:${!!origFetch}/resp:${!!(W.Response && W.Response.prototype)}`, true);
  (async function loop() {
    while (true) {
      try { await tick(); } catch (e) { await sleep(2000); }
    }
  })();
})();
