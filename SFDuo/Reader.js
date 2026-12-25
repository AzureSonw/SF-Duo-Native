// Isolated WKContentWorld. Only inspect text already visible on official chapter pages.
(() => {
  'use strict';
  const { hostname, pathname, protocol } = location;
  if (protocol !== 'https:' || !['m.sfacg.com', 'book.sfacg.com'].includes(hostname)
      || !/^\/(c\/\d+|vip\/c\/\d+|Novel\/\d+\/\d+\/\d+)\/?$/i.test(pathname)) return;
  const key = 'sf-duo-native-v1:';
  function setting(name) {
    try { return JSON.parse(localStorage.getItem(key + name)); } catch { return null; }
  }
  function visible(node) {
    if (!node.getClientRects().length || !node.checkVisibility({opacityProperty:true,visibilityProperty:true})) return false;
    const r = node.getBoundingClientRect();
    return r.height > 0 && r.width > 0 && r.right > 0 && r.left < document.documentElement.clientWidth;
  }
  const anyVisible = selector => Array.from(document.querySelectorAll(selector)).some(visible);
  function link(re) {
    for (const a of document.links) {
      if (a.protocol !== 'https:' || !['m.sfacg.com','book.sfacg.com'].includes(a.hostname) || !visible(a)) continue;
      if (re.test(a.textContent.trim().replace(/\s/g,'')) || re.test(a.pathname)) return a.origin + a.pathname;
    }
    return '';
  }
  // SF shows paid chapters and illustrations as pictures.
  const pictures = () => Array.from(document.querySelectorAll('.yuedu.Content_Frame img, #ChapterBody img')).filter(visible);
  const page = () => ({
    bookTitle: document.title.split(' - ')[0] || '',
    title: document.title.split(' - ')[1] || document.querySelector('h1')?.innerText || '正文',
    prev: link(/^上一章$/), next: link(/^下一章$/),
    catalog: link(/^(目录|\/i\/\d+\/?|\/Novel\/\d+\/MainIndex\/?)$/i),
    book: link(/^\/(b|Novel)\/\d+\/?$/i)
  });
  let previous = '', scheduled = false;
  function read() {
    scheduled = false;
    const blocked = anyVisible('.pay-section,#orderSingle,.yuedu a[href*="login" i],#ChapterBody a[href*="login" i],#slider,.pay-box,.subscribe-box,[aria-modal="true"]');
    // Sign-in and purchase prompts mean this session may not read the chapter.
    const denied = anyVisible('.pay-section,#orderSingle,.yuedu a[href*="login" i],#ChapterBody a[href*="login" i],.pay-box,.subscribe-box');
    // Downloads stop here: only the reader may answer SF's slider check.
    const verify = anyVisible('#slider');
    const candidates = blocked ? [] : Array.from(document.querySelectorAll('.yuedu.Content_Frame > div, #ChapterBody'))
      .filter(visible).map(root => Array.from(root.querySelectorAll('p')).filter(visible)
        .map(p=>p.innerText.trim()).filter(Boolean)).sort((a,b)=>b.length-a.length);
    const paragraphs = candidates[0] || [];
    const readable = paragraphs.length >= 2 && paragraphs.join('').length >= 40;
    const data = readable ? {
      ...page(), paragraphs,
      font: setting('font'), dark: setting('dark'), mode: setting('mode'),
      fraction: setting('progress:' + hostname + pathname.replace(/\/$/, ''))
    } : null;
    const image = !data && !blocked && pictures().length > 0;
    const about = image ? page() : null;
    const signature = JSON.stringify([data,denied,verify,image,about]);
    if (signature === previous) return;
    previous = signature;
    window.webkit.messageHandlers.chapter.postMessage({path:pathname,data,denied,verify,image,about});
  }
  // Copies the pictures the page is showing, in strips, without asking SF for them again.
  globalThis.chapterPictures = async () => {
    const result = [];
    for (const image of pictures()) {
      const until = Date.now() + 12000;
      while (!image.complete && Date.now() < until) await new Promise(done => setTimeout(done, 200));
      const width = image.naturalWidth, height = image.naturalHeight;
      const item = {width, height, shown: Math.round(image.getBoundingClientRect().width), source: image.currentSrc || image.src, strips: []};
      // Skip icons, and stop at pictures that did not load.
      if (width && height && (width < 100 || height < 100)) continue;
      result.push(item);
      if (!width || !height) { item.error = 'not loaded'; continue; }
      try {
        const canvas = document.createElement('canvas');
        const context = canvas.getContext('2d');
        for (let top = 0; top < height; top += 2000) {
          canvas.width = width;
          canvas.height = Math.min(2000, height - top);
          context.drawImage(image, 0, -top);
          item.strips.push(canvas.toDataURL('image/png').split(',')[1] || '');
        }
      } catch (error) { item.strips = []; item.error = error.name; }
    }
    return result;
  };
  function schedule() {
    if (scheduled) return;
    scheduled = true;
    // Animation frames stop while the app is in the background.
    if (document.hidden) setTimeout(read, 0); else requestAnimationFrame(read);
  }
  const observer = new MutationObserver(schedule);
  function connect() {
    observer.observe(document.documentElement,{childList:true,subtree:true,characterData:true,attributes:true,
      attributeFilter:['hidden','class','style','aria-hidden','href']});
    previous = '';
    schedule();
  }
  connect();
  addEventListener('pageshow',connect);
  addEventListener('pagehide',()=>observer.disconnect());
  addEventListener('load',schedule);
  addEventListener('resize',schedule);
  document.addEventListener('visibilitychange',()=>{ scheduled = false; schedule(); });
  document.fonts.ready.then(schedule);
  globalThis.recheckChapter = () => { previous = ''; schedule(); };
})();

