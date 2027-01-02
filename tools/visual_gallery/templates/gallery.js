const DATA = JSON.parse(document.getElementById("gallery-data").textContent);
const DOMAINS = DATA.domains || [...new Set(DATA.journeys.map(j => j.domain))];
const JOURNEY_MAP = new Map(DATA.journeys.map(j => [j.name, j]));

const state = {
  view: "overview",       // "overview" | "domain" | "journey"
  selectedDomain: null,
  selectedJourney: null,
  expandedDomains: new Set(DOMAINS.length <= 2 ? DOMAINS : [DOMAINS[0]]),
  showVideo: true,
  preferAudio: true,
  showOverlayCaptions: true,
  selectedLang: "en",
  initialSeekTime: null,
  showQa: false,
  playbackRate: 1.0,
  pauseAtSteps: false,
  search: "",
  onlyFindings: false,
  onlyDiff: false,
  preferDark: false,
  flatSteps: [],
  modalIdx: -1,
  showFindings: true,
  showWidgets: false,
  compareMode: "none",
  split: 50,
  highlightWidget: -1
};

const QA_COUNT = DATA.journeys.filter(j => j.tier === "qa").length;
const qaToggleBtn = document.getElementById("qaToggle");
if (QA_COUNT > 0) {
  qaToggleBtn.style.display = "";
  qaToggleBtn.textContent = `Show QA tests (${QA_COUNT})`;
}
if (DATA.hasDark) document.getElementById("themeToggle").style.display = "";
if (DATA.hasBaseline) document.getElementById("onlyDiff").style.display = "";

function esc(s) {
  return String(s ?? "").replace(/[&<>"']/g, c => ({
    "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;"
  }[c]));
}

function fmtTime(s) {
  const m = Math.floor(s / 60), sec = (s % 60).toFixed(1).padStart(4, "0");
  return `${m}:${sec}`;
}

function fmtDuration(ms) {
  if (ms >= 1000) return `${(ms / 1000).toFixed(1)} s`;
  return `${ms} ms`;
}

function stepImg(step) {
  return (state.preferDark && step.darkImage) ? step.darkImage : step.image;
}

function coverImg(journey) {
  return (state.preferDark && journey.coverDarkImage) ? journey.coverDarkImage : journey.coverImage;
}

function isFiltered() {
  return Boolean(state.search.trim() || state.onlyFindings || state.onlyDiff);
}

function filterStep(journey, step) {
  if (state.onlyFindings && step.findings.length === 0) return false;
  if (state.onlyDiff && (!step.diff || step.diff.percent === 0)) return false;
  const q = state.search.trim().toLowerCase();
  if (!q) return true;
  return journey.name.toLowerCase().includes(q)
      || (journey.title || "").toLowerCase().includes(q)
      || journey.domain.toLowerCase().includes(q)
      || (journey.subcategory || "").toLowerCase().includes(q)
      || step.name.toLowerCase().includes(q);
}

function getFilteredJourneys() {
  const out = [];
  for (const j of DATA.journeys) {
    if (j.tier === "qa" && !state.showQa) continue;
    const steps = j.steps.filter(s => filterStep(j, s));
    if (isFiltered() && steps.length === 0) continue;
    out.push({ journey: j, matchedSteps: steps });
  }
  return out;
}

function getVisibleTierJourneys() {
  return DATA.journeys.filter(j => state.showQa || j.tier !== "qa");
}

function groupBySubcategory(items) {
  const groups = new Map();
  for (const item of items) {
    const sub = item.journey.subcategory || "General";
    if (!groups.has(sub)) groups.set(sub, []);
    groups.get(sub).push(item);
  }
  return [...groups.entries()];
}

function syncHash(replace = false) {
  let hash = "#overview";
  if (state.modalIdx >= 0 && state.flatSteps[state.modalIdx]) {
    const { journey, step } = state.flatSteps[state.modalIdx];
    hash = `#step=${encodeURIComponent(journey.name)}/${step.index}`;
  } else if (state.view === "journey" && state.selectedJourney) {
    hash = `#journey=${encodeURIComponent(state.selectedJourney)}`;
  } else if (state.view === "domain" && state.selectedDomain) {
    hash = `#domain=${encodeURIComponent(state.selectedDomain)}`;
  }
  if (location.hash !== hash) {
    if (replace) history.replaceState(null, "", hash);
    else history.pushState(null, "", hash);
  }
}

function parseQuerySeekTime() {
  try {
    const params = new URLSearchParams(location.search);
    const raw = params.get("t");
    if (raw !== null && raw !== "") {
      const val = Number(raw);
      if (Number.isFinite(val) && val >= 0) return val;
    }
  } catch (_) {}
  return null;
}

function applyHash() {
  const h = location.hash || "";
  state.initialSeekTime = parseQuerySeekTime();
  if (h.startsWith("#step=")) {
    const raw = h.slice(6);
    const slash = raw.lastIndexOf("/");
    if (slash > 0) {
      const jName = decodeURIComponent(raw.slice(0, slash));
      const idxNum = Number(raw.slice(slash + 1));
      const j = JOURNEY_MAP.get(jName);
      if (j) {
        if (j.tier === "qa" && !state.showQa) {
          state.showQa = true;
          qaToggleBtn.classList.add("active");
        }
        state.view = "journey";
        state.selectedDomain = j.domain;
        state.selectedJourney = j.name;
        state.expandedDomains.add(j.domain);
        render(false);
        const found = state.flatSteps.findIndex(e => e.journey.name === jName && e.step.index === idxNum);
        if (found >= 0) openModal(found, false);
        return;
      }
    }
  } else if (h.startsWith("#journey=")) {
    const raw = h.slice(9);
    let jPart = raw;
    let seekVal = state.initialSeekTime;
    const amp = raw.indexOf("&");
    if (amp >= 0) {
      jPart = raw.slice(0, amp);
      const qParams = new URLSearchParams(raw.slice(amp + 1));
      if (qParams.has("t")) {
        const parsed = Number(qParams.get("t"));
        if (Number.isFinite(parsed) && parsed >= 0) seekVal = parsed;
      }
    } else {
      const atIdx = raw.lastIndexOf("@");
      if (atIdx > 0) {
        const parsed = Number(raw.slice(atIdx + 1));
        if (Number.isFinite(parsed) && parsed >= 0) {
          jPart = raw.slice(0, atIdx);
          seekVal = parsed;
        }
      }
    }
    const jName = decodeURIComponent(jPart);
    const j = JOURNEY_MAP.get(jName);
    if (j) {
      closeModal(false);
      if (j.tier === "qa" && !state.showQa) {
        state.showQa = true;
        qaToggleBtn.classList.add("active");
      }
      state.initialSeekTime = seekVal;
      state.view = "journey";
      state.selectedDomain = j.domain;
      state.selectedJourney = j.name;
      state.expandedDomains.add(j.domain);
      render(false);
      return;
    }
  } else if (h.startsWith("#domain=")) {
    const dom = decodeURIComponent(h.slice(8));
    if (DOMAINS.includes(dom)) {
      closeModal(false);
      state.view = "domain";
      state.selectedDomain = dom;
      state.selectedJourney = null;
      state.expandedDomains.add(dom);
      render(false);
      return;
    }
  }
  closeModal(false);
  state.view = "overview";
  state.selectedDomain = null;
  state.selectedJourney = null;
  render(false);
}

function selectOverview() {
  state.view = "overview";
  state.selectedDomain = null;
  state.selectedJourney = null;
  document.getElementById("navTree").classList.remove("open");
  render(true);
  document.getElementById("mainPane").scrollTop = 0;
}

function selectDomain(dom) {
  state.view = "domain";
  state.selectedDomain = dom;
  state.selectedJourney = null;
  state.expandedDomains.add(dom);
  document.getElementById("navTree").classList.remove("open");
  render(true);
  document.getElementById("mainPane").scrollTop = 0;
}

function selectJourney(jName) {
  const j = JOURNEY_MAP.get(jName);
  if (!j) return;
  state.view = "journey";
  state.selectedDomain = j.domain;
  state.selectedJourney = j.name;
  state.expandedDomains.add(j.domain);
  document.getElementById("navTree").classList.remove("open");
  render(true);
  document.getElementById("mainPane").scrollTop = 0;
}

function renderHeaderStats() {
  const tierJourneys = getVisibleTierJourneys();
  let totalSteps = 0, totalFindings = 0, passedCount = 0;
  for (const j of tierJourneys) {
    if (j.passed) passedCount++;
    totalSteps += j.steps.length;
    totalFindings += j.findingCount;
  }
  const activeDomains = new Set(tierJourneys.map(j => j.domain)).size;
  document.getElementById("stats").innerHTML = `
    <span class="pill ${passedCount === tierJourneys.length ? 'ok' : 'err'}">${passedCount}/${tierJourneys.length} passed</span>
    <span class="pill">${activeDomains} categories</span>
    <span class="pill">${totalSteps} steps</span>
    <span class="pill ${totalFindings ? 'err' : 'ok'}">${totalFindings} findings</span>
    <span class="pill">${state.preferDark ? 'dark' : esc(DATA.theme)} &middot; ${DATA.pixelScale}x</span>
  `;
}

function renderSidebar(filtered) {
  const nav = document.getElementById("navScroll");
  nav.innerHTML = "";

  const byDomain = new Map(DOMAINS.map(d => [d, []]));
  for (const item of filtered) {
    if (!byDomain.has(item.journey.domain)) byDomain.set(item.journey.domain, []);
    byDomain.get(item.journey.domain).push(item);
  }

  const ovBtn = document.createElement("button");
  ovBtn.className = "nav-overview" + (state.view === "overview" ? " active" : "");
  ovBtn.innerHTML = `<span>All Categories</span><span class="tree-count">${filtered.length}</span>`;
  ovBtn.onclick = selectOverview;
  nav.appendChild(ovBtn);

  const autoExpand = isFiltered();
  for (const [dom, items] of byDomain.entries()) {
    if (autoExpand && items.length === 0) continue;
    const isExpanded = autoExpand || state.expandedDomains.has(dom);
    const hasErr = items.some(x => !x.journey.passed || x.journey.findingCount > 0);

    const wrap = document.createElement("div");
    wrap.className = "tree-domain";

    const row = document.createElement("div");
    row.className = "tree-domain-row" + (state.view === "domain" && state.selectedDomain === dom ? " active" : "");

    const chev = document.createElement("button");
    chev.className = "tree-chev";
    chev.textContent = isExpanded ? "▾" : "▸";
    chev.title = isExpanded ? "Collapse" : "Expand";
    chev.onclick = (e) => {
      e.stopPropagation();
      if (state.expandedDomains.has(dom)) state.expandedDomains.delete(dom);
      else state.expandedDomains.add(dom);
      renderSidebar(filtered);
    };

    const domBtn = document.createElement("button");
    domBtn.className = "tree-domain-btn";
    domBtn.innerHTML = `
      <span style="display:flex;align-items:center;gap:7px;min-width:0">
        <span class="status-dot ${hasErr ? 'err' : ''}"></span>
        <span class="tree-domain-label">${esc(dom)}</span>
      </span>
      <span class="tree-count">${items.length}</span>
    `;
    domBtn.onclick = () => selectDomain(dom);

    row.appendChild(chev);
    row.appendChild(domBtn);
    wrap.appendChild(row);

    const children = document.createElement("div");
    children.className = "tree-children" + (isExpanded ? "" : " collapsed");

    for (const [subcat, subItems] of groupBySubcategory(items)) {
      const sc = document.createElement("div");
      sc.className = "tree-subcat";
      sc.textContent = subcat;
      children.appendChild(sc);

      for (const { journey: j, matchedSteps } of subItems) {
        const jBtn = document.createElement("button");
        jBtn.className = "tree-journey" + (state.view === "journey" && state.selectedJourney === j.name ? " active" : "");
        const dotCls = !j.passed ? "err" : (j.findingCount ? "err" : "");
        const badge = j.findingCount
          ? `<span class="tree-badge err">${j.findingCount}!</span>`
          : `<span class="tree-badge">${matchedSteps.length}</span>`;
        jBtn.innerHTML = `
          <span class="status-dot ${dotCls}"></span>
          <span class="label" title="${esc(j.title)} (${esc(j.name)})">${esc(j.title)}</span>
          ${badge}
        `;
        jBtn.onclick = () => selectJourney(j.name);
        children.appendChild(jBtn);
      }
    }
    wrap.appendChild(children);
    nav.appendChild(wrap);
  }
}

function renderBreadcrumbs(filtered) {
  const crumbs = document.getElementById("crumbs");
  const actions = document.getElementById("navActions");
  crumbs.innerHTML = "";
  actions.innerHTML = "";

  const addBtn = (label, onClick) => {
    const b = document.createElement("button");
    b.className = "crumb-btn";
    b.textContent = label;
    b.onclick = onClick;
    crumbs.appendChild(b);
  };
  const addSep = () => {
    const s = document.createElement("span");
    s.className = "crumb-sep";
    s.textContent = "/";
    crumbs.appendChild(s);
  };
  const addCur = (label) => {
    const s = document.createElement("span");
    s.className = "crumb-current";
    s.textContent = label;
    crumbs.appendChild(s);
  };

  if (state.view === "overview") {
    addCur(isFiltered() ? `Filtered results (${filtered.length} journeys)` : "All Categories");
    return;
  }

  addBtn("All Categories", selectOverview);
  if (state.view === "domain") {
    addSep();
    addCur(state.selectedDomain);
    return;
  }

  const j = JOURNEY_MAP.get(state.selectedJourney);
  if (!j) return;
  addSep();
  addBtn(j.domain, () => selectDomain(j.domain));
  addSep();
  addBtn(j.subcategory || "General", () => selectDomain(j.domain));
  addSep();
  addCur(j.title);

  const ordered = filtered.map(x => x.journey);
  const pos = ordered.findIndex(x => x.name === j.name);
  const prevBtn = document.createElement("button");
  prevBtn.textContent = "← Prev journey";
  prevBtn.disabled = pos <= 0;
  prevBtn.title = "Previous journey ([)";
  prevBtn.onclick = () => { if (pos > 0) selectJourney(ordered[pos - 1].name); };

  const nextBtn = document.createElement("button");
  nextBtn.textContent = "Next journey →";
  nextBtn.disabled = pos < 0 || pos + 1 >= ordered.length;
  nextBtn.title = "Next journey (])";
  nextBtn.onclick = () => { if (pos >= 0 && pos + 1 < ordered.length) selectJourney(ordered[pos + 1].name); };

  actions.appendChild(prevBtn);
  actions.appendChild(nextBtn);
}

function createJourneyCard(j) {
  const card = document.createElement("div");
  card.className = "journey-card";
  const img = coverImg(j);
  const hasVid = Boolean((state.preferDark && j.darkVideo) || j.video);
  card.innerHTML = `
    <div class="journey-thumb">
      ${img ? `<img loading="lazy" src="${esc(img)}" alt="${esc(j.title)}">` : ""}
      <div class="thumb-badges">
        ${j.tier === "qa" ? `<span class="thumb-badge">QA</span>` : ""}
        ${hasVid ? `<span class="thumb-badge">&#9654; Video</span>` : ""}
        ${!j.passed ? `<span class="thumb-badge err">FAILED</span>` : ""}
        ${j.findingCount ? `<span class="thumb-badge err">${j.findingCount} findings</span>` : ""}
        ${j.maxDiffPercent > 0 ? `<span class="thumb-badge">${j.maxDiffPercent}% diff</span>` : ""}
      </div>
    </div>
    <div class="journey-card-body">
      <div class="journey-card-title">
        <span class="status-dot ${(!j.passed || j.findingCount) ? 'err' : ''}"></span>
        <span>${esc(j.title)}</span>
      </div>
      <div class="journey-card-id">${esc(j.name)}</div>
      <div class="journey-card-meta">
        <span>${j.steps.length} steps</span>
        <span>&middot;</span>
        <span>${fmtDuration(j.durationMs)}</span>
      </div>
    </div>
  `;
  card.onclick = () => selectJourney(j.name);
  return card;
}

function createStepCard(j, s) {
  const idx = state.flatSteps.length;
  state.flatSteps.push({ journey: j, step: s });
  const card = document.createElement("div");
  card.className = "step-card";
  const img = stepImg(s);
  const usingNarrated = Boolean(
    ((state.preferDark && j.darkNarratedVideo) || j.narratedVideo) && state.preferAudio
  );
  const seekSec = usingNarrated
    ? (state.preferDark && s.darkNarratedVideoTimeSeconds != null
        ? s.darkNarratedVideoTimeSeconds
        : (s.narratedVideoTimeSeconds != null ? s.narratedVideoTimeSeconds : s.videoTimeSeconds))
    : (state.preferDark && s.darkVideoTimeSeconds != null ? s.darkVideoTimeSeconds : s.videoTimeSeconds);
  const mediaHtml = img
    ? `<img loading="lazy" src="${esc(img)}" alt="${esc(j.name)} / ${esc(s.name)}">`
    : `<div class="step-thumb-placeholder"><strong>${fmtTime(seekSec || 0)}</strong><span>Jump to video step</span></div>`;
  card.innerHTML = `
    ${mediaHtml}
    <div class="step-meta">
      <span class="name" title="${esc(s.name)}">${s.index}. ${esc(s.name)}</span>
      <span class="dim">${s.logicalWidth}&times;${s.logicalHeight}${s.findings.length ? ` &middot; <strong style="color:var(--err)">${s.findings.length}</strong>` : ""}${s.diff && s.diff.percent > 0 ? ` &middot; <strong style="color:var(--warn)">${s.diff.percent}%</strong>` : ""}</span>
    </div>
  `;
  card.onclick = () => {
    if (img) {
      openModal(idx);
      return;
    }
    const vid = document.querySelector(".video-stage video");
    if (vid && state.view === "journey" && state.selectedJourney === j.name) {
      vid.currentTime = Math.max(0, Number(seekSec || 0));
      vid.scrollIntoView({ behavior: "smooth", block: "center" });
    } else {
      state.initialSeekTime = Math.max(0, Number(seekSec || 0));
      selectJourney(j.name);
    }
  };
  return card;
}

function renderOverview(app, filtered) {
  const byDomain = new Map(DOMAINS.map(d => [d, []]));
  for (const item of filtered) {
    if (!byDomain.has(item.journey.domain)) byDomain.set(item.journey.domain, []);
    byDomain.get(item.journey.domain).push(item);
  }

  if (isFiltered()) {
    if (filtered.length === 0) {
      app.innerHTML = `<div class="empty-state">No journeys or steps match the current filter.</div>`;
      return;
    }
    const head = document.createElement("div");
    head.className = "section-head";
    head.innerHTML = `<div><h2>Matching Results</h2><p class="section-sub">${filtered.length} matching journeys across categories</p></div>`;
    app.appendChild(head);

    for (const { journey: j, matchedSteps } of filtered) {
      const box = document.createElement("div");
      box.className = "search-group";
      const gHead = document.createElement("div");
      gHead.className = "search-group-head";
      const left = document.createElement("div");
      left.className = "search-group-title";
      const openBtn = document.createElement("button");
      openBtn.textContent = j.title;
      openBtn.onclick = () => selectJourney(j.name);
      left.appendChild(openBtn);
      left.insertAdjacentHTML("beforeend", `
        <span class="pill">${esc(j.domain)} &rsaquo; ${esc(j.subcategory || "General")}</span>
        <span class="pill">${matchedSteps.length} matched steps</span>
        ${j.findingCount ? `<span class="pill err">${j.findingCount} findings</span>` : ""}
      `);
      gHead.appendChild(left);
      box.appendChild(gHead);

      const grid = document.createElement("div");
      grid.className = "steps-grid";
      for (const s of matchedSteps) grid.appendChild(createStepCard(j, s));
      box.appendChild(grid);
      app.appendChild(box);
    }
    return;
  }

  const head = document.createElement("div");
  head.className = "section-head";
  head.innerHTML = `<div><h2>Categories</h2><p class="section-sub">Pick a category or expand any group below to inspect journey videos and step screenshots.</p></div>`;
  app.appendChild(head);

  const grid = document.createElement("div");
  grid.className = "domains-grid";
  for (const [dom, items] of byDomain.entries()) {
    if (items.length === 0) continue;
    const totalSteps = items.reduce((a, x) => a + x.journey.steps.length, 0);
    const totalFindings = items.reduce((a, x) => a + x.journey.findingCount, 0);
    const failed = items.filter(x => !x.journey.passed).length;
    const subcats = [...new Set(items.map(x => x.journey.subcategory || "General"))];
    const thumbs = items.map(x => coverImg(x.journey)).filter(Boolean).slice(0, 3);

    const card = document.createElement("div");
    card.className = "domain-card";
    const mosaicCls = thumbs.length <= 1 ? "domain-mosaic single" : "domain-mosaic";
    let mosaicHtml = "";
    if (thumbs.length >= 3) {
      mosaicHtml = `<img class="hero" loading="lazy" src="${esc(thumbs[0])}" alt=""><img loading="lazy" src="${esc(thumbs[1])}" alt=""><img loading="lazy" src="${esc(thumbs[2])}" alt="">`;
    } else if (thumbs.length === 2) {
      mosaicHtml = `<img class="hero" loading="lazy" src="${esc(thumbs[0])}" alt=""><img class="hero" loading="lazy" src="${esc(thumbs[1])}" alt="">`;
    } else if (thumbs.length === 1) {
      mosaicHtml = `<img loading="lazy" src="${esc(thumbs[0])}" alt="">`;
    }
    card.innerHTML = `
      <div class="${mosaicCls}">${mosaicHtml}</div>
      <div class="domain-card-body">
        <div class="domain-card-top">
          <h3>${esc(dom)}</h3>
          <span class="pill ${failed || totalFindings ? 'err' : 'ok'}">${items.length} journeys</span>
        </div>
        <div class="domain-subcats">${esc(subcats.join(" · "))}</div>
        <div class="domain-meta">
          <span class="pill">${totalSteps} steps</span>
          ${totalFindings ? `<span class="pill err">${totalFindings} findings</span>` : `<span class="pill ok">0 findings</span>`}
        </div>
      </div>
    `;
    card.onclick = () => selectDomain(dom);
    grid.appendChild(card);
  }
  app.appendChild(grid);

  // Collapsible per-category directory below the overview cards
  const dirHead = document.createElement("div");
  dirHead.className = "section-head";
  dirHead.innerHTML = `<div><h2>Journey Directory</h2><p class="section-sub">Expand any category to browse journeys grouped by workflow area.</p></div>`;
  app.appendChild(dirHead);

  for (const [dom, items] of byDomain.entries()) {
    if (items.length === 0) continue;
    const totalFindings = items.reduce((a, x) => a + x.journey.findingCount, 0);
    const det = document.createElement("details");
    det.className = "cat-accordion";
    const sum = document.createElement("summary");
    sum.innerHTML = `
      <span class="acc-chev">&#9656;</span>
      <span>${esc(dom)}</span>
      <span class="pill">${items.length} journeys</span>
      ${totalFindings ? `<span class="pill err">${totalFindings} findings</span>` : ""}
    `;
    det.appendChild(sum);

    const body = document.createElement("div");
    body.className = "acc-body";
    for (const [subcat, subItems] of groupBySubcategory(items)) {
      const block = document.createElement("div");
      block.className = "subcat-block";
      block.innerHTML = `<div class="subcat-head"><h3>${esc(subcat)}</h3><span class="count">${subItems.length}</span></div>`;
      const jGrid = document.createElement("div");
      jGrid.className = "journeys-grid";
      for (const { journey: j } of subItems) jGrid.appendChild(createJourneyCard(j));
      block.appendChild(jGrid);
      body.appendChild(block);
    }
    det.appendChild(body);
    app.appendChild(det);
  }
}

function renderDomain(app, filtered) {
  const dom = state.selectedDomain;
  const items = filtered.filter(x => x.journey.domain === dom);
  const totalSteps = items.reduce((a, x) => a + x.journey.steps.length, 0);
  const totalFindings = items.reduce((a, x) => a + x.journey.findingCount, 0);

  const head = document.createElement("div");
  head.className = "section-head";
  head.innerHTML = `
    <div>
      <h2>${esc(dom)}</h2>
      <p class="section-sub">${items.length} journeys &middot; ${totalSteps} steps</p>
    </div>
    <div class="journey-hero-pills">
      <span class="pill ${totalFindings ? 'err' : 'ok'}">${totalFindings} findings</span>
    </div>
  `;
  app.appendChild(head);

  if (items.length === 0) {
    app.innerHTML += `<div class="empty-state">No matching journeys in ${esc(dom)}.</div>`;
    return;
  }

  for (const [subcat, subItems] of groupBySubcategory(items)) {
    const block = document.createElement("div");
    block.className = "subcat-block";
    block.innerHTML = `<div class="subcat-head"><h3>${esc(subcat)}</h3><span class="count">${subItems.length} journeys</span></div>`;
    const grid = document.createElement("div");
    grid.className = "journeys-grid";
    for (const { journey: j } of subItems) grid.appendChild(createJourneyCard(j));
    block.appendChild(grid);
    app.appendChild(block);
  }
}

function renderJourney(app) {
  const j = JOURNEY_MAP.get(state.selectedJourney);
  if (!j) { selectOverview(); return; }

  const matchedSteps = j.steps.filter(s => filterStep(j, s));
  const hero = document.createElement("div");
  hero.className = "journey-hero";
  hero.innerHTML = `
    <div class="journey-hero-title">
      <h2>${esc(j.title)}</h2>
      <div class="journey-card-id">${esc(j.name)} &middot; ${esc(j.domain)} &rsaquo; ${esc(j.subcategory || "General")}</div>
    </div>
    <div class="journey-hero-pills">
      <span class="pill ${j.passed ? 'ok' : 'err'}">${j.passed ? "passed" : "FAILED"}</span>
      <span class="pill">${j.steps.length} steps &middot; ${fmtDuration(j.durationMs)}</span>
      ${j.findingCount ? `<span class="pill err">${j.findingCount} findings</span>` : `<span class="pill ok">0 findings</span>`}
      ${j.maxDiffPercent > 0 ? `<span class="pill warn">max diff ${j.maxDiffPercent}%</span>` : ""}
    </div>
  `;
  app.appendChild(hero);

  const silentVideo = (state.preferDark && j.darkVideo) ? j.darkVideo : j.video;
  const silentCaps = (state.preferDark && j.darkCaptions) ? j.darkCaptions : j.captions;
  const narratedVideo = (state.preferDark && j.darkNarratedVideo) ? j.darkNarratedVideo : j.narratedVideo;
  const narratedCaps = (state.preferDark && j.darkNarratedCaptions) ? j.darkNarratedCaptions : j.narratedCaptions;
  const silentCues = (state.preferDark && j.darkCues && j.darkCues.length) ? j.darkCues : (j.cues || []);
  const narratedCues = (state.preferDark && j.darkNarratedCues && j.darkNarratedCues.length)
    ? j.darkNarratedCues : (j.narratedCues || []);
  const silentInputs = (state.preferDark && j.darkInputs && j.darkInputs.length) ? j.darkInputs : (j.inputs || []);
  const narratedInputs = (state.preferDark && j.darkNarratedInputs && j.darkNarratedInputs.length)
    ? j.darkNarratedInputs : (j.narratedInputs || []);
  const rawTracks = (state.preferDark && j.darkCaptionTracks && Object.keys(j.darkCaptionTracks).length)
    ? j.darkCaptionTracks : (j.captionTracks || {});
  const hasNarrated = Boolean(narratedVideo);
  const usingNarrated = hasNarrated && state.preferAudio;
  const videoSrc = usingNarrated ? narratedVideo : (silentVideo || narratedVideo);
  const captionSrc = usingNarrated ? (narratedCaps || silentCaps) : (silentCaps || narratedCaps);
  const fallbackCues = usingNarrated
    ? (narratedCues.length ? narratedCues : silentCues)
    : (silentCues.length ? silentCues : narratedCues);
  const activeInputs = usingNarrated
    ? (narratedInputs.length ? narratedInputs : silentInputs)
    : (silentInputs.length ? silentInputs : narratedInputs);
  const captionTracks = Object.keys(rawTracks).length
    ? rawTracks
    : (fallbackCues.length ? { en: { label: "English", cues: fallbackCues } } : {});
  const langKeys = Object.keys(captionTracks);
  if (langKeys.length && !captionTracks[state.selectedLang]) {
    state.selectedLang = captionTracks.en ? "en" : langKeys[0];
  }
  const activeLangTrack = captionTracks[state.selectedLang] || null;
  const activeCues = (activeLangTrack && Array.isArray(activeLangTrack.cues) && activeLangTrack.cues.length)
    ? activeLangTrack.cues : fallbackCues;
  const hasSubtitles = Boolean(activeCues.length || captionSrc || langKeys.length);
  if (videoSrc) {
    const vCard = document.createElement("div");
    vCard.className = "video-card";
    const vHead = document.createElement("div");
    vHead.className = "video-card-head";
    vHead.innerHTML = `<h3>Journey Recording (${state.preferDark && (j.darkVideo || j.darkNarratedVideo) ? "Dark" : "Light"}${usingNarrated ? " · Narrated" : ""})</h3>`;

    const vControls = document.createElement("div");
    vControls.className = "video-controls";

    if (hasNarrated && silentVideo) {
      const audioBtn = document.createElement("button");
      audioBtn.className = state.preferAudio ? "active" : "";
      audioBtn.textContent = state.preferAudio ? "Audio: Narrated" : "Audio: Silent";
      audioBtn.title = "Switch between TTS-narrated MP4 and silent MP4";
      audioBtn.onclick = () => { state.preferAudio = !state.preferAudio; render(false); };
      vControls.appendChild(audioBtn);
    }

    let vidRef = null;
    let stageRef = null;
    let syncOverlaysRef = null;
    const speedGroup = document.createElement("div");
    speedGroup.className = "speed-group";
    speedGroup.setAttribute("role", "group");
    speedGroup.setAttribute("aria-label", "Playback speed");
    const speedButtons = [];
    for (const rate of [0.25, 0.5, 0.75, 1, 1.5, 2]) {
      const sb = document.createElement("button");
      sb.className = "speed-btn" + (state.playbackRate === rate ? " active" : "");
      sb.textContent = `${rate}×`;
      sb.title = `Set playback speed to ${rate}×`;
      sb.onclick = () => {
        state.playbackRate = rate;
        if (vidRef) vidRef.playbackRate = rate;
        speedButtons.forEach(({ btn, r }) => btn.classList.toggle("active", r === rate));
      };
      speedGroup.appendChild(sb);
      speedButtons.push({ btn: sb, r: rate });
    }
    vControls.appendChild(speedGroup);

    const pauseStepBtn = document.createElement("button");
    pauseStepBtn.className = state.pauseAtSteps ? "active" : "";
    pauseStepBtn.textContent = "Pause at steps";
    pauseStepBtn.title = "Automatically pause playback whenever the video reaches the next captured step";
    pauseStepBtn.onclick = () => {
      state.pauseAtSteps = !state.pauseAtSteps;
      pauseStepBtn.classList.toggle("active", state.pauseAtSteps);
    };
    vControls.appendChild(pauseStepBtn);

    if (langKeys.length > 0) {
      const langSelect = document.createElement("select");
      langSelect.className = "lang-select";
      langSelect.setAttribute("aria-label", "Caption language");
      langSelect.title = "Switch subtitle and audio language";
      for (const code of langKeys) {
        const opt = document.createElement("option");
        opt.value = code;
        opt.textContent = `${code.toUpperCase()} · ${captionTracks[code].label || code.toUpperCase()}`;
        if (code === state.selectedLang) opt.selected = true;
        langSelect.appendChild(opt);
      }
      langSelect.onchange = (e) => {
        state.selectedLang = e.target.value;
        const curT = vidRef ? vidRef.currentTime : 0;
        state.initialSeekTime = curT > 0 ? curT : null;
        render(false);
      };
      vControls.appendChild(langSelect);
    }

    if (hasSubtitles) {
      const ccBtn = document.createElement("button");
      ccBtn.className = state.showOverlayCaptions ? "active" : "";
      ccBtn.textContent = "CC";
      ccBtn.title = "Toggle rich subtitle card overlay (works in fullscreen)";
      ccBtn.onclick = () => {
        state.showOverlayCaptions = !state.showOverlayCaptions;
        ccBtn.classList.toggle("active", state.showOverlayCaptions);
        if (stageRef) stageRef.classList.toggle("subtitles-hidden", !state.showOverlayCaptions);
        if (syncOverlaysRef) syncOverlaysRef();
      };
      vControls.appendChild(ccBtn);
    }

    const toggleStageFullscreen = () => {
      if (!stageRef) return;
      if (document.fullscreenElement === stageRef || document.webkitFullscreenElement === stageRef) {
        if (document.exitFullscreen) document.exitFullscreen().catch(() => {});
        else if (document.webkitExitFullscreen) document.webkitExitFullscreen();
      } else if (stageRef.requestFullscreen) {
        stageRef.requestFullscreen().catch(() => {});
      } else if (stageRef.webkitRequestFullscreen) {
        stageRef.webkitRequestFullscreen();
      }
    };

    const fsBtn = document.createElement("button");
    fsBtn.textContent = "⛶ Fullscreen";
    fsBtn.title = "Open video with Retina keycap and subtitle overlays in fullscreen (F)";
    fsBtn.onclick = toggleStageFullscreen;
    vControls.appendChild(fsBtn);

    const toggleBtn = document.createElement("button");
    toggleBtn.textContent = state.showVideo ? "Collapse video" : "Show video";
    toggleBtn.onclick = () => { state.showVideo = !state.showVideo; render(false); };
    vControls.appendChild(toggleBtn);
    vHead.appendChild(vControls);
    vCard.appendChild(vHead);

    if (state.showVideo) {
      const vp = document.createElement("div");
      vp.className = "video-panel";
      const vidCol = document.createElement("div");
      vidCol.className = "video-col";
      const stage = document.createElement("div");
      stage.className = "video-stage" + (state.showOverlayCaptions ? "" : " subtitles-hidden");
      stageRef = stage;
      const vid = document.createElement("video");
      vidRef = vid;
      vid.controls = true; vid.preload = "metadata"; vid.src = videoSrc;
      vid.setAttribute("controlsList", "nofullscreen");
      vid.playbackRate = state.playbackRate;
      vid.ondblclick = (e) => {
        e.preventDefault();
        toggleStageFullscreen();
      };

      const stageFsBtn = document.createElement("button");
      stageFsBtn.type = "button";
      stageFsBtn.className = "stage-fs-btn";
      stageFsBtn.textContent = "⛶";
      stageFsBtn.title = "Fullscreen with keycap & subtitle overlays (F)";
      stageFsBtn.setAttribute("aria-label", "Toggle fullscreen with overlays");
      stageFsBtn.onclick = (e) => {
        e.stopPropagation();
        toggleStageFullscreen();
      };
      const syncFsLabels = () => {
        const isFs = document.fullscreenElement === stage || document.webkitFullscreenElement === stage;
        fsBtn.textContent = isFs ? "✕ Exit Fullscreen" : "⛶ Fullscreen";
        stageFsBtn.textContent = isFs ? "✕" : "⛶";
        stageFsBtn.title = isFs ? "Exit fullscreen (Esc / F)" : "Fullscreen with keycap & subtitle overlays (F)";
      };
      stage.addEventListener("fullscreenchange", syncFsLabels);
      stage.addEventListener("webkitfullscreenchange", syncFsLabels);

      const extAudioSrc = (activeLangTrack && activeLangTrack.audio) ? activeLangTrack.audio : null;
      let extAudio = null;
      if (extAudioSrc) {
        extAudio = document.createElement("audio");
        extAudio.src = extAudioSrc;
        extAudio.preload = "metadata";
        extAudio.playbackRate = state.playbackRate;
        vid.muted = true;
      }

      const overlayStack = document.createElement("div");
      overlayStack.className = "video-overlay-stack";
      const keysOverlay = document.createElement("div");
      keysOverlay.className = "overlay-keys";
      keysOverlay.setAttribute("aria-hidden", "true");
      const subOverlay = document.createElement("div");
      subOverlay.className = "overlay-subtitles";
      subOverlay.setAttribute("aria-live", "polite");
      overlayStack.appendChild(keysOverlay);
      overlayStack.appendChild(subOverlay);

      const narrationBar = document.createElement("div");
      narrationBar.className = "video-narration empty";
      narrationBar.setAttribute("aria-live", "polite");
      narrationBar.textContent = hasSubtitles ? "Press play to follow milestone narration." : "";

      let activeTrack = null;
      let lastRenderedKeySig = "";
      let lastRenderedSub = null;
      const cueForTime = (cues, t) => {
        if (!cues || !cues.length) return null;
        for (const c of cues) {
          if (t >= c.start - 0.05 && t < c.end) return c;
        }
        return null;
      };
      const inputForTime = (inputs, t) => {
        if (!inputs || !inputs.length) return null;
        for (const ev of inputs) {
          if (t >= ev.startSeconds && t < ev.endSeconds) return ev;
        }
        return null;
      };
      const renderKeyOverlayHtml = (ev) => {
        if (!ev) return "";
        if (ev.kind === "type") {
          const text = ev.text || ev.label || "";
          return `<span class="type-pill"><span class="type-dot"></span><span class="type-tag">TYPE</span><span class="type-text">${esc(text)}</span></span>`;
        }
        const keys = (Array.isArray(ev.keys) && ev.keys.length) ? ev.keys : (ev.label ? [ev.label] : []);
        return keys.map(k => `<kbd class="keycap">${esc(k)}</kbd>`).join(`<span class="keycap-plus">+</span>`);
      };
      const syncOverlays = (overrideTime) => {
        const t = (typeof overrideTime === "number" && Number.isFinite(overrideTime))
          ? overrideTime : (vid.currentTime || 0);
        // Subtitle text
        let subText = "";
        if (activeCues.length > 0) {
          const cue = cueForTime(activeCues, t) || (t < 0.05 ? activeCues[0] : null);
          if (cue) subText = cue.text || "";
        } else if (activeTrack) {
          const cues = activeTrack.activeCues;
          if (cues && cues.length > 0) subText = cues[0].text || "";
          else if (t < 0.05 && activeTrack.cues && activeTrack.cues.length > 0) subText = activeTrack.cues[0].text || "";
        }
        if (subText) {
          narrationBar.textContent = subText;
          narrationBar.classList.remove("empty");
        }
        const showSub = Boolean(state.showOverlayCaptions && subText);
        const subKey = showSub ? subText : "";
        if (subKey !== lastRenderedSub) {
          lastRenderedSub = subKey;
          subOverlay.textContent = subText;
          subOverlay.classList.toggle("visible", showSub);
        }
        // Keycap / typing overlay
        const activeInput = inputForTime(activeInputs, t);
        const keySig = activeInput
          ? `${activeInput.kind}|${(activeInput.keys || []).join("+")}|${activeInput.text || ""}|${activeInput.label || ""}`
          : "";
        if (keySig !== lastRenderedKeySig) {
          lastRenderedKeySig = keySig;
          if (activeInput) {
            keysOverlay.innerHTML = renderKeyOverlayHtml(activeInput);
            keysOverlay.classList.add("visible");
          } else {
            keysOverlay.classList.remove("visible");
          }
        }
      };
      syncOverlaysRef = syncOverlays;

      if (captionSrc) {
        const track = document.createElement("track");
        track.kind = "captions"; track.label = "Narration"; track.srclang = "en";
        track.src = captionSrc; track.default = false;
        vid.appendChild(track);
        track.addEventListener("load", () => {
          track.track.mode = "hidden";
          activeTrack = track.track;
          track.track.oncuechange = () => syncOverlays();
          syncOverlays();
        });
      }
      syncOverlays(state.initialSeekTime !== null ? state.initialSeekTime : 0);

      // Frame-accurate overlay sync via requestVideoFrameCallback (with timeupdate fallback).
      let rvfcStarted = false;
      const startFrameLoop = () => {
        if (rvfcStarted || typeof vid.requestVideoFrameCallback !== "function") return;
        rvfcStarted = true;
        const onFrame = (_now, metadata) => {
          if (!vid.isConnected) return;
          syncOverlays(metadata && typeof metadata.mediaTime === "number" ? metadata.mediaTime : vid.currentTime);
          vid.requestVideoFrameCallback(onFrame);
        };
        vid.requestVideoFrameCallback(onFrame);
      };
      startFrameLoop();

      const chapters = document.createElement("div");
      chapters.className = "chapters";
      const chapterBtns = [];
      const findChapterIdx = (timeSec) => {
        const t = timeSec + 0.05;
        let idx = 0;
        for (let i = 0; i < chapterBtns.length; i++) {
          if (chapterBtns[i].time <= t) idx = i;
        }
        return idx;
      };
      const videoSteps = j.steps.filter(s => s.inVideo !== false);
      const chapterSteps = videoSteps.length ? videoSteps : j.steps;
      const stepVideoTime = (s) => {
        if (usingNarrated) {
          if (state.preferDark && typeof s.darkNarratedVideoTimeSeconds === "number") return s.darkNarratedVideoTimeSeconds;
          if (typeof s.narratedVideoTimeSeconds === "number") return s.narratedVideoTimeSeconds;
        }
        if (state.preferDark && typeof s.darkVideoTimeSeconds === "number") return s.darkVideoTimeSeconds;
        return s.videoTimeSeconds || 0;
      };
      const chapterLabel = (s) => j.tier !== "qa" ? s.name.replace(/\s+at\s+\d+x\d+$/, "") : s.name;
      let lastStepIdx = 0;
      for (let i = 0; i < chapterSteps.length; i++) {
        const s = chapterSteps[i];
        const tSec = stepVideoTime(s);
        const btn = document.createElement("button");
        btn.className = "chapter" + (i === 0 ? " current" : "");
        btn.innerHTML = `<span>${i + 1}. ${esc(chapterLabel(s))}${s.findings.length ? ` <strong style="color:var(--err)">(${s.findings.length})</strong>` : ""}</span>
                         <span class="time">${fmtTime(tSec)}</span>`;
        btn.onclick = () => {
          lastStepIdx = i;
          vid.currentTime = tSec;
          vid.playbackRate = state.playbackRate;
          if (extAudio) { extAudio.currentTime = tSec; extAudio.playbackRate = state.playbackRate; }
          syncOverlays(tSec);
          vid.play().catch(() => {});
        };
        chapters.appendChild(btn);
        chapterBtns.push({ btn, time: tSec });
      }
      vid.onloadedmetadata = () => {
        vid.playbackRate = state.playbackRate;
        if (vid.textTracks && vid.textTracks.length > 0) {
          vid.textTracks[0].mode = "hidden";
          activeTrack = vid.textTracks[0];
          activeTrack.oncuechange = () => syncOverlays();
        }
        if (state.initialSeekTime !== null) {
          const target = Math.max(0, Math.min(vid.duration || state.initialSeekTime, state.initialSeekTime));
          state.initialSeekTime = null;
          vid.currentTime = target;
          if (extAudio) extAudio.currentTime = target;
          syncOverlays(target);
        } else {
          syncOverlays();
        }
      };
      vid.onplay = () => {
        vid.playbackRate = state.playbackRate;
        lastStepIdx = findChapterIdx(vid.currentTime);
        if (extAudio) {
          extAudio.currentTime = vid.currentTime;
          extAudio.playbackRate = state.playbackRate;
          extAudio.play().catch(() => {});
        }
        syncOverlays();
      };
      vid.onpause = () => {
        if (extAudio) extAudio.pause();
        syncOverlays();
      };
      vid.onratechange = () => {
        if (extAudio) extAudio.playbackRate = vid.playbackRate;
      };
      vid.onseeked = () => {
        lastStepIdx = findChapterIdx(vid.currentTime);
        if (extAudio) extAudio.currentTime = vid.currentTime;
        syncOverlays();
      };
      vid.ontimeupdate = () => {
        syncOverlays();
        if (extAudio && !vid.paused && Math.abs(extAudio.currentTime - vid.currentTime) > 0.25) {
          extAudio.currentTime = vid.currentTime;
        }
        const activeIdx = findChapterIdx(vid.currentTime);
        chapterBtns.forEach((c, i) => c.btn.classList.toggle("current", i === activeIdx));
        if (state.pauseAtSteps && !vid.paused && activeIdx > lastStepIdx) {
          vid.pause();
          vid.currentTime = chapterBtns[activeIdx].time;
          if (extAudio) extAudio.currentTime = chapterBtns[activeIdx].time;
          lastStepIdx = activeIdx;
        } else if (!vid.paused) {
          lastStepIdx = activeIdx;
        }
      };
      stage.appendChild(vid);
      stage.appendChild(overlayStack);
      stage.appendChild(stageFsBtn);
      if (extAudio) stage.appendChild(extAudio);
      vidCol.appendChild(stage);
      if (hasSubtitles) vidCol.appendChild(narrationBar);
      vp.appendChild(vidCol);
      vp.appendChild(chapters);
      vCard.appendChild(vp);
    }
    app.appendChild(vCard);
  }

  const stepsSec = document.createElement("div");
  stepsSec.className = "steps-section";
  const storySteps = matchedSteps.filter(s => s.inVideo !== false);
  const auditSteps = matchedSteps.filter(s => s.inVideo === false);
  const useDrawer = storySteps.length > 0 && auditSteps.length > 0;
  const primarySteps = useDrawer ? storySteps : matchedSteps;

  const sHead = document.createElement("div");
  sHead.className = "subcat-head";
  const countText = useDrawer
    ? `${storySteps.length} story milestones (+${auditSteps.length} responsive audit) &middot; click any step to inspect`
    : `${matchedSteps.length} of ${j.steps.length} shown &middot; click any step to inspect`;
  sHead.innerHTML = `<h3>Captured Steps</h3><span class="count">${countText}</span>`;
  stepsSec.appendChild(sHead);

  if (matchedSteps.length === 0) {
    stepsSec.innerHTML += `<div class="empty-state">No steps in this journey match the active filter.</div>`;
  } else {
    const grid = document.createElement("div");
    grid.className = "steps-grid";
    for (const s of primarySteps) grid.appendChild(createStepCard(j, s));
    stepsSec.appendChild(grid);

    if (useDrawer) {
      const auditFindings = auditSteps.reduce((acc, s) => acc + s.findings.length, 0);
      const drawer = document.createElement("details");
      drawer.className = "cat-accordion responsive-drawer";
      if (auditFindings > 0 || state.onlyFindings) drawer.open = true;
      const summary = document.createElement("summary");
      summary.innerHTML = `
        <span class="acc-chev">&#9656;</span>
        <span>Responsive audit snapshots</span>
        <span class="pill">${auditSteps.length}</span>
        <span class="pill ${auditFindings ? 'err' : 'ok'}">${auditFindings} findings</span>
        <span class="responsive-drawer-hint">Narrow-viewport &amp; paused-video checks excluded from playback</span>
      `;
      drawer.appendChild(summary);
      const body = document.createElement("div");
      body.className = "acc-body";
      const auditGrid = document.createElement("div");
      auditGrid.className = "steps-grid";
      for (const s of auditSteps) auditGrid.appendChild(createStepCard(j, s));
      body.appendChild(auditGrid);
      drawer.appendChild(body);
      stepsSec.appendChild(drawer);
    }
  }
  app.appendChild(stepsSec);
}

function render(updateUrl = false) {
  const filtered = getFilteredJourneys();
  state.flatSteps = [];
  renderHeaderStats();
  renderSidebar(filtered);
  renderBreadcrumbs(filtered);

  const app = document.getElementById("app");
  app.innerHTML = "";
  if (state.view === "journey") renderJourney(app);
  else if (state.view === "domain") renderDomain(app, filtered);
  else renderOverview(app, filtered);

  if (updateUrl) syncHash();
  const activeNav = document.querySelector(".nav-scroll .active");
  if (activeNav) activeNav.scrollIntoView({ block: "nearest" });
}

function openModal(idx, updateUrl = true) {
  state.modalIdx = idx;
  state.highlightWidget = -1;
  document.getElementById("modal").classList.add("open");
  renderModal();
  if (updateUrl) syncHash();
  const activeNav = document.querySelector(".nav-scroll .active");
  if (activeNav) activeNav.scrollIntoView({ block: "nearest" });
}

function closeModal(updateUrl = true) {
  document.getElementById("modal").classList.remove("open");
  state.modalIdx = -1;
  if (updateUrl) syncHash(true);
}

function renderModal() {
  if (state.modalIdx < 0 || state.modalIdx >= state.flatSteps.length) return;
  const { journey, step } = state.flatSteps[state.modalIdx];
  document.getElementById("modalTitle").textContent =
    `${journey.title} (${journey.name}) / ${step.index}. ${step.name} (${step.logicalWidth}x${step.logicalHeight} @ ${step.pixelScale}x)`;

  const primary = stepImg(step);
  const modalImg = document.getElementById("modalImg");
  const compareLayer = document.getElementById("compareLayer");
  const compareImg = document.getElementById("compareImg");
  const compareLine = document.getElementById("compareLine");
  const compareSlider = document.getElementById("compareSlider");

  document.getElementById("btnCompareDark").style.display = step.darkImage ? "" : "none";
  document.getElementById("btnCompareDiff").style.display = step.diff ? "" : "none";
  document.getElementById("btnDiffMask").style.display = (step.diff && step.diff.diffImage) ? "" : "none";

  if (state.compareMode === "dark" && !step.darkImage) state.compareMode = "none";
  if (state.compareMode === "diff" && !step.diff) state.compareMode = "none";
  if (state.compareMode === "mask" && !(step.diff && step.diff.diffImage)) state.compareMode = "none";

  if (state.compareMode === "mask") {
    modalImg.src = step.diff.diffImage;
    compareLayer.style.display = compareLine.style.display = compareSlider.style.display = "none";
  } else if (state.compareMode === "dark") {
    modalImg.src = step.image;
    compareImg.src = step.darkImage;
    compareLayer.style.display = compareLine.style.display = compareSlider.style.display = "";
    applySplit();
  } else if (state.compareMode === "diff") {
    modalImg.src = step.image;
    compareImg.src = step.diff.baselineImage;
    compareLayer.style.display = compareLine.style.display = compareSlider.style.display = "";
    applySplit();
  } else {
    modalImg.src = primary;
    compareLayer.style.display = compareLine.style.display = compareSlider.style.display = "none";
  }

  document.getElementById("btnOverlayFindings").classList.toggle("active", state.showFindings);
  document.getElementById("btnOverlayWidgets").classList.toggle("active", state.showWidgets);
  document.getElementById("btnCompareDark").classList.toggle("active", state.compareMode === "dark");
  document.getElementById("btnCompareDiff").classList.toggle("active", state.compareMode === "diff");
  document.getElementById("btnDiffMask").classList.toggle("active", state.compareMode === "mask");

  const svg = document.getElementById("overlaySvg");
  svg.setAttribute("viewBox", `0 0 ${step.logicalWidth} ${step.logicalHeight}`);
  let shapes = "";
  if (state.showWidgets) {
    step.widgets.forEach((w, i) => {
      const hi = i === state.highlightWidget;
      const stroke = hi ? "#f59e0b" : "rgba(79,140,255,0.65)";
      const fill = hi ? "rgba(245,158,11,0.22)" : "rgba(79,140,255,0.06)";
      shapes += `<rect x="${w.bounds.x}" y="${w.bounds.y}" width="${w.bounds.width}" height="${w.bounds.height}" fill="${fill}" stroke="${stroke}" stroke-width="${hi ? 2.5 : 1}"/>`;
    });
  }
  if (state.showFindings) {
    for (const f of step.findings) {
      shapes += `<rect x="${f.bounds.x}" y="${f.bounds.y}" width="${f.bounds.width}" height="${f.bounds.height}" fill="rgba(239,68,68,0.18)" stroke="#ef4444" stroke-width="2.5"/>`;
    }
  }
  svg.innerHTML = shapes;

  const sidebar = document.getElementById("sidebar");
  let sb = `<div><h3>Audit Findings (${step.findings.length})</h3>`;
  if (step.findings.length === 0) sb += `<div style="color:var(--ok)">No usability audit findings.</div>`;
  for (const f of step.findings) {
    sb += `<div class="finding-item"><strong>${esc(f.rule)}</strong>: ${esc(f.subject)}<br><span style="color:var(--muted)">${esc(f.detail)}</span></div>`;
  }
  sb += `</div>`;
  sb += `<div><h3>Visible Controls (${step.widgets.length})</h3><div id="widgetList"></div></div>`;
  sidebar.innerHTML = sb;
  const wl = document.getElementById("widgetList");
  step.widgets.forEach((w, i) => {
    const el = document.createElement("div");
    el.className = "widget-item";
    el.innerHTML = `<span title="${esc(w.label)}" style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap">${esc(w.label)}</span>
                    <span style="color:var(--muted);flex-shrink:0">${esc(w.role)}</span>`;
    el.onmouseenter = () => { state.showWidgets = true; state.highlightWidget = i; renderModal(); };
    wl.appendChild(el);
  });
}

function applySplit() {
  const pct = state.split;
  document.getElementById("compareLayer").style.clipPath = `inset(0 ${100 - pct}% 0 0)`;
  document.getElementById("compareLine").style.left = pct + "%";
}

document.getElementById("brandHome").onclick = selectOverview;
document.getElementById("mobileMenuBtn").onclick = () => document.getElementById("navTree").classList.toggle("open");
document.getElementById("search").oninput = e => { state.search = e.target.value; render(false); };
qaToggleBtn.onclick = () => { state.showQa = !state.showQa; qaToggleBtn.classList.toggle("active", state.showQa); render(false); };
document.getElementById("onlyFindings").onclick = e => { state.onlyFindings = !state.onlyFindings; e.target.classList.toggle("active", state.onlyFindings); render(false); };
document.getElementById("onlyDiff").onclick = e => { state.onlyDiff = !state.onlyDiff; e.target.classList.toggle("active", state.onlyDiff); render(false); };
document.getElementById("themeToggle").onclick = e => { state.preferDark = !state.preferDark; e.target.classList.toggle("active", state.preferDark); render(false); };
document.getElementById("btnPrev").onclick = () => { if (state.modalIdx > 0) { state.modalIdx--; renderModal(); syncHash(true); } };
document.getElementById("btnNext").onclick = () => { if (state.modalIdx + 1 < state.flatSteps.length) { state.modalIdx++; renderModal(); syncHash(true); } };
document.getElementById("btnClose").onclick = () => closeModal(true);
document.getElementById("btnOverlayFindings").onclick = () => { state.showFindings = !state.showFindings; renderModal(); };
document.getElementById("btnOverlayWidgets").onclick = () => { state.showWidgets = !state.showWidgets; renderModal(); };
document.getElementById("btnCompareDark").onclick = () => { state.compareMode = state.compareMode === "dark" ? "none" : "dark"; renderModal(); };
document.getElementById("btnCompareDiff").onclick = () => { state.compareMode = state.compareMode === "diff" ? "none" : "diff"; renderModal(); };
document.getElementById("btnDiffMask").onclick = () => { state.compareMode = state.compareMode === "mask" ? "none" : "mask"; renderModal(); };
document.getElementById("compareSlider").oninput = e => { state.split = Number(e.target.value); applySplit(); };

window.addEventListener("hashchange", applyHash);
window.addEventListener("keydown", e => {
  if (e.target && (e.target.tagName === "INPUT" || e.target.tagName === "TEXTAREA")) {
    if (e.key === "Escape") e.target.blur();
    return;
  }
  if (state.modalIdx >= 0) {
    if (e.key === "Escape") closeModal(true);
    else if (e.key === "ArrowLeft" && state.modalIdx > 0) { state.modalIdx--; renderModal(); syncHash(true); }
    else if (e.key === "ArrowRight" && state.modalIdx + 1 < state.flatSteps.length) { state.modalIdx++; renderModal(); syncHash(true); }
    return;
  }
  if (e.key === "/") {
    e.preventDefault();
    document.getElementById("search").focus();
  } else if (state.view === "journey" && (e.key === "f" || e.key === "F") && !e.ctrlKey && !e.metaKey && !e.altKey) {
    const stage = document.querySelector(".video-stage");
    if (stage) {
      e.preventDefault();
      if (document.fullscreenElement === stage || document.webkitFullscreenElement === stage) {
        if (document.exitFullscreen) document.exitFullscreen().catch(() => {});
        else if (document.webkitExitFullscreen) document.webkitExitFullscreen();
      } else if (stage.requestFullscreen) {
        stage.requestFullscreen().catch(() => {});
      } else if (stage.webkitRequestFullscreen) {
        stage.webkitRequestFullscreen();
      }
    }
  } else if (state.view === "journey" && (e.key === "[" || e.key === "]")) {
    const ordered = getFilteredJourneys().map(x => x.journey);
    const pos = ordered.findIndex(x => x.name === state.selectedJourney);
    if (e.key === "[" && pos > 0) selectJourney(ordered[pos - 1].name);
    else if (e.key === "]" && pos >= 0 && pos + 1 < ordered.length) selectJourney(ordered[pos + 1].name);
  }
});

applyHash();
