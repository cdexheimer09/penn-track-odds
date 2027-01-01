// Links out to NJ TRANSIT's own tools. NJ TRANSIT publishes no deep links into its app, so:
// - Android: open the app itself (falls back to the Play Store if it isn't installed).
// - iPhone/iPad: the App Store page, which shows "Open" when the app is installed.
// - Elsewhere: NJ TRANSIT's app page.
// DepartureVision (live station board) is NJ TRANSIT's web page for one station.
window.NJT = (function () {
  const PLAY = "https://play.google.com/store/apps/details?id=com.njtransit.njtapp";
  const IOS = "https://apps.apple.com/us/app/nj-transit-mobile-app/id589549928";
  const ua = navigator.userAgent || "";
  const android = /Android/i.test(ua);
  const ios = /iPhone|iPad|iPod/i.test(ua) || (navigator.platform === "MacIntel" && navigator.maxTouchPoints > 1);
  return {
    appUrl() {
      if (android) return `intent://#Intent;package=com.njtransit.njtapp;S.browser_fallback_url=${encodeURIComponent(PLAY)};end`;
      if (ios) return IOS;
      return "https://www.njtransit.com/app";
    },
    dvUrl(stationName) {
      return stationName ? `https://www.njtransit.com/dv-to/${encodeURIComponent(stationName)}` : "https://www.njtransit.com/dv-to";
    },
  };
})();
