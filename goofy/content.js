window.__GOOFY = {
  ALT_TEXT_TO_EMOJI: {
    "(Y)": "👍",
    "❤": "❤️",
  },

  // Snippets that mean the latest message is your own. Facebook localizes the
  // "You: " prefix, so English alone misses non-English accounts (issue #519).
  // Add your language here if your own messages still trigger notifications.
  IGNORED_SNIPPET_PREFIXES: [
    "You sent ", // "You sent an attachment.", "You sent a photo.", ...
    "You: ", // English
    "Ty: ", // Polish
    "Du: ", // German
    "Vous : ", // French
    "Vous: ",
    "Tú: ", // Spanish
    "Tu: ", // Italian, Portuguese (Portugal)
    "Você: ", // Portuguese (Brazil)
    "Jij: ", // Dutch
  ],

  // Facebook ships auto-generated CSS class names that change when Facebook
  // updates its site. Every such class Goofy depends on lives here, so when
  // notifications or the badge break, this is the one place to update.
  // Run window.__GOOFY.checkSelectors() in the Web Inspector to see which
  // ones still match.
  SELECTORS: {
    threadList: '[role="navigation"] [role="grid"]',
    threadLink: '[role="navigation"] [role="row"] a',
    firstTab: '[role="tablist"] [role="tab"]',
    threadName: "span.xlyipyv",
    snippet: "div.xi81zsa span",
    unreadDot: '[role="button"] .x1spa7qu',
    mutedIcon: "svg.x14rh7hd",
    screenReaderOnly: "x1i1rx1s",
  },

  // How long to collect a burst of chat-list changes into one scan.
  SCAN_DELAY_MS: 100,

  // Set to true to send diagnostics to the app's log. Off by default: every
  // log crosses into Swift, and the badge path logs on each scan.
  DEBUG: false,

  threadSnapshots: null,
  lastBadgeCount: null,
  pageReady: false,

  postToNative: function (message) {
    if (
      window.webkit &&
      window.webkit.messageHandlers &&
      window.webkit.messageHandlers.goofy
    ) {
      window.webkit.messageHandlers.goofy.postMessage(message);
    }
  },

  getTextWithImageAlts: function (element) {
    if (!element) return "";

    let result = "";
    for (const node of element.childNodes) {
      if (node.nodeType === Node.TEXT_NODE) {
        result += node.textContent;
      } else if (node.nodeType === Node.ELEMENT_NODE) {
        // Skip screen-reader-only elements (e.g. "Ungelesene Nachricht:")
        if (node.classList.contains(this.SELECTORS.screenReaderOnly)) continue;
        if (node.tagName === "IMG") {
          const alt = node.alt || "";
          result += this.ALT_TEXT_TO_EMOJI[alt] || alt;
        } else {
          result += this.getTextWithImageAlts(node);
        }
      }
    }
    return result;
  },

  log: function (message) {
    if (!this.DEBUG) return;
    const timestamp = new Date().toISOString();
    const logEntry = `[${timestamp}] ${message}`;
    console.log(`[Goofy] ${logEntry}`);
    this.postToNative({ type: "log", message: logEntry });
  },

  // --- Reusable observer that re-attaches when the element is removed ---
  //
  // Facebook's page changes constantly. Watching all of document.body just to
  // notice when the thread list gets replaced made Goofy do work on every
  // change anywhere in the page (issue #509). Instead, we check every few
  // seconds whether the element is still attached, and only scan the thread
  // list once its changes have settled.

  observe: function (selector, callback, options = {}) {
    const {
      subtree = true,
      childList = true,
      characterData = true,
      // Unread dots and tab selection change through attributes, not only
      // added or removed elements, so watch those too.
      attributeFilter = ["class", "aria-selected", "aria-label"],
      findInterval = 300,
      retryInterval = 3000,
      delayMs = this.SCAN_DELAY_MS,
      onSetup = null,
      onRemove = null,
    } = options;

    let contentObserver = null;
    let removalCheck = null;
    let scanTimer = null;

    const setup = () => {
      const element = document.querySelector(selector);
      if (!element) {
        // Poll quickly so the badge and notifications start as soon as
        // Messenger renders the chat list, not up to seconds later.
        setTimeout(setup, findInterval);
        return;
      }

      this.log(`observe(${selector}): attached`);
      if (onSetup) onSetup(element);

      contentObserver?.disconnect();
      // Collect a burst of changes (typing indicators, presence, timestamps)
      // into one scan. The scan runs a fixed delay after the first change, so
      // a page that never stops changing can't postpone it forever.
      contentObserver = new MutationObserver(() => {
        if (scanTimer) return;
        scanTimer = setTimeout(() => {
          scanTimer = null;
          callback(element);
        }, delayMs);
      });
      contentObserver.observe(element, {
        subtree,
        childList,
        characterData,
        attributes: true,
        attributeFilter,
      });

      clearInterval(removalCheck);
      removalCheck = setInterval(() => {
        if (element.isConnected) return;
        this.log(`observe(${selector}): removed, re-attaching`);
        clearInterval(removalCheck);
        clearTimeout(scanTimer);
        scanTimer = null;
        contentObserver?.disconnect();
        if (onRemove) onRemove();
        setup();
      }, retryInterval);
    };

    setup();
  },

  // --- Badge count ---

  updateBadgeCount: function () {
    // The thread list only shows chats on the first tab; on other tabs it
    // would count the wrong rows, so keep the last count until the user
    // returns (the list is rebuilt then, which recounts via onSetup).
    const firstTab = document.querySelector(this.SELECTORS.firstTab);
    if (firstTab && firstTab.getAttribute("aria-selected") !== "true") return;

    const count = this.getThreads().filter((t) => t.isUnread).length;
    if (count === this.lastBadgeCount) return;
    this.lastBadgeCount = count;
    this.postToNative({ type: "badge", count });
    this.log(`Badge count: ${count}`);
  },

  // --- New message detection ---

  getThreads: function () {
    const S = this.SELECTORS;
    return Array.from(document.querySelectorAll(S.threadLink))
      .map((a, index) => ({
        threadKey: a.getAttribute("href"),
        threadName: a.querySelector(S.threadName)?.textContent,
        snippet: this.getTextWithImageAlts(a.querySelector(S.snippet)),
        isUnread: !!a.querySelector(S.unreadDot),
        isMuted: !!a.querySelector(S.mutedIcon),
        position: index,
      }))
      .filter((t) => Boolean(t.threadKey));
  },

  isOwnMessage: function (snippet) {
    // Facebook sometimes uses non-breaking or narrow spaces (e.g. French
    // "Vous : "), so normalize whitespace before comparing.
    const normalized = snippet.replace(/[\u00a0\u202f]/g, " ");
    return this.IGNORED_SNIPPET_PREFIXES.some((prefix) =>
      normalized.startsWith(prefix),
    );
  },

  checkForNewMessages: function () {
    const threads = this.getThreads();

    let firstRun = false;
    if (threads.length > 0 && this.threadSnapshots == null) {
      this.threadSnapshots = new Map();
      firstRun = true;
    }

    const readThreadKeys = [];
    threads.forEach((thread) => {
      const prev = this.threadSnapshots.get(thread.threadKey);
      this.threadSnapshots.set(thread.threadKey, thread);

      if (!thread.isUnread) {
        // Read since the last scan: clear its banner from Notification Center
        if (prev && prev.isUnread) readThreadKeys.push(thread.threadKey);
        return;
      }
      if (thread.isMuted) return;

      let shouldNotify = false;

      if (prev) {
        if (!prev.isUnread) {
          shouldNotify = true;
        } else if (thread.snippet !== prev.snippet) {
          shouldNotify = true;
        }
      } else {
        if (thread.position === 0 && !firstRun) {
          shouldNotify = true;
        }
      }

      if (shouldNotify) {
        if (this.isOwnMessage(thread.snippet)) return;

        this.postToNative({
          type: "notification",
          title: thread.threadName,
          body: thread.snippet,
          threadKey: thread.threadKey,
        });
      }
    });

    if (readThreadKeys.length) {
      this.postToNative({ type: "read", threadKeys: readThreadKeys });
    }
  },

  // --- Actions called from Swift ---

  // Called when the app comes to the foreground: recount unread threads so the
  // badge can't stay stale after messages were read (issue #528).
  refresh: function () {
    if (!this.pageReady && this.isReady()) {
      this.pageReady = true;
      this.postToNative({ type: "ready" });
    }
    this.lastBadgeCount = null;
    this.updateBadgeCount();
  },

  // Called from Swift every few seconds. The call itself keeps WebKit from
  // suspending the page while the window is hidden; re-scanning also
  // recovers notifications and the badge if the observer missed a change.
  keepAlive: function () {
    this.checkForNewMessages();
    this.updateBadgeCount();
  },

  // --- Right-click downloads ---
  //
  // WebKit's "Download Image" menu item doesn't say which image was clicked,
  // so remember what was under the pointer when the menu opened.

  lastContextMenu: null,

  trackContextMenu: function () {
    document.addEventListener(
      "contextmenu",
      (event) => {
        // Facebook often lays a transparent layer over photos and videos,
        // so look at everything under the pointer, not just the top element.
        const stack = document.elementsFromPoint(event.clientX, event.clientY);
        const find = (selector) => {
          for (const el of stack) {
            const match = el.closest(selector);
            if (match) return match;
          }
          return null;
        };
        const img = find("img");
        const media = find("video, audio");
        const link = find("a[href]");
        this.lastContextMenu = {
          image: img ? img.currentSrc || img.src : null,
          media: media ? media.currentSrc || media.src : null,
          link: link ? link.href : null,
        };
      },
      true,
    );
  },

  contextMenuURL: function (kind) {
    const target = this.lastContextMenu;
    if (!target) return null;
    return target[kind] || target.image || target.media || target.link || null;
  },

  // Saves a blob: or data: URL that only the page can read.
  saveURL: function (url) {
    const a = document.createElement("a");
    a.href = url;
    a.download = "";
    a.style.display = "none";
    document.body.appendChild(a);
    a.click();
    a.remove();
  },

  // --- Keep page controls out from under the window buttons ---
  //
  // The red/yellow/green window buttons sit on top of the page's top-left
  // corner. Messenger's normal layout leaves that corner empty, but some
  // screens (such as Marketplace chats) put a back arrow there, where it
  // can't be seen or clicked. Nudge any such control to the right.

  TRAFFIC_LIGHTS: { width: 80, height: 52 }, // in window points
  zoom: 1,

  setZoom: function (zoom) {
    this.zoom = zoom > 0 ? zoom : 1;
    this.avoidTrafficLights();
  },

  avoidTrafficLights: function () {
    const w = this.TRAFFIC_LIGHTS.width / this.zoom;
    const h = this.TRAFFIC_LIGHTS.height / this.zoom;
    const points = [
      [w * 0.25, h * 0.5],
      [w * 0.5, h * 0.5],
      [w * 0.8, h * 0.5],
      [w * 0.5, h * 0.3],
      [w * 0.5, h * 0.75],
    ];
    for (const [x, y] of points) {
      const target = document
        .elementFromPoint(x, y)
        ?.closest('a, button, [role="button"], [role="link"]');
      if (!target || target.dataset.goofyMoved) continue;
      const rect = target.getBoundingClientRect();
      // Skip large things like whole chat rows; only small controls.
      if (rect.width > w * 2 || rect.height > h * 2) continue;
      if (rect.left >= w) continue;
      const current = parseFloat(getComputedStyle(target).marginLeft) || 0;
      target.style.setProperty(
        "margin-left",
        `${current + Math.ceil(w - rect.left)}px`,
        "important",
      );
      target.dataset.goofyMoved = "1";
      this.log("Moved a control out from under the window buttons");
    }
  },

  // Debug helper: reports how many elements each selector matches. A count of
  // 0 while chats are visible means Facebook changed that class name.
  checkSelectors: function () {
    const S = this.SELECTORS;
    const result = {};
    for (const [name, selector] of Object.entries(S)) {
      const css = name === "screenReaderOnly" ? `.${selector}` : selector;
      result[name] = document.querySelectorAll(css).length;
    }
    console.table(result);
    return result;
  },

  navigateToThread: function (threadKey) {
    // Only ever go to a Messenger chat on this site
    const url = new URL(threadKey, window.location.href);
    if (url.origin !== window.location.origin || !url.pathname.startsWith("/messages/")) {
      return;
    }
    const link = Array.from(document.querySelectorAll("a[href]")).find(
      (a) => a.getAttribute("href") === threadKey,
    );
    if (link) {
      link.click();
    } else {
      window.location.href = threadKey;
    }
  },

  newMessage: function () {
    const link = document.querySelector('a[href="/messages/new/"]');
    if (link) {
      link.click();
    } else {
      window.location.href = "/messages/new/";
    }
  },

  focusSearch: function () {
    const input = document.querySelector(
      '[role="navigation"] input[type="search"]',
    );
    if (input) {
      input.click();
      input.focus();
    }
  },

  // True once Messenger's chat list is on screen; tells the app to hide its
  // loading screen.
  isReady: function () {
    return !!document.querySelector(this.SELECTORS.threadList);
  },

  // --- Init ---

  init: function () {
    this.log("Initializing Goofy");

    this.observe(this.SELECTORS.threadList, () => {
      this.checkForNewMessages();
      this.updateBadgeCount();
    }, {
      onSetup: () => {
        if (!this.pageReady) {
          this.pageReady = true;
          this.postToNative({ type: "ready" });
        }
        // Record the chats as they are now, so the first change is compared
        // against them (no notifications are sent for this first look)
        this.checkForNewMessages();
        this.lastBadgeCount = null;
        this.updateBadgeCount();
      },
      onRemove: () => { this.threadSnapshots = null; },
    });

    this.trackContextMenu();

    // Recount when the window comes back into view, and after the page is
    // restored from the back/forward cache.
    window.addEventListener("focus", () => this.refresh());
    document.addEventListener("visibilitychange", () => {
      if (document.visibilityState === "visible") this.refresh();
    });
    window.addEventListener("pageshow", (event) => {
      if (!event.persisted) return;
      this.pageReady = false;
      this.threadSnapshots = null;
      this.refresh();
    });

    // Cheap (a few hit tests), and only while the window is visible.
    setInterval(() => {
      if (document.visibilityState === "visible") this.avoidTrafficLights();
    }, 1000);
  },
};

window.__GOOFY.init();
