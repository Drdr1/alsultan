/* Core: helpers, money rules, demo backend (local, realtime across tabs) and Supabase backend. */
export const CFG = window.APP_CONFIG || {};
export const TERM_DAYS = Number(CFG.termDays) || 15;
export const LIVE = !!(CFG.supabaseUrl && CFG.supabaseAnonKey);
export const DAY = 86400000;

/* ---------------- helpers ---------------- */
export const esc = (s) => String(s ?? '').replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
export const money = (n) => (Math.round((Number(n) || 0) * 100) / 100).toLocaleString('en-US', { maximumFractionDigits: 2 });
export const egp = (n) => `${money(n)} <span class="cur">ج.م</span>`;
export const dFmt = new Intl.DateTimeFormat('ar-EG-u-nu-latn', { year: 'numeric', month: 'short', day: 'numeric' });
export const dtFmt = new Intl.DateTimeFormat('ar-EG-u-nu-latn', { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' });
export const mFmt = new Intl.DateTimeFormat('ar-EG-u-nu-latn', { year: 'numeric', month: 'long' });
export const fmtDate = (d) => dFmt.format(new Date(d));
export const fmtDT = (d) => dtFmt.format(new Date(d));
export const monthKey = (d) => { const x = new Date(d); return `${x.getFullYear()}-${String(x.getMonth() + 1).padStart(2, '0')}`; };
export const monthLabel = (k) => { const [y, m] = k.split('-').map(Number); return mFmt.format(new Date(y, m - 1, 1)); };
export const startOfDay = (d) => { const x = new Date(d); x.setHours(0, 0, 0, 0); return x.getTime(); };
export const uid = () => (crypto.randomUUID ? crypto.randomUUID() : 'id-' + Math.random().toString(36).slice(2) + Date.now().toString(36));
export const parseAmount = (s) => {
  const t = String(s ?? '').replace(/[٠-٩]/g, (d) => '٠١٢٣٤٥٦٧٨٩'.indexOf(d)).replace(/[٫]/g, '.').replace(/[,،\s]/g, '');
  const n = Number(t);
  return Number.isFinite(n) ? Math.round(n * 100) / 100 : NaN;
};
export const safe = (fn, fallback) => { try { return fn(); } catch { return fallback; } };
export const KIND = { opening: 'رصيد افتتاحي', invoice: 'فاتورة آجل', collection: 'تحصيل', return: 'مرتجع', correction: 'تصحيح', transfer: 'نقل رصيد' };
// Admin permissions an owner can give a manager (owners have all of them).
export const PERMS = { credit: 'تعديل حد الائتمان', review: 'التصحيح والمرتجعات', coding: 'تكويد العملاء', cash: 'استلام الخزنة', stock: 'قائمة الموقوفين (أمين مخزن)', moves: 'يشوف حركة المناديب' };
// Cash office: each closing waits for the cashier, who writes what he actually got (cash / Vodafone Cash).
// What the rep collected but has not handed in yet (e.g. stuck in a wallet with a monthly limit) stays on him as custody (عهدة).
// custody the owners add by hand (custody_adds) is kept in the receipts list as kind 'add' with cash = -amount,
// so every custody total includes it; it is never cash received.
export const custodyAdd = (a) => ({ id: a.id, rep_id: a.rep_id, closing_id: null, cash: -Number(a.amount), wallet: 0, kind: 'add', note: a.note, created_by: a.created_by, created_at: a.created_at });
export const receivedOf = (receipts, closingId) => (receipts || []).filter((x) => x.closing_id === closingId).reduce((a, x) => a + Number(x.cash) + Number(x.wallet), 0);
export function custodyOf(closings, receipts, repId) {
  const rc = (receipts || []).filter((x) => x.rep_id === repId);
  const done = new Set(rc.map((x) => x.closing_id).filter(Boolean));
  const due = (closings || []).filter((x) => x.rep_id === repId && done.has(x.id)).reduce((a, x) => a + Number(x.collections), 0);
  return Math.round((due - rc.reduce((a, x) => a + Number(x.cash) + Number(x.wallet), 0)) * 100) / 100;
}
// The cash office sheet ("وردية الخزنة"), like the rep's day: no fixed hours, it covers every receipt since the
// agency's last cash closing. Per rep: the closings handed in, the custody he already had, what was received
// (cash / Vodafone Cash) and the custody left. Always: closings + old custody - received = custody left.
export function cashSheet({ reps, closings, receipts, from = 0, to = Infinity }) {
  const t = (x) => new Date(x.created_at).getTime();
  const upTo = (lim) => (x) => t(x) <= lim;
  const rows = reps.map((r) => {
    const rc = (receipts || []).filter((x) => x.rep_id === r.id && x.kind !== 'add' && t(x) > from && t(x) <= to);
    const ids = new Set(rc.map((x) => x.closing_id).filter(Boolean));
    const col = (closings || []).filter((x) => ids.has(x.id)).reduce((a, x) => a + Number(x.collections), 0);
    const cash = rc.reduce((a, x) => a + Number(x.cash), 0), wallet = rc.reduce((a, x) => a + Number(x.wallet), 0);
    // custody added by the owners counts as custody the rep already had (same as the server's close_cash)
    const custody = Number.isFinite(to) ? custodyOf((closings || []).filter(upTo(to)), (receipts || []).filter(upTo(to)), r.id) : custodyOf(closings, receipts, r.id);
    const before = Math.round((custody - col + cash + wallet) * 100) / 100;
    return { rep_id: r.id, name: r.full_name, col, before, cash, wallet, got: cash + wallet, custody, n: rc.length };
  }).filter((x) => x.n || x.before > 0.009);
  const sum = (k) => Math.round(rows.reduce((a, x) => a + x[k], 0) * 100) / 100;
  return { rows, col: sum('col'), before: sum('before'), cash: sum('cash'), wallet: sum('wallet'), got: sum('got'), custody: sum('custody'), n: sum('n') };
}
export const lastCashClosing = (cashClosings, agencyId) => (cashClosings || []).filter((x) => x.agency_id === agencyId).sort((a, b) => new Date(b.created_at) - new Date(a.created_at))[0];
// a closing with no collections has nothing to hand in, so it never waits for the cashier
export const pendingReceipt = (closings, receipts, repId) => (closings || []).filter((x) => (!repId || x.rep_id === repId) && Number(x.collections) > 0.009 && !(receipts || []).some((r) => r.closing_id === x.id));
export const dayKey = (d = Date.now()) => { const x = new Date(d); return `${x.getFullYear()}-${String(x.getMonth() + 1).padStart(2, '0')}-${String(x.getDate()).padStart(2, '0')}`; };
// A rep's day has no fixed hours: it stays open until he closes it, and the next day starts right after.
const ms = (x) => new Date(x).getTime();
const repClosings = (closings, repId) => (closings || []).filter((x) => x.rep_id === repId).sort((a, b) => ms(a.created_at) - ms(b.created_at));
export function openDay(closings, txs, repId) {
  const cl = repClosings(closings, repId), last = cl.length ? ms(cl[cl.length - 1].created_at) : 0;
  const mine = txs.filter((t) => t.rep_id === repId && t.created_by === repId && t.status !== 'rejected' && ms(t.created_at) > last);
  const start = mine.reduce((a, t) => (a == null || ms(t.created_at) < a ? ms(t.created_at) : a), null);
  const sum = (k) => mine.filter((t) => t.kind === k).reduce((a, t) => a + Number(t.amount), 0);
  return { last: cl[cl.length - 1] || null, txs: mine, day: start == null ? null : dayKey(start - DAY_START),  collections: sum('collection'), invoices: sum('invoice'), returns: sum('return'), count: mine.length };
}
// Which day a transaction is counted on: the rep's own entries go to the day he closed them in; anything else by its date.
export function dayLabeler(closings, txs, repId) {
  const cl = repClosings(closings, repId), open = openDay(closings, txs, repId).day;
  return (t) => {
    if (t.created_by !== repId) return dayKey(t.occurred_at);
    const c = cl.find((x) => ms(x.created_at) >= ms(t.created_at));
    return c ? c.day : open;
  };
}
// The rep's open day started before today = he didn't close yesterday.
export const unclosedDay = (closings, txs, repId, now = Date.now()) => { const d = openDay(closings, txs, repId).day; return d && d < dayKey(now - DAY_START) ? d : null; };
// Reps don't close their day any more (Sayed 2026-12-21): it closes by itself at 6 AM Cairo (server cron).
export const DAY_START = 6 * 3600 * 1000;
export const lastCutoff = (now = Date.now()) => { const d = new Date(now); d.setHours(6, 0, 0, 0); if (d.getTime() > now) d.setDate(d.getDate() - 1); return d.getTime(); };
// Phone numbers compared by digits only (+20 / 0020 prefix = 0).
// Premium reps may register a shop another rep already has; every other rep may not (same rep: never).
export function phoneConflict(db, phone, repId, exceptId) {
  if (!normPhone(phone)) return null;
  const prem = (id) => !!db.profiles.find((x) => x.id === id)?.premium;
  const hits = db.customers.filter((x) => x.id !== exceptId && !['rejected', 'moved', 'deleted'].includes(x.status) && !x.moved_to && normPhone(x.phone) === normPhone(phone) && (x.rep_id === repId || !(prem(x.rep_id) || prem(repId))));
  const c = hits.find((x) => x.rep_id === repId) || hits[0]; if (!c) return null;
  return c.rep_id === repId ? `رقم التليفون ده متسجل عند نفس المندوب (${c.name})` : `رقم التليفون ده متسجل عند المندوب ${db.profiles.find((x) => x.id === c.rep_id)?.full_name || ''} (${c.name})`;
}
export const normPhone = (p) => { let d = String(p || '').replace(/[٠-٩]/g, (x) => '٠١٢٣٤٥٦٧٨٩'.indexOf(x)).replace(/\D/g, ''); if (d.startsWith('0020')) d = d.slice(4); if (d.startsWith('20') && d.length === 12) d = d.slice(2); if (d.length === 10 && d[0] === '1') d = '0' + d; return d; };
// Everything a new customer needs before he can be coded (activated).
// owner switches (app_settings): coding and shop photo start off (Sayed 2026-12-01), turned on later from settings
export const SETTINGS_DEFAULT = { coding_required: false, photo_required: false, invoice_no_required: false };
export const settingsOf = (rows) => ({ ...SETTINGS_DEFAULT, ...Object.fromEntries((rows || []).map((r) => [r.key, r.value === true || r.value === 'true'])) });
export const missingFor = (c, st = SETTINGS_DEFAULT, noPhoto = false) => [!c.name && 'اسم المحل', !c.owner_name && 'اسم صاحب المحل', !c.phone && 'التليفون', !c.location && 'العنوان', st.photo_required && !noPhoto && !c.photo && 'صورة المحل'].filter(Boolean);
export const dueOf = (t) => new Date(t.occurred_at).getTime() + (TERM_DAYS - 1) * DAY; // last day of the term for an invoice
export const TYPE = { retail: 'قطاعي', wholesale: 'جملة' };
export const REP_TYPE = { retail: 'مندوب قطاعي', wholesale: 'مندوب جملة' };

/* ---------------- domain logic ---------------- */
// Signed amount: collections and returns lower the debt.
export const signed = (t) => (t.kind === 'collection' || t.kind === 'return' ? -Number(t.amount) : Number(t.amount));
export function effect(t) {
  if (t.status !== 'approved') return 0;
  return signed(t);
}

// FIFO: collections pay the oldest debt first. The oldest unpaid part decides overdue.
export const CARRY_MONTHS = 3; // live mode loads this many months back (plus the current one)
export function analyzeCustomer(c, txs, now = Date.now()) {
  const list = txs.filter((t) => t.customer_id === c.id).sort((a, b) => new Date(a.occurred_at) - new Date(b.occurred_at) || new Date(a.created_at) - new Date(b.created_at));
  let balance = 0, credit = 0, monthCollected = 0, lastCollection = null;
  const debits = [];
  const mk = monthKey(now);
  for (const t of list) {
    const e = effect(t);
    balance += e;
    if (e > 0) debits.push({ at: new Date(t.occurred_at).getTime(), left: e, t });
    else if (e < 0) credit += -e;
    if (t.kind === 'collection' && t.status === 'approved') {
      if (monthKey(t.occurred_at) === mk) monthCollected += Number(t.amount);
      lastCollection = t.occurred_at;
    }
  }
  for (const d of debits) { const use = Math.min(d.left, credit); d.left -= use; credit -= use; }
  const open = debits.filter((d) => d.left > 0.009);
  const oldest = open.length ? open[0].at : null;
  const age = oldest == null ? null : Math.floor((startOfDay(now) - startOfDay(oldest)) / DAY) + 1; // day 1 = invoice day
  const overdue = balance > 0.009 && age != null && age > TERM_DAYS;
  return {
    balance: Math.round(balance * 100) / 100,
    monthCollected, lastCollection, list,
    oldestOpen: oldest, age, overdue,
    overdueDays: overdue ? age - TERM_DAYS : 0,
    dueDate: oldest == null ? null : oldest + (TERM_DAYS - 1) * DAY, // last day of the term
    pending: list.filter((t) => t.status === 'pending').length,
    // invoices (and opening balance) still unpaid, oldest first, with what is left and the due day
    openItems: open.map((d) => ({ t: d.t, left: Math.round(d.left * 100) / 100, due: d.at + (TERM_DAYS - 1) * DAY })),
  };
}

export function repSummary(rep, customers, stats) {
  const mine = customers.filter((c) => c.rep_id === rep.id);
  let total = 0, month = 0, overdue = 0, retail = 0, wholesale = 0;
  for (const c of mine) {
    const s = stats.get(c.id);
    total += s.balance; month += s.monthCollected; if (s.overdue) overdue++;
    if (c.debt_type === 'wholesale') wholesale += s.balance; else retail += s.balance;
  }
  const limit = Number(rep.credit_limit) || 0;
  return { customers: mine, total, month, overdue, retail, wholesale, limit, over: total > limit, pct: limit ? total / limit : (total > 0 ? 2 : 0) };
}

/* ---------------- roles ---------------- */
export const isOwner = (p) => !!p && p.role === 'admin' && p.active !== false && !!p.is_owner;
export const hasPerm = (p, k) => isOwner(p) || (!!p && p.role === 'admin' && p.active !== false && (p.perms || []).includes(k));
// أمين المخزن: sees only the reps stopped from goods (over the credit limit or account stopped)
export const stockOnly = (p) => !!p && p.role === 'admin' && !p.is_owner && (p.perms || []).length === 1 && p.perms[0] === 'stock';
export const inScopes = (admin, rep) => (admin?.scopes || []).some((x) => x.agency_id === rep.agency_id && x.rep_type === rep.rep_type);

/* ---------------- demo backend (local, realtime across tabs) ---------------- */
export function demoSeed() {
  const now = Date.now();
  const at = (daysAgo, h = 11) => { const d = new Date(now - daysAgo * DAY); d.setHours(h, 15, 0, 0); return d.toISOString(); };
  const profiles = [
    { id: 'u-sayed', username: 'sayed', full_name: 'سيد', role: 'admin', is_owner: true, title: 'مدير عام', credit_limit: 0, active: true, created_at: at(120) },
    { id: 'u-mohamed', username: 'mohamed', full_name: 'محمد', role: 'admin', is_owner: true, title: 'مدير عام', credit_limit: 0, active: true, created_at: at(120) },
    { id: 'u-barqi', username: 'barqi', full_name: 'محمد البرقي', role: 'admin', title: 'مدير فرع تايجر', scopes: [{ agency_id: 'ag-tiger', rep_type: 'retail' }, { agency_id: 'ag-tiger', rep_type: 'wholesale' }], credit_limit: 0, active: true, created_at: at(110) },
    { id: 'u-younis', username: 'younis', full_name: 'محمد يونس', role: 'admin', title: 'مشرف تجزئة', scopes: [{ agency_id: 'ag-tiger', rep_type: 'retail' }], credit_limit: 0, active: true, created_at: at(110) },
    { id: 'u-aref', username: 'aref', full_name: 'أحمد عارف', role: 'admin', title: 'مشرف جملة', scopes: [{ agency_id: 'ag-tiger', rep_type: 'wholesale' }], credit_limit: 0, active: true, created_at: at(110) },
    { id: 'u-mokhtar', username: 'mokhtar', full_name: 'محمد مختار', role: 'admin', title: 'محاسب الفرع', scopes: [{ agency_id: 'ag-tiger', rep_type: 'retail' }, { agency_id: 'ag-tiger', rep_type: 'wholesale' }], perms: ['credit', 'review', 'coding'], credit_limit: 0, active: true, created_at: at(110) },
    { id: 'u-khazna', username: 'khazna1', full_name: 'خزنة تايجر', role: 'admin', title: 'موظف خزنة تايجر', scopes: [{ agency_id: 'ag-tiger', rep_type: 'retail' }, { agency_id: 'ag-tiger', rep_type: 'wholesale' }], perms: ['cash'], credit_limit: 0, active: true, created_at: at(110) },
    { id: 'u-khazna2', username: 'khazna2', full_name: 'خزنة مولفيكس', role: 'admin', title: 'موظف خزنة مولفيكس', scopes: [{ agency_id: 'ag-molfix', rep_type: 'retail' }, { agency_id: 'ag-molfix', rep_type: 'wholesale' }], perms: ['cash'], credit_limit: 0, active: true, created_at: at(110) },
    { id: 'u-stock', username: 'makhzan', full_name: 'أمين مخزن تايجر', role: 'admin', title: 'أمين مخزن', scopes: [{ agency_id: 'ag-tiger', rep_type: 'retail' }, { agency_id: 'ag-tiger', rep_type: 'wholesale' }], perms: ['stock'], credit_limit: 0, active: true, created_at: at(110) },
    { id: 'u-ezzat', username: 'ezzat', full_name: 'محمد عزت', role: 'admin', title: 'محاسب', scopes: [{ agency_id: 'ag-tiger', rep_type: 'retail' }, { agency_id: 'ag-tiger', rep_type: 'wholesale' }], perms: ['credit', 'review', 'coding'], credit_limit: 0, active: true, created_at: at(110) },
    { id: 'u-gomaa', username: 'gomaa', full_name: 'محمود جمعة', role: 'admin', title: 'محاسب', scopes: [{ agency_id: 'ag-tiger', rep_type: 'retail' }, { agency_id: 'ag-tiger', rep_type: 'wholesale' }], perms: ['credit', 'review', 'coding'], credit_limit: 0, active: true, created_at: at(110) },
    { id: 'u-ahmed', username: 'ahmed', full_name: 'أحمد عبد العزيز', role: 'rep', credit_limit: 1000000, rep_type: 'wholesale', agency_id: 'ag-tiger', active: true, created_at: at(100) },
    { id: 'u-mahmoud', username: 'mahmoud', full_name: 'محمود السيد', role: 'rep', credit_limit: 500000, rep_type: 'retail', agency_id: 'ag-molfix', active: true, created_at: at(100) },
    { id: 'u-karim', username: 'karim', full_name: 'كريم فتحي', role: 'rep', credit_limit: 200000, rep_type: 'retail', agency_id: 'ag-tiger', active: true, created_at: at(100) },
    { id: 'u-youssef', username: 'youssef', full_name: 'يوسف رمضان', role: 'rep', credit_limit: 0, rep_type: 'wholesale', agency_id: 'ag-molfix', active: false, created_at: at(1) },
  ];
  const passwords = Object.fromEntries(profiles.map((p) => [p.username, '1234']));
  // [rep, name, phone, location, type, weekly invoice, pay ratio]
  const shops = [
    ['u-ahmed', 'سوبر ماركت أبو الوفا', '01001234567', 'الأربعين - ش الجيش', 'wholesale', 52000, 1],
    ['u-ahmed', 'كشك الحاج سعيد', '01112345678', 'الأربعين - ميدان الشهداء', 'retail', 9000, 1],
    ['u-ahmed', 'ماركت النور', '01223456789', 'فيصل - ش 23 يوليو', 'retail', 21000, 0.62],
    ['u-ahmed', 'صيدلية الشفاء', '01098765432', 'السلام - المرحلة الأولى', 'retail', 14000, 1],
    ['u-ahmed', 'مخازن الإخلاص', '01287654321', 'عتاقة - المنطقة الصناعية', 'wholesale', 78000, 1],
    ['u-ahmed', 'بقالة أم هاشم', '01555443322', 'الجناين - عزبة الشلوفة', 'retail', 7000, 0.7],
    ['u-ahmed', 'هايبر الفتح', '01033221100', 'حي السويس - ش صدقي', 'wholesale', 46000, 1],
    ['u-mahmoud', 'كشك عم رضا', '01144556677', 'فيصل - مساكن السلام', 'retail', 6000, 1],
    ['u-mahmoud', 'ماركت الرحمة', '01266778899', 'الأربعين - ش النيل', 'retail', 18000, 1],
    ['u-mahmoud', 'سوبر ماركت المدينة', '01011223344', 'حي الغريب', 'wholesale', 41000, 0.68],
    ['u-mahmoud', 'بقالة الأمانة', '01577889900', 'السلام 2', 'retail', 8500, 1],
    ['u-mahmoud', 'صيدلية د. منى', '01199887766', 'فيصل - ش الشهيد', 'retail', 12000, 1],
    ['u-mahmoud', 'ماركت أولاد الشيخ', '01200112233', 'عتاقة - مساكن عتاقة', 'wholesale', 33000, 1],
    ['u-karim', 'كشك الصفا', '01022334455', 'الجناين - كبريت', 'retail', 5000, 0.5],
    ['u-karim', 'ماركت البركة', '01133445566', 'الجناين - الشلوفة', 'retail', 10000, 0.65],
    ['u-karim', 'سوبر ماركت الهدى', '01244556677', 'عتاقة - الأدبية', 'wholesale', 15000, 0.7],
    ['u-karim', 'بقالة الحرمين', '01555667788', 'الجناين - جنيفة', 'retail', 4500, 1],
    ['u-karim', 'ماركت السلطان الصغير', '01066778899', 'الجناين - عامر', 'retail', 6000, 1],
  ];
  const owners = ['الحاج محمد سعيد', 'سعيد عبد الله', 'محمود النجار', 'د. هاني فؤاد', 'إبراهيم الشاذلي', 'أم هاشم', 'فتحي عبد الرحمن', 'رضا السيد', 'عادل حسن', 'وليد مصطفى', 'جمال عبده', 'د. منى رشاد', 'أحمد الشيخ', 'صفاء محمود', 'حسن البركة', 'عبد الهادي علي', 'محمد الحرمين', 'سلطان فرج'];
  const customers = [], transactions = [], closings = [];
  let seedR = 7;
  const rnd = () => { seedR = (seedR * 16807) % 2147483647; return seedR / 2147483647; };
  const round = (n) => Math.round(n / 50) * 50;
  shops.forEach(([rep, name, phone, location, type, weekly, ratio], i) => {
    const id = 'c-' + (i + 1);
    customers.push({ id, rep_id: rep, name, owner_name: owners[i], code: String(1001 + i), status: 'approved', phone, location, debt_type: rep === 'u-ahmed' ? 'wholesale' : 'retail', agency_id: rep === 'u-mahmoud' ? 'ag-molfix' : 'ag-tiger', created_at: at(84, 9), created_by: rep });
    const debts = [];
    const opening = round(weekly * (1.4 + rnd()));
    debts.push(opening);
    transactions.push({ id: uid(), customer_id: id, rep_id: rep, kind: 'opening', amount: opening, note: 'رصيد افتتاحي', status: 'approved', occurred_at: at(84, 9), created_at: at(84, 9), created_by: rep });
    for (let d = 77, w = 1; d >= 0; d -= 7, w++) {
      const prev = debts[w - 2] || 0;
      const pay = round(prev * ratio * (ratio < 1 ? 0.9 + rnd() * 0.2 : 1));
      if (pay > 0) transactions.push({ id: uid(), customer_id: id, rep_id: rep, kind: 'collection', amount: pay, note: '', status: 'approved', occurred_at: at(d, 10 + (i % 6)), created_at: at(d, 10 + (i % 6)), created_by: rep });
      {
        const inv = round(weekly * (0.75 + rnd() * 0.5));
        debts.push(inv);
        transactions.push({ id: uid(), customer_id: id, rep_id: rep, kind: 'invoice', amount: inv, invoice_no: String(5000 + i * 20 + w), note: '', status: 'approved', occurred_at: at(d, d ? 12 + (i % 5) : 8), created_at: at(d, d ? 12 + (i % 5) : 8), created_by: rep });
      }
    }
  });
  // one pending correction request for the demo
  const c3 = customers[2];
  transactions.push({ id: uid(), customer_id: c3.id, rep_id: c3.rep_id, kind: 'correction', amount: -2000, note: 'العميل دفع 2000 امبارح ونسيت أسجلها - أكد معاه بالتليفون', status: 'pending', occurred_at: at(0, 9), created_at: at(0, 9), created_by: c3.rep_id });
  // a pending return (needs approval) and a new-customer coding request
  const c1 = customers[0];
  transactions.push({ id: uid(), customer_id: c1.id, rep_id: c1.rep_id, kind: 'return', amount: 3500, note: 'مرتجع 5 كراتين منتهية الصلاحية', status: 'pending', occurred_at: at(0, 10), created_at: at(0, 10), created_by: c1.rep_id });
  customers.push({ id: 'c-new', rep_id: 'u-karim', name: 'ماركت الأمل', owner_name: 'عم شعبان', code: null, status: 'pending', phone: '01099887766', location: 'الجناين - الشلوفة', debt_type: 'retail', agency_id: 'ag-tiger', opening_amount: 4200, opening_date: at(3, 12), created_at: at(0, 9), created_by: 'u-karim' });
  const ck = customers.find((c) => c.rep_id === 'u-karim' && c.status === 'approved');
  transactions.push({ id: uid(), customer_id: ck.id, rep_id: 'u-karim', kind: 'collection', amount: 1500, note: '', status: 'approved', occurred_at: at(1, 21), created_at: at(1, 21), created_by: 'u-karim' });
  // daily closings for every past day each rep worked (karim left yesterday open)
  for (const rep of ['u-ahmed', 'u-mahmoud', 'u-karim']) {
    let prev = 0;
    for (let d = 90; d >= 1; d--) {
      if (rep === 'u-karim' && d === 1) continue;
      const end = ms(at(d, 22));
      const mine = transactions.filter((t) => t.rep_id === rep && t.created_by === rep && t.status !== 'rejected' && ms(t.created_at) > prev && ms(t.created_at) <= end);
      if (!mine.length) continue;
      const sum = (k) => mine.filter((t) => t.kind === k).reduce((a, t) => a + Number(t.amount), 0);
      const col = sum('collection');
      closings.push({ id: uid(), rep_id: rep, day: dayKey(Math.min(...mine.map((t) => ms(t.created_at)))), collections: col, invoices: sum('invoice'), returns: sum('return'), remitted: col, note: '', created_at: at(d, 22) });
      prev = end;
    }
  }
  // the cashier received every closing in full, except: mahmoud's last one is still waiting,
  // and ahmed's last one is waiting too, the one before it came short (part stuck in his Vodafone Cash wallet)
  const receipts = [];
  for (const rep of ['u-ahmed', 'u-mahmoud', 'u-karim']) {
    const cl = closings.filter((x) => x.rep_id === rep);
    cl.forEach((x, i) => {
      const last = i === cl.length - 1;
      if ((rep === 'u-mahmoud' || rep === 'u-ahmed') && last) return;
      const col = Number(x.collections);
      if (rep === 'u-ahmed' && i === cl.length - 2 && col > 0) { const stuck = Math.min(col, 5000); receipts.push({ id: uid(), rep_id: rep, closing_id: x.id, cash: col - stuck, wallet: 0, note: 'باقي فودافون كاش، الليمت خلص', created_by: 'u-khazna', created_at: x.created_at }); return; }
      receipts.push({ id: uid(), rep_id: rep, closing_id: x.id, cash: col, wallet: 0, note: '', created_by: rep === 'u-mahmoud' ? 'u-khazna2' : 'u-khazna', created_at: x.created_at });
    });
  }
  // the cash office closed a shift every evening there were receipts (the report went to the owners)
  const cash_closings = [];
  for (const ag of ['ag-tiger', 'ag-molfix']) {
    const agReps = profiles.filter((p) => p.role === 'rep' && p.agency_id === ag);
    let from = new Date(at(31, 23)).getTime(), fromAt = null;
    for (let d = 30; d >= 1; d--) {
      const to = new Date(at(d, 23)).getTime();
      const sh = cashSheet({ reps: agReps, closings, receipts, from, to });
      if (!sh.n) continue;
      cash_closings.push({ id: uid(), day: dayKey(at(d, 23)), agency_id: ag, from_at: fromAt, collections: sh.col, before: sh.before, cash: sh.cash, wallet: sh.wallet, custody: sh.custody, rows: sh.rows, note: '', created_by: ag === 'ag-tiger' ? 'u-khazna' : 'u-khazna2', created_at: at(d, 23) });
      from = to; fromAt = at(d, 23);
    }
  }
  const agencies = [{ id: 'ag-tiger', name: 'تايجر', created_at: at(120) }, { id: 'ag-molfix', name: 'مولفيكس', created_at: at(120) }];
  return { v: 1, agencies, profiles, passwords, customers, transactions, closings, receipts, cash_closings };
}

export function DemoBackend() {
  const KEY = 'alsultan-demo-v16';
  const SKEY = 'alsultan-demo-session';
  let memSession = null;
  let db = safe(() => JSON.parse(localStorage.getItem(KEY)), null) || demoSeed();
  const demoSettings = () => { db.app_settings ||= []; for (const [key, value] of Object.entries(SETTINGS_DEFAULT)) if (!db.app_settings.some((x) => x.key === key)) db.app_settings.push({ key, value }); return db.app_settings; };
  db.closings ||= []; db.receipts ||= []; db.cash_closings ||= [];
  const persist = () => safe(() => localStorage.setItem(KEY, JSON.stringify(db)));
  persist();
  const ch = 'BroadcastChannel' in window ? new BroadcastChannel(KEY) : null;
  const listeners = [];
  const emit = (evt, remote) => listeners.forEach((f) => f({ ...evt, remote }));
  if (ch) ch.onmessage = (e) => { if (e.data?.db) db = e.data.db; emit(e.data.evt, true); };
  window.addEventListener('storage', (e) => { if (e.key === KEY && e.newValue) { db = safe(() => JSON.parse(e.newValue), db); } });
  const commit = (evt) => { persist(); ch?.postMessage({ evt, db }); emit(evt, false); };

  const me = () => {
    const id = safe(() => sessionStorage.getItem(SKEY), null) ?? memSession;
    return db.profiles.find((p) => p.id === id) || null;
  };
  const setSession = (id) => { memSession = id; safe(() => (id ? sessionStorage.setItem(SKEY, id) : sessionStorage.removeItem(SKEY))); };
  const requireActive = () => { const m = me(); if (!m || !m.active) throw new Error('الحساب غير مفعل'); return m; };
  // Owners (Sayed, Mohamed) see everything. Other admins are managers: they see the reps whose
  // agency + type (retail/wholesale) is in their scopes, set by an owner from the settings page.
  const repVisible = (m, repId) => {
    if (m.role !== 'admin') return repId === m.id;
    if (isOwner(m)) return true;
    const r = db.profiles.find((p) => p.id === repId);
    return !!r && r.role === 'rep' && inScopes(m, r);
  };
  const nextCode = () => String(Math.max(1000, ...db.customers.map((c) => Number(c.code) || 0)) + 1);
  const balOf = (pred) => db.transactions.filter((t) => t.status === 'approved' && pred(t)).reduce((s, t) => s + effect(t), 0);

  function insertTx(input) {
    const m = requireActive();
    const cust = db.customers.find((c) => c.id === input.customer_id);
    if (!cust) throw new Error('العميل غير موجود');
    if (!repVisible(m, cust.rep_id)) throw new Error('العميل ده مش بتاعك');
    if (cust.status === 'moved') throw new Error('العميل ده اتنقل لمندوب تاني');
    if ((cust.status || 'approved') !== 'approved' && !input.fromCoding) throw new Error('العميل ده لسه مستني التكويد');
    const isAdmin = m.role === 'admin';
    if (isAdmin && (input.kind === 'correction' || input.kind === 'return') && !hasPerm(m, 'review')) throw new Error('التصحيح والمرتجعات محتاجين صلاحية');
    const amount = Number(input.amount);
    if (!amount || (input.kind !== 'correction' && amount <= 0)) throw new Error('اكتب مبلغ صحيح');
    const nowIso = new Date().toISOString();
    let occurred = nowIso;
    if (input.kind === 'opening' && input.occurred_at) {
      const t = Math.min(Date.now(), Math.max(new Date(input.occurred_at).getTime(), Date.now() - 365 * DAY));
      occurred = new Date(t).toISOString();
    }
    if (input.kind === 'opening' && db.transactions.some((t) => t.customer_id === cust.id && t.kind === 'opening')) throw new Error('الرصيد الافتتاحي متسجل قبل كده');
    if (input.kind === 'collection' || input.kind === 'return') {
      const bal = balOf((t) => t.customer_id === cust.id);
      if (amount > bal + 0.001) throw new Error(`المبلغ (${money(amount)}) أكبر من مديونية العميل (${money(bal)})`);
    }
    if (input.kind === 'invoice') {
      const no = String(input.invoice_no || '').trim();
      if (!no && settingsOf(demoSettings()).invoice_no_required) throw new Error('اكتب رقم الفاتورة');
      const agOf = (rid) => db.profiles.find((p) => p.id === rid)?.agency_id;
      if (no && db.transactions.some((t) => t.kind === 'invoice' && String(t.invoice_no || '') === no && t.status !== 'rejected' && agOf(t.rep_id) === agOf(cust.rep_id))) throw new Error(`رقم الفاتورة ${no} متسجل قبل كده`);
      const rep = db.profiles.find((p) => p.id === cust.rep_id);
      const bal = balOf((t) => t.rep_id === cust.rep_id);
      if (bal + amount > Number(rep.credit_limit)) throw new Error(`مرفوض: المديونية هتبقى ${money(bal + amount)} وحد الائتمان ${money(rep.credit_limit)}`);
    }
    const needsReview = input.kind === 'correction' || input.kind === 'return';
    const tx = {
      id: uid(), customer_id: cust.id, rep_id: cust.rep_id, kind: input.kind, amount,
      note: (input.note || '').trim(), corrects_id: input.corrects_id || null, invoice_no: input.kind === 'invoice' ? String(input.invoice_no || '').trim() || null : null,
      status: needsReview && !isAdmin ? 'pending' : 'approved',
      occurred_at: occurred, created_at: nowIso, created_by: m.id,
      reviewed_by: needsReview && isAdmin ? m.id : null,
      reviewed_at: needsReview && isAdmin ? nowIso : null,
    };
    db.transactions.push(tx);
    return tx;
  }

  // demo stand-in for the server's 6 AM cron
  const autoClose = () => {
    const cut = lastCutoff();
    for (const r of db.profiles.filter((p) => p.role === 'rep')) {
      const last = db.closings.filter((x) => x.rep_id === r.id).reduce((a, x) => Math.max(a, new Date(x.created_at).getTime()), 0);
      const mine = db.transactions.filter((t) => t.rep_id === r.id && t.created_by === r.id && t.status !== 'rejected' && new Date(t.created_at).getTime() > last && new Date(t.created_at).getTime() <= cut);
      if (!mine.length) continue;
      const start = Math.min(...mine.map((t) => new Date(t.created_at).getTime())), sum = (k) => mine.filter((t) => t.kind === k).reduce((a, t) => a + Number(t.amount), 0);
      db.closings.push({ id: uid(), rep_id: r.id, day: dayKey(start - DAY_START), collections: sum('collection'), invoices: sum('invoice'), returns: sum('return'), remitted: sum('collection'), note: 'تقفيل تلقائي 6 الصبح', created_at: new Date(cut).toISOString() });
    }
  };

  return {
    mode: 'demo',
    async session() { return me(); },
    async signIn(username, password) {
      const u = String(username).trim().toLowerCase();
      const p = db.profiles.find((x) => x.username === u);
      if (!p || db.passwords[u] !== password) throw new Error('اسم المستخدم أو كلمة المرور غلط');
      setSession(p.id);
      return p;
    },
    async signUp(username, password, fullName, repType, agencyId) {
      const u = String(username).trim().toLowerCase();
      if (db.profiles.some((x) => x.username === u)) throw new Error('اسم المستخدم ده موجود');
      const p = { id: 'u-' + uid(), username: u, full_name: fullName, role: 'rep', rep_type: repType, agency_id: agencyId || null, credit_limit: 0, active: false, created_at: new Date().toISOString() };
      db.profiles.push(p); db.passwords[u] = password;
      commit({ table: 'profiles', type: 'INSERT', row: p });
    },
    async createUser({ username, password, full_name, role, agency_id, rep_type, credit_limit, title, scopes, perms }) {
      const m = requireActive(); if (!isOwner(m)) throw new Error('إضافة الحسابات للمدير العام بس');
      const u = String(username || '').trim().toLowerCase();
      if (!/^[a-z0-9_.\-]{3,30}$/.test(u)) throw new Error('اسم المستخدم: حروف إنجليزية أو أرقام، من 3 لـ 30');
      if (String(password || '').length < 6) throw new Error('كلمة المرور 6 حروف على الأقل');
      if (!String(full_name || '').trim()) throw new Error('اكتب الاسم');
      if (role === 'rep' && (!agency_id || !['retail', 'wholesale'].includes(rep_type))) throw new Error('اختار التوكيل ونوع المندوب');
      if (db.profiles.some((x) => x.username === u)) throw new Error(`اسم المستخدم ${u} موجود`);
      const admin = role === 'admin';
      const p = { id: 'u-' + uid(), username: u, full_name: String(full_name).trim(), role: admin ? 'admin' : 'rep', rep_type: admin ? null : rep_type, agency_id: admin ? null : agency_id, credit_limit: Math.max(0, Number(credit_limit) || 0), active: true, title: (title || '').trim() || null, scopes: admin ? scopes || [] : [], perms: admin ? perms || [] : [], created_at: new Date().toISOString() };
      db.profiles.push(p); db.passwords[u] = password;
      commit({ table: 'profiles', type: 'INSERT', row: p }); return p.id;
    },
    async changeMyPassword(oldPw, newPw) {
      const m = requireActive();
      if (db.passwords[m.username] !== oldPw) throw new Error('كلمة المرور الحالية غلط');
      if (String(newPw || '').length < 6) throw new Error('كلمة المرور 6 حروف على الأقل');
      db.passwords[m.username] = newPw; persist();
    },
    async setPassword(id, password) {
      const m = requireActive(); if (!isOwner(m)) throw new Error('تغيير كلمة المرور للمدير العام بس');
      if (String(password || '').length < 6) throw new Error('كلمة المرور 6 حروف على الأقل');
      const p = db.profiles.find((x) => x.id === id); if (!p) throw new Error('الحساب مش موجود');
      if (isOwner(p) && p.id !== m.id) throw new Error('مينفعش تغيّر كلمة مرور مدير عام تاني');
      db.passwords[p.username] = password; persist();
    },
    async setSetting(key, value) {
      const m = requireActive(); if (!isOwner(m)) throw new Error('للمدير العام بس');
      const r = demoSettings().find((x) => x.key === key); if (r) r.value = !!value; else db.app_settings.push({ key, value: !!value });
      commit({ table: 'app_settings', type: 'UPDATE', row: { key, value: !!value } });
    },
    async signOut() { setSession(null); },
    async loadAll() {
      const m = me(); if (!m) return { agencies: [], profiles: [], customers: [], transactions: [], closings: [], receipts: [], cash_closings: [], app_settings: [] };
      autoClose();
      if (m.role === 'admin') {
        if (isOwner(m)) return structuredClone({ agencies: db.agencies, profiles: db.profiles, customers: db.customers, transactions: db.transactions, closings: db.closings, receipts: db.receipts, cash_closings: db.cash_closings, app_settings: demoSettings() });
        const reps = new Set(db.profiles.filter((p) => repVisible(m, p.id)).map((p) => p.id));
        return structuredClone({
          agencies: db.agencies.filter((a) => (m.scopes || []).some((x) => x.agency_id === a.id)),
          profiles: db.profiles.filter((p) => reps.has(p.id) || p.id === m.id || isOwner(p)),
          customers: db.customers.filter((c) => reps.has(c.rep_id)),
          transactions: db.transactions.filter((t) => reps.has(t.rep_id)),
          closings: db.closings.filter((x) => reps.has(x.rep_id)),
          receipts: db.receipts.filter((x) => reps.has(x.rep_id)),
          cash_closings: db.cash_closings.filter((x) => (m.scopes || []).some((y) => y.agency_id === x.agency_id)), app_settings: demoSettings(),
        });
      }
      return structuredClone({ agencies: db.agencies.filter((a) => a.id === m.agency_id), profiles: [m], customers: db.customers.filter((c) => c.rep_id === m.id), transactions: db.transactions.filter((t) => t.rep_id === m.id), closings: db.closings.filter((x) => x.rep_id === m.id), receipts: db.receipts.filter((x) => x.rep_id === m.id), cash_closings: [], app_settings: demoSettings() });
    },
    async addCustomer({ name, owner_name, phone, location, photo, opening, opening_date, rep_id }) {
      const m = requireActive();
      const miss = missingFor({ name: (name || '').trim(), owner_name: (owner_name || '').trim(), phone: (phone || '').trim(), location: (location || '').trim(), photo }, settingsOf(demoSettings()), !!(m.role === 'admin' && rep_id ? db.profiles.find((x) => x.id === rep_id) : m)?.no_photo);
      if (miss.length) throw new Error('ناقص: ' + miss.join('، '));
      const forRep = m.role === 'admin' && rep_id ? rep_id : m.id;
      const clash = phoneConflict(db, phone, forRep); if (clash) throw new Error(clash);
      if (m.role === 'admin' && rep_id && !repVisible(m, rep_id)) throw new Error('المندوب ده مش في توكيلك');
      const owner = m.role === 'admin' && rep_id ? db.profiles.find((x) => x.id === rep_id) : m;
      const debt_type = owner?.rep_type || 'retail';
      const agency_id = owner?.agency_id || null;
      // a rep's new customer is a coding request: it waits for someone with the coding permission
      const st = settingsOf(demoSettings());
      const coded = (m.role === 'admin' && hasPerm(m, 'coding')) || !st.coding_required;
      const c = { id: 'c-' + uid(), rep_id: m.role === 'admin' && rep_id ? rep_id : m.id, name: name.trim(), owner_name: (owner_name || '').trim(), phone: (phone || '').trim(), location: (location || '').trim(), photo, debt_type, agency_id,
        code: coded ? nextCode() : null, status: coded ? 'approved' : 'pending', opening_amount: opening > 0 ? opening : 0, opening_date: opening_date || null, created_at: new Date().toISOString(), created_by: m.id };
      db.customers.push(c);
      if (coded && opening > 0) insertTx({ customer_id: c.id, kind: 'opening', amount: opening, note: 'رصيد افتتاحي', occurred_at: opening_date });
      commit({ table: 'customers', type: 'INSERT', row: c });
      return c.id;
    },
    async codeCustomer(id, approve, code) {
      const m = requireActive(); if (!hasPerm(m, 'coding')) throw new Error('تكويد العملاء محتاج صلاحية');
      const c = db.customers.find((x) => x.id === id);
      if (!c || c.status !== 'pending' || !repVisible(m, c.rep_id)) throw new Error('الطلب ده اتراجع قبل كده');
      if (approve) {
        const miss = missingFor(c, settingsOf(demoSettings()), !!db.profiles.find((x) => x.id === c.rep_id)?.no_photo); if (miss.length) throw new Error('مينفعش يتكوّد، ناقص: ' + miss.join('، '));
        const k = String(code || '').trim(); if (!k) throw new Error('اكتب كود العميل');
        if (db.customers.some((x) => x.code === k)) throw new Error('الكود ده متسجل لعميل تاني');
        c.status = 'approved'; c.code = k;
        if (Number(c.opening_amount) > 0) insertTx({ customer_id: c.id, kind: 'opening', amount: c.opening_amount, note: 'رصيد افتتاحي', occurred_at: c.opening_date, fromCoding: true });
      } else c.status = 'rejected';
      c.reviewed_by = m.id; c.reviewed_at = new Date().toISOString();
      commit({ table: 'customers', type: 'UPDATE', row: c });
    },
    async addCustody({ rep_id, amount, note }) {
      const m = requireActive(); if (!isOwner(m)) throw new Error('إضافة العهدة للمدير العام بس');
      const a = Number(amount); if (!a) throw new Error('اكتب المبلغ');
      if (a < 0 && custodyOf(db.closings, db.receipts, rep_id) + a < -0.009) throw new Error('التخفيض أكبر من العهدة اللي عليه');
      const x = custodyAdd({ id: uid(), rep_id, amount: a, note: (note || '').trim() || null, created_by: m.id, created_at: new Date().toISOString() });
      db.receipts.push(x); commit({ table: 'cash_receipts', type: 'INSERT', row: x }); return x;
    },
    async receive({ closing_id, rep_id, cash, wallet, note }) {
      const m = requireActive(); if (!hasPerm(m, 'cash')) throw new Error('الاستلام لموظف الخزنة بس');
      if (!repVisible(m, rep_id)) throw new Error('المندوب ده مش عندك');
      const c = Number(cash) || 0, w = Number(wallet) || 0;
      if (c < 0 || w < 0) throw new Error('اكتب مبلغ صحيح');
      if (closing_id) {
        const cl = db.closings.find((x) => x.id === closing_id && x.rep_id === rep_id); if (!cl) throw new Error('التقفيل ده مش موجود');
        if (db.receipts.some((x) => x.closing_id === closing_id)) throw new Error('التقفيل ده اتسلّم قبل كده');
        if (c + w > Number(cl.collections) + custodyOf(db.closings, db.receipts, rep_id) + 0.009) throw new Error('المبلغ أكبر من اللي عند المندوب');
      } else {
        if (!(c + w > 0)) throw new Error('اكتب المبلغ');
        if (c + w > custodyOf(db.closings, db.receipts, rep_id) + 0.009) throw new Error('المبلغ أكبر من العهدة اللي عند المندوب');
      }
      const x = { id: uid(), rep_id, closing_id: closing_id || null, cash: c, wallet: w, note: (note || '').trim(), created_by: m.id, created_at: new Date().toISOString() };
      db.receipts.push(x); commit({ table: 'cash_receipts', type: 'INSERT', row: x }); return x;
    },
    // تقفيل الخزنة: the day's sheet goes to the owners (once per agency per day)
    async closeCash({ agency_id, note }) {
      const m = requireActive(); if (!hasPerm(m, 'cash')) throw new Error('تقفيل الخزنة لموظف الخزنة بس');
      if (!isOwner(m) && !(m.scopes || []).some((x) => x.agency_id === agency_id)) throw new Error('التوكيل ده مش عندك');
      const last = lastCashClosing(db.cash_closings, agency_id);
      const from = last ? new Date(last.created_at).getTime() : 0, now = new Date();
      const sh = cashSheet({ reps: db.profiles.filter((p) => p.role === 'rep' && p.agency_id === agency_id), closings: db.closings, receipts: db.receipts, from, to: now.getTime() });
      if (!sh.n) throw new Error('مفيش استلامات تتقفل');
      const x = { id: uid(), day: dayKey(now), agency_id, from_at: last ? last.created_at : null, collections: sh.col, before: sh.before, cash: sh.cash, wallet: sh.wallet, custody: sh.custody, rows: sh.rows, note: (note || '').trim(), created_by: m.id, created_at: now.toISOString() };
      db.cash_closings.push(x); commit({ table: 'cash_closings', type: 'INSERT', row: x }); return x;
    },
    async updateCustomerInfo(id, { name, owner_name, phone, location }) {
      const m = requireActive(); if (!isOwner(m)) throw new Error('تعديل بيانات التاجر للمدير العام بس');
      const c = db.customers.find((x) => x.id === id);
      if (!c) throw new Error('العميل غير موجود');
      if (!String(name || '').trim()) throw new Error('اكتب اسم المحل');
      const clash = normPhone(phone) !== normPhone(c.phone) && phoneConflict(db, phone, c.rep_id, id); if (clash) throw new Error(clash);
      Object.assign(c, { name: name.trim(), owner_name: (owner_name || '').trim() || null, phone: (phone || '').trim() || null, location: (location || '').trim() || null });
      commit({ table: 'customers', type: 'UPDATE', row: c });
    },
    async deleteCustomer(id) {
      const m = requireActive(); if (!isOwner(m)) throw new Error('حذف التاجر للمدير العام بس');
      const c = db.customers.find((x) => x.id === id);
      if (!c) throw new Error('العميل غير موجود');
      c.status = 'deleted'; c.deleted_by = m.id; c.deleted_at = new Date().toISOString();
      commit({ table: 'customers', type: 'UPDATE', row: c });
    },
    // نقل العملاء: withDebt = unpaid invoices go with the trader (own dates); otherwise the debt stays on the old rep
    async transferCustomers({ ids, to, withDebt }) {
      const m = requireActive(); if (!hasPerm(m, 'credit')) throw new Error('نقل العملاء للمحاسب والمدير العام بس');
      const dest = db.profiles.find((p) => p.id === to);
      if (!dest || dest.role !== 'rep') throw new Error('اختار المندوب');
      if (!repVisible(m, to)) throw new Error('المندوب ده مش في توكيلك');
      const list = db.customers.filter((c) => ids.includes(c.id));
      for (const c of list) {
        if (!repVisible(m, c.rep_id)) throw new Error(`العميل ${c.name} مش في توكيلك`);
        if (['deleted', 'moved', 'rejected'].includes(c.status)) throw new Error(`العميل ${c.name} مش موجود`);
        if (db.transactions.some((t) => t.customer_id === c.id && t.status === 'pending')) throw new Error(`العميل ${c.name} عليه طلب لسه مستني المراجعة`);
      }
      const now = new Date().toISOString(); let n = 0;
      const tx = (cid, rep, amount, note, at = now) => db.transactions.push({ id: uid(), customer_id: cid, rep_id: rep, kind: 'transfer', amount: Math.round(amount * 100) / 100, note, status: 'approved', occurred_at: at, created_at: now, created_by: m.id });
      for (const c of list) {
        if (c.rep_id === to) continue;
        const src = db.profiles.find((p) => p.id === c.rep_id)?.full_name || '';
        const s = analyzeCustomer(c, db.transactions);
        if (Math.abs(s.balance) <= 0.009 || c.status === 'pending') { Object.assign(c, { rep_id: to, agency_id: dest.agency_id, debt_type: dest.rep_type || c.debt_type }); n++; continue; }
        const nc = { ...c, id: 'c-' + uid(), rep_id: to, agency_id: dest.agency_id, debt_type: dest.rep_type || c.debt_type, status: 'approved', opening_amount: 0, opening_date: null, moved_from: c.id, moved_to: null, created_at: now, created_by: m.id };
        db.customers.push(nc);
        if (withDebt) {
          if (s.balance > 0) for (const it of s.openItems) tx(nc.id, to, it.left, `منقول من ${src}${it.t.invoice_no ? ' · فاتورة ' + it.t.invoice_no : ''}`, it.t.occurred_at);
          else tx(nc.id, to, s.balance, `رصيد منقول من ${src}`);
          tx(c.id, c.rep_id, -s.balance, `اتنقل بمديونيته لـ ${dest.full_name}`);
          c.status = 'moved';
        }
        c.moved_to = nc.id; c.code = null; n++;
      }
      commit({ table: 'customers', type: 'UPDATE', row: {} }); return n;
    },
    async closeDay({ note } = {}) {
      const m = requireActive(); if (m.role !== 'rep') throw new Error('التقفيل للمندوب بس');
      const o = openDay(db.closings, db.transactions, m.id);
      if (!o.count) throw new Error('مفيش حاجة تتقفل');
      const x = { id: uid(), rep_id: m.id, day: o.day, collections: o.collections, invoices: o.invoices, returns: o.returns, remitted: o.collections, note: (note || '').trim(), created_at: new Date().toISOString() };
      db.closings.push(x); commit({ table: 'day_closings', type: 'INSERT', row: x }); return x;
    },
    async addTransaction(input) { const tx = insertTx(input); commit({ table: 'transactions', type: 'INSERT', row: tx }); return tx; },
    async reviewTransaction(id, approve) {
      const m = requireActive(); if (m.role !== 'admin') throw new Error('للإدارة فقط');
      const t = db.transactions.find((x) => x.id === id);
      if (!t || t.status !== 'pending' || !repVisible(m, t.rep_id)) throw new Error('الطلب ده اتراجع قبل كده');
      if (!hasPerm(m, 'review')) throw new Error('مراجعة التصحيح والمرتجعات محتاجة صلاحية');
      if (approve && t.kind === 'return') {
        const bal = balOf((x) => x.customer_id === t.customer_id);
        if (t.amount > bal + 0.001) throw new Error(`المرتجع (${money(t.amount)}) أكبر من مديونية العميل (${money(bal)})`);
      }
      t.status = approve ? 'approved' : 'rejected'; t.reviewed_by = m.id; t.reviewed_at = new Date().toISOString();
      commit({ table: 'transactions', type: 'UPDATE', row: t });
    },
    async updateProfile(id, patch) {
      const m = requireActive(); if (m.role !== 'admin') throw new Error('للإدارة فقط');
      const p = db.profiles.find((x) => x.id === id);
      if (!p) throw new Error('الحساب مش موجود');
      if ('is_owner' in patch && !!patch.is_owner !== !!p.is_owner) throw new Error('مينفعش تغيير المدير العام من هنا');
      if (!isOwner(m)) {
        if (!repVisible(m, id)) throw new Error('الحساب ده مش في صلاحياتك');
        if (('role' in patch && patch.role !== p.role) || 'scopes' in patch || 'title' in patch || 'perms' in patch || ('premium' in patch && !!patch.premium !== !!p.premium) || ('no_photo' in patch && !!patch.no_photo !== !!p.no_photo)) throw new Error('الصلاحيات بيحددها المدير العام بس');
        if (!inScopes(m, { ...p, ...patch })) throw new Error('مينفعش تنقل مندوب لحاجة مش في صلاحياتك');
      } else if (isOwner(p) && p.id !== m.id) throw new Error('مينفعش تعدّل حساب مدير عام تاني');
      if ('credit_limit' in patch && Number(patch.credit_limit) !== Number(p.credit_limit) && !hasPerm(m, 'credit')) throw new Error('تعديل حد الائتمان للمحاسب والمدير العام بس');
      Object.assign(p, patch);
      commit({ table: 'profiles', type: 'UPDATE', row: p });
    },
    async listAgencies() { return structuredClone(db.agencies); },
    async customerHistory(id) { const { data, error } = await sb.from('transactions').select('*').eq('customer_id', id).order('occurred_at'); fail(error); return data; },
    async photoUrl(c) { return c?.photo || null; },
    async addAgency(name) {
      const m = requireActive(); if (!isOwner(m)) throw new Error('للمدير العام بس');
      const n = String(name || '').trim(); if (!n) throw new Error('اكتب اسم التوكيل');
      if (db.agencies.some((a) => a.name === n)) throw new Error('التوكيل ده موجود');
      const a = { id: 'ag-' + uid(), name: n, created_at: new Date().toISOString() };
      db.agencies.push(a); commit({ table: 'agencies', type: 'INSERT', row: a }); return a;
    },
    onChange(cb) { listeners.push(cb); },
    resetDemo() { db = demoSeed(); commit({ table: 'all', type: 'RESET' }); },
  };
}

/* ---------------- Supabase backend (production) ---------------- */

export async function SupabaseBackend() {
  const { createClient } = await import('@supabase/supabase-js');
  // An expired login (phone asleep, tab in the background) must not break the app: on "JWT expired"
  // refresh the session once and repeat the request; if the login can't be refreshed, go back to the login page.
  let sb, refreshing = null;
  const authFetch = async (input, init = {}) => {
    const res = await fetch(input, init);
    const url = typeof input === 'string' ? input : input.url;
    if ((res.status !== 401 && res.status !== 403) || url.includes('/auth/v1/')) return res;
    const body = await res.clone().text().catch(() => '');
    if (!/jwt expired|invalid jwt|jwt.*(expired|invalid)/i.test(body)) return res;
    refreshing ||= sb.auth.refreshSession().finally(() => { setTimeout(() => { refreshing = null; }, 0); });
    const { data, error } = await refreshing;
    if (error || !data.session) { await sb.auth.signOut().catch(() => {}); location.reload(); return res; }
    const headers = new Headers(init.headers || (typeof input !== 'string' ? input.headers : undefined));
    headers.set('Authorization', 'Bearer ' + data.session.access_token);
    return fetch(input, { ...init, headers });
  };
  sb = createClient(CFG.supabaseUrl, CFG.supabaseAnonKey, { global: { fetch: authFetch } });
  const myId = async () => { const { data } = await sb.auth.getSession(); if (!data.session) { location.reload(); throw new Error('ادخل تاني'); } return data.session.user.id; };
  const email = (u) => `${String(u).trim().toLowerCase()}@${CFG.emailDomain || 'alsultan.app'}`;
  const fail = (error) => { if (error) throw new Error(error.message?.replace(/^.*?ERROR:\s*/, '') || 'حصل خطأ'); };
  const profileOf = async (id) => { const { data, error } = await sb.from('profiles').select('*').eq('id', id).single(); fail(error); return data; };
  const fetchAll = async (table, order, filter = (q) => q) => {
    const out = [];
    for (let from = 0; ; from += 1000) {
      const { data, error } = await filter(sb.from(table).select('*')).order(order).range(from, from + 999);
      fail(error); out.push(...data); if (data.length < 1000) break;
    }
    return out;
  };
  let changed = () => {}; // own writes refresh the screen right away, without waiting for realtime
  const done = (x) => { changed(); return x; };
  return {
    mode: 'live',
    async session() {
      const { data } = await sb.auth.getSession(); if (!data.session) return null;
      const { data: p, error } = await sb.from('profiles').select('*').eq('id', data.session.user.id).maybeSingle();
      if (error && /jwt/i.test(error.message)) { await sb.auth.signOut().catch(() => {}); return null; } // login can't be renewed: login page
      fail(error);
      if (!p) await sb.auth.signOut(); // account removed (e.g. test accounts remade): back to the login page
      return p || null;
    },
    async signIn(u, p) {
      const { data, error } = await sb.auth.signInWithPassword({ email: email(u), password: p });
      if (error) throw new Error('اسم المستخدم أو كلمة المرور غلط');
      return profileOf(data.user.id);
    },
    async signUp(u, p, name, repType, agencyId) {
      const { error } = await sb.auth.signUp({ email: email(u), password: p, options: { data: { username: u.trim().toLowerCase(), full_name: name, rep_type: repType, agency_id: agencyId || null } } });
      if (error) throw new Error(/registered/i.test(error.message) ? 'اسم المستخدم ده موجود' : error.message);
      await sb.auth.signOut();
    },
    async createUser(x) {
      const { data, error } = await sb.rpc('admin_create_user', { p_username: x.username, p_password: x.password, p_full_name: x.full_name, p_email_domain: CFG.emailDomain || 'alsultan.app', p_role: x.role, p_agency: x.agency_id || null, p_rep_type: x.rep_type || null, p_credit_limit: Number(x.credit_limit) || 0, p_title: x.title || null, p_scopes: x.scopes || [], p_perms: x.perms || [] });
      fail(error); return done(data);
    },
    async changeMyPassword(oldPw, newPw) {
      if (String(newPw || '').length < 6) throw new Error('كلمة المرور 6 حروف على الأقل');
      const { data: p } = await sb.from('profiles').select('username').eq('id', await myId()).single();
      const { error: e1 } = await sb.auth.signInWithPassword({ email: email(p.username), password: oldPw }); if (e1) throw new Error('كلمة المرور الحالية غلط');
      const { error } = await sb.auth.updateUser({ password: newPw }); if (error) throw new Error(/different/i.test(error.message) ? 'دي نفس كلمة المرور القديمة' : error.message);
    },
    async setPassword(id, password) { const { error } = await sb.rpc('admin_set_password', { p_id: id, p_password: password }); fail(error); },
    async setSetting(key, value) { const { data, error } = await sb.from('app_settings').update({ value: !!value }).eq('key', key).select('key'); fail(error); if (!data?.length) throw new Error('للمدير العام بس'); changed(); },
    async signOut() { await sb.auth.signOut(); },
    async loadAll() {
      // Only recent months are loaded; older history comes as carried balances (unpaid invoices + credit), so the
      // phones stay fast after years of entries. A customer's full history is loaded when his page is opened.
      const cut = new Date(); cut.setHours(0, 0, 0, 0); cut.setDate(1); cut.setMonth(cut.getMonth() - CARRY_MONTHS);
      const iso = cut.toISOString();
      const carriedP = (async () => { const out = []; for (let from = 0; ; from += 1000) { const { data, error } = await sb.rpc('carried_balances', { p_before: iso }).range(from, from + 999); fail(error); out.push(...data); if (data.length < 1000) break; } return out; })();
      const [agencies, profiles, customers, recent, closings, receipts0, cash_closings, carried, settingsRes, adds] = await Promise.all([fetchAll('agencies', 'name'), fetchAll('profiles', 'created_at'), fetchAll('customers', 'created_at'), fetchAll('transactions', 'occurred_at', (q) => q.or(`occurred_at.gte.${iso},status.eq.pending`)), fetchAll('day_closings', 'day'), fetchAll('cash_receipts', 'created_at'), fetchAll('cash_closings', 'created_at'), carriedP, sb.from('app_settings').select('*'), fetchAll('custody_adds', 'created_at').catch(() => [])]);
      const receipts = [...receipts0, ...adds.map(custodyAdd)].sort((a, b) => new Date(a.created_at) - new Date(b.created_at));
      const repOf = new Map(customers.map((c) => [c.id, c.rep_id])), lastSeen = new Set();
      const carry = [];
      for (const x of carried) {
        const base = { customer_id: x.customer_id, rep_id: repOf.get(x.customer_id), status: 'approved', note: 'رصيد مرحّل', carried: true };
        if (x.kind === 'credit') carry.push({ ...base, id: 'carry-cr-' + x.customer_id, kind: 'correction', amount: Number(x.amount), occurred_at: new Date(cut.getTime() - 1000).toISOString(), created_at: iso });
        else if (x.kind !== 'last') carry.push({ ...base, id: 'carry-' + x.tx_id, kind: x.kind, invoice_no: x.invoice_no, amount: Number(x.amount), occurred_at: x.occurred_at, created_at: x.occurred_at });
        if (x.last_collection && !lastSeen.has(x.customer_id)) { lastSeen.add(x.customer_id); carry.push({ ...base, id: 'carry-lc-' + x.customer_id, kind: 'collection', amount: 0, occurred_at: x.last_collection, created_at: x.last_collection }); }
      }
      return { agencies, profiles, customers, transactions: [...carry, ...recent], closings, receipts, cash_closings, app_settings: settingsRes.data || [] };
    },
    async photoUrl(c) { if (!c?.photo) return null; if (c.photo.startsWith('data:')) return c.photo; const { data } = await sb.storage.from('shop-photos').createSignedUrl(c.photo, 3600); return data?.signedUrl || null; },
    async addCustomer(c) {
      let photo = null;
      if (c.photo) { // upload the shop photo to storage, keep only its path on the customer
        const blob = await (await fetch(c.photo)).blob();
        photo = `${await myId()}/${crypto.randomUUID()}.jpg`;
        const { error: e } = await sb.storage.from('shop-photos').upload(photo, blob, { contentType: 'image/jpeg' }); fail(e);
      }
      const { data, error } = await sb.rpc('add_customer', { p_photo: photo, p_name: c.name, p_phone: c.phone, p_location: c.location, p_debt_type: null, p_opening: c.opening || 0, p_opening_date: c.opening_date || null, p_rep_id: c.rep_id || null, p_owner_name: c.owner_name || null });
      fail(error); return done(data);
    },
    async codeCustomer(id, approve, code) { const { error } = await sb.rpc('code_customer', { p_id: id, p_approve: !!approve, p_code: code || null }); fail(error); changed(); },
    async addCustody({ rep_id, amount, note }) { const { error } = await sb.from('custody_adds').insert({ rep_id, amount: Number(amount), note: note || null }); fail(error); changed(); },
    async receive({ closing_id, rep_id, cash, wallet, note }) { const { data, error } = await sb.from('cash_receipts').insert({ closing_id: closing_id || null, rep_id, cash: Number(cash) || 0, wallet: Number(wallet) || 0, note: note || null }).select().single(); fail(error); return done(data); },
    async deleteCustomer(id) { const { error } = await sb.rpc('delete_customer', { p_id: id }); fail(error); changed(); },
    async updateCustomerInfo(id, { name, owner_name, phone, location }) { const { error } = await sb.rpc('update_customer_info', { p_id: id, p_name: name, p_owner_name: owner_name, p_phone: phone, p_location: location }); fail(error); changed(); },
    async transferCustomers({ ids, to, withDebt }) { const { data, error } = await sb.rpc('transfer_customers', { p_ids: ids, p_to: to, p_with_debt: !!withDebt }); fail(error); changed(); return data; },
    async closeCash({ agency_id, note, sheet }) { const { data, error } = await sb.rpc('close_cash', { p_agency: agency_id, p_note: note || null, p_rows: sheet?.rows || [] }); fail(error); return done(data); },
    async closeDay({ note } = {}) { const { data, error } = await sb.from('day_closings').insert({ note: note || null }).select().single(); fail(error); return done(data); },
    async addTransaction(t) {
      const row = { customer_id: t.customer_id, rep_id: t.rep_id, kind: t.kind, amount: t.amount, note: t.note || null, corrects_id: t.corrects_id || null, invoice_no: t.invoice_no || null };
      const { data, error } = await sb.from('transactions').insert(row).select().single(); fail(error); return done(data);
    },
    // an update that RLS filters out returns no error and no rows: say so instead of showing "saved"
    async reviewTransaction(id, approve) { const { data, error } = await sb.from('transactions').update({ status: approve ? 'approved' : 'rejected' }).eq('id', id).select('id'); fail(error); if (!data?.length) throw new Error('مش مسموحلك'); changed(); },
    async updateProfile(id, patch) { const { data, error } = await sb.from('profiles').update(patch).eq('id', id).select('id'); fail(error); if (!data?.length) throw new Error('مش مسموحلك'); changed(); },
    async listAgencies() { const { data, error } = await sb.from('agencies').select('id,name').order('name'); fail(error); return data; },
    async addAgency(name) { const { data, error } = await sb.from('agencies').insert({ name: String(name || '').trim() }).select().single(); fail(error); return done(data); },
    onChange(cb) {
      changed = () => cb({ type: 'LOCAL' });
      sb.channel('alsultan-live')
        .on('postgres_changes', { event: '*', schema: 'public' }, (p) => cb({ table: p.table, type: p.eventType, row: p.new, remote: true }))
        .subscribe((status) => cb({ type: 'STATUS', status }));
    },
  };
}

