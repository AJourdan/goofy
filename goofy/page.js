// Runs in the page's own JavaScript world at document start, so it can wrap
// browser APIs before Facebook's code uses them. Keep it small: everything
// else lives in content.js, which runs isolated from the page.

(function () {
  // --- Don't hold on to the Mac's media keys -------------------------------
  //
  // Messenger plays message sounds through <audio> elements. Once an audio
  // element has played, macOS treats Goofy as the "Now Playing" app, so the
  // play/pause keys and Control Center control Goofy instead of your music.
  //
  // When an audio-only element finishes, unload its source so WebKit drops it
  // from Now Playing. The source is put back just before it plays again, so
  // the next sound (or voice message replay) still works. Paused media is left
  // alone, so a voice message you pause can still be resumed with the keys.

  const RELEASED = "__goofyReleasedSrc";
  const proto = HTMLMediaElement.prototype;
  const originalPlay = proto.play;

  function isAudioOnly(el) {
    return el instanceof HTMLAudioElement || (el.videoWidth === 0 && el.videoHeight === 0);
  }

  function restore(el) {
    const src = el[RELEASED];
    if (src === undefined) return;
    delete el[RELEASED];
    if (!el.getAttribute("src") && !el.querySelector("source")) {
      el.src = src;
    }
  }

  function release(el) {
    try {
      if (!isAudioOnly(el)) return;
      const src = el.currentSrc || el.src;
      if (!src || el.querySelector("source")) return;
      el[RELEASED] = src;
      el.removeAttribute("src");
      el.load();
    } catch (e) {
      // Never break playback because of this.
    }
  }

  const HOOKED = "__goofyEndedHooked";

  proto.play = function () {
    restore(this);
    // Listen on the element itself: Facebook often plays sounds with
    // `new Audio()`, which never joins the page, so a listener on the
    // document wouldn't hear its "ended" event.
    if (!this[HOOKED]) {
      this[HOOKED] = true;
      this.addEventListener("ended", () => release(this));
    }
    return originalPlay.apply(this, arguments);
  };

  // Facebook may also swap in a new source itself; if it does, forget ours.
  const srcDescriptor = Object.getOwnPropertyDescriptor(proto, "src");
  if (srcDescriptor && srcDescriptor.set) {
    Object.defineProperty(proto, "src", {
      configurable: true,
      enumerable: srcDescriptor.enumerable,
      get: srcDescriptor.get,
      set: function (value) {
        delete this[RELEASED];
        srcDescriptor.set.call(this, value);
      },
    });
  }
})();
