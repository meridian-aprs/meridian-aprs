// Starts the app, unless it is already open in another tab of this browser.
//
// Two tabs would log in to APRS-IS twice with the same callsign, which its
// servers don't allow, and both would send the same beacons (ADR-086).
(() => {
  const LOCK = 'meridian-app';

  // A tab that was just reloaded can hold its old lock for a moment.
  const WAIT_MS = 1000;

  const start = () => {
    const script = document.createElement('script');
    script.src = 'flutter_bootstrap.js';
    document.body.append(script);
  };

  /** Starts the app once the lock is ours, and keeps it until the tab closes. */
  async function startWithLock(options) {
    let held = false;
    try {
      await navigator.locks.request(LOCK, options, () => {
        held = true;
        start();
        return new Promise(() => {});
      });
    } catch (e) {
      if (!held) throw e;
      // Another tab took over. Reloading stops everything here, and then shows
      // the notice.
      location.reload();
    }
  }

  function showNotice() {
    const notice = document.getElementById('other-tab');
    notice.hidden = false;
    notice.querySelector('button').onclick = () => {
      notice.hidden = true;
      startWithLock({ steal: true }).catch(start);
    };
  }

  (async () => {
    let signal;
    try {
      signal = AbortSignal.timeout(WAIT_MS);
      await startWithLock({ signal });
    } catch {
      // Without working locks, two tabs are better than none.
      if (signal?.aborted) showNotice();
      else start();
    }
  })();
})();
