// Theme picker shared by every page: Light, Dark, Old school. With no choice saved, the page follows the device setting.
(function () {
  const KEY = "penn.theme";
  const THEMES = [["light", "Light"], ["dark", "Dark"], ["classic", "Old school"]];
  const META = { light: "#f3f5f7", dark: "#0e151d", classic: "#efe6cf" };
  const root = document.documentElement;
  let saved = null;
  try { saved = localStorage.getItem(KEY); } catch (_) {}
  if (!THEMES.some(t => t[0] === saved)) saved = null;

  function effective() {
    return saved || (matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light");
  }
  function loadClassicFonts() {
    if (document.getElementById("classic-fonts")) return;
    const l = document.createElement("link");
    l.id = "classic-fonts"; l.rel = "stylesheet";
    l.href = "https://fonts.googleapis.com/css2?family=Old+Standard+TT:wght@400;700&family=Courier+Prime:wght@400;700&display=swap";
    document.head.appendChild(l);
  }
  function apply() {
    if (saved) root.setAttribute("data-theme", saved); else root.removeAttribute("data-theme");
    const eff = effective();
    if (eff === "classic") loadClassicFonts();
    const m = document.querySelector('meta[name="theme-color"]');
    if (m) m.setAttribute("content", META[eff]);
    document.querySelectorAll(".theme-pick button").forEach(b => b.setAttribute("aria-pressed", String(b.dataset.theme === eff)));
  }
  function render() {
    const el = document.getElementById("themePick");
    if (!el) return;
    el.innerHTML = THEMES.map(([id, label]) => `<button type="button" data-theme="${id}">${label}</button>`).join("");
    el.addEventListener("click", (e) => {
      const b = e.target.closest("button[data-theme]"); if (!b) return;
      saved = b.dataset.theme;
      try { localStorage.setItem(KEY, saved); } catch (_) {}
      apply();
    });
    apply();
  }
  apply();
  matchMedia("(prefers-color-scheme: dark)").addEventListener?.("change", apply);
  if (document.readyState === "loading") document.addEventListener("DOMContentLoaded", render); else render();
})();
