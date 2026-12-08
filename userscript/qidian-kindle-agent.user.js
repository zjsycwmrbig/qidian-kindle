// ==UserScript==
// @name         Qidian → Kindle Bridge Agent
// @namespace    https://github.com/zjsycwmrbig/qidian-kindle
// @version      0.4.7
// @description  多标签页并行工作模式：短轮询彻底消除多页单连接队头阻塞、事件驱动极速抓评、翻章静默预热、多页共享协同空闲预抓（高评优先/从前到后与速率可调，严格让路真实请求），遇验证码仅上报。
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

  const cfg = {
    get base() { return GM_getValue('bridge', 'http://127.0.0.1:8765'); },
    get token() { return GM_getValue('token', ''); },
    get idlePrefetch() { return GM_getValue('idle_prefetch', true) !== false; },
    get idleIntervalMs() {
      const v = Number(GM_getValue('idle_interval_ms', 2800));
      return Number.isFinite(v) ? Math.min(30000, Math.max(800, Math.round(v))) : 2800;
    },
    get replaySegments() { return GM_getValue('experimental_segment_replay', false) === true; },
    get idleOrder() {
      return GM_getValue('idle_order', 'count_desc') === 'seg_asc' ? 'seg_asc' : 'count_desc';
    },
  };
  GM_registerMenuCommand('设置桥接地址', () => {
    const v = prompt('桥接服务地址(Mac 局域网 IP:端口)', cfg.base);
    if (v) GM_setValue('bridge', v.replace(/\/+$/, ''));
  });
  GM_registerMenuCommand('设置 Token', () => {
    const v = prompt('Token(与服务端 QD_AGENT_TOKEN/QD_TOKEN 一致,没有则留空)', cfg.token);
    if (v !== null) GM_setValue('token', v);
  });
  GM_registerMenuCommand('切换空闲自动预抓评论 (开/关)', () => {
    const next = !cfg.idlePrefetch;
    GM_setValue('idle_prefetch', next);
    alog('info', 'idle_toggle', `enabled=${next} interval=${cfg.idleIntervalMs}ms`, true);
    if (!next && idleTimer) { clearTimeout(idleTimer); idleTimer = null; }
    if (next && !busy && bridgeConnected) scheduleIdlePrefetch(cfg.idleIntervalMs);
    if (!busy && bridgeConnected) setBadge(next ? `在线 · 空闲 (${(cfg.idleIntervalMs / 1000).toFixed(1)}s)` : '在线 · 空闲 (预抓关)');
    alert(`空闲自动预抓评论已${next ? '开启' : '关闭'}（当前间隔 ${(cfg.idleIntervalMs / 1000).toFixed(1)} 秒）`);
  });
  GM_registerMenuCommand('设置空闲预抓间隔 (秒)', () => {
    const curSec = (cfg.idleIntervalMs / 1000).toFixed(1);
    const v = prompt('空闲自动预抓评论的间隔时间（秒，建议 1.5 ~ 10，范围 0.8 ~ 30）', curSec);
    if (v === null) return;
    const sec = parseFloat(v);
    if (!Number.isFinite(sec) || sec < 0.8 || sec > 30) {
      alert('请输入 0.8 ~ 30 之间的数字（秒）');
      return;
    }
    const ms = Math.round(sec * 1000);
    GM_setValue('idle_interval_ms', ms);
    alog('info', 'idle_rate', `interval=${ms}ms enabled=${cfg.idlePrefetch}`, true);
    if (cfg.idlePrefetch && !busy && bridgeConnected) scheduleIdlePrefetch(ms);
    alert(`空闲预抓间隔已更新为 ${(ms / 1000).toFixed(1)} 秒`);
  });
  GM_registerMenuCommand('切换空闲预抓顺序 (高评优先/从前到后)', () => {
    const next = cfg.idleOrder === 'seg_asc' ? 'count_desc' : 'seg_asc';
    GM_setValue('idle_order', next);
    alog('info', 'idle_order', `order=${next}`, true);
    alert(`空闲预抓顺序已切换为：${next === 'seg_asc' ? '从前到后（按段落顺序）' : '高评优先（评论数从高到低）'}`);
  });
  GM_registerMenuCommand('打开插件设置面板', () => showSettingsModal());
  GM_registerMenuCommand('设置预缓存评论每页条数', () => {
    const value = prompt('预缓存首批评论条数（1～100，0 使用网页原值作为对照）', GM_getValue('prefetch_page_size', 50));
    if (value === null) return;
    const size = Number(value);
    if (!value.trim() || !Number.isInteger(size) || size < 0 || size > 100) return alert('请输入 0～100 的整数');
    GM_setValue('prefetch_page_size', size);
    alog('info', 'size_probe_config', 'prefetch_page_size=' + (size || 'original'), true);
  });
  function openWorkerTab() {
    if (typeof GM_openInTab === 'function') {
      GM_openInTab('https://www.qidian.com/', { active: false, insert: true });
    } else {
      window.open('https://www.qidian.com/', '_blank');
    }
  }
  GM_registerMenuCommand('新建并行工作标签页 (+1)', openWorkerTab);

  // ---- capture the page's own XHR/fetch responses + event-driven waiters
  const norm = (u) => { const a = new URL(u, location.href); return a.host + a.pathname.replace(/\/+$/, ''); };
  const captured = { url: norm(location.href), booklist: null, reviewsummary: null, reviewlists: new Map() };
  const segWaiters = new Map(); // seg -> [resolveFn, ...]
  const summaryWaiters = [];    // [resolveFn, ...]
  const idleTried = new Set();  // segments already attempted by idle prefetcher on current URL
  let idleDoneForUrl = '';
  let idleFailStreak = 0;
  let idleInFlight = false;
  let idleTimer = null;
  let idleDoneWaiters = [];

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
    window.addEventListener('pagehide', flushLogs);
    window.addEventListener('beforeunload', flushLogs);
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

    // Idle prefetch switch
    const swRow = document.createElement('label');
    swRow.style.cssText = 'display:flex;align-items:center;justify-content:space-between;cursor:pointer;padding:4px 0;';
    const swTxt = document.createElement('span');
    swTxt.textContent = '空闲自动预抓评论';
    const swChk = document.createElement('input');
    swChk.type = 'checkbox';
    swChk.checked = cfg.idlePrefetch;
    swChk.style.cssText = 'width:16px;height:16px;cursor:pointer;';
    swRow.appendChild(swTxt);
    swRow.appendChild(swChk);
    ov.appendChild(swRow);

    const replayLabel = document.createElement('label');
    const replayCheck = document.createElement('input');
    replayCheck.type = 'checkbox';
    replayCheck.checked = cfg.replaySegments;
    replayLabel.append(replayCheck, ' 实验：预缓存时复用同章段评请求');
    ov.appendChild(replayLabel);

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

    // Idle prefetch interval (seconds) + quick presets
    const rateRow = document.createElement('div');
    rateRow.style.cssText = rowStyle;
    const rateLbl = document.createElement('div');
    rateLbl.style.cssText = 'display:flex;justify-content:space-between;color:#ccc;';
    rateLbl.innerHTML = '<span>空闲预抓间隔（秒，0.8 ~ 30）</span><span style="color:#888;font-size:11px;">越小越快</span>';
    const rateInp = document.createElement('input');
    rateInp.type = 'number';
    rateInp.step = '0.1';
    rateInp.min = '0.8';
    rateInp.max = '30';
    rateInp.value = (cfg.idleIntervalMs / 1000).toFixed(1);
    rateInp.style.cssText = inpStyle;
    const presets = document.createElement('div');
    presets.style.cssText = 'display:flex;gap:6px;margin-top:2px;';
    for (const [label, val] of [['较快 1.5s', '1.5'], ['均衡 2.8s', '2.8'], ['温和 5.0s', '5.0'], ['极慢 10s', '10.0']]) {
      const b = document.createElement('button');
      b.type = 'button';
      b.textContent = label;
      b.style.cssText = 'flex:1;padding:2px 4px;border:1px solid #555;border-radius:4px;background:#262626;color:#ddd;cursor:pointer;font-size:11px;';
      b.onclick = () => { rateInp.value = val; };
      presets.appendChild(b);
    }
    rateRow.appendChild(rateLbl);
    rateRow.appendChild(rateInp);
    rateRow.appendChild(presets);
    ov.appendChild(rateRow);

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
      const sec = parseFloat(rateInp.value);
      if (!Number.isFinite(sec) || sec < 0.8 || sec > 30) {
        alert('空闲预抓间隔请输入 0.8 ~ 30 之间的秒数');
        return;
      }
      const nextBase = (baseInp.value || '').trim().replace(/\/+$/, '');
      if (nextBase) GM_setValue('bridge', nextBase);
      GM_setValue('token', tokInp.value || '');
      GM_setValue('idle_prefetch', !!swChk.checked);
      GM_setValue('experimental_segment_replay', replayCheck.checked);
      if (!replayCheck.checked) segmentTemplate = null;
      GM_setValue('idle_order', ordSel.value === 'seg_asc' ? 'seg_asc' : 'count_desc');
      const ms = Math.round(sec * 1000);
      GM_setValue('idle_interval_ms', ms);
      alog('info', 'cfg_save', `idlePrefetch=${!!swChk.checked} order=${cfg.idleOrder} idleMs=${ms}`, true);
      if (!swChk.checked && idleTimer) { clearTimeout(idleTimer); idleTimer = null; }
      if (swChk.checked && !busy && bridgeConnected) scheduleIdlePrefetch(ms);
      if (!busy && bridgeConnected) {
        setBadge(swChk.checked ? `在线 · 空闲 (${(ms / 1000).toFixed(1)}s)` : '在线 · 空闲 (预抓关)');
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
      captured.url = cur;
      captured.booklist = null;
      captured.reviewsummary = null;
      captured.reviewlists.clear();
      segWaiters.clear();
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
  let probeSequence = 0;
  let pendingSizeProbe = null;
  async function prefetchClick(el, seg, source, timeout) {
    const probe = { id: ++probeSequence, seg, source, chapter: location.pathname, size: GM_getValue('prefetch_page_size', 50), matched: false };
    pendingSizeProbe = probe;
    try {
      const waiting = waitSeg(seg, timeout);
      triggerClick(el);
      const result = await waiting;
      if (!probe.matched || !result.ok) {
        alog('warn', 'size_probe_wait', `source=${source} seg=${seg} matched=${probe.matched} result=${result.reason || 'captured'}`);
      }
      return result;
    } finally {
      if (pendingSizeProbe === probe) pendingSizeProbe = null;
    }
  }

  function prepareSizeProbe(rawUrl, method, layer) {
    const probe = pendingSizeProbe;
    if (!probe || probe.matched || probe.chapter !== location.pathname || !rawUrl.includes('/chapterreview/reviewlist')) return null;
    const url = new URL(rawUrl, document.baseURI);
    const params = url.searchParams;
    if (!/(^|\.)qidian\.com$/i.test(url.hostname) || !/\/chapterreview\/reviewlist\/?$/.test(url.pathname)
        || params.get('segmentId') !== String(probe.seg) || (params.get('page') || '1') !== '1') return null;
    if (String(method).toUpperCase() !== 'GET') {
      alog('info', 'size_probe_skip', `seg=${probe.seg} method=${method} layer=${layer}`);
      return null;
    }
    const key = ['pageSize', 'page_size', 'pagesize', 'limit'].find(k => params.has(k)) || 'pageSize';
    const old = params.get(key);
    const details = `id=${probe.id} source=${probe.source} seg=${probe.seg} layer=${layer} page=1 key=${key} original=${old ?? 'absent'} requested=${probe.size || 'original'}`;
    probe.matched = true;
    alog('info', 'size_probe_request', details);
    // Preserve the original encoding of every unrelated query field.
    if (probe.size && old !== String(probe.size)) {
      const fields = url.search.slice(1).split('&').filter(Boolean);
      if (old === null) fields.push(key + '=' + probe.size);
      else {
        for (let i = 0; i < fields.length; i++) {
          if (new URLSearchParams(fields[i]).has(key)) fields[i] = key + '=' + probe.size;
        }
      }
      url.search = fields.join('&');
    }
    const effectiveUrl = probe.size && old !== String(probe.size) ? url.href : rawUrl;
    const candidate = cfg.replaySegments && probe.seg >= 0 && url.protocol === 'https:' &&
      params.getAll('segmentId').length === 1 && /[?&]segmentId=\d+(?:&|$)/.test(url.search)
      ? { chapter: probe.chapter, seg: probe.seg, url: url.href, size: probe.size, headers: new Headers() } : null;
    return { url: effectiveUrl, details, candidate };
  }

  function logSizeResponse(probe, status, body) {
    if (!probe) return;
    let json;
    try { json = JSON.parse(body); } catch (e) { /* network or non-JSON response */ }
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
      if (u.includes('chapterreview') || u.includes('booklist')) {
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
          if (u.includes('chapterreview') || u.includes('booklist')) {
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
        if (u.includes('chapterreview') || u.includes('booklist')) {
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
        if (u.includes('chapterreview') || u.includes('booklist')) {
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
  const onTarget = (stepUrl) => norm(stepUrl) === norm(location.href);

  const isVisible = (el) => {
    if (!el) return false;
    const st = getComputedStyle(el);
    if (st.display === 'none' || st.visibility === 'hidden' || parseFloat(st.opacity) === 0) return false;
    const r = el.getBoundingClientRect();
    return r.width > 50 && r.height > 50;
  };

  const hasCaptcha = () => {
    if (document.readyState === 'loading') return false;
    if (document.querySelector('#shelfTable, .catalog-volume, main p, header, .header, .nav-wrap')) return false;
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
  let lastBadge = { text: '连接中…', warn: false };

  function ensureBadgeMounted() {
    if (!document.body) return false;
    if (!badgeWrap) {
      badgeWrap = document.createElement('div');
      badgeWrap.style.cssText = 'position:fixed;right:12px;bottom:12px;z-index:2147483647;display:flex;align-items:center;gap:8px;padding:5px 10px;border-radius:6px;font:12px/1.4 sans-serif;color:#fff;background:rgba(20,20,20,0.82);';
      badgeTxt = document.createElement('span');
      const addBtn = document.createElement('button');
      addBtn.textContent = '+工作页';
      addBtn.title = '打开一个并行工作标签页以加速批量缓存';
      addBtn.style.cssText = 'padding:1px 6px;border:1px solid rgba(255,255,255,0.5);border-radius:4px;background:transparent;color:#fff;font-size:11px;cursor:pointer;';
      addBtn.onclick = openWorkerTab;
      const cfgBtn = document.createElement('button');
      cfgBtn.textContent = '设置';
      cfgBtn.title = '配置空闲自动预抓开关与速率、桥接地址与 Token';
      cfgBtn.style.cssText = 'padding:1px 6px;border:1px solid rgba(255,255,255,0.4);border-radius:4px;background:transparent;color:#fff;font-size:11px;cursor:pointer;';
      cfgBtn.onclick = showSettingsModal;
      const logBtn = document.createElement('button');
      logBtn.textContent = '日志';
      logBtn.title = '查看或复制插件诊断日志（无需开控制台）';
      logBtn.style.cssText = 'padding:1px 6px;border:1px solid rgba(255,255,255,0.4);border-radius:4px;background:transparent;color:#fff;font-size:11px;cursor:pointer;';
      logBtn.onclick = showLogViewer;
      badgeWrap.appendChild(badgeTxt);
      badgeWrap.appendChild(addBtn);
      badgeWrap.appendChild(cfgBtn);
      badgeWrap.appendChild(logBtn);
      document.body.appendChild(badgeWrap);
    }
    badgeTxt.textContent = `Kindle[${WORKER_ID}]: ${lastBadge.text}`;
    badgeWrap.style.background = lastBadge.warn ? 'rgba(200,40,40,0.92)' : 'rgba(20,20,20,0.82)';
    return true;
  }

  function setBadge(text, warn = false) {
    lastBadge = { text, warn: !!warn };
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
        '[data-index="-1"], [class*="chapter-review"], [class*="chapterReview"], main h1 [class*="review"], main h1 + [class*="review"]'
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
    const cached = () => (captured.reviewlists.get(seg) || []).filter(Boolean);
    if (cached().length === 0) {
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
        clickTimes.set(seg, t0);
        const p = waitSeg(seg, 6500);
        if (attempt === 0) triggerClick(curEl);
        else {
          try { curEl.click(); } catch (e) { triggerClick(curEl); }
        }
        res = await p;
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

  async function replaySegment(seg, source) {
    const template = segmentTemplate;
    if (!cfg.replaySegments || !origFetch || !readResponseText || !template || template.chapter !== location.pathname ||
        seg < 0 || seg === template.seg || template.size !== GM_getValue('prefetch_page_size', 50)) return null;
    const controller = new AbortController();
    const timeout = setTimeout(() => controller.abort(), 5500);
    try {
      const url = new URL(template.url);
      url.search = url.search.replace(/([?&]segmentId=)\d+(?=&|$)/, (_, prefix) => prefix + seg);
      alog('info', 'segment_replay_request', 'source=' + source + ' from=' + template.seg + ' to=' + seg + ' pageSize=' + (template.size || 'original'));
      const response = await origFetch.call(W, url.href, {
        headers: template.headers, credentials: template.credentials, signal: controller.signal, redirect: 'error', cache: 'no-store',
      });
      if (!response.ok) throw new Error('HTTP ' + response.status);
      const json = JSON.parse(await readResponseText.call(response));
      const rows = json?.data?.list;
      if (json?.code !== 0 || !Array.isArray(rows) || !rows.length) throw new Error('invalid list or code=' + json?.code);
      if (rows.some(c => c?.reviewId == null || template.ids.has(String(c.reviewId)) ||
          (c.segmentId != null && Number(c.segmentId) !== seg))) throw new Error('segment mismatch');
      if (template.chapter !== location.pathname || !cfg.replaySegments || hasCaptcha()) return null;
      const pages = captured.reviewlists.get(seg) || [];
      pages[0] = json;
      captured.reviewlists.set(seg, pages);
      alog('info', 'segment_replay_ok', 'source=' + source + ' from=' + template.seg + ' to=' + seg + ' rows=' + rows.length + ' total=' + (json.data.total ?? '?') + ' isEnd=' + (json.data.isEnd ?? '?'));
      return { ok: true, json };
    } catch (err) {
      if (segmentTemplate === template) segmentTemplate = null;
      alog('warn', 'segment_replay_fallback', 'source=' + source + ' seg=' + seg + ' reason=' + err.message);
      return null;
    } finally { clearTimeout(timeout); }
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
        setBadge(`拉取评论 ${i + 1}/${segs.length}`);

        // Reuse if already captured on this chapter URL
        const existing = captured.reviewlists.get(seg);
        if (existing && existing[0]) {
          out[String(seg)] = [existing[0]];
          okCnt++;
          continue;
        }

        const tSeg = Date.now();
        let res = await replaySegment(seg, 'batch');
        if (location.pathname !== batchChapter) throw new Error('批量缓存期间章节已切换');
        if (!res) {
          if (hasCaptcha()) break;
          const el = findCommentBubble(seg);
          if (!el) {
            missBubbles++;
            alog('warn', 'batch_bubble_miss', `seg=${seg} idx=${i + 1}/${segs.length}`);
            continue;
          }

          clickTimes.set(seg, tSeg);
          res = await prefetchClick(el, seg, 'batch', 6500);

          // If aborted/timed out once (e.g. Qidian overlay/UI state), dismiss & retry gently once
          if ((!res || !res.ok) && (!res || !String(res.reason || '').startsWith('api_'))) {
            alog('warn', 'batch_seg_retry', `seg=${seg} ms=${Date.now() - tSeg} reason=${res ? res.reason : 'none'} ${drawerDiag()}`);
            dismissOverlays();
            await sleep(300);
            clickTimes.set(seg, Date.now());
            res = await prefetchClick(el, seg, 'batch_retry', 6500);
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
          alog('info', 'batch_progress', `jid=${jobId || '-'} ${i + 1}/${segs.length} ok=${okCnt} missB=${missBubbles} missX=${missXhr} avg=${Math.round(elapsed / (i + 1))}ms dom=${document.getElementsByTagName('*').length} heap=${memInfo()} hidden=${document.hidden}`);
          if (jobId) {
            api('POST', '/agent/status', {
              job_id: jobId, state: 'working', worker_id: WORKER_ID,
              detail: `cmt ${i + 1}/${segs.length}`,
            }, 5000).catch(() => {});
          }
        }

        // Yield to browser paint/GC every segment and periodically clear drawer DOM
        await nextFrame();
        await sleep(180);
        if ((i + 1) % 15 === 0) {
          dismissOverlays();
          await sleep(120);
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
    if (idleTimer) { clearTimeout(idleTimer); idleTimer = null; }
    if (!cfg.idlePrefetch) return;
    const base = Math.max(800, Number(delayMs) || cfg.idleIntervalMs);
    const jitter = Math.floor(Math.random() * Math.min(800, Math.round(base * 0.25)));
    idleTimer = setTimeout(runIdlePrefetchStep, base + jitter);
  }

  async function runIdlePrefetchStep() {
    idleTimer = null;
    resetCapturedIfNavigated();
    if (!cfg.idlePrefetch || !bridgeConnected || busy || idleInFlight) return;
    if (hasCaptcha()) return;
    const idleChapter = location.pathname;
    const ids = currentChapterIds();
    if (!ids || !captured.reviewsummary) return;
    if (idleDoneForUrl === captured.url || idleFailStreak >= 3) return;

    const { candidates, cntBySeg, totalEligible } = listIdleCandidates();
    if (candidates.length === 0) {
      idleDoneForUrl = captured.url;
      alog('info', 'idle_prefetch_done', `ch=${ids.chapterId} cached=${captured.reviewlists.size}/${totalEligible}`);
      if (!busy) setBadge(`在线 · 本章已缓 ${captured.reviewlists.size}/${totalEligible}`);
      return;
    }

    // Lock BEFORE any async bridge call so tick() / timers can NEVER spawn overlapping coroutines on this tab!
    idleInFlight = true;
    let shouldReschedule = true;
    let nextDelay = cfg.idleIntervalMs;
    try {
      // Coordinate across all open tabs via bridge: skip already-cached & sibling-claimed segments!
      let chosenSeg = null;
      let cachedCount = captured.reviewlists.size;
      let total = totalEligible;
      let allCached = false;
      try {
        const claim = await api('POST', '/agent/prefetch_claim', {
          worker_id: WORKER_ID,
          book_id: ids.bookId,
          chapter_id: ids.chapterId,
          candidates,
        }, 8000);
        chosenSeg = claim.segment !== null && claim.segment !== undefined ? Number(claim.segment) : null;
        cachedCount = Number(claim.cached_count || 0);
        total = Number(claim.total || totalEligible);
        allCached = !!claim.all_cached;
      } catch (e) {
        // Fallback for older bridge without /agent/prefetch_claim
        const localNext = candidates.find((s) => !captured.reviewlists.has(s));
        chosenSeg = localNext !== undefined ? localNext : null;
        allCached = chosenSeg === null;
      }

      if (location.pathname !== idleChapter || busy || !cfg.idlePrefetch || hasCaptcha()) {
        shouldReschedule = false;
        return;
      }

      if (chosenSeg === null) {
        if (allCached) {
          idleDoneForUrl = captured.url;
          shouldReschedule = false;
          alog('info', 'idle_prefetch_done', `ch=${ids.chapterId} shared_cached=${cachedCount}/${total}`);
          if (!busy) setBadge(`在线 · 本章已缓 ${cachedCount}/${total}`);
        } else {
          // Remaining segments are currently claimed by sibling tabs; check again shortly
          nextDelay = 2000;
        }
        return;
      }

      const next = { seg: chosenSeg, cnt: cntBySeg.get(chosenSeg) || 0 };
      const doneCnt = Math.min(total, cachedCount + 1);
      const t0 = Date.now();
      let payloadJson = null;

      // Fast-path: if this tab already has it in memory (e.g. previous upload timed out), upload directly without clicking!
      const localList = captured.reviewlists.get(next.seg);
      if (localList && localList[0]) {
        payloadJson = localList[0];
      } else {
        const replay = await replaySegment(next.seg, 'idle');
        payloadJson = replay?.json;
      }
      if (location.pathname !== idleChapter) return;
      if (!payloadJson) {
        const el = findCommentBubble(next.seg);
        if (!el) {
          idleTried.add(next.seg);
          nextDelay = 1000;
          return;
        }
        if (busy || hasCaptcha()) {
          shouldReschedule = false;
          return;
        }
        setBadge(`在线 · 共享预缓 ${doneCnt}/${total} (#${next.seg}:${next.cnt}评)`);
        clickTimes.set(next.seg, t0);
        const res = await prefetchClick(el, next.seg, 'idle', 5500);
        if (res && res.ok && res.json) {
          payloadJson = res.json;
        } else {
          idleFailStreak++;
          idleTried.add(next.seg);
          alog('warn', 'idle_prefetch_miss', `seg=${next.seg} reason=${res ? res.reason : 'none'} streak=${idleFailStreak}`);
          return;
        }
      }

      // AWAIT bridge upload so Chrome's 6-connection pool never backs up and drops prefetch_comment!
      try {
        await api('POST', '/agent/prefetch_comment', {
          worker_id: WORKER_ID,
          book_id: ids.bookId,
          chapter_id: ids.chapterId,
          segment: next.seg,
          payload: payloadJson,
        }, 10000);
        idleFailStreak = 0;
        alog('info', 'idle_prefetch_ok', `seg=${next.seg} cnt=${next.cnt} ms=${Date.now() - t0} prog=${doneCnt}/${total}`);
      } catch (e) {
        alog('warn', 'idle_upload_err', `seg=${next.seg} err=${String(e && e.message || e)}`);
        nextDelay = Math.max(2000, cfg.idleIntervalMs);
      }
    } finally {
      idleInFlight = false;
      if (idleDoneWaiters.length) {
        const ws = idleDoneWaiters.splice(0);
        for (const fn of ws) { try { fn(true); } catch (e) { /* noop */ } }
      }
      if (shouldReschedule && !busy && bridgeConnected && cfg.idlePrefetch && idleFailStreak < 3 && idleDoneForUrl !== captured.url) {
        scheduleIdlePrefetch(nextDelay);
      }
    }
  }

  // ---- step handlers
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
    async chapter(step, jobId) {
      if (!(await waitFor(() => document.querySelector('main p')))) throw new Error('等待正文超时');
      await waitSummary(4500);
      if (!captured.reviewsummary) {
        alog('warn', 'summary_miss', `hooks=${hookStats.xhrOpen}/${hookStats.xhrSend}/${hookStats.fetch}/${hookStats.respProto}/m=${hookStats.matched}`, true);
      }
      const out = { html: html(), reviewsummary: captured.reviewsummary };
      if (step.comment_filter && step.comment_filter.mode !== 'none' && captured.reviewsummary) {
        const segs = pickFilteredSegments(captured.reviewsummary, step.comment_filter);
        out.comments_expected = segs.length;
        out.comments = await captureSegmentsFast(segs, jobId);
      }
      return out;
    },
    async comments(step) {
      if (!(await waitFor(() => document.querySelector('main p')))) throw new Error('等待正文超时');
      if (!captured.reviewsummary && !findCommentBubble(step.segment)) {
        await Promise.race([waitSummary(4500), waitFor(() => findCommentBubble(step.segment), 4500)]);
      }
      const lists = await clickAndCaptureComments(step.segment, step.page || 1);
      return { reviewlists: lists };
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
        `/agent/job?wait=0&worker_id=${encodeURIComponent(WORKER_ID)}&url=${encodeURIComponent(location.href)}`,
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
    if (job.idle) {
      if (job.warm_url && !onTarget(job.warm_url) && !hasCaptcha()) {
        if (job.nav_ok) {
          setBadge('预热当前阅读章…');
          alog('info', 'warm_nav', `to=${job.warm_url}`, true);
          location.href = job.warm_url;
          await sleep(2000);
          return false;
        }
        await sleep(Math.min((job.nav_wait || 1) * 1000, 3000));
        return false;
      }
      if (!idleInFlight) setBadge(cfg.idlePrefetch ? '在线 · 空闲' : '在线 · 空闲 (预抓关)');
      if (!idleInFlight && !idleTimer) scheduleIdlePrefetch(cfg.idleIntervalMs);
      await sleep(document.hidden ? 900 : 450);
      return true;
    }
    if (idleTimer) { clearTimeout(idleTimer); idleTimer = null; }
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
      if (!error && hasCaptcha()) {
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

  alog('info', 'boot', `v0.4.7 rs=${document.readyState} vis=${document.visibilityState || 'na'} idlePrefetch=${cfg.idlePrefetch} order=${cfg.idleOrder} idleMs=${cfg.idleIntervalMs} pageSize=${GM_getValue('prefetch_page_size', 50) || 'original'} hooks=open:${hookState.open}/send:${hookState.send}/fetch:${!!origFetch}/resp:${!!(W.Response && W.Response.prototype)}`, true);
  (async function loop() {
    while (true) {
      try { await tick(); } catch (e) { await sleep(2000); }
    }
  })();
})();
