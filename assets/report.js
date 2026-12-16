'use strict';
let restoreMetrics = [];
window.addEventListener('beforeprint', () => {
    for (const item of document.querySelectorAll('details.metric:not([open])')) {
        restoreMetrics.push(item);
        item.open = true;
    }
});
window.addEventListener('afterprint', () => {
    for (const item of restoreMetrics) item.open = false;
    restoreMetrics = [];
});
const table = document.getElementById('records');
if (table) {
    const rows = Array.from(table.tBodies[0].rows);
    const query = document.getElementById('query');
    const kind = document.getElementById('kind');
    const count = document.getElementById('count');
    const items = rows.map(row => ({
        row, kind: row.cells[2].textContent.trim(), text: row.textContent.toLowerCase()
    }));
    for (const label of Array.from(new Set(items.map(item => item.kind))).sort()) {
        kind.add(new Option(label, label));
    }
    function refresh() {
        let visible = 0;
        const term = query.value.trim().toLowerCase();
        for (const item of items) {
            item.row.hidden = !!((kind.value && kind.value !== item.kind) || !item.text.includes(term));
            if (!item.row.hidden) visible++;
        }
        count.textContent = visible + ' of ' + items.length + ' rows';
    }
    query.addEventListener('input', refresh);
    kind.addEventListener('change', refresh);
    refresh();
}
document.getElementById('print').addEventListener('click', () => window.print());
