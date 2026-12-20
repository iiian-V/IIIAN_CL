(function () {
  // The inline sign-in script probes lookbehind before the transpiler sees it.
  // Bypass only that constructor probe; actual patterns use removeLookbehind.
  var NativeRegExp = window.RegExp;
  window.RegExp = new Proxy(NativeRegExp, {
    construct: function (target, args, newTarget) {
      if (args[0] === "(?<=a)b") {
        args[0] = "b";
      }
      return Reflect.construct(target, args, newTarget);
    },
  });

  const BASE_URL =
    "https://assets-proxy.anthropic.com/claude-ai/v2/assets/v1";
//  const BASE_URL = window.location.href

  const status = (payload) => {
    try {
      window.webkit.messageHandlers.loadingStatus.postMessage(payload);
    } catch (e) {}
  };

  const shortName = (src) => {
    const path = String(src || "").split("?")[0];
    const parts = path.split("/");
    return parts[parts.length - 1] || path;
  };

  const reportError = (message, fatal) => {
    status({ stage: "error", message: String(message), fatal: !!fatal });
  };

  status({ stage: "boot" });

  // Anything thrown while the page is still loading is worth showing: at that
  // point a failure means a blank screen, not a glitch in an already-running app.
  window.addEventListener("error", (event) => {
    if (event && event.message) {
      const where = event.filename
        ? " (" + shortName(event.filename) + ":" + event.lineno + ")"
        : "";
      reportError(event.message + where, false);
    }
  });

  window.addEventListener("unhandledrejection", (event) => {
    const reason = event && event.reason;
    if (reason) {
      reportError((reason && reason.message) || reason, false);
    }
  });

  if (!window.LegacyTranspiler || typeof window.LegacyTranspiler.init !== "function") {
    reportError(
      "legacy-transpiler.js did not load — check the Web Inspector console for a SyntaxError.",
      true
    );
    return;
  }

  // Report every module download so the loading screen can name the file it waits on.
  const originalFetch = window.fetch;
  if (typeof originalFetch === "function") {
    window.fetch = function (input) {
      const url = typeof input === "string" ? input : (input && input.url) || "";
      if (url.indexOf(BASE_URL) === 0) {
        status({ stage: "download", file: shortName(url) });
      }
      return originalFetch.apply(this, arguments);
    };
  }

  // The page is considered loaded once module activity settles and something is painted.
  let readySent = false;
  let readyTimer = null;
  let readyAttempts = 0;

  const checkReady = () => {
    if (readySent) return;
    const painted =
      document.body && document.body.innerText.trim().length > 0;
    if (document.readyState === "complete" && painted) {
      readySent = true;
      status({ stage: "ready" });
      return;
    }
    // Claude paints well after the last module runs — around 15s in on a fast
    // device, considerably later on an old one. Poll briskly at first, then back
    // off, so the same number of (layout-forcing) innerText reads covers ~85s
    // instead of 30s and the native side is not left guessing.
    if (++readyAttempts > 100) return;
    readyTimer = setTimeout(checkReady, readyAttempts < 20 ? 300 : 1000);
  };

  const scheduleReadyCheck = () => {
    if (readySent) return;
    readyAttempts = 0;
    clearTimeout(readyTimer);
    readyTimer = setTimeout(checkReady, 800);
  };

  // Modules are fetched and transpiled by the app, outside this web process:
  // parsing claude.ai's chunks here is what ran it out of memory. The app
  // evaluates the result straight into the page.
  const nativeLoader =
    window.webkit &&
    window.webkit.messageHandlers &&
    window.webkit.messageHandlers.moduleLoader;

  const loadModule = nativeLoader
    ? (src) => {
        status({ stage: "download", file: shortName(src) });
        nativeLoader.postMessage({
          src: String(src),
          file: shortName(src),
          userAgent: navigator.userAgent,
        });
        scheduleReadyCheck();
      }
    : undefined;

  // Called by the app when it could not download a module itself: fetch it here
  // and hand only the source text over for transpiling.
  window.__iiianFetchModule = (src) => {
    fetch(src)
      .then((r) => {
        if (!r.ok) throw new Error("HTTP " + r.status);
        return r.text();
      })
      .then((code) => {
        nativeLoader.postMessage({ src: src, file: shortName(src), code: code });
      })
      .catch((e) => {
        reportError(
          "Failed to download " + shortName(src) + ": " + (e && e.message ? e.message : e),
          false
        );
        nativeLoader.postMessage({ src: src, file: shortName(src), failed: true });
      });
  };

  try {
    window.LegacyTranspiler.init({
      BASE_URL,
      loadModule,
      // Emit code without indentation: smaller strings in the page, over the
      // native bridge and in the cache.
      minify: true,
      runScript: (code, src) => {
        window.webkit.messageHandlers.patchScript.postMessage({
          code: code,
          file: shortName(src),
        });
        scheduleReadyCheck();
      },
      target: {
        platform: 'iOS',
        version: iosVersion
      }
    });
  } catch (e) {
    reportError("LegacyTranspiler.init failed: " + (e && e.message ? e.message : e), true);
    return;
  }

  // "https://…/claude-ai/v2" for BASE_URL "https://…/claude-ai/v2/assets/v1".
  const ASSET_ROOT = BASE_URL.replace(/\/assets\/v\d+$/, "");
  const isAppModule = (url) =>
    typeof url === "string" && url.indexOf(BASE_URL) === 0 && /\.js(\?|#|$)/.test(url);

  // Modules the page says it will need soon. The app compiles them in the
  // background once the page is up, so opening a chat later reads them from its
  // cache instead of compiling them while you wait.
  const prefetched = new Set();
  const prefetch = (url) => {
    if (!nativeLoader || !isAppModule(url) || prefetched.has(url)) return;
    prefetched.add(url);
    try {
      nativeLoader.postMessage({ prefetch: url });
    } catch (e) {}
  };
  const prefetchListed = () => {
    // claude.ai lists chunks for later in JSON script tags ("/assets/v1/…").
    document.querySelectorAll('script[type="application/json"][id$="-files"]').forEach((node) => {
      try {
        const list = JSON.parse(node.textContent || "[]");
        if (!Array.isArray(list)) return;
        list.forEach((path) => {
          if (typeof path === "string" && /\.js$/.test(path)) {
            prefetch(path.charAt(0) === "/" ? ASSET_ROOT + path : ASSET_ROOT + "/" + path);
          }
        });
      } catch (e) {}
    });
  };
  document.addEventListener("DOMContentLoaded", prefetchListed);

  // claude.ai preloads each part of a page with <link rel=modulepreload> and waits
  // for its load event before going on. WebKit before iOS 17 ignores that rel, so
  // the event never comes and every page change (opening Claude Code above all)
  // sat until the site's stall watchdog gave up, 5-7 seconds later. The module
  // itself still arrives through the app, so tell the page it is ready.
  const nativeModulePreload = (() => {
    try {
      const relList = document.createElement("link").relList;
      return !!(relList && relList.supports && relList.supports("modulepreload"));
    } catch (e) {
      return false;
    }
  })();
  const announced = new WeakSet();
  const announceModulePreload = (link) => {
    if (nativeModulePreload || announced.has(link)) return;
    announced.add(link);
    setTimeout(() => link.dispatchEvent(new Event("load")), 0);
  };

  // claude.ai draws busy labels ("thinking", "searching") and a few others as a
  // gradient clipped to the text, with the text itself made transparent. The
  // gradients use color-mix(), which WebKit before iOS 16.2 lacks: the
  // background is dropped and the label vanishes, or it is painted unclipped
  // as a white bar. Without color-mix those rules get plain text instead. Class
  // names change with every build, so the rules are found in the stylesheets.
  const lacksColorMix = !(
    window.CSS &&
    CSS.supports &&
    CSS.supports("color", "color-mix(in srgb, red 50%, white)")
  );
  if (lacksColorMix) {
    const scannedSheets = new WeakSet();
    const gradientTextSelectors = new Set();
    let gradientTextFix = null;

    const checkRule = (rule) => {
      const style = rule.style;
      if (style.getPropertyValue("-webkit-text-fill-color").trim() !== "transparent") return;
      const background =
        style.getPropertyValue("background") + " " + style.getPropertyValue("background-image");
      if (/gradient/.test(background)) {
        gradientTextSelectors.add(rule.selectorText);
      }
    };
    const visitRules = (rules) => {
      for (let i = 0; i < rules.length; i++) {
        const rule = rules[i];
        if (rule.type === 7) continue; // @keyframes
        if (rule.style && rule.selectorText) checkRule(rule);
        if (rule.cssRules) visitRules(rule.cssRules);
      }
    };
    const writeFix = () => {
      if (gradientTextFix === null) {
        gradientTextFix = document.createElement("style");
        gradientTextFix.id = "iiiancli-gradient-text-fix";
      }
      gradientTextFix.textContent = Array.from(gradientTextSelectors)
        .map((s) => s + "{-webkit-text-fill-color:currentcolor!important;background:none!important}")
        .join("\n");
      if (!gradientTextFix.isConnected) {
        (document.head || document.documentElement).appendChild(gradientTextFix);
      }
    };
    const scanSheets = () => {
      const before = gradientTextSelectors.size;
      for (const sheet of Array.from(document.styleSheets)) {
        if (scannedSheets.has(sheet) || sheet.ownerNode === gradientTextFix) continue;
        try {
          visitRules(sheet.cssRules);
          scannedSheets.add(sheet);
        } catch (e) {
          // Still loading (tried again on load), or cross-origin without CORS.
        }
      }
      if (gradientTextSelectors.size !== before) writeFix();
    };
    let scanTimer = null;
    const scheduleScan = () => {
      if (scanTimer !== null) return;
      scanTimer = setTimeout(() => {
        scanTimer = null;
        scanSheets();
      }, 30);
    };

    // Rules added one at a time (CSS-in-JS) never touch the DOM.
    const insertRule = CSSStyleSheet.prototype.insertRule;
    CSSStyleSheet.prototype.insertRule = function (rule, index) {
      const at = insertRule.apply(this, arguments);
      try {
        const before = gradientTextSelectors.size;
        visitRules([this.cssRules[at]]);
        if (gradientTextSelectors.size !== before) writeFix();
      } catch (e) {}
      return at;
    };

    new MutationObserver((mutations) => {
      for (const mutation of mutations) {
        for (const node of mutation.addedNodes) {
          if (node.tagName === "STYLE") {
            scheduleScan();
          } else if (node.tagName === "LINK" && /stylesheet/.test(node.rel)) {
            node.addEventListener("load", scheduleScan);
          }
        }
        if (mutation.target.tagName === "STYLE") scheduleScan();
      }
    }).observe(document.documentElement, { childList: true, subtree: true });
    document.addEventListener("DOMContentLoaded", scheduleScan);
    window.addEventListener("load", scheduleScan);
  }

  // At launch claude.ai switches from the server-rendered page's copies of its
  // styles (#copies, #parts-copies, #box-copies) to its own stylesheets, and
  // turns the copies off in the same task. On this WebKit the new sheets take a
  // few hundred milliseconds to apply, so for that long the page is unstyled:
  // buttons show the browser's white default (the model picker as a white bar)
  // and text turns black. Keep the copies on a little longer instead.
  const staticCopies = new Set(["copies", "parts-copies", "box-copies"]);
  const styleMedia = Object.getOwnPropertyDescriptor(HTMLStyleElement.prototype, "media");
  if (styleMedia && styleMedia.set && styleMedia.configurable) {
    const pendingMedia = new WeakMap();
    Object.defineProperty(HTMLStyleElement.prototype, "media", {
      configurable: true,
      enumerable: styleMedia.enumerable,
      get() {
        return pendingMedia.has(this) ? pendingMedia.get(this) : styleMedia.get.call(this);
      },
      set(value) {
        pendingMedia.delete(this);
        if (staticCopies.has(this.id) && String(value) === "not all") {
          const element = this;
          pendingMedia.set(element, value);
          setTimeout(() => {
            if (pendingMedia.get(element) !== value) return;
            pendingMedia.delete(element);
            styleMedia.set.call(element, value);
          }, 1500);
          return;
        }
        styleMedia.set.call(this, value);
      },
    });
  }

  // The app's own entry used to be `index-<hash>.js`; it is now a module script
  // such as `shared-960-<hash>.js`. Either way it must not run untranspiled.
  const isEntryScript = (node) =>
    node.src.includes("index") || (node.type === "module" && isAppModule(node.src));

  const observer = new MutationObserver((mutations) => {
    for (const mutation of mutations) {
      for (const node of mutation.addedNodes) {
        if (node.tagName === "SCRIPT" && node.src && isEntryScript(node)) {
          node.type = "javascript/blocked";
          const src = node.src;
          // The entry chunk is blocked at this point, so failing here means
          // nothing will ever render.
          const fail = (e) =>
            reportError(
              "Failed to transpile " + shortName(src) + ": " + (e && e.message ? e.message : e),
              true
            );
          try {
            Promise.resolve(window.LegacyTranspiler.loadCode(src)).catch(fail);
          } catch (e) {
            fail(e);
          }
        } else if (node.tagName === "LINK" && node.rel === "modulepreload") {
          // Let the app prepare the transpiled module too.
          prefetch(node.href);
          announceModulePreload(node);
        }
      }
    }
  });

  observer.observe(document.documentElement, {
    childList: true,
    subtree: true,
  });
})();
