const root = document.documentElement;
const reducedMotion = window.matchMedia("(prefers-reduced-motion: reduce)");
const systemDarkMode = window.matchMedia("(prefers-color-scheme: dark)");
function remember(key, value) {
  try { localStorage.setItem(key, value); } catch { /* Session-only when storage is blocked. */ }
}

function resolvedTheme() {
  return root.dataset.theme || (systemDarkMode.matches ? "dark" : "light");
}

function updateThemeControls() {
  const theme = resolvedTheme();
  const isEnglish = root.lang === "en";
  document.querySelectorAll("[data-theme-toggle]").forEach((button) => {
    button.textContent = theme === "dark" ? "☀︎" : "☾";
    button.setAttribute("aria-label", theme === "dark"
      ? (isEnglish ? "Use light appearance" : "切换到浅色外观")
      : (isEnglish ? "Use dark appearance" : "切换到深色外观"));
  });
}

document.querySelectorAll("[data-theme-toggle]").forEach((button) => {
  button.addEventListener("click", () => {
    const current = resolvedTheme();
    const next = current === "dark" ? "light" : "dark";
    root.dataset.theme = next;
    remember("fanshu-theme", next);
    updateThemeControls();
  });
});
updateThemeControls();
systemDarkMode.addEventListener?.("change", () => {
  if (!root.dataset.theme) updateThemeControls();
});

const header = document.querySelector(".site-header");
const hero = document.querySelector(".hero");
if (header && hero && "IntersectionObserver" in window) {
  const headerObserver = new IntersectionObserver(([entry]) => {
    header.classList.toggle("is-past-hero", !entry.isIntersecting);
  }, { threshold: 0.01, rootMargin: "-64px 0px 0px" });
  headerObserver.observe(hero);
}

document.querySelectorAll("[data-lang]").forEach((link) => {
  link.addEventListener("click", () => remember("fanshu-lang", link.dataset.lang));
});

const nav = document.querySelector("[data-nav]");
const menuButton = document.querySelector("[data-menu]");
menuButton?.addEventListener("click", () => {
  const isOpen = nav?.classList.toggle("is-open") ?? false;
  menuButton.setAttribute("aria-expanded", String(isOpen));
});

nav?.querySelectorAll("a").forEach((link) => {
  link.addEventListener("click", () => {
    nav.classList.remove("is-open");
    menuButton?.setAttribute("aria-expanded", "false");
  });
});

const revealElements = document.querySelectorAll(".reveal");
if (reducedMotion.matches || !("IntersectionObserver" in window)) {
  revealElements.forEach((element) => element.classList.add("is-visible"));
} else {
  const revealObserver = new IntersectionObserver((entries, observer) => {
    entries.forEach((entry) => {
      if (!entry.isIntersecting) return;
      entry.target.classList.add("is-visible");
      observer.unobserve(entry.target);
    });
  }, { threshold: 0.12, rootMargin: "0px 0px -35px" });
  revealElements.forEach((element) => revealObserver.observe(element));
}

function syncRange(range) {
  const minimum = Number(range.min || 0);
  const maximum = Number(range.max || 100);
  const progress = ((Number(range.value) - minimum) / (maximum - minimum)) * 100;
  range.style.setProperty("--range-progress", `${progress}%`);
  const output = range.closest("label")?.querySelector("output");
  if (output && range.closest(".display-row")) {
    output.textContent = `${range.value}%`;
    document.querySelector("[data-external-meter]").style.width = `${progress}%`;
  }
}

document.querySelectorAll('input[type="range"]').forEach((range) => {
  syncRange(range);
  range.addEventListener("input", () => syncRange(range));
});

const demoTabs = [...document.querySelectorAll("[data-demo-tab]")];
function activateDemo(name) {
  demoTabs.forEach((tab) => {
    const selected = tab.dataset.demoTab === name;
    tab.setAttribute("aria-selected", String(selected));
    tab.tabIndex = selected ? 0 : -1;
  });
  document.querySelectorAll("[data-demo-copy]").forEach((copy) => copy.classList.toggle("is-active", copy.dataset.demoCopy === name));
  document.querySelectorAll("[data-demo-canvas]").forEach((canvas) => { canvas.hidden = canvas.dataset.demoCanvas !== name; });
}
demoTabs.forEach((tab, index) => {
  const name = tab.dataset.demoTab;
  const panel = document.querySelector(`[data-demo-canvas="${name}"]`);
  tab.id = `tab-${name}`;
  panel.id = `demo-${name}`;
  tab.setAttribute("aria-controls", panel.id);
  panel.setAttribute("role", "tabpanel");
  panel.setAttribute("aria-labelledby", tab.id);
  tab.addEventListener("click", () => activateDemo(name));
  tab.addEventListener("keydown", (event) => {
    const next = { ArrowLeft: index - 1, ArrowRight: index + 1, Home: 0, End: demoTabs.length - 1 }[event.key];
    if (next === undefined) return;
    event.preventDefault();
    const target = demoTabs[(next + demoTabs.length) % demoTabs.length];
    target.focus();
    target.click();
  });
});
activateDemo(location.hash === "#f50" ? "f50" : "display");
document.querySelectorAll('a[href="#f50"]').forEach((link) => {
  link.addEventListener("click", () => activateDemo("f50"));
});
window.addEventListener("hashchange", () => {
  if (location.hash === "#f50") activateDemo("f50");
});

const signalRange = document.querySelector("[data-f50-range]");
const signalHeader = document.querySelector("[data-f50-header]");
const signalBars = document.querySelector(".f50-demo .signal-bars");
// Example snapshots, not a conversion between bars and radio measurements.
const samples = [null, [-118, -4], [-109, 2], [-101, 9], [-93, 16], [-83, 23]];
function updateSignal() {
  const level = signalRange.valueAsNumber;
  const sample = samples[level];
  const english = root.lang === "en";
  const label = english ? `${level} ${level === 1 ? "bar" : "bars"}` : `${level} 格`;
  const snr = sample ? `${sample[1]} dB` : "--";
  const readings = {
    none: "",
    signal: sample ? `5G ${sample[0]} dBm` : label,
    snr: `5G SNR ${snr}`,
    band: sample ? "5G n41" : "--",
    remaining: english ? "Data left 410 GB" : "剩余流量 410 GB"
  };
  const title = readings[signalHeader.value];
  document.querySelector("[data-f50-reading]").textContent = title ? `: ${title}` : "";
  document.querySelector("[data-band]").textContent = sample ? "n41" : "--";
  document.querySelector("[data-snr]").textContent = snr;
  signalBars.hidden = signalHeader.value === "remaining";
  signalBars.dataset.strength = level;
  signalBars.setAttribute("aria-label", label);
  signalRange.setAttribute("aria-valuetext", label);
  signalRange.parentElement.querySelector("output").textContent = `${level} / 5`;
}
signalRange.addEventListener("input", updateSignal);
signalHeader.addEventListener("change", updateSignal);
updateSignal();

const brightnessRange = document.querySelector("[data-demo-brightness]");
const brightnessOutput = document.querySelector("[data-demo-brightness-output]");
const screenName = document.querySelector("[data-screen-name]");
const screenLayout = document.querySelector(".screen-layout");
const screenValues = { "built-in": 46, external: 20 };
const screenLabels = {
  "built-in": document.documentElement.lang === "en" ? "Retina Display" : "视网膜显示器",
  external: "PG271Q"
};
let selectedScreen = "external";

function updateBrightness(value) {
  const next = Math.max(0, Math.min(100, Number(value)));
  screenValues[selectedScreen] = next;
  if (brightnessRange) {
    brightnessRange.value = String(next);
    syncRange(brightnessRange);
  }
  if (brightnessOutput) brightnessOutput.textContent = `${next}%`;
  const screen = document.querySelector(`[data-screen="${selectedScreen}"]`);
  const label = screen?.querySelector("small");
  if (label) label.textContent = selectedScreen === "external" ? `DDC ${next}%` : "macOS";
}

document.querySelectorAll("[data-screen]").forEach((screen) => {
  screen.addEventListener("click", () => {
    selectedScreen = screen.dataset.screen;
    document.querySelectorAll("[data-screen]").forEach((item) => item.classList.toggle("selected", item === screen));
    screenLayout?.classList.toggle("built-in-target", selectedScreen === "built-in");
    if (screenName) screenName.textContent = screenLabels[selectedScreen];
    updateBrightness(screenValues[selectedScreen]);
  });
});

brightnessRange?.addEventListener("input", () => updateBrightness(brightnessRange.value));
document.querySelectorAll("[data-brightness-step]").forEach((button) => {
  button.addEventListener("click", () => updateBrightness(screenValues[selectedScreen] + Number(button.dataset.brightnessStep)));
});

const dpiRange = document.querySelector("[data-dpi-range]");
const dpiOutput = document.querySelector("[data-dpi-output]");
function updateDPI(value) {
  const next = Math.max(400, Math.min(8000, Number(value)));
  if (dpiRange) {
    dpiRange.value = String(next);
    syncRange(dpiRange);
  }
  if (dpiOutput) dpiOutput.textContent = String(next);
  document.querySelectorAll("[data-dpi]").forEach((button) => button.classList.toggle("selected", Number(button.dataset.dpi) === next));
}
dpiRange?.addEventListener("input", () => updateDPI(dpiRange.value));
document.querySelectorAll("[data-dpi]").forEach((button) => button.addEventListener("click", () => updateDPI(button.dataset.dpi)));

document.querySelectorAll(".faq-list details").forEach((detail) => {
  detail.addEventListener("toggle", () => {
    if (!detail.open) return;
    document.querySelectorAll(".faq-list details").forEach((other) => {
      if (other !== detail) other.open = false;
    });
  });
});

const clockNodes = document.querySelectorAll(".panel-topbar time, [data-demo-clock]");
function updateClock() {
  const now = new Date();
  const value = new Intl.DateTimeFormat(document.documentElement.lang, { hour: "2-digit", minute: "2-digit", hour12: false }).format(now);
  clockNodes.forEach((node) => { node.textContent = value; });
}
updateClock();
window.setInterval(updateClock, 60_000);

const livePanel = document.querySelector("[data-live-panel]");
let panelIsVisible = true;
if (livePanel && "IntersectionObserver" in window) {
  const panelObserver = new IntersectionObserver(([entry]) => { panelIsVisible = entry.isIntersecting; }, { threshold: 0.05 });
  panelObserver.observe(livePanel);
}

let liveTick = 0;
window.setInterval(() => {
  if (!panelIsVisible || document.hidden || reducedMotion.matches) return;
  liveTick += 1;
  const cpu = 12 + ((liveTick * 7) % 9);
  const memory = 57 + ((liveTick * 3) % 4);
  const cpuNode = document.querySelector('[data-live-value="cpu"]');
  const memoryNode = document.querySelector('[data-live-value="memory"]');
  const memoryBar = document.querySelector('[data-live-bar="memory"]');
  if (cpuNode) cpuNode.textContent = String(cpu);
  if (memoryNode) memoryNode.textContent = String(memory);
  if (memoryBar) memoryBar.style.width = `${memory}%`;
}, 2800);
