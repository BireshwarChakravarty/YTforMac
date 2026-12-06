import Foundation

/// JavaScript injected into the two YouTube web views.
///
/// Everything lives in raw string literals so the app stays a single,
/// resource-free executable. The scripts talk to Swift exclusively through
/// `window.webkit.messageHandlers.encore.postMessage({...})`.
enum Scripts {

    // MARK: - Shared

    /// Makes YouTube believe the page is always visible so it never throttles,
    /// pauses or degrades playback when the window is hidden or closed.
    static let visibilitySpoof = #"""
    (() => {
      try {
        const def = (obj, key, value) =>
          Object.defineProperty(obj, key, { configurable: true, get: () => value });
        def(Document.prototype, 'hidden', false);
        def(Document.prototype, 'webkitHidden', false);
        def(Document.prototype, 'visibilityState', 'visible');
        def(Document.prototype, 'webkitVisibilityState', 'visible');
        Document.prototype.hasFocus = () => true;
        const swallow = (e) => e.stopImmediatePropagation();
        document.addEventListener('visibilitychange', swallow, true);
        document.addEventListener('webkitvisibilitychange', swallow, true);
        window.addEventListener('blur', (e) => { if (e.target === window) e.stopImmediatePropagation(); }, true);
      } catch (e) {}
    })();
    """#

    /// Native-feeling scrollbars and a background that matches the app while
    /// YouTube's own CSS is still loading (avoids the white flash).
    static let baseStyle = #"""
    (() => {
      const css = `
        html { background: #0b0a10 !important; }
        ::-webkit-scrollbar { width: 10px; height: 10px; background: transparent; }
        ::-webkit-scrollbar-thumb { background: rgba(255,255,255,.18); border-radius: 10px;
          border: 3px solid transparent; background-clip: content-box; }
        ::-webkit-scrollbar-thumb:hover { background-color: rgba(255,255,255,.32); }
      `;
      const add = () => {
        if (document.getElementById('encore-base')) return;
        const s = document.createElement('style');
        s.id = 'encore-base';
        s.textContent = css;
        (document.head || document.documentElement).appendChild(s);
      };
      if (document.documentElement) add();
      document.addEventListener('DOMContentLoaded', add);
    })();
    """#

    // MARK: - Browser web view

    /// Runs in the browsing web view. It must never play media itself; instead
    /// every click on a video is handed to the native player engine.
    static let browser = #"""
    (() => {
      if (window.__encoreBrowser) return;
      window.__encoreBrowser = true;
      const post = (type, payload) => {
        try { window.webkit.messageHandlers.encore.postMessage(Object.assign({ type }, payload || {})); } catch (e) {}
      };

      // 1. No playback in the browser: kills hover previews and home-page autoplay,
      //    and guarantees this view never competes for Now Playing / media keys.
      const proto = HTMLMediaElement.prototype;
      const blockedPlay = function () {
        try { this.muted = true; this.pause(); } catch (e) {}
        return Promise.reject(new DOMException('Playback is handled by Encore', 'NotAllowedError'));
      };
      Object.defineProperty(proto, 'play', { configurable: true, writable: true, value: blockedPlay });
      setInterval(() => {
        document.querySelectorAll('video, audio').forEach(m => { if (!m.paused) { m.muted = true; m.pause(); } });
      }, 1000);

      // 2. Route video links to the native player.
      const isPlayable = (url) => {
        try {
          const u = new URL(url, location.href);
          if (!/(^|\.)youtube\.com$/.test(u.hostname) && u.hostname !== 'youtu.be') return false;
          if (u.hostname === 'youtu.be') return u.pathname.length > 1;
          return u.pathname === '/watch' || u.pathname.startsWith('/shorts/') || u.pathname.startsWith('/live/');
        } catch (e) { return false; }
      };
      window.addEventListener('click', (e) => {
        if (e.defaultPrevented || e.button !== 0 || e.metaKey || e.ctrlKey || e.shiftKey || e.altKey) return;
        const a = e.target && e.target.closest ? e.target.closest('a[href]') : null;
        if (!a) return;
        const href = a.getAttribute('href');
        if (!href || href.startsWith('#') || href.startsWith('javascript')) return;
        if (!isPlayable(href)) return;
        e.preventDefault();
        e.stopImmediatePropagation();
        post('play', { url: new URL(href, location.href).href });
      }, true);

      // 3. Safety net for programmatic SPA navigations.
      document.addEventListener('yt-navigate-start', (e) => {
        const url = e && e.detail && e.detail.url;
        if (url && isPlayable(url)) post('play', { url: new URL(url, location.href).href, viaRouter: true });
      }, true);

      // 4. Optional "native chrome": hide YouTube's own header and guide.
      const chromeCSS = `
        html.encore-clean #masthead-container,
        html.encore-clean ytd-masthead,
        html.encore-clean tp-yt-app-drawer#guide,
        html.encore-clean #guide,
        html.encore-clean ytd-mini-guide-renderer { display: none !important; }
        html.encore-clean ytd-app { --ytd-masthead-height: 0px !important; --ytd-toolbar-height: 0px !important; }
        html.encore-clean ytd-app[mini-guide-visible] ytd-page-manager,
        html.encore-clean ytd-app ytd-page-manager,
        html.encore-clean #page-manager.ytd-app { margin-left: 0 !important; margin-top: 0 !important; }
        html.encore-clean #frosted-glass, html.encore-clean #header.ytd-rich-grid-renderer { top: 0 !important; }
        html.encore-clean ytd-feed-filter-chip-bar-renderer, html.encore-clean #chips-wrapper { top: 0 !important; }
        html.encore-clean ytd-browse[page-subtype] #primary { padding-top: 12px; }
      `;
      const addChrome = () => {
        if (document.getElementById('encore-chrome')) return;
        const s = document.createElement('style');
        s.id = 'encore-chrome';
        s.textContent = chromeCSS;
        (document.head || document.documentElement).appendChild(s);
      };
      if (document.documentElement) addChrome();
      document.addEventListener('DOMContentLoaded', addChrome);

      window.__encore = {
        setClean(on) { document.documentElement.classList.toggle('encore-clean', !!on); window.dispatchEvent(new Event('resize')); },
      };
      if (window.__encoreInitialClean) window.__encore.setClean(true);

      // 5. Signed-in account: name, handle and photo from YouTube's own
      //    account menu endpoint (the same request the avatar menu makes).
      const text = (t) => !t ? '' : (t.simpleText || (t.runs || []).map(r => r.text).join(''));
      const find = (obj, key, depth = 0) => {
        if (!obj || typeof obj !== 'object' || depth > 14) return null;
        if (obj[key]) return obj[key];
        for (const k in obj) { const r = find(obj[k], key, depth + 1); if (r) return r; }
        return null;
      };
      const sapisidHash = async () => {
        const m = document.cookie.match(/(?:^|; )(?:SAPISID|__Secure-3PAPISID)=([^;]+)/);
        if (!m || !window.crypto || !crypto.subtle) return null;
        const ts = Math.floor(Date.now() / 1000);
        const buf = await crypto.subtle.digest('SHA-1', new TextEncoder().encode(`${ts} ${m[1]} ${location.origin}`));
        const hex = Array.from(new Uint8Array(buf)).map(b => b.toString(16).padStart(2, '0')).join('');
        return `SAPISIDHASH ${ts}_${hex}`;
      };
      let accountTries = 0, accountDone = false;
      const fetchAccount = async () => {
        if (accountDone || accountTries > 8) return;
        accountTries++;
        const cfg = window.ytcfg && window.ytcfg.get ? window.ytcfg : null;
        if (!cfg || !cfg.get('INNERTUBE_API_KEY')) return;
        if (!cfg.get('LOGGED_IN')) { accountDone = true; post('account', { signedIn: false }); return; }
        try {
          const headers = { 'Content-Type': 'application/json', 'X-Origin': location.origin,
                            'X-Goog-AuthUser': String(cfg.get('SESSION_INDEX') || 0) };
          const auth = await sapisidHash();
          if (auth) headers['Authorization'] = auth;
          const res = await fetch(`/youtubei/v1/account/account_menu?key=${cfg.get('INNERTUBE_API_KEY')}&prettyPrint=false`, {
            method: 'POST', credentials: 'include', headers, body: JSON.stringify({ context: cfg.get('INNERTUBE_CONTEXT') }) });
          const json = await res.json();
          const header = find(json, 'activeAccountHeaderRenderer');
          if (!header) return;
          const thumbs = (header.accountPhoto && header.accountPhoto.thumbnails) || [];
          accountDone = true;
          post('account', { signedIn: true, name: text(header.accountName), handle: text(header.channelHandle),
                            photo: thumbs.length ? thumbs[thumbs.length - 1].url : '' });
        } catch (e) {}
      };
      setTimeout(fetchAccount, 1500);
      setInterval(fetchAccount, 5000);
      window.__encore.refreshAccount = () => { accountDone = false; accountTries = 0; fetchAccount(); };
    })();
    """#

    // MARK: - Player web view

    /// Runs in the dedicated playback web view. Exposes a small command API on
    /// `window.__encore`, streams player state and (optionally) audio spectrum
    /// data for the visualisers.
    static let player = #"""
    (() => {
      if (window.__encore) return;
      const post = (type, payload) => {
        try { window.webkit.messageHandlers.encore.postMessage(Object.assign({ type }, payload || {})); } catch (e) {}
      };

      // Lyrics fallback: when Encore asks the player for captions, capture the
      // caption file the player downloads (it carries the tokens YouTube now
      // requires) and hand it to whoever is waiting in window.__encoreCaptionSink.
      (() => {
        const deliver = (url, text) => {
          if (!text || !window.__encoreCaptionSink || String(url).indexOf('/api/timedtext') < 0) return;
          try { window.__encoreCaptionSink(String(url), text); } catch (e) {}
        };
        const origOpen = XMLHttpRequest.prototype.open;
        XMLHttpRequest.prototype.open = function (method, url) {
          this.__encoreURL = url;
          if (String(url).indexOf('/api/timedtext') >= 0) {
            this.addEventListener('load', () => { try { deliver(this.__encoreURL, this.responseText); } catch (e) {} });
          }
          return origOpen.apply(this, arguments);
        };
        const origFetch = window.fetch;
        window.fetch = function (input) {
          const url = typeof input === 'string' ? input : (input && input.url) || '';
          const result = origFetch.apply(this, arguments);
          if (String(url).indexOf('/api/timedtext') >= 0) {
            result.then(r => r.clone().text().then(t => deliver(url, t))).catch(() => {});
          }
          return result;
        };
        const css = document.createElement('style');
        css.textContent = 'html.encore-cc-hidden .ytp-caption-window-container, html.encore-cc-hidden .caption-window { display: none !important; }';
        (document.head || document.documentElement).appendChild(css);
      })();

      const settings = Object.assign({
        autoSkipAds: true,
        dismissStillWatching: true,
        cinema: true,
        quality: 'auto',
      }, window.__encoreInitial || {});

      // Hold autoplay when restoring the last session on launch, and on the
      // standby deck, which preloads the next track silently for a DJ mix.
      const isStandby = location.hash.indexOf('encore-standby') !== -1;
      let holdAutoplay = isStandby || location.hash.indexOf('encore-hold') !== -1;
      // Drop the marker from the address, so going back to this page later
      // loads it normally instead of held (or silent).
      if (holdAutoplay) { try { history.replaceState(history.state, '', location.pathname + location.search); } catch (e) {} }
      // While held, the page's own play() is refused the way Safari refuses
      // autoplay, so the media never starts at all (no blip of sound, and the
      // held page never shows up in Control Center). The standby holds until
      // it's mixed in; a launch restore for a few seconds, or until a click.
      const holdUntil = isStandby ? Infinity : Date.now() + 6000;
      try {
        const origPlay = HTMLMediaElement.prototype.play;
        HTMLMediaElement.prototype.play = function () {
          if (holdAutoplay && Date.now() < holdUntil) {
            return Promise.reject(new DOMException('Held by Encore', 'NotAllowedError'));
          }
          return origPlay.apply(this, arguments);
        };
      } catch (e) {}
      if (!isStandby) document.addEventListener('pointerdown', () => { holdAutoplay = false; }, true);

      // ---------- Media Session ----------
      // This page's media session is Encore's one entry in Control Center's Now
      // Playing (Encore doesn't publish a second one). Encore owns the transport:
      // the page's own handlers are ignored and ours forward to native, which
      // de-duplicates so every key press acts exactly once. No skip-10s buttons,
      // so Control Center shows previous / next.
      try {
        const ms = navigator.mediaSession;
        if (ms && ms.setActionHandler) {
          const original = ms.setActionHandler.bind(ms);
          const owned = { play: 'play', pause: 'pause', nexttrack: 'next', previoustrack: 'previous', stop: 'pause' };
          const blocked = { seekforward: 1, seekbackward: 1, seekto: 1 };
          ms.setActionHandler = function (action, handler) {
            if (action in owned || action in blocked) return;
            try { original(action, handler); } catch (e) {}
          };
          Object.keys(owned).forEach((action) => {
            try { original(action, () => post('remote', { command: owned[action] })); } catch (e) {}
          });
          try { original('seekforward', null); original('seekbackward', null); } catch (e) {}
          try { original('seekto', (d) => { if (d && isFinite(d.seekTime)) post('remote', { command: 'seekTo', time: d.seekTime }); }); } catch (e) {}
        }
      } catch (e) {}

      // ---------- Volume and fades ----------
      // Encore's volume (0-100) and mute, handed over by native on 'ready'.
      // Fades are a gain on top, applied through YouTube's own setVolume so the
      // player's loudness normalisation keeps working and nothing fights it.
      let userVol = null, userMuted = null, gain = isStandby ? 0 : 1;
      let ramp = null, rampTimer = null, lastEnforce = 0, outgoing = false, keepPitch = true;
      // Encore's queue decides what plays next: the page holds each track at its
      // end (so its own autoplay never starts) and says so.
      let ownsQueue = false, endedFor = '';

      // ---------- Player access ----------
      const player = () => document.getElementById('movie_player');
      const video = () =>
        document.querySelector('#movie_player video.html5-main-video') ||
        document.querySelector('#movie_player video') ||
        document.querySelector('video');
      const call = (name, ...args) => {
        const p = player();
        try { if (p && typeof p[name] === 'function') return p[name](...args); } catch (e) {}
        return undefined;
      };
      const isAd = () => {
        const p = player();
        if (!p) return false;
        try { if (typeof p.getPresentingPlayerType === 'function' && p.getPresentingPlayerType(true) === 2) return true; } catch (e) {}
        return p.classList.contains('ad-showing') || p.classList.contains('ad-interrupting');
      };

      const snapshot = () => {
        const p = player();
        const v = video();
        let d = {};
        try { d = (p && p.getVideoData) ? (p.getVideoData() || {}) : {}; } catch (e) {}
        const meta = (navigator.mediaSession && navigator.mediaSession.metadata) || {};
        const params = new URLSearchParams(location.search);
        let id = d.video_id || params.get('v') || '';
        if (!id) {
          const m = location.pathname.match(/^\/(?:shorts|live)\/([\w-]{6,})/);
          if (m) id = m[1];
        }
        const duration = v && isFinite(v.duration) ? v.duration : (call('getDuration') || 0);
        // Encore's own volume is the truth once it has been handed over; the
        // player's value moves during fades and must never be reported then.
        const volume = userVol !== null ? userVol : call('getVolume');
        const muted = userMuted !== null ? userMuted : call('isMuted');
        // Playability problems (sign-in walls, region locks, removed videos).
        let error = '';
        const visible = (el) => el && el.offsetParent !== null && (el.innerText || '').trim().length > 0;
        const errEl = document.querySelector('#movie_player .ytp-error');
        if (visible(errEl)) error = errEl.innerText.trim().split('\n')[0];
        if (!error) {
          const wall = document.querySelector('yt-playability-error-supported-renderers');
          if (visible(wall)) error = wall.innerText.trim().split('\n')[0];
        }
        return {
          videoId: id,
          title: d.title || meta.title || document.title.replace(/^\s*-\s*/, '').replace(/\s*-\s*YouTube$/, ''),
          author: d.author || meta.artist || '',
          isLive: !!(d.isLive || (v && v.duration === Infinity)),
          currentTime: v ? (v.currentTime || 0) : 0,
          duration: duration || 0,
          paused: v ? v.paused : true,
          ended: v ? v.ended : false,
          buffering: v ? v.readyState < 3 && !v.paused : false,
          rate: v ? v.playbackRate : 1,
          volume: typeof volume === 'number' ? volume : (v ? Math.round(v.volume * 100) : 100),
          muted: typeof muted === 'boolean' ? muted : (v ? v.muted : false),
          volumeKnown: userVol !== null,
          loaded: v ? v.readyState >= 2 : false,
          gain,
          isAd: isAd(),
          playlistId: params.get('list') || '',
          url: location.href,
          isWatch: !!id,
          error,
          quality: call('getPlaybackQuality') || '',
        };
      };

      let lastPost = 0;
      let lastKey = '';
      const pushState = (force) => {
        const s = snapshot();
        const key = [s.videoId, s.title, s.author, s.paused, s.isAd, s.rate, s.volume, s.muted, Math.round(s.duration), s.error].join('|');
        const now = Date.now();
        if (!force && key === lastKey && now - lastPost < 1000) return;
        lastKey = key;
        lastPost = now;
        post('state', s);
      };

      // ---------- Quality ----------
      // Highest resolution (and with it YouTube's best audio stream) by default.
      const ORDER = ['tiny', 'small', 'medium', 'large', 'hd720', 'hd1080', 'hd1440', 'hd2160', 'highres'];
      const applyQuality = () => {
        const q = settings.quality || 'best';
        const levels = (call('getAvailableQualityLevels') || []).filter(l => ORDER.indexOf(l) !== -1)
          .sort((a, b) => ORDER.indexOf(b) - ORDER.indexOf(a));   // best first
        if (!levels.length) return false;
        let target = levels[0];
        if (q !== 'best' && q !== 'auto') {
          const want = ORDER.indexOf(q);
          target = levels.find(l => ORDER.indexOf(l) <= want) || levels[levels.length - 1];
        }
        call('setPlaybackQualityRange', target, target);
        call('setPlaybackQuality', target);
        return true;
      };
      // YouTube resets quality per video and after ads; re-apply a few times.
      let qualityTimers = [];
      const scheduleQuality = () => {
        qualityTimers.forEach(clearTimeout);
        qualityTimers = [300, 1500, 4000, 9000].map(ms => setTimeout(applyQuality, ms));
      };

      // ---------- Cinema layout ----------
      // Cinema: only the player is visible and it fills the view. Everything
      // else is made invisible (not removed), so YouTube's own layout code keeps
      // working and nothing can ever draw on top of the video.
      const cinemaCSS = `
        /* Encore provides search and navigation, so YouTube's header and guide are never needed here. */
        #masthead-container, ytd-masthead, tp-yt-app-drawer#guide, ytd-mini-guide-renderer { display: none !important; }
        ytd-app { --ytd-masthead-height: 0px !important; }
        ytd-page-manager, #page-manager.ytd-app { margin-top: 0 !important; margin-left: 0 !important; }

        html.encore-cinema, html.encore-cinema body { overflow: hidden !important; background: #000 !important; }
        html.encore-cinema body *:not(#movie_player):not(#movie_player *):not(ytd-popup-container):not(ytd-popup-container *):not(tp-yt-iron-overlay-backdrop) {
          visibility: hidden !important; }
        html.encore-cinema #movie_player {
          visibility: visible !important;
          position: fixed !important; inset: 0 !important; width: 100vw !important; height: 100vh !important;
          max-width: none !important; max-height: none !important; min-height: 0 !important;
          z-index: 2147483000 !important; background: #000 !important; border-radius: 0 !important; }
        html.encore-cinema #movie_player .html5-video-container { width: 100% !important; height: 100% !important; }
        html.encore-cinema #movie_player video.html5-main-video {
          width: 100% !important; height: 100% !important; left: 0 !important; top: 0 !important;
          object-fit: contain !important; }
        html.encore-cinema .ytp-miniplayer-button, html.encore-cinema .ytp-size-button { display: none !important; }
        html.encore-hide-player #movie_player video { visibility: hidden !important; }
      `;
      const addCinemaStyle = () => {
        if (document.getElementById('encore-cinema')) return;
        const s = document.createElement('style');
        s.id = 'encore-cinema';
        s.textContent = cinemaCSS;
        (document.head || document.documentElement).appendChild(s);
      };
      const applyCinema = () => {
        addCinemaStyle();
        const was = document.documentElement.classList.contains('encore-cinema');
        document.documentElement.classList.toggle('encore-cinema', !!settings.cinema);
        if (was && !settings.cinema) window.scrollTo(0, 0);
        // YouTube sizes the player from resize events; nudge it twice so the
        // controls and video settle at the new size.
        window.dispatchEvent(new Event('resize'));
        setTimeout(() => window.dispatchEvent(new Event('resize')), 250);
      };
      if (document.documentElement) applyCinema();
      document.addEventListener('DOMContentLoaded', applyCinema);

      // ---------- Video element wiring ----------
      let wired = null;
      let lastVideoId = '';
      let lastAd = false;
      const onEvent = () => pushState(true);
      const EVENTS = ['play', 'pause', 'playing', 'seeked', 'ratechange', 'durationchange', 'ended', 'loadedmetadata', 'waiting'];
      // The player's volume changed. Outside fades and Encore's own changes
      // that means the listener used YouTube's slider or keys: adopt it.
      const onVolume = () => {
        if (ramp || gain !== 1 || Date.now() - lastEnforce < 1500 || userVol === null) return;
        const vol = call('getVolume'), m = call('isMuted');
        if (typeof vol === 'number' && Math.abs(vol - userVol) >= 1) userVol = vol;
        if (typeof m === 'boolean') userMuted = m;
        pushState(false);
      };
      // Holds playback (launch restore, standby deck) before any sound is made.
      const onPlay = () => {
        if (!holdAutoplay) return;
        if (!isStandby) holdAutoplay = false;   // the standby holds until it's mixed in
        const v = video();
        try { v && v.pause(); } catch (e) {}
        call('pauseVideo');
      };
      // The outgoing deck of a mix never reaches 'ended', so YouTube's
      // autoplay can't start the track the other deck is already playing.
      const onTime = () => {
        const v = video();
        if (!v || !isFinite(v.duration) || v.duration < 1) return;
        if (outgoing) {
          if (v.duration - v.currentTime < 0.6) { try { v.pause(); } catch (e) {} }
          return;
        }
        if (ownsQueue && !isAd() && v.duration - v.currentTime < 0.35) {
          const id = (snapshot().videoId || '') + ':' + Math.round(v.duration);
          if (endedFor !== id) {
            endedFor = id;
            try { v.pause(); } catch (e) {}
            post('trackEnded', {});
          }
        }
      };
      // Media events don't bubble, but a capturing listener on the document
      // sees them, even for a video element that isn't wired up yet.
      document.addEventListener('play', (e) => {
        if (e.target instanceof HTMLMediaElement) { enforce(); onPlay(); }
      }, true);
      const wire = () => {
        const v = video();
        if (!v || v === wired) return;
        if (wired) {
          EVENTS.forEach(n => wired.removeEventListener(n, onEvent));
          wired.removeEventListener('volumechange', onVolume);
          wired.removeEventListener('timeupdate', onTime);
          wired.removeEventListener('loadeddata', scheduleQuality);
        }
        wired = v;
        EVENTS.forEach(n => v.addEventListener(n, onEvent));
        v.addEventListener('volumechange', onVolume);
        v.addEventListener('timeupdate', onTime);
        v.addEventListener('loadeddata', scheduleQuality);
        try { v.preservesPitch = keepPitch; } catch (e) {}
        enforce();
      };

      // Periodic housekeeping: rewire, ads, "still watching?", state heartbeat.
      setInterval(() => {
        wire();
        const s = snapshot();
        if (s.videoId && s.videoId !== lastVideoId) {
          lastVideoId = s.videoId;
          scheduleQuality();
          applyCinema();
          enforce();
          pushState(true);
        }
        if (lastAd && !s.isAd) { scheduleQuality(); enforce(); }
        if (holdAutoplay && s.isAd) onPlay();
        lastAd = s.isAd;
        if (settings.autoSkipAds && s.isAd) {
          const skip = document.querySelector('.ytp-skip-ad-button, .ytp-ad-skip-button, .ytp-ad-skip-button-modern, .ytp-ad-skip-button-container button');
          if (skip) skip.click();
        }
        if (settings.dismissStillWatching) {
          const there = document.querySelector('ytmusic-you-there-renderer');
          if (there && there.offsetParent !== null) {
            const b = there.querySelector('button, tp-yt-paper-button, yt-button-renderer');
            if (b) { b.click(); setTimeout(() => call('playVideo'), 250); }
          }
          const dialog = document.querySelector('ytd-popup-container yt-confirm-dialog-renderer, ytd-popup-container tp-yt-paper-dialog');
          if (dialog && dialog.offsetParent !== null) {
            const btn = dialog.querySelector('#confirm-button button, #confirm-button, yt-button-renderer[dialog-confirm] button');
            if (btn && /watch|continue|yes/i.test((dialog.innerText || ''))) { btn.click(); setTimeout(() => call('playVideo'), 250); }
          }
        }
        pushState(false);
      }, 500);

      // ---------- Command API (called from Swift) ----------
      // Puts the player at Encore's volume times the fade gain.
      function enforce() {
        if (userVol === null || !player()) return;
        const want = Math.round(userVol * gain * 10) / 10;
        const cur = call('getVolume');
        if (typeof cur === 'number' && Math.abs(cur - want) >= 0.05) { lastEnforce = Date.now(); call('setVolume', want); }
        const m = call('isMuted');
        if (typeof m === 'boolean' && userMuted !== null && m !== userMuted) { lastEnforce = Date.now(); userMuted ? call('mute') : call('unMute'); }
      }
      // Equal-power curves: two decks crossing keep a constant loudness.
      const stepRamp = () => {
        if (ramp) {
          const p = ramp.ms > 0 ? Math.min(1, (performance.now() - ramp.t0) / ramp.ms) : 1;
          if (ramp.points) {
            gain = envAt(ramp.points, p);
          } else {
            const shape = ramp.to >= ramp.from ? Math.sin(p * Math.PI / 2) : 1 - Math.cos(p * Math.PI / 2);
            gain = ramp.from + (ramp.to - ramp.from) * shape;
          }
          if (p >= 1) { gain = ramp.to; ramp = null; }
          enforce();
        }
        if (!ramp) {
          clearInterval(rampTimer); rampTimer = null;
          if (outgoing && gain === 0) { const v = video(); try { v && v.pause(); } catch (e) {} }
        }
      };
      // A gain envelope: [[progress 0-1, gain 0-1], ...], eased between points.
      const envAt = (pts, p) => {
        for (let i = 1; i < pts.length; i++) {
          if (p <= pts[i][0]) {
            const p0 = pts[i - 1][0], g0 = pts[i - 1][1], p1 = pts[i][0], g1 = pts[i][1];
            const k = p1 > p0 ? Math.max(0, Math.min(1, (p - p0) / (p1 - p0))) : 1;
            return g0 + (g1 - g0) * k * k * (3 - 2 * k);
          }
        }
        return pts[pts.length - 1][1];
      };
      const envelope = (pts, seconds) => {
        if (!Array.isArray(pts) || pts.length < 2) return false;
        const ms = Math.max(0, (+seconds || 0) * 1000);
        ramp = { points: pts, to: Math.max(0, Math.min(1, +pts[pts.length - 1][1] || 0)), t0: performance.now(), ms };
        if (!rampTimer) rampTimer = setInterval(stepRamp, 30);
        stepRamp();
        return true;
      };
      const fadeTo = (to, seconds) => {
        to = Math.max(0, Math.min(1, +to || 0));
        const ms = Math.max(0, (+seconds || 0) * 1000);
        if (!ramp && Math.abs(gain - to) < 0.001) { gain = to; enforce(); return; }
        ramp = { from: gain, to, t0: performance.now(), ms };
        if (!rampTimer) rampTimer = setInterval(stepRamp, 30);
        stepRamp();
      };
      window.__encore = {
        snapshot,
        play() { holdAutoplay = false; if (call('playVideo') === undefined) { const v = video(); v && v.play(); } pushState(true); },
        pause() { if (call('pauseVideo') === undefined) { const v = video(); v && v.pause(); } pushState(true); },
        seek(t) { if (isAd()) return; if (call('seekTo', t, true) === undefined) { const v = video(); if (v) v.currentTime = t; } setTimeout(() => pushState(true), 150); },
        seekBy(dt) { const v = video(); if (v) this.seek(Math.max(0, (v.currentTime || 0) + dt)); },
        next() {
          if (call('nextVideo') === undefined) { const b = document.querySelector('.ytp-next-button'); b && b.click(); }
          setTimeout(() => pushState(true), 400);
        },
        previous() {
          const v = video();
          if (v && v.currentTime > 4) { this.seek(0); return 'restarted'; }
          const params = new URLSearchParams(location.search);
          if (params.get('list')) { call('previousVideo'); return 'playlist'; }
          return 'history';
        },
        setVolume(vol) {
          userVol = Math.max(0, Math.min(100, +vol || 0));
          if (userVol > 0) userMuted = false;
          enforce(); pushState(true);
        },
        setMuted(m) { userMuted = !!m; if (userVol === null) userVol = call('getVolume') ?? 100; enforce(); pushState(true); },
        // Native hands over its volume when the page loads; it is enforced as
        // soon as YouTube's player exists (before then there's nothing to set).
        setUserVolume(vol, m) { userVol = Math.max(0, Math.min(100, +vol || 0)); userMuted = !!m; enforce(); },
        // Fades (crossfade, sleep timer): a gain on top of the volume, so the
        // volume itself never moves. Seconds 0 jumps.
        fadeTo(to, seconds) { fadeTo(to, seconds); },
        setFade(f) { fadeTo(f, 0.25); },
        // The next track: the playlist's next item, or YouTube's autoplay pick
        // when autoplay is on. Empty when playback would stop here.
        nextURL() {
          const v = video();
          if (v && v.loop) return '';          // looping this one
          const params = new URLSearchParams(location.search);
          const list = params.get('list');
          const a = document.querySelector('a.ytp-next-button');
          const href = a && a.getAttribute('href');
          if (list) {
            try {
              if (href && href.indexOf('list=') !== -1) return new URL(href, location.href).href;
              const ids = call('getPlaylist'), idx = call('getPlaylistIndex');
              if (ids && ids.length && typeof idx === 'number' && idx >= 0 && idx + 1 < ids.length)
                return `https://www.youtube.com/watch?v=${ids[idx + 1]}&list=${encodeURIComponent(list)}&index=${idx + 2}`;
            } catch (e) {}
            return '';
          }
          const toggle = document.querySelector('.ytp-autonav-toggle-button');
          if (toggle && toggle.getAttribute('aria-checked') === 'false') return '';
          try { return href ? new URL(href, location.href).href : ''; } catch (e) { return ''; }
        },
        // DJ mix. The incoming deck starts silent at the music and rises while
        // the outgoing deck falls, both on equal-power curves.
        mixIn(seconds, startAt, rate, points) {
          holdAutoplay = false; outgoing = false;
          // Tempo match: stretch (pitch kept) to the outgoing track's tempo.
          const r = +rate || 1;
          const vr = video();
          if (vr && r !== 1) { try { vr.preservesPitch = true; vr.playbackRate = r; } catch (e) {} }
          ramp = null; gain = 0; enforce();
          const v = video();
          const t = Math.max(0, +startAt || 0);
          if (v && Math.abs((v.currentTime || 0) - t) > 0.75) { if (call('seekTo', t, true) === undefined) v.currentTime = t; }
          // The rise starts when sound does (it may buffer for a moment) and
          // still lands with the outgoing deck's fall.
          const t0 = Date.now(), total = Math.max(0.5, +seconds || 0);
          let started = false;
          const rise = () => {
            if (started) return; started = true;
            const left = Math.max(0.5, total - (Date.now() - t0) / 1000);
            if (!envelope(points, left)) fadeTo(1, left);
          };
          if (v && !v.paused && v.readyState >= 3) rise();
          else {
            const onPlaying = () => { (video() || v) && (video() || v).removeEventListener('playing', onPlaying); rise(); };
            if (v) v.addEventListener('playing', onPlaying);
            setTimeout(rise, total * 1000 * 0.6);
          }
          if (call('playVideo') === undefined && v) v.play();
          pushState(true);
        },
        mixOut(seconds, points) { outgoing = true; if (!envelope(points, seconds)) fadeTo(0, seconds); },
        // Glides the playback rate to `to` over `seconds` (after a tempo-matched mix).
        easeRate(to, seconds) {
          const v = video(); if (!v) return;
          const from = v.playbackRate || 1, t0 = Date.now(), ms = Math.max(100, (+seconds || 0) * 1000);
          const step = () => {
            const p = Math.min(1, (Date.now() - t0) / ms);
            try { v.playbackRate = from + (to - from) * (p * p * (3 - 2 * p)); } catch (e) {}
            if (p < 1) setTimeout(step, 100); else pushState(true);
          };
          step();
        },
        // Silent, held standby (in case the page was already loaded).
        prepareStandby(vol, m) { userVol = Math.max(0, Math.min(100, +vol || 0)); userMuted = !!m; ramp = null; gain = 0; enforce(); },
        stop() { outgoing = true; const v = video(); try { v && v.pause(); } catch (e) {} call('pauseVideo'); },
        setRate(r) { const v = video(); if (call('setPlaybackRate', r) === undefined && v) v.playbackRate = r; },
        setKeepPitch(on) { keepPitch = !!on; const v = video(); if (v) { try { v.preservesPitch = keepPitch; } catch (e) {} } },
        // AirPlay: WebKit's own speaker picker for the playing video.
        showAirPlay() {
          const v = video();
          if (v && v.webkitShowPlaybackTargetPicker) { try { v.webkitShowPlaybackTargetPicker(); return true; } catch (e) {} }
          return false;
        },
        setQuality(q) { settings.quality = q; applyQuality(); scheduleQuality(); },
        setCinema(on) { settings.cinema = !!on; applyCinema(); },
        setHideVideo(on) { addCinemaStyle(); document.documentElement.classList.toggle('encore-hide-player', !!on); },
        setAutoSkipAds(on) { settings.autoSkipAds = !!on; },
        setDismissStillWatching(on) { settings.dismissStillWatching = !!on; },
        setVisualizer(on) {},
        setOwnsQueue(on) { ownsQueue = !!on; },
        forceState() { pushState(true); },
      };

      // Leaving the watch page inside the player view would stop playback, so
      // non-video links open in the browser view instead.
      window.addEventListener('click', (e) => {
        if (e.button !== 0) return;
        const a = e.target && e.target.closest ? e.target.closest('a[href]') : null;
        if (!a) return;
        const href = a.getAttribute('href') || '';
        if (!href || href.startsWith('#') || href.startsWith('javascript')) return;
        let u;
        try { u = new URL(href, location.href); } catch (err) { return; }
        const playable = u.pathname === '/watch' || u.pathname.startsWith('/shorts/') || u.pathname.startsWith('/live/');
        if (playable && /(^|\.)youtube\.com$/.test(u.hostname)) return; // keep in player
        e.preventDefault();
        e.stopImmediatePropagation();
        post('browse', { url: u.href });
      }, true);

      post('ready', {});
    })();
    """#
}
