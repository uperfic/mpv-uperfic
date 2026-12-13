// ==UserScript==
// @name         Bilibili / YouTube / 抖音 → 本地 mpv
// @namespace    uperfic.mpv
// @version      1.4.0
// @description  悬停播放器/视频卡片出现按钮，调用本地 mpv 播放，支持嗅探音视频直链
// @author       uperfic
// @match        https://www.youtube.com/*
// @match        https://youtu.be/*
// @match        https://*.bilibili.com/*
// @match        https://music.youtube.com/*
// @match        https://www.douyin.com/*
// @match        https://*.douyin.com/*
// @match        https://live.douyin.com/*
// @grant        GM_xmlhttpRequest
// @grant        GM_registerMenuCommand
// @connect      127.0.0.1
// @run-at       document-idle
// ==/UserScript==

(function () {
  'use strict';

  const ENDPOINT = 'http://127.0.0.1:8765/play';
  // ⚠ 换成你自己的 token，必须与 `tools/mpv-web/mpv-web.env` 里的 MPV_WEB_TOKEN 一致
  //   生成：python3 -c 'import secrets; print(secrets.token_urlsafe(24))'
  const TOKEN = 'REPLACE_WITH_YOUR_MPV_WEB_TOKEN';
  const MIN_START = 3;
  const HIDE_DELAY = 350;
  const BTN_ID = 'uperfic-mpv-btn';
  const PANEL_ID = 'uperfic-mpv-panel';
  const TOAST_ID = 'uperfic-mpv-toast';
  const SELF_SELECTOR = '#' + BTN_ID + ',#' + PANEL_ID + ',#' + TOAST_ID;

  const CARD_SELECTOR = '[class*="bili-video-card"],[class*="video-page-card"],[class*="video-list-item"],'
    + '.bili-dyn-card-video,.video-card,ytd-rich-item-renderer,ytd-compact-video-renderer,'
    + 'ytd-video-renderer,ytd-grid-video-renderer';

  // YouTube 首页/推荐流的“一格”：封面、信息块、甚至别的视频链接都套在里面，
  // 必须取最外层命中项，否则会分别锚到封面图和标题块上。
  const YT_CARD_TAGS = ['ytd-rich-item-renderer', 'ytd-rich-grid-media', 'yt-lockup-view-model', 'ytd-rich-grid-slim-media'];

  const CARD_MAX_AREA = 900 * 700;
  const VIDEO_LINK_RE = /\/video\/|\/watch|youtu\.be\/|\/shorts\/|bangumi\/play\/|v\.douyin\.com\/|iesdouyin\.com\/share\/video/;

  // 抖音播放器类名是 douyin-player / douyin-player-controls（不是 xgplayer），且视频上盖着 mask，
  // 鼠标事件目标是 mask 或控制层，容器类名必须进来，否则 closest() 到不了 video。
  const PLAYER_SELECTOR = 'video,audio,#bilibili-player,.bpx-player-container,#live-player,'
    + '[class*="live-player"],[class*="player-wrap"],.web-player,#movie_player,.html5-video-player,'
    + 'ytd-player,#sliderVideo,[data-e2e="feed-active-video"],[data-e2e="video-player"],'
    + 'xg-video-container,[class*="douyin-player"],[class*="xgplayer"],.xgplayer,#video-player';

  // 播放器自己的控制层：B 站/YouTube 的候选位靠它避让（挡住操作、且带逐帧动画会跟着重绘）。
  const PLAYER_UI_SELECTOR = '.bpx-player-control-wrap,.bpx-player-progress-wrap,.bpx-player-dm-wrap,'
    + '.bpx-player-top-wrap,.ytp-chrome-bottom,.ytp-chrome-top,[class*="xgplayer-controls"],'
    + '[class*="douyin-player-controls"],.xg-inner-controls,.xgplayer-progress,[data-e2e="video-action"]';
  const UI_PAD = 6;

  const SNIFF_RE = /\.(m3u8|mpd|mp4|flv|webm|mp3|m4a|aac|ogg|opus)(?:[?#]|$)/i;
  // 抖音 CDN 直链大多没有扩展名（形如 /video/tos/cn/...?mime_type=video_mp4），只能按主机判断。
  const DOUYIN_CDN_RE = /(^|\.)(douyinvod\.com|douyinpic\.com|douyinstatic\.com|byteicdn\.com|ibytedtos\.com|bytedance\.com)$/i;

  // 抖音：按钮一律画在目标矩形左上角内侧这么远；B 站/YouTube 仍走候选位 + 卡片右下角。
  const BUTTON_INSET = 8;
  const IS_DOUYIN = /(^|\.)douyin\.com$/i.test(location.hostname);

  const sniffed = [];
  const lastPointer = { x: -1, y: -1 }; // 抖音锚点常是一大片容器，退回“鼠标所在 video”时靠它区分相邻卡片
  let anchorTarget = null;
  let hideTimer = 0;
  let busy = false;

  const isLivePage = () => /(^|\.)live\.bilibili\.com$/.test(location.hostname)
    || /^live\.douyin\.com$/.test(location.hostname);

  const px = (v) => Math.round(v) + 'px';

  function toast(text, ok) {
    let el = document.getElementById(TOAST_ID);
    if (!el) {
      el = document.createElement('div');
      el.id = TOAST_ID;
      el.style.cssText = 'position:fixed;right:24px;bottom:88px;z-index:2147483647;opacity:0;'
        + 'padding:10px 14px;border-radius:8px;max-width:320px;white-space:pre-wrap;'
        + 'font:13px/1.5 system-ui,sans-serif;color:#fff;pointer-events:none;'
        + 'box-shadow:0 6px 24px rgba(0,0,0,.35);transition:opacity .25s';
      document.body.appendChild(el);
    }
    el.textContent = text;
    el.style.background = ok ? 'rgba(22,163,74,.95)' : 'rgba(185,28,28,.95)';
    el.style.opacity = '1';
    clearTimeout(el._timer);
    el._timer = setTimeout(() => { el.style.opacity = '0'; }, 2600);
  }

  /* ---------- 地址归一化 ---------- */

  function canonicalize(raw) {
    let u;
    try { u = new URL(raw, location.href); } catch (_) { return null; }
    if (u.protocol !== 'http:' && u.protocol !== 'https:') return null;
    const host = u.hostname.replace(/^www\./, '');
    const yt = (id) => (id ? 'https://www.youtube.com/watch?v=' + encodeURIComponent(id) : null);
    const seg = (n) => u.pathname.split('/').filter(Boolean)[n];

    if (host === 'youtu.be') return yt(seg(0));
    if (host === 'youtube.com' || host === 'm.youtube.com') {
      if (u.pathname === '/watch') return yt(u.searchParams.get('v'));
      return u.pathname.startsWith('/shorts/') ? yt(seg(1)) : null;
    }
    // 直播间：live.bilibili.com/<房间号>（可带 blanc/blackboard 前缀）。
    if (host === 'live.bilibili.com') {
      const m = u.pathname.match(/^\/((?:blanc\/|blackboard\/)?\d+)\/?$/);
      return m ? 'https://live.bilibili.com/' + m[1] : null;
    }
    if (host === 'bilibili.com' || host === 'm.bilibili.com') {
      const m = u.pathname.match(/^\/(video\/(BV[0-9A-Za-z]+|av\d+)|bangumi\/play\/(ep\d+|ss\d+))/);
      if (!m) return null;
      const p = u.searchParams.get('p');
      return 'https://www.bilibili.com/' + m[1] + (p && /^\d+$/.test(p) ? '?p=' + p : '');
    }
    if (host === 'b23.tv') return 'https://' + u.hostname + u.pathname;
    // 抖音直播 yt-dlp 没有解析器，只能靠嗅探直链；分享短链无法前端解析，原样交给 yt-dlp 跟随。
    if (host === 'live.douyin.com') return null;
    if (host === 'v.douyin.com') {
      const code = u.pathname.replace(/^\/+|\/+$/g, '');
      return code ? 'https://v.douyin.com/' + code + '/' : null;
    }
    if (host === 'douyin.com' || host === 'm.douyin.com' || host === 'iesdouyin.com') {
      const pathId = (u.pathname.match(/\/(?:share\/)?(?:video|note)\/(\d{6,})/) || [])[1];
      const modal = u.searchParams.get('modal_id') || '';
      const id = pathId || (/^\d{6,}$/.test(modal) ? modal : '');
      return id ? 'https://www.douyin.com/video/' + id : null;
    }
    return null;
  }

  function videoTime() {
    const v = document.querySelector('video');
    return v && isFinite(v.currentTime) ? Math.max(0, Math.floor(v.currentTime)) : 0;
  }

  // 抖音推荐流切换视频时 URL 不一定变，活动视频的 vid 写在容器属性上。
  function douyinFeedVideoId() {
    const el = document.querySelector('[data-e2e="feed-active-video"]');
    const raw = el ? el.getAttribute('data-e2e-vid') || el.getAttribute('data-e2e-video-id') || '' : '';
    return /^\d{6,}$/.test(raw) ? raw : '';
  }

  function pageTarget() {
    let url = canonicalize(location.href);
    if (!url && /(^|\.)douyin\.com$/.test(location.hostname) && !isLivePage()) {
      const id = douyinFeedVideoId();
      if (id) url = 'https://www.douyin.com/video/' + id;
    }
    if (!url) return null;
    // 直播没有“进度”，发 --start 会让 mpv/yt-dlp 处理直播流出错。
    const start = isLivePage() ? 0 : videoTime();
    return { url, start: start >= MIN_START ? start : 0 };
  }

  function mediaSrc(el) {
    if (!el) return null;
    const nodes = el.matches && el.matches('video, audio')
      ? [el, ...el.querySelectorAll('video, audio, source')]
      : [...el.querySelectorAll('video, audio, source')];
    for (const n of nodes) {
      const src = n.currentSrc || n.src || n.getAttribute('src') || '';
      if (/^https?:/i.test(src)) return src;
    }
    return null;
  }

  // 鼠标所在（或最近的祖先）链接指向的视频地址；不在链接区域时返回 null。
  function linkUrlNear(node, root) {
    const a = node.closest('a[href]');
    if (!a || !root.contains(a)) return null;
    const href = a.getAttribute('href') || a.href || '';
    return VIDEO_LINK_RE.test(href) ? canonicalize(href) : null;
  }

  function cardUrl(card) {
    const links = card.querySelectorAll('a[href*="/video/"],a[href*="/bangumi/play/"],a[href*="/watch"],'
      + 'a[href*="youtu.be/"],a[href*="v.douyin.com"],a[href*="douyin.com/video/"]');
    for (const a of links) {
      const url = canonicalize(a.getAttribute('href') || a.href);
      if (url) return url;
    }
    return null;
  }

  function embedUrl(frame) {
    try {
      const u = new URL(frame.getAttribute('src') || frame.src || '', location.href);
      const host = u.hostname.replace(/^www\./, '');
      if (host === 'youtube.com' || host === 'youtube-nocookie.com') {
        const m = u.pathname.match(/^\/embed\/([0-9A-Za-z_-]+)/);
        if (m) return 'https://www.youtube.com/watch?v=' + m[1];
      }
      if (host === 'player.bilibili.com') {
        const bv = u.searchParams.get('bvid');
        const av = u.searchParams.get('aid');
        if (bv) return 'https://www.bilibili.com/video/' + bv;
        if (av) return 'https://www.bilibili.com/video/av' + av;
      }
    } catch (_) { /* 忽略 */ }
    return null;
  }

  /* ---------- 直链嗅探 ---------- */

  function sniffWorthy(url) {
    if (SNIFF_RE.test(url)) return true;
    if (!IS_DOUYIN) return false;
    try {
      const u = new URL(url);
      return DOUYIN_CDN_RE.test(u.hostname)
        && !/\.(js|css|json|png|jpe?g|webp|gif|svg|ico|woff2?)([?#]|$)/i.test(u.pathname);
    } catch (_) { return false; }
  }

  // 抖音播放器下发的直链要带 referer；yt-dlp 的 Douyin 解析器要求新鲜 cookie，页面地址大概率失败。
  function douyinDirect(scope) {
    const src = mediaSrc(scope);
    if (src) return src;
    const cdn = sniffed.filter((s) => {
      try { return DOUYIN_CDN_RE.test(new URL(s.url).hostname); } catch (_) { return false; }
    });
    // 整段 mp4 > 其它 > m3u8/mpd；MSE 下的 .m4s 分片单独交给 mpv 播不了，放最后。
    const weight = (s) => (/\.m4s([?#]|$)|\/seg-?\d+\./i.test(s.url) ? 0
      : /mime_type=video_mp4|\.mp4([?#]|$)/i.test(s.url) ? 3
        : /\.(m3u8|mpd)([?#]|$)/i.test(s.url) ? 1 : 2);
    cdn.sort((a, b) => weight(b) - weight(a) || b.size - a.size);
    return cdn.length ? cdn[0].url : null;
  }

  function addSniff(url, size) {
    if (!url || !/^https?:/i.test(url) || !sniffWorthy(url)) return;
    const hit = sniffed.find((s) => s.url === url);
    if (hit) {
      hit.size = Math.max(hit.size, size || 0);
      hit.ts = Date.now();
      return;
    }
    sniffed.unshift({ url, size: size || 0, ts: Date.now() });
    if (sniffed.length > 40) sniffed.pop();
  }

  function collectSniffed() {
    try {
      for (const e of performance.getEntriesByType('resource')) {
        addSniff(e.name, e.transferSize || e.encodedBodySize || 0);
      }
    } catch (_) { /* 忽略 */ }
  }

  collectSniffed();
  try {
    new PerformanceObserver((list) => {
      for (const e of list.getEntries()) addSniff(e.name, e.transferSize || 0);
    }).observe({ type: 'resource', buffered: true });
  } catch (_) { collectSniffed(); }

  function bestSniff() {
    const rank = (u) => (/\.(m3u8|mpd)(\?|#|$)/i.test(u) ? 2 : 1);
    return sniffed.slice().sort((a, b) => rank(b.url) - rank(a.url) || b.size - a.size)[0] || null;
  }

  /* ---------- 悬停目标判定 ---------- */

  function ytCardFor(node) {
    let el = node;
    let best = null;
    for (let i = 0; i < 12 && el && el !== document.body; i++) {
      if (el.matches && YT_CARD_TAGS.some((t) => el.matches(t))) best = el;
      el = el.parentElement;
    }
    return best;
  }

  // 按“去重后的视频地址数”判定：卡片常把封面和标题都做成 <a>，指向同一集不算多条。
  function countVideoLinks(root) {
    const urls = new Set();
    for (const a of root.querySelectorAll('a[href]')) {
      if (!VIDEO_LINK_RE.test(a.getAttribute('href') || '')) continue;
      const url = canonicalize(a.getAttribute('href') || '');
      if (!url) continue;
      urls.add(url);
      if (urls.size > 1) return 2;
    }
    return urls.size;
  }

  function genericCard(node) {
    const link = node.closest('a[href]');
    if (!link || link.closest(SELF_SELECTOR) || link.closest(PLAYER_SELECTOR)) return null;
    const url = canonicalize(link.getAttribute('href') || link.href);
    if (!url) return null;
    // 向上爬，取最后一个仍只含单个视频链接、且面积像卡片的祖先。
    let el = link;
    let best = null;
    for (let i = 0; i < 6 && el && el !== document.body; i++) {
      if (countVideoLinks(el) > 1) break;
      const r = el.getBoundingClientRect();
      const area = r.width * r.height;
      if (r.width >= 120 && r.height >= 60 && area <= CARD_MAX_AREA) best = el;
      el = el.parentElement;
    }
    return best ? { el: best, url, start: 0, kind: 'card' } : null;
  }

  function targetFor(node) {
    if (!node || node.nodeType !== 1) return null;

    // YouTube：整格锚定，URL 取鼠标所在链接（不在链接上时取格内第一个视频链接）。
    const ytItem = ytCardFor(node);
    if (ytItem) {
      const url = linkUrlNear(node, ytItem) || cardUrl(ytItem);
      if (url) return { el: ytItem, url, start: 0, kind: 'card' };
    }

    const card = node.closest(CARD_SELECTOR);
    if (card) {
      // 某些容器（如 .video-page-card 列表外壳）会同时含多条视频链接，交给通用判定。
      const url = countVideoLinks(card) <= 1 ? cardUrl(card) : null;
      if (url) return { el: card, url, start: 0, kind: 'card' };
    }

    // 播放器优先于通用卡片判定，避免把标题链接当成卡片。
    const player = node.closest(PLAYER_SELECTOR);
    if (player) {
      if (IS_DOUYIN && !isLivePage()) {
        const direct = douyinDirect(player);
        if (direct) return { el: player, url: direct, start: 0, kind: 'media' };
      }
      const page = pageTarget();
      if (page) return { el: player, url: page.url, start: page.start, kind: 'player' };
      const direct = mediaSrc(player) || mediaSrc(document.querySelector('video, audio')) || (bestSniff() || {}).url;
      if (direct) return { el: player, url: direct, start: 0, kind: 'media' };
    }

    const frame = node.closest('iframe');
    if (frame) {
      const url = embedUrl(frame);
      if (url) return { el: frame, url, start: 0, kind: 'embed' };
    }

    return genericCard(node);
  }

  /* ---------- 按钮与面板 ---------- */

  // 页面后来注入的元素（播放器控件、弹窗、全屏层）能盖住 z-index 最高的普通元素；
  // 用 Popover API 进 top layer 才盖不住。
  const TOP_LAYER_OK = typeof HTMLElement !== 'undefined'
    && typeof HTMLElement.prototype.showPopover === 'function';

  function topLayer(el, on) {
    if (!TOP_LAYER_OK) return;
    try {
      const open = el.matches(':popover-open');
      if (on && !open) el.showPopover();
      else if (!on && open) el.hidePopover();
    } catch (_) { /* 元素未连接等，静默退回普通 z-index */ }
  }

  function hideElement(el) {
    el.style.opacity = '0';
    el.style.display = 'none';
    topLayer(el, false);
  }

  function ensureButton() {
    let btn = document.getElementById(BTN_ID);
    if (btn) return btn;

    btn = document.createElement('button');
    btn.id = BTN_ID;
    btn.type = 'button';
    btn.textContent = '使用mpv播放';
    btn.title = '用本地 mpv 播放（Alt+M，右键选择资源）';
    // 不用 backdrop-filter：盖在视频上会逐帧重采样 backdrop，整块跟着重绘。
    btn.style.cssText = 'position:fixed;inset:auto;right:auto;bottom:auto;margin:0;'
      + 'z-index:2147483647;display:none;height:34px;padding:0 14px;border:0;border-radius:17px;'
      + 'background:rgba(31,41,55,.92);color:#fff;font:600 13px/1 system-ui,sans-serif;'
      + 'cursor:pointer;white-space:nowrap;box-shadow:0 6px 20px rgba(0,0,0,.35);'
      + 'align-items:center;justify-content:center;opacity:0;transition:opacity .15s,transform .15s';
    if (TOP_LAYER_OK) btn.setAttribute('popover', 'manual');

    btn.addEventListener('mouseenter', () => {
      clearTimeout(hideTimer);
      btn.style.transform = 'scale(1.08)';
    });
    btn.addEventListener('mouseleave', () => {
      btn.style.transform = 'scale(1)';
      scheduleHide();
    });
    btn.addEventListener('click', (e) => {
      e.preventDefault();
      e.stopPropagation();
      playInMpv(anchorTarget);
    });
    btn.addEventListener('contextmenu', (e) => {
      e.preventDefault();
      e.stopPropagation();
      openChooser();
    });

    document.body.appendChild(btn);
    return btn;
  }

  function playerUiRects() {
    const vw = window.innerWidth;
    const vh = window.innerHeight;
    const out = [];
    document.querySelectorAll(PLAYER_UI_SELECTOR).forEach((el) => {
      const s = getComputedStyle(el);
      if (s.display === 'none' || s.visibility === 'hidden' || Number(s.opacity) === 0) return;
      const b = el.getBoundingClientRect();
      if (b.width < 2 || b.height < 2) return;
      if (b.bottom < 0 || b.top > vh || b.right < 0 || b.left > vw) return;
      out.push(b);
    });
    return out;
  }

  const hitsRect = (l, t, w, h, b, pad) => l < b.right + pad && l + w > b.left - pad
    && t < b.bottom + pad && t + h > b.top - pad;

  // 按钮中心压到链接/按钮上时换个位置（宽屏模式下播放器上方正好是 UP 主信息条）。
  function centerBlocked(l, t, w, h) {
    const stack = document.elementsFromPoint(Math.round(l + w / 2), Math.round(t + h / 2));
    for (const el of stack) {
      if (!el || el === document.body || el === document.documentElement) return false;
      if (el.closest(SELF_SELECTOR)) continue;
      if (el.tagName === 'VIDEO' || el.tagName === 'CANVAS') return false;
      if (el.closest('a,button,[role="button"],input,select,textarea')) return true;
    }
    return false;
  }

  // 卡片：按钮贴右下角内侧（信息行右侧空白），严格限制在卡片矩形内，不会压到相邻卡片。
  function cardInnerPos(r, w, h, m) {
    const pad = Math.min(m, Math.max(3, Math.round(Math.min(r.width, r.height) * 0.05)));
    if (w + pad * 2 > r.width || h + pad * 2 > r.height) return null;
    return { l: r.right - w - pad, t: r.bottom - h - pad };
  }

  // 抖音：悬停命中的锚点常是比视频大得多的容器（详情页 mask 铺满视口、推荐流轮播容器横跨相邻视频），
  // 直接用它的 rect 会让按钮飞到卡片外。锚点只当定位范围，落点取其中**最小的可见媒体盒**。
  function douyinBox(el, r, vw, vh) {
    if (el.tagName === 'VIDEO' || el.tagName === 'AUDIO') return r;

    const area = (b) => b.width * b.height;
    const visible = (b) => b && b.width >= 16 && b.height >= 16
      && b.right > 0 && b.left < vw && b.bottom > 0 && b.top < vh;
    const holdsPointer = (b) => lastPointer.x >= b.left && lastPointer.x <= b.right
      && lastPointer.y >= b.top && lastPointer.y <= b.bottom;
    // 鼠标所在的那个盒子优先（相邻卡片也可见时靠它分清楚），再按面积最小（最贴内容的那层）。
    const pick = (list) => {
      const hit = list.filter(holdsPointer);
      const pool = hit.length ? hit : list;
      return pool.slice().sort((a, b) => area(a) - area(b))[0];
    };

    const cands = [];
    const push = (node) => {
      if (!node || node === el || typeof node.getBoundingClientRect !== 'function') return;
      const b = node.getBoundingClientRect();
      if (visible(b)) cands.push(b);
    };
    push(el.querySelector && el.querySelector('video'));
    push(el.querySelector && el.querySelector('audio'));
    const host = el.closest && el.closest('.douyin-player,[class*="douyin-player"],[class*="xgplayer"],'
      + '[data-e2e="feed-active-video"],[data-e2e="video-player"]');
    if (host) {
      push(host.querySelector && host.querySelector('video'));
      push(host.querySelector && host.querySelector('audio'));
      push(host);
    }

    // 只收“真的在锚点范围内”的候选（防止拿到页面别处的 video），再取面积最小的那个。
    const inside = cands.filter((b) => area(b) <= area(r) * 1.05 + 1);
    if (inside.length) return pick(inside);

    // 锚点自己不带 video（外面套了跨列 wrapper）时，退到全页可见 video 里与锚点相交的那个。
    const loose = [];
    for (const v of document.querySelectorAll('video, audio')) {
      const b = v.getBoundingClientRect();
      if (!visible(b)) continue;
      const ox = Math.min(b.right, r.right) - Math.max(b.left, r.left);
      const oy = Math.min(b.bottom, r.bottom) - Math.max(b.top, r.top);
      if (ox <= 0 || oy <= 0 || ox * oy < area(b) * 0.25) continue;
      loose.push(b);
    }
    return loose.length ? pick(loose) : r;
  }

  // html/body 带 transform/filter/contain 或 CSS zoom 时，fixed 的包含块不再是视口、坐标也不再是 1:1。
  function unstableFixedBlock() {
    return [document.documentElement, document.body].some((el) => {
      if (!el) return false;
      const cs = getComputedStyle(el);
      const z = parseFloat(cs.zoom);
      return (Number.isFinite(z) && z !== 1) || cs.transform !== 'none' || cs.filter !== 'none'
        || cs.perspective !== 'none' || cs.backdropFilter !== 'none'
        || /paint|layout|strict|content/.test(cs.contain || '');
    });
  }

  // 抖音专用：左上角内侧 BUTTON_INSET（卡片太窄/太矮先收进矩形），再夹进视口。
  // 带变换时写完量一次，把“实测 ↔ 目标”的差值按缩放比 s 补回去；无变换且矩形安全时跳过测量。
  function placeDouyinButton(btn, r, w, h, vw, vh) {
    const into = (v, lo, hi, size) => (hi - lo >= size ? Math.min(v, hi - size) : v);
    const wantL = Math.max(BUTTON_INSET, Math.min(vw - w - BUTTON_INSET, into(r.left + BUTTON_INSET, r.left, r.right, w)));
    const wantT = Math.max(BUTTON_INSET, Math.min(vh - h - BUTTON_INSET, into(r.top + BUTTON_INSET, r.top, r.bottom, h)));

    let l = wantL;
    let t = wantT;
    const apply = () => {
      btn.style.left = px(l);
      btn.style.top = px(t);
    };
    apply();

    const safe = r.left >= BUTTON_INSET && r.top >= BUTTON_INSET
      && r.right <= vw - BUTTON_INSET && r.bottom <= vh - BUTTON_INSET;
    if (safe && !unstableFixedBlock()) return;

    // 纯平移/缩放一步到位，留 3 次兜浮点与多级变换。
    for (let i = 0; i < 3; i++) {
      const got = btn.getBoundingClientRect();
      const dl = (wantL - got.left) / (got.width > 0 ? got.width / w : 1);
      const dt = (wantT - got.top) / (got.height > 0 ? got.height / h : 1);
      if (Math.abs(dl) < 0.5 && Math.abs(dt) < 0.5) break;
      l += dl;
      t += dt;
      apply();
    }

    // 兜底：实测矩形仍出界（浮点/变换误差）时按差值拉回视口。
    const fit = btn.getBoundingClientRect();
    const fx = fit.width > 0 ? fit.width / w : 1;
    const fy = fit.height > 0 ? fit.height / h : 1;
    if (fit.left < BUTTON_INSET - 0.5) l += (BUTTON_INSET - fit.left) / fx;
    else if (fit.right > vw - BUTTON_INSET + 0.5) l -= (fit.right - vw + BUTTON_INSET) / fx;
    if (fit.top < BUTTON_INSET - 0.5) t += (BUTTON_INSET - fit.top) / fy;
    else if (fit.bottom > vh - BUTTON_INSET + 0.5) t -= (fit.bottom - vh + BUTTON_INSET) / fy;
    apply();
  }

  function placeButton(btn) {
    if (!anchorTarget) return;
    topLayer(btn, true);
    btn.style.display = 'flex';
    const w = btn.offsetWidth;
    const h = btn.offsetHeight;
    const r = anchorTarget.el.getBoundingClientRect();
    const m = 8;
    const vw = window.innerWidth;
    const vh = window.innerHeight;

    if (r.bottom <= 0 || r.top >= vh || r.right <= 0 || r.left >= vw) {
      hideElement(btn);
      return;
    }

    // 抖音只有一条位置规则：左上角内侧 8px（不压控制栏 —— 控制栏都在底部/顶部中部）。
    if (IS_DOUYIN) {
      const box = douyinBox(anchorTarget.el, r, vw, vh);
      // 卡片比按钮还小（窄条/缩略图）时索性不画，也不画到卡片外面。
      if (box.width < w || box.height < h) {
        hideElement(btn);
        return;
      }
      placeDouyinButton(btn, box, w, h, vw, vh);
      return;
    }

    const fits = (l, t) => l >= m && t >= m && l + w <= vw - m && t + h <= vh - m;
    const clampX = (l) => Math.max(m, Math.min(vw - w - m, l));
    const clampVp = (p) => ({ l: clampX(p.l), t: Math.max(m, Math.min(vh - h - m, p.t)) });

    if (anchorTarget.kind === 'card') {
      const inner = cardInnerPos(r, w, h, m);
      // 卡片被视口裁掉一部分时把按钮拉回视口内，仍落在卡片矩形里面。
      if (inner) {
        const pos = clampVp(inner);
        btn.style.left = px(pos.l);
        btn.style.top = px(pos.t);
        return;
      }
    }

    const ui = playerUiRects();
    const clear = (l, t) => !ui.some((b) => hitsRect(l, t, w, h, b, UI_PAD));
    // 控制栏高度随悬停变化，底部候选位取“控制栏上沿”，避免栏出现/消失时按钮跳动。
    const uiTop = ui.filter((b) => b.top > r.top && b.top < r.bottom && b.right > r.left && b.left < r.right)
      .reduce((acc, b) => Math.min(acc, b.top), Infinity);
    const aboveUi = uiTop === Infinity ? r.bottom - h : Math.min(r.bottom - h, uiTop - h - m);

    const candidates = [
      { l: r.right + m, t: r.bottom - h },
      { l: clampX(r.right - w - m), t: aboveUi },
      { l: r.right + m, t: r.top + m },
      { l: clampX(r.right - w), t: r.bottom + m },
      { l: clampX(r.right - w), t: r.top - h - m },
      { l: r.left - w - m, t: r.bottom - h },
      { l: clampX(r.left + m), t: r.top + m },
    ];
    // 播放器铺满视口时（全屏）外部候选位全放不下，退到内部四角，优先避开控制栏与页面控件。
    const innerFallback = () => {
      const cands = [
        { l: r.left + m, t: r.top + m },
        { l: r.right - w - m, t: r.top + m },
        { l: r.left + m, t: r.bottom - h - m },
        { l: r.right - w - m, t: r.bottom - h - m },
      ].map(clampVp);
      return cands.find((p) => clear(p.l, p.t) && !centerBlocked(p.l, p.t, w, h))
        || cands.find((p) => clear(p.l, p.t))
        || { l: vw - w - m, t: vh - h - m };
    };

    const pos = candidates.find((c) => fits(c.l, c.t) && clear(c.l, c.t) && !centerBlocked(c.l, c.t, w, h))
      || candidates.find((c) => fits(c.l, c.t) && clear(c.l, c.t))
      || innerFallback();

    btn.style.left = px(pos.l);
    btn.style.top = px(pos.t);
  }

  function showFor(target) {
    clearTimeout(hideTimer);
    const btn = ensureButton();
    if (anchorTarget && anchorTarget.el === target.el && btn.style.display === 'flex') {
      anchorTarget = target;
      // 同一格里换到另一个链接时同步 tooltip，否则还显示上一个视频地址。
      if (target.kind === 'card' && btn.title !== target.url) btn.title = target.url;
      return;
    }
    anchorTarget = target;
    placeButton(btn);
    btn.style.opacity = '1';
    btn.title = target.kind === 'card' ? target.url : '用本地 mpv 播放（Alt+M，右键选择资源）';
  }

  function scheduleHide(delay) {
    clearTimeout(hideTimer);
    hideTimer = setTimeout(() => {
      const btn = document.getElementById(BTN_ID);
      if (btn) hideElement(btn);
      anchorTarget = null;
    }, delay || HIDE_DELAY);
  }

  function shortUrl(u) {
    try {
      const x = new URL(u);
      return x.hostname.replace(/^www\./, '') + ' / ' + (x.pathname.split('/').pop() || x.hostname).slice(0, 34);
    } catch (_) { return String(u).slice(0, 60); }
  }

  function closeChooser() {
    const p = document.getElementById(PANEL_ID);
    if (!p) return;
    topLayer(p, false);
    p.remove();
  }

  function openChooser() {
    closeChooser();
    const items = [];
    const seen = new Set();
    const push = (label, target) => {
      if (!target || !target.url || seen.has(target.url)) return;
      seen.add(target.url);
      items.push({ label, target });
    };

    const page = pageTarget();
    if (page) push('当前页面（推荐）', { url: page.url, start: page.start, kind: 'page' });
    const media = mediaSrc(document.querySelector('video, audio'));
    if (media) push('页面媒体直链', { url: media, start: 0, kind: 'media' });
    for (const s of sniffed.slice(0, 12)) push(shortUrl(s.url), { url: s.url, start: 0, kind: 'media' });

    const panel = document.createElement('div');
    panel.id = PANEL_ID;
    panel.style.cssText = 'position:fixed;inset:auto;left:auto;top:auto;right:24px;bottom:80px;margin:0;'
      + 'z-index:2147483647;width:340px;max-height:300px;overflow:auto;padding:6px;'
      + 'background:rgba(17,24,39,.97);border-radius:10px;color:#e5e7eb;'
      + 'display:flex;flex-direction:column;gap:2px;font:12px/1.4 system-ui,sans-serif;'
      + 'box-shadow:0 10px 30px rgba(0,0,0,.45)';

    if (!items.length) {
      panel.textContent = '没有嗅探到可播放的资源';
      panel.style.padding = '12px';
    } else {
      for (const it of items) {
        const row = document.createElement('button');
        row.type = 'button';
        row.textContent = it.label;
        row.title = it.target.url;
        row.style.cssText = 'text-align:left;background:transparent;color:inherit;border:0;font:inherit;'
          + 'padding:8px 10px;border-radius:6px;cursor:pointer;white-space:nowrap;'
          + 'overflow:hidden;text-overflow:ellipsis';
        row.addEventListener('mouseenter', () => { row.style.background = 'rgba(55,65,81,.9)'; });
        row.addEventListener('mouseleave', () => { row.style.background = 'transparent'; });
        row.addEventListener('click', () => {
          closeChooser();
          playInMpv(it.target);
        });
        panel.appendChild(row);
      }
    }

    if (TOP_LAYER_OK) panel.setAttribute('popover', 'manual');
    document.body.appendChild(panel);
    topLayer(panel, true);
    setTimeout(() => {
      const onDown = (e) => {
        if (panel.contains(e.target)) return;
        closeChooser();
        document.removeEventListener('mousedown', onDown, true);
      };
      document.addEventListener('mousedown', onDown, true);
    }, 0);
  }

  /* ---------- 发送 ---------- */

  function send(payload) {
    const body = JSON.stringify(payload);
    const headers = { 'Content-Type': 'application/json' };
    if (TOKEN) headers['X-Mpv-Token'] = TOKEN;
    const check = (ok, text) => (ok ? Promise.resolve() : Promise.reject(new Error(text)));

    if (typeof GM_xmlhttpRequest === 'function') {
      return new Promise((resolve, reject) => {
        GM_xmlhttpRequest({
          method: 'POST',
          url: ENDPOINT,
          headers,
          data: body,
          timeout: 8000,
          onload: (r) => check(r.status >= 200 && r.status < 300, 'HTTP ' + r.status + ': ' + (r.responseText || ''))
            .then(resolve, reject),
          onerror: () => reject(new Error('连接失败')),
          ontimeout: () => reject(new Error('请求超时')),
        });
      });
    }
    return fetch(ENDPOINT, { method: 'POST', headers, body, mode: 'cors' })
      .then((r) => check(r.ok, 'HTTP ' + r.status));
  }

  async function playInMpv(target) {
    if (busy) return;
    // start 用悬停时算好的值：点击时再取 videoTime() 会把直播的播放时长当成进度。
    const payload = target && target.url
      ? { url: target.url, start: target.start || 0 }
      : pageTarget();
    if (!payload) {
      toast('没有找到可播放的视频地址', false);
      return;
    }
    if (target && target.kind === 'media') {
      payload.referer = location.href;
      payload.user_agent = navigator.userAgent;
    }
    if (payload.start < MIN_START) payload.start = 0;

    busy = true;
    const btn = document.getElementById(BTN_ID);
    if (btn) btn.style.opacity = '.5';

    try {
      await send(payload);
      toast('已发送到 mpv' + (payload.start ? '（从 ' + payload.start + 's 开始）' : ''), true);
    } catch (err) {
      const hint = String((err && err.message) || err);
      let advice = '确认本地接收器已启动：systemctl --user status mpv-web';
      if (/\b403\b/.test(hint)) advice = 'token 不匹配：脚本里的 TOKEN 要与接收器的 MPV_WEB_TOKEN 一致';
      else if (/\b4\d\d\b/.test(hint)) advice = '请求被接收器拒绝：检查地址域名是否在白名单内';
      toast('调用失败：' + hint + '\n' + advice, false);
    } finally {
      setTimeout(() => {
        busy = false;
        if (btn) btn.style.opacity = '1';
      }, 800);
    }
  }

  /* ---------- 事件 ---------- */

  document.addEventListener('mouseover', (e) => {
    const btn = document.getElementById(BTN_ID);
    if (btn && btn.contains(e.target)) {
      clearTimeout(hideTimer);
      return;
    }
    const target = targetFor(e.target);
    if (target) showFor(target);
    else {
      clearTimeout(hideTimer);
      scheduleHide();
    }
  }, true);

  document.addEventListener('mouseout', (e) => {
    if (!anchorTarget || !anchorTarget.el.contains(e.target)) return;
    const next = e.relatedTarget;
    const btn = document.getElementById(BTN_ID);
    if (next && (anchorTarget.el.contains(next) || (btn && btn.contains(next)))) return;
    scheduleHide();
  }, true);

  window.addEventListener('mousemove', (e) => {
    lastPointer.x = e.clientX;
    lastPointer.y = e.clientY;
  }, { capture: true, passive: true });

  const reposition = () => {
    const btn = document.getElementById(BTN_ID);
    if (btn && anchorTarget && btn.style.display === 'flex') placeButton(btn);
  };
  window.addEventListener('scroll', reposition, { passive: true });
  window.addEventListener('resize', reposition);

  window.addEventListener('keydown', (e) => {
    if (e.key === 'Escape') {
      closeChooser();
      return;
    }
    if (e.altKey && !e.ctrlKey && !e.metaKey && (e.key === 'm' || e.key === 'M')) {
      e.preventDefault();
      playInMpv(anchorTarget);
    }
  });

  try {
    if (typeof GM_registerMenuCommand === 'function') {
      GM_registerMenuCommand('mpv：选择音视频资源…', openChooser);
    }
  } catch (_) { /* 不支持菜单命令时忽略 */ }
})();
