// All data is inserted with textContent (never innerHTML): database values and
// model output are untrusted and must not be able to inject markup.

const $ = (id) => document.getElementById(id);
let chart = null;

function el(tag, text, cls) {
  const e = document.createElement(tag);
  if (text !== undefined && text !== null) e.textContent = text;
  if (cls) e.className = cls;
  return e;
}

function fmt(v, kind) {
  if (v === null || v === undefined) return "";
  if (kind === "number" && typeof v === "number") {
    return Number.isInteger(v) ? v.toLocaleString("en-IN") : v.toLocaleString("en-IN", { maximumFractionDigits: 2 });
  }
  return String(v);
}

function showStatus(text, isError) {
  const s = $("status");
  s.hidden = false;
  s.textContent = text;
  s.className = "status" + (isError ? " error" : "");
}

function renderTable(cols, kinds, rows) {
  const t = $("table");
  t.replaceChildren();
  const head = el("tr");
  cols.forEach((c) => head.appendChild(el("th", c)));
  t.appendChild(el("thead")).appendChild(head);
  const body = el("tbody");
  rows.forEach((r) => {
    const tr = el("tr");
    r.forEach((v, i) => tr.appendChild(el("td", fmt(v, kinds[i]), kinds[i] === "number" ? "num" : "")));
    body.appendChild(tr);
  });
  t.appendChild(body);
}

function renderChart(spec, cols, rows) {
  const wrap = $("chart-wrap");
  if (chart) { chart.destroy(); chart = null; }
  if (!spec || spec.type === "none" || typeof Chart === "undefined") { wrap.hidden = true; return; }
  const xi = cols.indexOf(spec.x);
  const datasets = spec.y.map((y) => ({ label: y, data: rows.map((r) => r[cols.indexOf(y)]) }));
  wrap.hidden = false;
  chart = new Chart($("chart"), {
    type: spec.type,
    data: { labels: rows.map((r) => String(r[xi] ?? "")), datasets },
    options: {
      responsive: true,
      maintainAspectRatio: false,
      plugins: { legend: { display: datasets.length > 1 || spec.type === "pie" } },
      scales: spec.type === "pie" ? {} : { y: { beginAtZero: true } },
    },
  });
}

function renderAttempts(attempts) {
  const box = $("attempts");
  box.replaceChildren();
  attempts.filter((a) => a.error).forEach((a, i) => {
    box.appendChild(el("p", `Attempt ${i + 1} was rejected: ${a.error}`));
  });
}

async function ask(question) {
  const btn = $("ask-btn");
  btn.disabled = true;
  $("result").hidden = true;
  showStatus("Thinking…", false);
  try {
    const res = await fetch("/api/ask", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ question }),
    });
    const data = await res.json();
    if (!res.ok) { showStatus(data.detail || `Error ${res.status}`, true); return; }

    $("sql").textContent = data.sql || "(no query)";
    $("meta").textContent = `· ${data.attempts.length} attempt${data.attempts.length === 1 ? "" : "s"} · ${data.elapsed_ms} ms`;
    renderAttempts(data.attempts);

    if (!data.ok) {
      showStatus(data.error || "Something went wrong.", true);
      if (data.sql) { $("result").hidden = false; $("explanation").textContent = ""; $("table").replaceChildren(); $("chart-wrap").hidden = true; }
      return;
    }
    $("status").hidden = true;
    $("result").hidden = false;
    $("explanation").textContent = data.rows.length ? data.explanation : "The query ran but returned no rows.";
    renderTable(data.columns, data.column_types, data.rows);
    renderChart(data.chart, data.columns, data.rows);
    $("truncated").hidden = !data.truncated;
  } catch (e) {
    showStatus("Could not reach the server.", true);
  } finally {
    btn.disabled = false;
  }
}

$("ask-form").addEventListener("submit", (e) => {
  e.preventDefault();
  const q = $("question").value.trim();
  if (q) ask(q);
});

fetch("/api/examples").then((r) => r.json()).then((d) => {
  d.questions.forEach((q) => {
    const b = el("button", q);
    b.type = "button";
    b.addEventListener("click", () => { $("question").value = q; ask(q); });
    $("examples").appendChild(b);
  });
}).catch(() => {});
