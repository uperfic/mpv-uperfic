// 模拟 Tampermonkey 的 GM_* API（仅测试用）。
// 记录所有调用，便于断言。
(() => {
  window.__gmLog = [];
  const realFetch = window.fetch.bind(window);

  window.GM_xmlhttpRequest = function (opts) {
    window.__gmLog.push({ type: 'GM_xmlhttpRequest', url: opts.url, headers: opts.headers });
    const ctl = new AbortController();
    const timer = setTimeout(() => ctl.abort(), opts.timeout || 8000);
    realFetch(opts.url, {
      method: opts.method || 'GET',
      headers: opts.headers,
      body: opts.data,
      signal: ctl.signal,
    }).then(async (r) => {
      const text = await r.text();
      opts.onload && opts.onload({ status: r.status, responseText: text });
    }).catch(() => {
      opts.onerror && opts.onerror(new Error('network'));
    }).finally(() => clearTimeout(timer));
  };

  window.__gmMenus = [];
  window.GM_registerMenuCommand = function (label, fn) {
    window.__gmMenus.push({ label, fn });
  };
})();
