(() => {
  'use strict';
  const $ = id => document.getElementById(id);
  const encode = encodeURIComponent;
  const ns = ['http:', '', 'www.w3.org', '2000', 'svg'].join('/');
  const canvas = $('canvas'), minimap = $('minimap');
  const state = {health:null, manifest:null, notefiles:[], notefile:null, boxes:null, box:'contents', root:'contents', audience:'all', card:null, inheritedRO:false,
    editor:null, cardSaving:false, graph:null, extent:null, view:null, viewRect:null, routeSerial:0, cardSerial:0, graphSerial:0, jumpSerial:0,
    token:null, authAttempt:0, rooms:[], room:null, roomEdit:null, roomBusy:false, roomSerial:0};
  const el = (tag, text, cls) => {
    const node = document.createElement(tag);
    if (text !== undefined) node.textContent = text;
    if (cls) node.className = cls;
    return node;
  };
  const svg = (tag, attrs = {}) => {
    const node = document.createElementNS(ns, tag);
    Object.entries(attrs).forEach(([key, value]) => node.setAttribute(key, String(value)));
    return node;
  };
  const button = (text, action) => {
    const node = el('button', text); node.type = 'button'; node.addEventListener('click', action); return node;
  };
  function stored(key, fallback) {
    try { return JSON.parse(localStorage.getItem(key)) ?? fallback; } catch (_) { return fallback; }
  }
  function persist(key, value) {
    try { localStorage.setItem(key, JSON.stringify(value)); } catch (_) { tell('Local storage is unavailable.'); }
  }
  function tell(text = '') { $('notice').textContent = text; $('notice').hidden = !text; }
  const errorText = e => e instanceof Error ? e.message : String(e);
  async function api(path, params, request) {
    const query = params ? '?' + new URLSearchParams(params) : '';
    const token = state.token;
    const writing = request?.method && request.method !== 'GET';
    if (token && writing) request = {...request, headers:{...request.headers, Authorization:'Bearer ' + token}};
    const global = path === 'notefiles' || path.startsWith('auth/');
    const prefix = global ? '/api/v1/' : '/api/v1/notefiles/' + encode(state.notefile);
    const response = await fetch(prefix + (global ? path : path === 'notefile' ? '' : '/' + path) + query, request);
    const data = await response.json();
    if (!response.ok) {
      if (writing && response.status === 401 && token === state.token) setToken(null);
      throw new Error(data.error || 'HTTP ' + response.status);
    }
    return data;
  }
  function changeTheme(value) {
    if (!Array.from($('theme').options).some(x => x.value === value)) value = 'genera';
    document.documentElement.dataset.theme = value; $('theme').value = value; persist('nc.theme', value);
  }
  const readOnly = () => !!(state.manifest?.read_only || state.inheritedRO || state.card?.read_only);
  const canWrite = () => !!state.notefile && !state.health?.read_only && (!state.health?.write_auth_required || !!state.token);
  const canCreateNoteFile = () => state.health?.mode === 'multi' && !state.health.read_only && !!state.token;
  const canEditCard = () => canWrite() && !readOnly();
  const canCreateCard = () => canWrite() && !state.inheritedRO;
  const canSaveCard = () => state.editor?.create ? canCreateCard() : canEditCard();
  const tokenKey = () => 'nc.write-token.' + (state.health.default_notefile || 'service');
  function setToken(token) {
    state.token = token;
    try {
      if (token) sessionStorage.setItem(tokenKey(), token);
      else sessionStorage.removeItem(tokenKey());
    } catch (_) { /* Authoring still works for this page without storage. */ }
    renderPermissions();
  }
  function renderPermissions() {
    $('auth-toggle').hidden = !state.health?.write_auth_required;
    $('new-notefile').hidden = state.health?.mode !== 'multi';
    $('new-notefile').disabled = !canCreateNoteFile();
    $('lint-open').disabled = $('rooms-open').disabled = !state.notefile;
    $('auth-toggle').textContent = state.token ? 'Lock' : 'Unlock';
    renderInspector();
    renderRooms();
  }
  function verifyToken(token) {
    return api('auth/verify', null, {headers:{Authorization:'Bearer ' + token}});
  }
  async function restoreToken() {
    if (!state.health.write_auth_required) return;
    let token;
    try { token = sessionStorage.getItem(tokenKey()); } catch (_) { return; }
    if (!token) return;
    const attempt = ++state.authAttempt;
    try {
      await verifyToken(token);
      if (attempt === state.authAttempt) setToken(token);
    } catch (_) { if (attempt === state.authAttempt) setToken(null); }
  }
  function toggleAuth() {
    ++state.authAttempt;
    if (state.token) { setToken(null); return; }
    $('auth-form').reset(); $('auth-submit').disabled = false; $('auth-error').hidden = true;
    $('auth-dialog').showModal(); $('auth-token').focus();
  }
  async function unlock(event) {
    event.preventDefault();
    const token = $('auth-token').value.trim();
    if (!/^[A-Za-z0-9._~+/-]+=*$/.test(token)) {
      $('auth-error').textContent = 'Enter a valid bearer token.'; $('auth-error').hidden = false; return;
    }
    const attempt = ++state.authAttempt;
    $('auth-submit').disabled = true; $('auth-error').hidden = true;
    try {
      await verifyToken(token);
      if (attempt !== state.authAttempt || !$('auth-dialog').open) return;
      setToken(token); $('auth-form').reset(); $('auth-dialog').close();
    } catch (e) {
      if (attempt !== state.authAttempt) return;
      $('auth-error').textContent = errorText(e); $('auth-error').hidden = false;
    } finally { if (attempt === state.authAttempt) $('auth-submit').disabled = false; }
  }
  const scopedHash = (kind, ref, file = state.notefile) => '#' + kind + '/' + encode(file) + '/' + encode(ref);
  const cardHash = (id, file) => scopedHash('card', id, file);
  const canNavigate = () => !state.cardSaving && !state.roomBusy && (!state.editor?.dirty || window.confirm('Discard unsaved card edits?'));
  const healthyFile = id => state.notefiles.some(item => item.id === id && item.healthy !== false);
  const defaultFile = () => healthyFile(state.health.default_notefile) ? state.health.default_notefile :
    state.notefiles.find(item => item.healthy !== false)?.id || null;
  let acceptedLocation;
  const snapshotLocation = () => ({url:location.href, data:history.state});
  function replaceRoute(data, url) {
    history.replaceState(data, '', url);
    acceptedLocation = snapshotLocation();
  }
  function historyNavigation() {
    const current = snapshotLocation();
    // Back/forward can fire both popstate and hashchange for the same entry.
    if (current.url === acceptedLocation.url && JSON.stringify(current.data) === JSON.stringify(acceptedLocation.data)) return;
    if (!canNavigate()) { replaceRoute(acceptedLocation.data, acceptedLocation.url); return; }
    acceptedLocation = current;
    return route();
  }
  function navigate(hash, inheritedRO = false, roomSlug = state.room?.slug) {
    if (!canNavigate()) return false;
    history.pushState({inheritedRO, roomSlug}, '', hash);
    acceptedLocation = snapshotLocation();
    route().catch(e => tell(errorText(e)));
    return true;
  }
  function openCard(id, inherited = false) { navigate(cardHash(id), inherited); }
  async function route() {
    const serial = ++state.routeSerial;
    const parts = location.hash.slice(1).split('/').map(decodeURIComponent);
    let [kind, first, second] = parts;
    const explicitFile = kind === 'notefile' || parts.length === 3;
    const requested = explicitFile ? first : state.notefile;
    const unavailable = explicitFile && !healthyFile(requested);
    const file = healthyFile(requested) ? requested : defaultFile();
    const ref = parts.length === 3 ? second : first;
    if (unavailable) kind = 'notefile';
    const switching = file !== state.notefile;
    if (switching) {
      state.notefile = file; $('notefile-select').value = file || '';
      state.manifest = {...state.health,notefile:file};
      ++state.cardSerial; ++state.graphSerial; ++state.roomSerial; ++state.jumpSerial;
      state.room = state.card = state.boxes = state.graph = null; state.rooms = [];
      state.inheritedRO = false; state.box = state.root = 'contents';
      $('jump').value = ''; searchJump(); $('box-tree').replaceChildren(); $('orphans').replaceChildren();
      $('canvas').replaceChildren(); $('minimap').replaceChildren(); $('graph-root').textContent = '';
      closeEditor(); editRoomForm(); renderPermissions();
    }
    if (!file) {
      tell(state.notefiles.length ? 'No healthy NoteFiles are available.' : 'No NoteFiles yet. Unlock to create one.');
      return;
    }
    if (switching || !state.boxes) {
      $('cartulary-status').textContent = 'Checking Cartulary…';
      api('notefile').then(info => {
        if (state.notefile !== file) return;
        state.manifest = info;
        $('cartulary-status').textContent = info.cartulary_reachable ? 'Cartulary online' : 'Cartulary offline';
        renderPermissions();
      }).catch(() => { if (state.notefile === file) $('cartulary-status').textContent = 'Cartulary unknown'; });
      await loadBoxes();
      if (serial !== state.routeSerial) return;
    }
    const roomSlug = kind === 'room' ? ref : switching || kind === 'notefile' ? null : history.state?.roomSlug;
    if (roomSlug && !state.rooms.some(room => room.slug === roomSlug)) {
      await loadRooms();
      if (serial !== state.routeSerial) return;
    }
    state.room = state.rooms.find(room => room.slug === roomSlug) || null;
    state.inheritedRO = !!((!switching && history.state?.inheritedRO) || state.room?.inherited_ro);
    renderRoomPanel(); closeEditor(); tell(unavailable ? 'NoteFile unavailable: ' + requested : '');
    if (kind === 'room') {
      if (!state.room) throw new Error('Room not found.');
      state.box = state.room.box || 'contents'; state.root = state.room.root || state.box;
      setAudience(state.room.audience);
      await Promise.all([loadCard(state.room.card || state.box), loadGraph(state.root)]);
    } else if (kind === 'card') {
      if (!ref) throw new Error('Missing card reference.');
      await Promise.all([loadCard(ref), switching ? loadGraph('contents') : null]);
      if (serial !== state.routeSerial) return;
    } else if (kind === 'box') {
      if (!ref) throw new Error('Missing FileBox reference.');
      state.box = state.root = ref; renderBoxTree();
      await Promise.all([loadCard(ref), loadGraph(ref)]);
    } else if (kind === 'browse') {
      if (!ref) throw new Error('Missing Browser root.');
      state.root = ref; await loadGraph(ref);
    } else {
      await Promise.all([loadCard(state.box), loadGraph(state.root)]);
    }
  }
  async function loadBoxes() {
    const file = state.notefile, boxes = await api('fileboxes');
    if (file === state.notefile) { state.boxes = boxes; renderBoxTree(); }
  }
  function setAudience(value) {
    if (!['all','agent','shared','human'].includes(value)) value = 'all';
    state.audience = value;
    document.querySelectorAll('[data-audience]').forEach(b => b.setAttribute('aria-pressed', String(b.dataset.audience === value)));
    renderBoxTree(); searchJump();
  }
  function renderBoxTree() {
    if (!state.boxes) return;
    const b = state.boxes, registry = new Map();
    const roots = [b.contents, ...b.boxes].filter(Boolean);
    function collect(item) {
      if (!item.reference && !registry.has(item.uid)) {
        registry.set(item.uid, item); (item.children || []).forEach(collect);
      }
    }
    roots.forEach(collect);
    function branch(item, expanded = false, depth = 0) {
      if (item.kind !== 'filebox' && state.audience !== 'all' && item.audience !== state.audience) return null;
      const li = el('li');
      if (item.kind === 'filebox') {
        const details = el('details'); details.open = expanded || item.slug === state.box;
        const summary = el('summary', '▣ ' + item.title);
        if (item.slug === state.box) summary.classList.add('active-box');
        details.append(summary);
        // Expand a DAG occurrence only when opened; do not materialize every path at once.
        let built = false;
        const expand = () => {
          if (built || !details.open) return;
          built = true;
          const children = el('ul');
          const open = el('li');
          open.append(button('Open ' + item.title, () => navigate(scopedHash('box',item.slug))));
          children.append(open);
          if (depth < 32) for (const child of registry.get(item.uid)?.children || []) {
            const childNode = branch(child, false, depth + 1); if (childNode) children.append(childNode);
          }
          details.append(children);
        };
        details.addEventListener('toggle', expand); expand(); li.append(details);
      } else {
        li.append(button('▤ ' + item.title, () => openCard(item.slug)));
      }
      return li;
    }
    const tree = el('ul', undefined, 'tree');
    roots.forEach(item => tree.append(branch(item, item === b.contents)));
    $('box-tree').replaceChildren(tree);
    $('inbox').textContent = `ToBeFiled (${b.to_be_filed_count})`;
    $('orphan-toggle').textContent = `Orphans (${b.orphans_count})`;
    const orphans = el('ul', undefined, 'tree');
    b.orphans.forEach(item => {
      if (state.audience !== 'all' && item.kind !== 'filebox' && item.audience !== state.audience) return;
      const li = el('li'); li.append(button(item.title, () => openCard(item.slug))); orphans.append(li);
    });
    $('orphans').replaceChildren(orphans);
  }
  let timer;
  function searchJump() {
    const serial = ++state.jumpSerial;
    clearTimeout(timer);
    const q = $('jump').value.trim();
    $('results').hidden = !q;
    if (!q) { $('results').replaceChildren(); return; }
    timer = setTimeout(async () => {
      try {
        const params = {q,limit:12};
        if (state.audience !== 'all') params.audience = state.audience;
        const data = await api('search', params);
        if (serial !== state.jumpSerial) return;
        const rows = (data.results || data).map(hit => hit.result);
        $('results').replaceChildren(...rows.map(row => {
          const item = el('li'); item.append(button(row.title, () => openCard(row.slug))); return item;
        }));
        if (!rows.length) $('results').append(el('li', 'No matches.'));
      } catch(e) { if (serial === state.jumpSerial) tell(errorText(e)); }
    }, 165);
  }
  function entityLink(qid) {
    const base = state.manifest.cartulary_public_url;
    const text = el(base ? 'a' : 'span', qid, 'entity-badge');
    if (base) {
      const url = new URL(base);
      if (!['http:', 'https:'].includes(url.protocol)) return el('span', qid, 'entity-badge');
      url.pathname = '/ui/';
      url.hash = 'split/inspector/compass/' + encode(qid.split('#')[0]) + '/' + encode(qid);
      text.href = url.href; text.target = '_blank'; text.rel = 'noopener noreferrer';
    }
    return text;
  }
  function inline(parent, text) {
    const pattern = /(`+)(.*?)\1|\[\[nc:(\/\/[^/\]\s]+\/)?([a-z0-9][a-z0-9-]*)\]\]|\*\*([^*]+)\*\*/g;
    let next = 0;
    for (const match of text.matchAll(pattern)) {
      parent.append(document.createTextNode(text.slice(next, match.index)));
      if (match[1]) parent.append(el('code', match[2]));
      else if (match[5]) parent.append(el('strong', match[5]));
      else {
        const file = match[3] ? match[3].slice(2,-1) : state.manifest.notefile;
        if (file !== state.manifest.notefile) parent.append(el('span', match[0], 'link-icon'));
        else {
          const a = el('a', match[4], 'link-icon'); a.href = cardHash(match[4]);
          a.addEventListener('click', e => { e.preventDefault(); openCard(match[4], readOnly()); }); parent.append(a);
        }
      }
      next = match.index + match[0].length;
    }
    parent.append(document.createTextNode(text.slice(next)));
  }
  function markdown(body) {
    const fragment = document.createDocumentFragment();
    let fence = null, code = [], paragraph = [], list = null;
    const flush = () => {
      if (paragraph.length) { const p = el('p'); inline(p, paragraph.join(' ')); fragment.append(p); paragraph = []; }
      list = null;
    };
    function flushCode() { const pre = el('pre'); pre.append(el('code', code.join('\n'))); fragment.append(pre); code = []; }
    for (const line of (body || '').split(/\r?\n/)) {
      const marker = /^ {0,3}(`{3,}|~{3,})(.*)$/.exec(line);
      if (fence) {
        if (marker && marker[1][0] === fence[0] && marker[1].length >= fence.length && !marker[2].trim()) {
          fence = null; flushCode();
        } else code.push(line);
        continue;
      }
      if (marker) { flush(); fence = marker[1]; continue; }
      const heading = /^(#{1,6})\s+(.+)$/.exec(line), entry = /^\s*(?:([-+*])|(\d+)\.)\s+(.+)$/.exec(line);
      if (heading) { flush(); const h = el('h' + heading[1].length); inline(h, heading[2]); fragment.append(h); }
      else if (entry) {
        if (paragraph.length) flush();
        const tag = entry[2] ? 'ol' : 'ul';
        if (!list || list.localName !== tag) { list = el(tag); fragment.append(list); }
        const li = el('li'); inline(li, entry[3]); list.append(li);
      } else if (!line.trim()) flush();
      else { list = null; paragraph.push(line); }
    }
    if (fence) flushCode(); flush(); return fragment;
  }
  const markers = {pass:'✓ verified',drift:'⚠ DRIFT',disputed:'⚠ DISPUTED',fail:'⚠ FAIL',absent:'⚠ ABSENT',unknown:'? offline/unknown'};
  function bindingTable(card) {
    const table = el('table'); const head = table.createTHead().insertRow();
    for (const title of ['Entity / predicate','Bound literal','Live verification']) head.append(el('th', title));
    const body = table.createTBody();
    (card.bindings || []).forEach((binding, i) => {
      const row = body.insertRow(), check = card.binding_checks?.[i], outcome = check?.outcome || 'unknown';
      row.insertCell().append(entityLink(binding.qid), document.createTextNode(' ' + binding.predicate));
      row.insertCell().append(el('code', binding.value));
      const status = row.insertCell(); status.textContent = markers[outcome] || markers.unknown;
      status.className = outcome === 'pass' ? 'verified' : outcome === 'unknown' ? '' : 'bad';
      if (check?.detail) status.title = check.detail;
      if (check?.live_values?.length && outcome !== 'pass') status.append(el('small', ' — ' + check.live_values.join(', ')));
    });
    return table;
  }
  function renderInspector() {
    const c = state.card;
    $('context-band').textContent = (readOnly() ? 'RO: ' : '') + state.manifest.notefile;
    $('card-heading').textContent = (state.editor?.dirty ? '* ' : '') + (state.editor?.create ? 'New Card' : c?.title || 'No card selected');
    $('edit-card').disabled = !c || !canEditCard() || !!state.editor;
    $('new-card').disabled = !canCreateCard() || !!state.editor;
    $('save-card').disabled = !canSaveCard() || state.cardSaving;
    $('verify-card').disabled = !c || !!state.editor;
    $('focus-card').disabled = !c || !!state.editor;
    if (!c) return;
    const content = $('card-content');
    content.replaceChildren(el('p', [c.kind,c.genre,c.audience,c.status].filter(Boolean).join(' · ')), markdown(c.body_md));
    for (const warning of c.warnings || []) content.append(el('p', warning, 'warning'));
    if (c.links?.length) {
      const links = el('ul');
      c.links.forEach(link => {
        const li = el('li', link.rel + ' → ');
        if (link.target.startsWith('nc:')) inline(li, '[[' + link.target + ']]');
        else li.append(entityLink(link.target)); links.append(li);
      });
      content.append(el('h3','Links'), links);
    }
    if (c.backlinks?.length) {
      const list = el('ul');
      for (const {source,rel} of c.backlinks) {
        const row = el('li', rel + ' ← '); row.append(button(source.title, () => openCard(source.slug, readOnly()))); list.append(row);
      }
      content.append(el('h3','Backlinks'), list);
    }
    if (c.bindings?.length) content.append(el('h3','Bound literals'), bindingTable(c));
    if (c.receipts?.length) {
      const list = el('ul');
      c.receipts.forEach(r => list.append(el('li', [r.cluster_id, r.status, r.disposition, r.justification_id].filter(Boolean).join(' · '))));
      content.append(el('h3','Promotion receipts'), list);
    }
  }
  async function loadCard(ref, verify = false) {
    const serial = ++state.cardSerial;
    const card = await api('card', {ref,verify});
    if (serial !== state.cardSerial) return;
    state.card = card; renderInspector(); markFocused();
  }
  function closeEditor() {
    state.editor = null; $('editor').hidden = true; $('card-content').hidden = false; $('edit-error').textContent = '';
    if (state.manifest) renderInspector();
  }
  function edit(create) {
    if (create ? !canCreateCard() : !canEditCard() || !state.card) return;
    state.editor = {create, dirty:false, snapshot:state.card};
    $('edit-title').value = create ? '' : state.card.title;
    $('edit-kind').value = create ? 'card' : state.card.kind;
    $('edit-body').value = create ? '' : state.card.body_md;
    $('edit-body').required = $('edit-kind').value === 'card';
    $('new-fields').hidden = !create;
    $('editor').hidden = false; $('card-content').hidden = true; renderInspector(); $('edit-title').focus();
  }
  async function save(event) {
    event.preventDefault();
    if (!state.editor || !canSaveCard() || state.cardSaving) return;
    const original = state.editor, data = {title:$('edit-title').value,body_md:$('edit-body').value};
    const editing = !original.create;
    if (editing) data.expected_sha256 = original.snapshot.sha256;
    else {
      data.kind = $('edit-kind').value; data.audience = $('edit-audience').value;
      if (data.kind === 'filebox' && state.box && state.box !== 'contents') data.box = state.box;
    }
    state.cardSaving = true; $('save-card').disabled = true; $('edit-error').textContent = '';
    try {
      const card = await api('cards' + (editing ? '/' + encode(original.snapshot.uid) : ''), null,
        {method: editing ? 'PUT' : 'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify(data)});
      if (state.editor !== original) return;
      state.cardSaving = false;
      closeEditor(); openCard(card.slug); loadBoxes().catch(e => tell(errorText(e)));
    } catch(e) { if (state.editor === original) $('edit-error').textContent = errorText(e); }
    finally { state.cardSaving = false; $('save-card').disabled = !canSaveCard(); }
  }
  function graphPositions(nodes, layout) {
    const positions = new Map(), layers = new Map();
    nodes.forEach(n => { const layer = layers.get(n.depth) || []; layers.set(n.depth, layer); layer.push(n); });
    for (const [depth, layer] of layers) {
      layer.forEach((n, i) => {
        let x, y;
        if (layout === 'Lattice') { x = depth * 225; y = (i - (layer.length - 1) / 2) * 70; }
        else if (layout === 'Compact') { const index = positions.size; x = (index % 4) * 176; y = Math.floor(index / 4) * 63; }
        else {
          const angle = (i / layer.length) * Math.PI * 2 - Math.PI / 2;
          const radius = depth ? Math.max(170 * depth, layer.length * 33) : 0;
          x = Math.cos(angle) * radius * 1.16; y = Math.sin(angle) * radius;
        }
        positions.set(n.id, {x,y});
      });
    }
    return positions;
  }
  function pointTowards(a,b,width,height) {
    const dx = b.x-a.x, dy = b.y-a.y;
    const scale = Math.min(width / (Math.abs(dx) || 0.001), height / (Math.abs(dy) || 0.001), 0.45);
    return {x:a.x+scale*dx,y:a.y+scale*dy};
  }
  function markFocused() {
    canvas.querySelectorAll('.graph-node').forEach(n => n.classList.toggle('selected', n.dataset.id === state.card?.uid));
  }
  function drawGraph(reset = false) {
    if (!state.graph) return;
    const {nodes,edges} = state.graph, positions = graphPositions(nodes,$('layout').value);
    const defs = svg('defs'), arrow = svg('marker',{id:'edge-arrow',viewBox:'0 0 7 7',refX:6,refY:3.5,markerWidth:7,markerHeight:7,orient:'auto-start-reverse'});
    arrow.append(svg('path',{class:'arrow',d:'M0,0 L7,3.5 L0,7 Z'})); defs.append(arrow);
    canvas.replaceChildren(defs); minimap.replaceChildren();
    let x1 = -80, y1 = -65, x2 = 80, y2 = 65;
    for (const {x,y} of positions.values()) { x1=Math.min(x1,x-86); x2=Math.max(x2,x+86); y1=Math.min(y1,y-49); y2=Math.max(y2,y+49); }
    state.extent = {x:x1,y:y1,w:x2-x1,h:y2-y1};
    minimap.setAttribute('viewBox',`${x1} ${y1} ${x2-x1} ${y2-y1}`);
    for (const edge of edges) {
      const a = positions.get(edge.source), b = positions.get(edge.target); if (!a || !b) continue;
      const from = pointTowards(a,b,70,22), to = pointTowards(b,a,76,25);
      const structural = ['filed-in','parent-box'].includes(edge.rel);
      const d = a === b ? `M${a.x} ${a.y-20} c 55 -55 -55 -55 0 0` : `M${from.x} ${from.y} L${to.x} ${to.y}`;
      canvas.append(svg('path',{d,class:'edge '+(structural?'structural':'semantic'),'marker-end':'url(#edge-arrow)'}));
      minimap.append(svg('path',{d,class:'overview-edge'}));
      const label = svg('text',{x:(from.x+to.x)/2,y:(from.y+to.y)/2-3,class:'edge-label'});
      label.textContent = edge.rel; canvas.append(label);
    }
    for (const node of nodes) {
      const p = positions.get(node.id), isEntity = node.kind === 'entity';
      const genre = ['quirk','procedure','decision','incident','concept'].includes(node.genre) ? node.genre : '';
      const group = svg('g',{class:`graph-node ${node.kind} ${genre}`,transform:`translate(${p.x} ${p.y})`,tabindex:0,role:'button','aria-label':node.title});
      group.dataset.id = node.id;
      const choose = () => isEntity ? navigate(scopedHash('browse',node.id)) : node.kind === 'filebox'
        ? navigate(scopedHash('box',node.slug)) : openCard(node.slug);
      group.addEventListener('click', choose);
      group.addEventListener('keydown', e => { if (e.key === 'Enter' || e.key === ' ') { e.preventDefault(); choose(); } });
      const note = svg('title'); note.textContent = node.title;
      const shape = isEntity ? svg('polygon',{points:'-82,0 -55,-22 55,-22 82,0 55,22 -55,22',class:'shape'})
        : svg('rect',{x:-70,y:-22,width:140,height:44,rx:genre === 'incident' ? 11 : 0,class:'shape'});
      const label = svg('text',{x:0,y:4});
      const prefix = isEntity ? '◇ ' : node.kind === 'filebox' ? '▣ ' : '▤ ';
      label.textContent = prefix + (node.title.length > 16 ? node.title.slice(0,15) + '…' : node.title);
      group.append(note,shape,label); canvas.append(group);
      minimap.append(svg('circle',{cx:p.x,cy:p.y,r:6,class:'mini-node'}));
    }
    state.viewRect = svg('rect',{class:'mini-view'}); minimap.append(state.viewRect);
    if (reset || !state.view) state.view = {...state.extent};
    updateView(); markFocused();
  }
  function updateView() {
    const v = state.view; if (!v) return;
    canvas.setAttribute('viewBox',`${v.x} ${v.y} ${v.w} ${v.h}`);
    if (state.viewRect) Object.entries({x:v.x,y:v.y,width:v.w,height:v.h}).forEach(([k,n]) => state.viewRect.setAttribute(k,n));
  }
  function svgPoint(element,x,y) {
    const p = element.createSVGPoint(); p.x=x; p.y=y;
    return p.matrixTransform(element.getScreenCTM().inverse());
  }
  function zoom(scale, x, y) {
    const v = state.view; if (!v) return;
    const m = x === undefined ? {x:v.x+v.w/2,y:v.y+v.h/2} : svgPoint(canvas,x,y);
    scale = Math.max(45/v.w, Math.min(scale, 25000/v.w));
    state.view = {x:m.x-(m.x-v.x)*scale,y:m.y-(m.y-v.y)*scale,w:v.w*scale,h:v.h*scale};
    updateView();
  }
  let drag = null;
  canvas.addEventListener('pointerdown', e => {
    if (e.target.closest('.graph-node') || !state.view) return;
    const inv = canvas.getScreenCTM().inverse();
    canvas.setPointerCapture(e.pointerId); drag={x:e.clientX,y:e.clientY,v:{...state.view},inv};
  });
  canvas.addEventListener('pointermove', e => {
    if (!drag) return;
    state.view.x=drag.v.x-(e.clientX-drag.x)*drag.inv.a; state.view.y=drag.v.y-(e.clientY-drag.y)*drag.inv.d; updateView();
  });
  for (const event of ['pointerup','pointercancel','lostpointercapture']) canvas.addEventListener(event, () => { drag = null; });
  canvas.addEventListener('wheel',e => {e.preventDefault(); zoom(e.deltaY > 0 ? 1.18 : .85,e.clientX,e.clientY);},{passive:false});
  minimap.addEventListener('click',e => {
    if (!state.view) return;
    const p=svgPoint(minimap,e.clientX,e.clientY); state.view.x=p.x-state.view.w/2; state.view.y=p.y-state.view.h/2; updateView();
  });
  async function loadGraph(root) {
    const serial = ++state.graphSerial;
    const graph = await api('browse',{root,depth:2});
    if (serial !== state.graphSerial) return;
    state.graph = graph; $('graph-root').textContent = ' / ' + root; drawGraph(true);
  }
  async function runLint() {
    const out = $('lint-results'); out.replaceChildren(el('li','Checking…'));
    try {
      const findings = await api('lint',{online:$('lint-online').checked});
      out.replaceChildren(...findings.map(f => {
        const row = el('li', `${f.code} ${f.severity}: ${f.message}`);
        if (f.card_slug) row.append(document.createTextNode(' '), button(f.card_slug, () => { $('lint-drawer').close(); openCard(f.card_slug); }));
        return row;
      }));
      if (!findings.length) out.append(el('li','No findings.'));
    } catch(e) { out.replaceChildren(el('li',errorText(e))); }
  }
  const roomStatus = text => { $('rooms-status').textContent = text; };
  async function loadRooms() {
    const serial = ++state.roomSerial;
    const data = await api('rooms');
    if (serial !== state.roomSerial) return;
    state.rooms = data.rooms;
    renderRooms();
  }
  function renderRooms() {
    const writable = canWrite();
    $('room-form').hidden = !writable;
    $('room-save').disabled = state.roomBusy;
    $('room-focus').textContent = `Current focus: ${state.box} / ${state.root}${state.card ? ' / ' + state.card.slug : ''}`;
    $('room-list').replaceChildren(...state.rooms.map(room => {
      const item = el('li', undefined, 'room-row');
      const controls = el('div', undefined, 'room-actions');
      const enter = button('Go to Room', () => {
        if (navigate(scopedHash('room',room.slug), false, room.slug)) $('rooms-drawer').close();
      });
      enter.setAttribute('aria-label', 'Go to Room: ' + room.name);
      controls.append(enter);
      if (writable) {
        const editRoom = button('Edit Room', () => { editRoomForm(room); $('room-name').focus(); });
        const remove = button('Delete Room', () => deleteRoom(room));
        editRoom.disabled = remove.disabled = state.roomBusy;
        remove.setAttribute('aria-label', 'Delete Room: ' + room.name);
        controls.append(editRoom, remove);
      }
      item.append(el('strong', room.name), controls);
      return item;
    }));
  }
  function editRoomForm(room = null) {
    state.roomEdit = room ? {slug:room.slug, etag:room.etag} : null;
    $('room-form-heading').textContent = room ? 'Update room' : 'Save this workspace';
    $('room-reset').hidden = !room;
    $('room-name').value = room?.name || '';
    $('room-cards').value = room?.pinned_cards?.join(', ') || '';
    $('room-entities').value = room?.pinned_entities?.join(', ') || '';
    $('room-input-notes').value = room?.notes || '';
  }
  async function openRooms() {
    editRoomForm(state.room); renderRooms();
    roomStatus('Loading shared rooms…'); $('rooms-drawer').showModal();
    try {
      await loadRooms();
      roomStatus(state.rooms.length ? 'Shared workspaces' : 'No shared rooms yet.');
    } catch (e) { roomStatus(errorText(e)); }
  }
  async function saveRoom(event) {
    event.preventDefault();
    if (!canWrite() || state.roomBusy) return;
    const name = $('room-name').value.trim();
    const slug = state.roomEdit?.slug || name.normalize('NFKD').toLowerCase().replace(/[\u0300-\u036f]/g, '')
      .replace(/[^a-z0-9]+/g, '-').slice(0, 96).replace(/^-|-$/g, '');
    if (!name || !slug) { roomStatus('Enter a room name with at least one Latin letter or digit.'); return; }
    if (!state.roomEdit && state.rooms.some(r => r.slug === slug)) { roomStatus('That room already exists. Use Edit Room to update it.'); return; }
    const split = value => [...new Set(value.trim().split(/[,\s]+/).filter(Boolean))];
    const room = {name, box:state.box, root:state.root, card:state.card?.slug || null, audience:state.audience,
      inherited_ro:state.inheritedRO, notes:$('room-input-notes').value,
      pinned_cards:split($('room-cards').value), pinned_entities:split($('room-entities').value),
      ...(state.roomEdit ? {expected_etag:state.roomEdit.etag} : {create:true})};
    const nf = state.notefile;
    state.roomBusy = true; renderRooms();
    try {
      const data = await api('rooms/' + encode(slug), null, {method:'PUT', headers:{'Content-Type':'application/json'}, body:JSON.stringify(room)});
      if (nf !== state.notefile) return;
      ++state.roomSerial;
      const index = state.rooms.findIndex(r => r.slug === slug);
      if (index < 0) state.rooms.push(data.room); else state.rooms[index] = data.room;
      if (state.room?.slug === slug) { state.room = data.room; renderRoomPanel(); }
      editRoomForm(data.room); roomStatus('Saved ' + data.room.name + '.');
    } catch (e) { if (nf === state.notefile) roomStatus(errorText(e)); }
    finally { state.roomBusy = false; renderRooms(); }
  }
  async function deleteRoom(room) {
    if (!canWrite() || state.roomBusy || !window.confirm('Delete shared room “' + room.name + '”?')) return;
    const nf = state.notefile;
    state.roomBusy = true; renderRooms();
    try {
      await api('rooms/' + encode(room.slug), null, {method:'DELETE', headers:{'Content-Type':'application/json'},
        body:JSON.stringify({expected_etag:room.etag})});
      if (nf !== state.notefile) return;
      ++state.roomSerial;
      state.rooms = state.rooms.filter(r => r.slug !== room.slug);
      if (state.roomEdit?.slug === room.slug) editRoomForm();
      if (state.room?.slug === room.slug) {
        state.room = null; state.inheritedRO = !!history.state?.inheritedRO;
        const hash = state.card ? cardHash(state.card.slug) : scopedHash('box',state.box);
        replaceRoute({inheritedRO:state.inheritedRO}, hash); renderRoomPanel(); renderInspector();
      }
      roomStatus('Deleted ' + room.name + '.');
    } catch (e) { if (nf === state.notefile) roomStatus(errorText(e)); }
    finally { state.roomBusy = false; renderRooms(); }
  }
  function renderRoomPanel() {
    const room = state.room;
    $('room-panel').hidden = !room;
    if (!room) return;
    $('room-heading').textContent = '▣ Room: ' + room.name;
    $('room-notes').textContent = room.notes; $('room-notes').hidden = !room.notes;
    const pins = $('room-pins'); pins.replaceChildren();
    for (const slug of room.pinned_cards) {
      const link = el('a', slug, 'link-icon'); link.href = cardHash(slug);
      link.addEventListener('click', e => { if (!(e.ctrlKey || e.metaKey || e.shiftKey || e.altKey)) { e.preventDefault(); openCard(slug); } });
      pins.append(link);
    }
    for (const qid of room.pinned_entities) pins.append(entityLink(qid));
  }
  function action(fn) { return () => Promise.resolve().then(fn).catch(e => tell(errorText(e))); }
  async function loadNoteFiles() {
    const data = await api('notefiles');
    state.notefiles = data.notefiles;
    state.health.default_notefile = data.default_notefile;
    const selector = $('notefile-select');
    selector.replaceChildren(...state.notefiles.map(item => {
      const unhealthy = item.healthy === false;
      const opt = el('option', item.id + (unhealthy ? ' (unavailable)' : ''));
      opt.value = item.id; opt.disabled = unhealthy;
      opt.title = (unhealthy ? item.error : item.description) || '';
      return opt;
    }));
    selector.value = (healthyFile(state.notefile) ? state.notefile : defaultFile()) || '';
    selector.disabled = !defaultFile();
  }
  async function createNoteFile(event) {
    event.preventDefault();
    if (!canCreateNoteFile()) return;
    const id = $('notefile-id').value.trim();
    const default_cluster = $('notefile-cluster').value.trim();
    const description = $('notefile-description').value.trim();
    const allowed_clusters = $('notefile-clusters').value.split(',').map(x => x.trim()).filter(Boolean);
    const error = $('notefile-error'); error.hidden = true; $('notefile-submit').disabled = true;
    try {
      await api('notefiles', null, {method:'POST',headers:{'Content-Type':'application/json'},
        body:JSON.stringify({id,default_cluster,description,allowed_clusters})});
      await loadNoteFiles();
      $('notefile-dialog').close(); navigate('#notefile/' + encode(id),false,null);
    } catch(e) { error.textContent = errorText(e); error.hidden = false; }
    finally { $('notefile-submit').disabled = false; }
  }
  async function boot() {
    changeTheme(stored('nc.theme','genera'));
    // Scope/permissions are local. Don't wait for Cartulary before showing the cards.
    const health = await fetch('/healthz');
    if (!health.ok) throw new Error('Could not load this NoteFile (HTTP ' + health.status + ')');
    state.health = await health.json(); state.manifest = state.health;
    await loadNoteFiles();
    $('notefile-select').addEventListener('change',e => {
      if (!navigate('#notefile/' + encode(e.target.value),false,null)) e.target.value = state.notefile;
    });
    $('new-notefile').addEventListener('click',() => {
      $('notefile-form').reset(); $('notefile-error').hidden = true; $('notefile-dialog').showModal(); $('notefile-id').focus();
    });
    $('notefile-form').addEventListener('submit',createNoteFile);
    $('theme').addEventListener('change',e => changeTheme(e.target.value));
    $('audience').addEventListener('click',e => { if (e.target.dataset.audience) setAudience(e.target.dataset.audience); });
    $('inbox').addEventListener('click',() => navigate(scopedHash('box','to-be-filed')));
    $('orphan-toggle').addEventListener('click',() => { $('orphans').hidden = !$('orphans').hidden; });
    $('jump').addEventListener('input',searchJump);
    $('jump').addEventListener('keydown',e => { if (e.key === 'Enter') $('results').querySelector('button')?.click(); });
    document.addEventListener('keydown',e => {
      if (e.key === '/' && !e.target.closest('input,textarea,select,[contenteditable]') && !document.querySelector('dialog[open]')) {
        e.preventDefault(); $('jump').focus();
      }
    });
    $('layout').addEventListener('change',() => drawGraph(true)); $('recompute').addEventListener('click',action(() => loadGraph(state.root)));
    $('zoom-in').addEventListener('click',() => zoom(.8)); $('zoom-out').addEventListener('click',() => zoom(1.25));
    $('new-card').addEventListener('click',() => edit(true)); $('edit-card').addEventListener('click',() => edit(false));
    $('verify-card').addEventListener('click',action(() => loadCard(state.card.uid,true)));
    $('focus-card').addEventListener('click',() => navigate(scopedHash('browse',state.card.slug),readOnly()));
    $('edit-kind').addEventListener('change', e => { $('edit-body').required = e.target.value === 'card'; });
    $('editor').addEventListener('submit',save); $('editor').addEventListener('input',() => {
      if (state.editor && !state.editor.dirty) { state.editor.dirty = true; renderInspector(); }
    });
    $('cancel-card').addEventListener('click',closeEditor);
    $('lint-open').addEventListener('click',() => { $('lint-drawer').showModal(); runLint(); }); $('lint-run').addEventListener('click',runLint);
    $('auth-toggle').addEventListener('click',toggleAuth); $('auth-form').addEventListener('submit',unlock);
    $('auth-dialog').addEventListener('close',() => { ++state.authAttempt; $('auth-form').reset(); });
    $('rooms-open').addEventListener('click',openRooms); $('room-form').addEventListener('submit',saveRoom);
    $('room-reset').addEventListener('click',() => editRoomForm());
    $('room-leave').addEventListener('click',() => navigate(scopedHash('box',state.box), false, null));
    document.querySelectorAll('[data-close]').forEach(b => b.addEventListener('click',() => $(b.dataset.close).close()));
    acceptedLocation = snapshotLocation();
    window.addEventListener('popstate',action(historyNavigation));
    window.addEventListener('hashchange',action(historyNavigation));
    window.addEventListener('beforeunload',e => { if (state.editor?.dirty) e.preventDefault(); });
    renderPermissions(); restoreToken();
    await route();
    if (state.notefile && !state.graph) await loadGraph(state.root);
  }
  boot().catch(e => tell(errorText(e)));
})();
