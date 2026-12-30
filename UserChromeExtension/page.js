// These fixed functions execute in a debugger-created isolated world. No caller code is evaluated.
// Each function is serialized on its own (Function.prototype.toString), so it must not use
// module-level helpers: shared rules are repeated inside every function that needs them.

export function observePage(args) {
  const key = '__switchboard_page_v1__';
  const state = globalThis[key] ||= {token: crypto.randomUUID(), next: 0, refs: new Map(), elements: new WeakMap()};
  const ref = el => {
    let value = state.elements.get(el);
    if (!value) { value = `ref_${++state.next}`; state.elements.set(el, value); state.refs.set(value, new WeakRef(el)); }
    return value;
  };
  const clip = (value, max) => String(value || '').replace(/\s+/g, ' ').trim().slice(0, max);
  const sensitiveOf = el => el.matches('input[type="password"],input[type="hidden"]') ||
    /password|one-time-code|cc-/.test(el.getAttribute('autocomplete') || '');
  // Text of the elements named by an ID list attribute (aria-labelledby, aria-describedby, aria-errormessage).
  const textOf = ids => clip(String(ids || '').split(/\s+/).filter(Boolean).slice(0, 5)
    .map(id => { const el = document.getElementById(id); return el ? el.innerText || el.textContent : ''; }).join(' '), 300);
  const nameOf = el => clip(el.getAttribute('aria-label') || textOf(el.getAttribute('aria-labelledby')) ||
    el.labels?.[0]?.innerText || (['INPUT', 'TEXTAREA', 'SELECT'].includes(el.tagName) ? '' : el.innerText) ||
    el.getAttribute('title') || el.getAttribute('placeholder') || el.getAttribute('alt') || el.getAttribute('name'), 240);
  const describe = el => {
    const sensitive = sensitiveOf(el);
    const control = {ref: ref(el), tag: el.tagName.toLowerCase(), role: clip(el.getAttribute('role'), 60), name: nameOf(el),
      type: clip(el.getAttribute('type') || (el.tagName === 'BUTTON' ? 'submit' : ''), 30), disabled: !!el.disabled, sensitive};
    if (el.tagName === 'A' && el.href) control.href = clip(el.href, 300);
    // Form state for non-sensitive controls only; sensitive values never leave the page.
    if (!sensitive) {
      if (el.tagName === 'SELECT') control.value = [...el.selectedOptions].slice(0, 10).map(o => clip(o.label, 120)).join(', ');
      else if (el.tagName === 'TEXTAREA') control.value = clip(el.value, 500);
      else if (el.tagName === 'INPUT') {
        const type = (el.type || 'text').toLowerCase();
        if (type === 'checkbox' || type === 'radio') control.checked = !!el.checked;
        else if (type === 'file') control.value = [...(el.files || [])].slice(0, 10).map(f => clip(f.name, 120)).join(', ');
        else if (!['submit', 'button', 'reset', 'image'].includes(type)) control.value = clip(el.value, 200);
      }
      if (el.getAttribute('role') === 'checkbox' || el.getAttribute('role') === 'switch' || el.getAttribute('role') === 'radio') {
        control.checked = el.getAttribute('aria-checked') === 'true';
      }
    }
    if (el.required || el.getAttribute('aria-required') === 'true') control.required = true;
    let invalid = el.getAttribute('aria-invalid') === 'true';
    try { invalid ||= el.matches(':user-invalid'); } catch {}
    if (invalid) {
      control.invalid = true;
      const message = textOf(el.getAttribute('aria-errormessage')) || clip(el.validationMessage, 200);
      if (message) control.error = message;
    }
    const description = textOf(el.getAttribute('aria-describedby'));
    if (description) control.description = clip(description, 200);
    return control;
  };
  const controls = [];
  const texts = [];
  let nodes = 0, length = 0, truncated = false;
  const start = performance.now();
  const query = String(args.query || '').slice(0, 500);
  const controlsOnly = args.controlsOnly === true && !query;
  const maxControls = query ? 2000 : controlsOnly ? 800 : 200;
  const maxNodes = (query || controlsOnly) ? 15000 : 5000;
  const maxMs = (query || controlsOnly) ? 150 : 100;
  const selector = 'button,a[href],input,textarea,select,[contenteditable="true"],[contenteditable=""],' +
    '[role="button"],[role="link"],[role="textbox"],[role="searchbox"],[role="combobox"],[role="listbox"],' +
    '[role="option"],[role="checkbox"],[role="radio"],[role="switch"],[role="tab"],[role="menuitem"],' +
    '[role="menuitemcheckbox"],[role="menuitemradio"],[role="slider"],[role="spinbutton"],[role="treeitem"]';
  // Walk the document and every open shadow root in document order, within one shared budget.
  const walk = root => {
    const walker = document.createTreeWalker(root, NodeFilter.SHOW_ELEMENT | NodeFilter.SHOW_TEXT);
    let node;
    while ((node = walker.nextNode())) {
      if (++nodes > maxNodes || performance.now() - start > maxMs) { truncated = true; return; }
      const el = node.nodeType === Node.ELEMENT_NODE ? node : node.parentElement;
      if (!el || el.closest('script,style,noscript,template,[hidden],[aria-hidden="true"]')) continue;
      if (node.nodeType === Node.TEXT_NODE) {
        if (controlsOnly || el.closest('textarea')) continue;
        if (length >= 24000) { truncated = true; continue; }
        const style = getComputedStyle(el);
        if (style.display === 'none' || style.visibility === 'hidden') continue;
        const text = clip(node.nodeValue, 24000 - length);
        if (text) { texts.push(text); length += text.length + 1; }
        continue;
      }
      const style = getComputedStyle(el);
      if (style.display === 'none' || style.visibility === 'hidden') continue;
      if (el.matches(selector)) {
        if (controls.length < maxControls) controls.push(describe(el));
        else truncated = true;
      }
      if (el.shadowRoot) { walk(el.shadowRoot); if (truncated) return; }
    }
  };
  walk(document.body || document.documentElement);
  const alerts = [...document.querySelectorAll('[role="alert"],[aria-live="assertive"]')].slice(0, 20)
    .map(el => clip(el.innerText, 300)).filter(Boolean).slice(0, 10);
  const text = texts.join('\n');
  let found = controls;
  if (query) {
    // Lexical ranking over role, tag, type, name, value, description and link address (ru/en).
    const norm = value => String(value || '').toLowerCase().replace(/ё/g, 'е');
    const words = value => norm(value).match(/[\p{L}\p{N}]+/gu) || [];
    const stem = word => word.length >= 5 ? word.slice(0, 5) : word;
    const roles = {button: ['button', 'btn', 'кнопка', 'кнопку'], link: ['link', 'ссылка', 'ссылку'],
      textbox: ['field', 'input', 'textbox', 'поле', 'ввод'], checkbox: ['checkbox', 'галочка', 'флажок', 'чекбокс'],
      radio: ['radio', 'переключатель'], combobox: ['select', 'dropdown', 'combobox', 'список']};
    const roleOf = control => control.role || (control.tag === 'a' ? 'link' : control.tag === 'button' ? 'button' :
      control.tag === 'select' ? 'combobox' : control.tag === 'textarea' ? 'textbox' :
      control.tag === 'input' ? (['checkbox', 'radio'].includes(control.type) ? control.type :
        ['submit', 'button', 'reset', 'image'].includes(control.type) ? 'button' : 'textbox') : control.tag);
    const tokens = words(query);
    const roleTokens = new Set(tokens.filter(t => Object.values(roles).some(list => list.includes(t))));
    const plain = tokens.filter(t => !roleTokens.has(t));
    found = controls.map((control, order) => {
      const body = words([control.name, control.value, control.description, control.href, control.type].join(' '));
      const stems = new Set(body.map(stem));
      let score = 0, hits = 0;
      for (const token of plain) {
        const hit = body.includes(token) ? 1 : stems.has(stem(token)) ? 0.6 : body.some(w => w.includes(token)) ? 0.4 : 0;
        score += hit; if (hit) hits++;
      }
      const roleHit = [...roleTokens].some(t => (roles[roleOf(control)] || []).includes(t));
      if (roleHit) score += 1;
      if ((plain.length && !hits) || (!plain.length && !roleHit)) return null;
      return {control, score: score / Math.max(tokens.length, 1), order};
    }).filter(Boolean).sort((a, b) => b.score - a.score || a.order - b.order).slice(0, 50)
      .map(({control, score}) => ({...control, score: Math.round(score * 100) / 100}));
  }
  return {url: location.href, title: document.title.slice(0, 500), documentToken: state.token,
    visibilityState: document.visibilityState || 'visible', text,
    controls: found, alerts,
    matches: query ? text.toLowerCase().indexOf(query.toLowerCase()) : undefined,
    frames: [...document.querySelectorAll('iframe,frame')].slice(0, 50).map(el => ({ref: ref(el), src: el.src})),
    truncated, omitted: ['closed_shadow_roots', 'sensitive_field_values', 'canvas_contents']};
}

// The document token, URL and device pixel ratio without walking the page.
export function pageInfo() {
  const key = '__switchboard_page_v1__';
  const state = globalThis[key] ||= {token: crypto.randomUUID(), next: 0, refs: new Map(), elements: new WeakMap()};
  return {documentToken: state.token, url: location.href, devicePixelRatio: devicePixelRatio || 1,
    viewport: {width: innerWidth, height: innerHeight}};
}

// Helpers for the functions below. The controller sends them along with every page function
// (see PAGE_HELPERS), because each function is serialized on its own.

// Whether something unrelated covers the element at a viewport point. Custom controls draw a placeholder or a
// styled switch over the real field; such a decoration is no bigger than the field and shares a wrapper with no other control.
export function isObscured(el, x, y) {
  const root = el.getRootNode();
  const hit = (root.elementFromPoint ? root : document).elementFromPoint(x, y);
  if (!hit) return true;
  // contains() stops at a shadow boundary: climb from the host of each shadow root instead.
  const holds = (outer, inner) => {
    for (let node = inner; node; node = node.getRootNode?.().host) if (outer.contains(node)) return true;
    return false;
  };
  if (el === hit || holds(el, hit) || (hit.shadowRoot && holds(hit, el))) return false;
  if (hit.tagName === 'LABEL' && (hit.control === el || holds(hit, el))) return false;
  const controls = 'button,a[href],input,textarea,select,label,[contenteditable="true"],[contenteditable=""],[tabindex],' +
    '[role="button"],[role="link"],[role="textbox"],[role="checkbox"],[role="switch"],[role="radio"]';
  const nearest = hit.closest(controls);
  if (nearest?.tagName === 'LABEL' && nearest.control === el) return false;
  const a = el.getBoundingClientRect(), b = hit.getBoundingClientRect(), slack = 24;
  if (b.left < a.left - slack || b.top < a.top - slack || b.right > a.right + slack || b.bottom > a.bottom + slack) return true;
  const parent = node => node.parentElement || (root.host && node !== root ? root : null);
  let wrap = parent(el);
  for (let depth = 0; wrap && depth < 3 && !wrap.contains(hit); depth++) wrap = parent(wrap);
  if (!wrap?.contains(hit) || wrap === wrap.ownerDocument.body) return true;
  return [...wrap.querySelectorAll(controls)].some(other => other !== el && !el.contains(other) && !other.contains(el));
}

// One edit in a contenteditable, with the events Chrome sends for a real keystroke. execCommand alone fires no
// beforeinput, so editors that keep their own model (Slate, Lexical) or listen to textInput (Draft.js) would
// show the text in the DOM and still consider themselves empty.
export function editContent(el, inputType, data = null) {
  const doc = el.ownerDocument, view = doc.defaultView;
  const sel = view.getSelection();
  if (!sel.rangeCount || !el.contains(sel.anchorNode)) {
    sel.selectAllChildren(el);
    sel.collapseToEnd();
  }
  // Editors sync their selection from the DOM late; the target range tells them where this edit goes.
  const range = sel.rangeCount ? sel.getRangeAt(0) : null;
  const targetRanges = range && !(inputType.startsWith('delete') && range.collapsed) ? [new view.StaticRange(range)] : [];
  const event = {bubbles: true, composed: true, inputType, data};
  if (!el.dispatchEvent(new view.InputEvent('beforeinput', {...event, cancelable: true, targetRanges}))) return;
  if (inputType === 'insertText') {
    const legacy = doc.createEvent('TextEvent');
    legacy.initTextEvent('textInput', true, true, view, data);
    if (!el.dispatchEvent(legacy)) return;
  }
  const command = {deleteContentBackward: 'delete', deleteContentForward: 'forwardDelete'}[inputType] || inputType;
  if (doc.execCommand(command, false, data) || inputType !== 'insertText' || !sel.rangeCount) return;
  const target = sel.getRangeAt(0), node = doc.createTextNode(data);
  target.deleteContents();
  target.insertNode(node);
  sel.collapse(node, data.length);
  el.dispatchEvent(new view.InputEvent('input', event));
}

// Set the value of an input or textarea the way a framework-controlled field accepts it.
export function setFieldValue(el, next, pos, inputType, data = null) {
  const view = el.ownerDocument.defaultView;
  const proto = el.tagName === 'TEXTAREA' ? view.HTMLTextAreaElement?.prototype : view.HTMLInputElement?.prototype;
  const setter = proto && Object.getOwnPropertyDescriptor(proto, 'value')?.set;
  if (setter) setter.call(el, next);
  else el.value = next;
  try { el.setSelectionRange?.(pos, pos); } catch {}
  const InputEv = view.InputEvent || view.Event;
  el.dispatchEvent(new InputEv('input', {bubbles: true, composed: true, inputType, data}));
}

// Replace the selection of a focused field with text. An unchanged value does not prove that execCommand did
// nothing: the same text may have been selected, or the page may have rejected the edit in its input handler.
export function insertFieldText(el, text, inputType = 'insertText') {
  const doc = el.ownerDocument, isValueField = el.tagName === 'INPUT' || el.tagName === 'TEXTAREA';
  const before = isValueField ? el.value : '';
  let start = before.length, end = before.length;
  try { start = el.selectionStart ?? start; end = el.selectionEnd ?? end; } catch {}
  let ok = false, edited = false;
  const onInput = () => { edited = true; };
  el.addEventListener?.('input', onInput, true);
  try { ok = !!doc.execCommand?.('insertText', false, text); } catch {}
  el.removeEventListener?.('input', onInput, true);
  if (!isValueField || edited || el.value !== before || (ok && before.slice(start, end) === text)) return;
  setFieldValue(el, before.slice(0, start) + text + before.slice(end), start + text.length, inputType, text);
}

export function resolveElement(args) {
  const state = globalThis.__switchboard_page_v1__;
  if (!state || state.token !== args.documentToken) throw new Error('stale_document');
  const el = state.refs.get(args.ref)?.deref();
  if (!el?.isConnected) throw new Error('stale_ref');
  if (el.matches('input[type="password"],input[type="hidden"]') || /password|one-time-code|cc-/.test(el.getAttribute('autocomplete') || '')) throw new Error('sensitive_input');
  // A click on a file field opens the native picker, which cannot be operated; upload exists for it.
  if (args.click && (el.matches('input[type="file"]') || el.control?.type === 'file')) throw new Error('file_input_use_upload');
  el.scrollIntoView({block: 'center', inline: 'center', behavior: 'instant'});
  const rect = el.getBoundingClientRect();
  if (!rect.width || !rect.height || (!args.allowDisabled && el.disabled)) throw new Error('element_unavailable');
  const x = rect.x + rect.width / 2, y = rect.y + rect.height / 2;
  if (!args.allowObscured && isObscured(el, x, y)) throw new Error('element_obscured');
  if (args.focus) el.focus({preventScroll: true});
  const type = (el.getAttribute('type') || '').toLowerCase();
  const role = el.getAttribute('role') || '';
  const checkable = (el.tagName === 'INPUT' && ['checkbox', 'radio'].includes(type)) || ['checkbox', 'switch', 'radio'].includes(role);
  return {x, y, tag: el.tagName.toLowerCase(), type: type || role,
    ...(checkable ? {checked: el.tagName === 'INPUT' ? !!el.checked : el.getAttribute('aria-checked') === 'true'} : {})};
}

// Classify the element under a viewport point, through same-origin frames and open shadow roots.
export function inspectPoint(args) {
  let doc = document, x = args.x, y = args.y, element = doc.elementFromPoint(x, y);
  while (element) {
    if (element.shadowRoot) {
      const inner = element.shadowRoot.elementFromPoint(x, y);
      if (inner && inner !== element) { element = inner; continue; }
    }
    if (element.tagName === 'IFRAME' || element.tagName === 'FRAME') {
      let inner = null;
      try { inner = element.contentDocument; } catch {}
      if (!inner) return {crossFrame: true};
      const rect = element.getBoundingClientRect(), style = getComputedStyle(element);
      x -= rect.left + parseFloat(style.borderLeftWidth) + parseFloat(style.paddingLeft);
      y -= rect.top + parseFloat(style.borderTopWidth) + parseFloat(style.paddingTop);
      doc = inner;
      const next = doc.elementFromPoint(x, y);
      if (!next) break;
      element = next;
      continue;
    }
    break;
  }
  if (!element) return {found: false};
  const field = element.closest('input,textarea,select') || (element.tagName === 'LABEL' ? element.control : null);
  const sensitive = !!field && (field.matches('input[type="password"],input[type="hidden"]') ||
    /password|one-time-code|cc-/.test(field.getAttribute('autocomplete') || ''));
  const file = !!field?.matches('input[type="file"]') || element.closest('label')?.control?.type === 'file';
  return {found: true, tag: element.tagName.toLowerCase(), sensitive, file};
}

// The focused element, through open shadow roots and same-origin frames.
// Do not require document.hasFocus(): background tabs keep document.activeElement without stealing OS focus.
export function inspectFocus() {
  let element = document.activeElement;
  while (element) {
    if (element.shadowRoot?.activeElement) { element = element.shadowRoot.activeElement; continue; }
    if (element.tagName === 'IFRAME' || element.tagName === 'FRAME') {
      let inner = null;
      try { inner = element.contentDocument; } catch {}
      if (!inner) return {focused: true, crossFrame: true};
      element = inner.activeElement;
      continue;
    }
    break;
  }
  if (!element || element === element.ownerDocument.body || element === element.ownerDocument.documentElement) return {focused: false};
  const sensitive = element.matches('input[type="password"],input[type="hidden"]') ||
    /password|one-time-code|cc-/.test(element.getAttribute('autocomplete') || '');
  const editable = element.isContentEditable || element.tagName === 'TEXTAREA' ||
    (element.tagName === 'INPUT' && !['checkbox', 'radio', 'file', 'submit', 'button', 'reset', 'image', 'range', 'color'].includes((element.type || '').toLowerCase())) ||
    ['textbox', 'searchbox', 'combobox'].includes(element.getAttribute('role'));
  return {focused: true, crossFrame: false, sensitive, editable, tag: element.tagName.toLowerCase()};
}

// Select an option of a native <select> by its visible label or value.
export function selectOption(args) {
  const state = globalThis.__switchboard_page_v1__;
  if (!state || state.token !== args.documentToken) throw new Error('stale_document');
  const el = state.refs.get(args.ref)?.deref();
  if (!el?.isConnected) throw new Error('stale_ref');
  if (el.tagName !== 'SELECT') throw new Error('ref_is_not_select');
  if (el.disabled) throw new Error('element_unavailable');
  const wanted = String(args.value);
  const option = [...el.options].find(o => o.label.trim() === wanted || o.value === wanted) ||
    [...el.options].find(o => o.label.trim().toLowerCase() === wanted.trim().toLowerCase());
  if (!option) {
    const options = [...el.options].slice(0, 50).map(o => o.label.trim().slice(0, 80));
    throw new Error('option_not_found: ' + JSON.stringify(options).slice(0, 2000));
  }
  if (option.disabled) throw new Error('option_disabled');
  el.value = option.value;
  el.dispatchEvent(new Event('input', {bubbles: true}));
  el.dispatchEvent(new Event('change', {bubbles: true}));
  return {selected: option.label.trim().slice(0, 120)};
}

// Background DOM click (left/double/triple/right) in the isolated world without activating the tab or Chrome window.
export function domClick(args) {
  let el, x, y;
  if (args.ref) {
    const state = globalThis.__switchboard_page_v1__;
    if (!state || state.token !== args.documentToken) throw new Error('stale_document');
    el = state.refs.get(args.ref)?.deref();
    if (!el?.isConnected) throw new Error('stale_ref');
    if (el.matches('input[type="password"],input[type="hidden"]') ||
        /password|one-time-code|cc-/.test(el.getAttribute('autocomplete') || '')) throw new Error('sensitive_input');
    if (!args.allowFileInput && (el.matches('input[type="file"]') || el.control?.type === 'file')) throw new Error('file_input_use_upload');
    el.scrollIntoView({block: 'center', inline: 'center', behavior: 'instant'});
    const rect = el.getBoundingClientRect();
    if (!rect.width || !rect.height || el.disabled) throw new Error('element_unavailable');
    x = rect.x + rect.width / 2;
    y = rect.y + rect.height / 2;
    if (!args.allowObscured && isObscured(el, x, y)) throw new Error('element_obscured');
  } else {
    let doc = document;
    x = args.x;
    y = args.y;
    el = doc.elementFromPoint(x, y);
    while (el) {
      if (el.shadowRoot) {
        const inner = el.shadowRoot.elementFromPoint(x, y);
        if (inner && inner !== el) { el = inner; continue; }
      }
      if (el.tagName === 'IFRAME' || el.tagName === 'FRAME') {
        let inner = null;
        try { inner = el.contentDocument; } catch {}
        if (!inner) throw new Error('cross_origin_frame');
        const rect = el.getBoundingClientRect(), style = getComputedStyle(el);
        x -= rect.left + parseFloat(style.borderLeftWidth) + parseFloat(style.paddingLeft);
        y -= rect.top + parseFloat(style.borderTopWidth) + parseFloat(style.paddingTop);
        doc = inner;
        const next = doc.elementFromPoint(x, y);
        if (!next) break;
        el = next;
        continue;
      }
      break;
    }
    if (!el) throw new Error('element_unavailable');
    const field = el.closest('input,textarea,select') || (el.tagName === 'LABEL' ? el.control : null);
    if (field && (field.matches('input[type="password"],input[type="hidden"]') ||
        /password|one-time-code|cc-/.test(field.getAttribute('autocomplete') || ''))) throw new Error('sensitive_input');
    if (!args.allowFileInput && (field?.matches('input[type="file"]') || el.closest('label')?.control?.type === 'file')) {
      throw new Error('file_input_use_upload');
    }
  }
  const view = el.ownerDocument?.defaultView || window;
  const button = args.button === 'right' ? 2 : 0;
  const held = button === 2 ? 2 : 1;
  const count = args.count || 1;
  const base = {bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, view};
  const firePointer = (type, extra) => {
    const Ctor = view.PointerEvent || view.MouseEvent;
    el.dispatchEvent(new Ctor(type, {...base, pointerId: 1, pointerType: 'mouse', isPrimary: true, ...extra}));
  };
  const fireMouse = (type, extra) => el.dispatchEvent(new view.MouseEvent(type, {...base, ...extra}));
  firePointer('pointerover', {button: 0, buttons: 0});
  fireMouse('mouseover', {button: 0, buttons: 0});
  firePointer('pointermove', {button: 0, buttons: 0});
  fireMouse('mousemove', {button: 0, buttons: 0});
  if (button === 2) {
    firePointer('pointerdown', {button: 2, buttons: 2});
    fireMouse('mousedown', {button: 2, buttons: 2, detail: 1});
    firePointer('pointerup', {button: 2, buttons: 0});
    fireMouse('mouseup', {button: 2, buttons: 0, detail: 1});
    fireMouse('contextmenu', {button: 2, buttons: 0, detail: 1});
  } else {
    for (let n = 1; n <= count; n++) {
      firePointer('pointerdown', {button: 0, buttons: held});
      fireMouse('mousedown', {button: 0, buttons: held, detail: n});
      if (n === 1 && typeof el.focus === 'function') {
        try { el.focus({preventScroll: true}); } catch {}
      }
      firePointer('pointerup', {button: 0, buttons: 0});
      fireMouse('mouseup', {button: 0, buttons: 0, detail: n});
      if (n === 1 && typeof el.click === 'function') el.click();
      else fireMouse('click', {button: 0, buttons: 0, detail: n});
      if (n === 2) fireMouse('dblclick', {button: 0, buttons: 0, detail: 2});
      if (n === 3 && typeof el.select === 'function') {
        try { el.select(); } catch {}
      }
    }
  }
  return {x, y, tag: el.tagName.toLowerCase()};
}

// Background DOM typing in the isolated world without activating the tab or Chrome window.
export async function domType(args) {
  let el;
  if (args.ref) {
    const state = globalThis.__switchboard_page_v1__;
    if (!state || state.token !== args.documentToken) throw new Error('stale_document');
    el = state.refs.get(args.ref)?.deref();
    if (!el?.isConnected) throw new Error('stale_ref');
    if (el.matches('input[type="password"],input[type="hidden"]') ||
        /password|one-time-code|cc-/.test(el.getAttribute('autocomplete') || '')) throw new Error('sensitive_input');
    if (el.matches('input[type="file"]') || el.control?.type === 'file') throw new Error('file_input_use_upload');
    el.scrollIntoView({block: 'center', inline: 'center', behavior: 'instant'});
    const rect = el.getBoundingClientRect();
    if (!rect.width || !rect.height || el.disabled) throw new Error('element_unavailable');
    const x = rect.x + rect.width / 2, y = rect.y + rect.height / 2;
    if (isObscured(el, x, y)) throw new Error('element_obscured');
    const view = el.ownerDocument?.defaultView || window;
    const base = {bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, button: 0, view};
    const Ctor = view.PointerEvent || view.MouseEvent;
    el.dispatchEvent(new Ctor('pointerdown', {...base, buttons: 1, pointerId: 1, pointerType: 'mouse', isPrimary: true}));
    el.dispatchEvent(new view.MouseEvent('mousedown', {...base, buttons: 1, detail: 1}));
    el.focus({preventScroll: true});
    el.dispatchEvent(new Ctor('pointerup', {...base, buttons: 0, pointerId: 1, pointerType: 'mouse', isPrimary: true}));
    el.dispatchEvent(new view.MouseEvent('mouseup', {...base, buttons: 0, detail: 1}));
    if (typeof el.click === 'function') el.click();
  } else {
    el = document.activeElement;
    while (el) {
      if (el.shadowRoot?.activeElement) { el = el.shadowRoot.activeElement; continue; }
      if (el.tagName === 'IFRAME' || el.tagName === 'FRAME') {
        let inner = null;
        try { inner = el.contentDocument; } catch {}
        if (!inner) throw new Error('focused_element_unverified');
        el = inner.activeElement;
        continue;
      }
      break;
    }
    if (!el || el === el.ownerDocument.body || el === el.ownerDocument.documentElement) throw new Error('no_focused_element');
    if (el.matches('input[type="password"],input[type="hidden"]') ||
        /password|one-time-code|cc-/.test(el.getAttribute('autocomplete') || '')) throw new Error('sensitive_input');
    const editable = el.isContentEditable || el.tagName === 'TEXTAREA' ||
      (el.tagName === 'INPUT' && !['checkbox', 'radio', 'file', 'submit', 'button', 'reset', 'image', 'range', 'color'].includes((el.type || '').toLowerCase())) ||
      ['textbox', 'searchbox', 'combobox'].includes(el.getAttribute('role'));
    if (!editable) throw new Error('focused_element_not_editable');
  }
  const text = String(args.text || '');
  const doc = el.ownerDocument || document;
  const view = doc.defaultView || window;
  const isValueField = el.tagName === 'INPUT' || el.tagName === 'TEXTAREA';
  if (!isValueField && el.isContentEditable) {
    // A line break is its own edit (Shift+Enter, never the submitting Enter); editors apply an edit after the current task, so yield between them.
    const edits = text.split(/(\r\n|\r|\n)/).filter(Boolean);
    for (const [index, part] of edits.entries()) {
      if (index) {
        await new Promise(resolve => {
          const {port1, port2} = new MessageChannel();
          port1.onmessage = () => { port1.close(); resolve(); };
          port2.postMessage(null);
        });
        if (!el.isConnected) throw new Error('stale_ref');
      }
      if (/^[\r\n]/.test(part)) {
        // ProseMirror and Draft.js bind the line break to the key itself.
        const key = {key: 'Enter', code: 'Enter', keyCode: 13, which: 13, shiftKey: true, bubbles: true, cancelable: true, composed: true, view};
        if (el.dispatchEvent(new view.KeyboardEvent('keydown', key))) editContent(el, 'insertLineBreak');
        el.dispatchEvent(new view.KeyboardEvent('keyup', key));
      }
      else editContent(el, 'insertText', part);
    }
    return {typed: text.length};
  }
  insertFieldText(el, text);
  return {typed: text.length};
}

// Background DOM key dispatch in the isolated world without activating the tab or Chrome window.
export function domKey(args) {
  let el;
  if (args.ref) {
    const state = globalThis.__switchboard_page_v1__;
    if (!state || state.token !== args.documentToken) throw new Error('stale_document');
    el = state.refs.get(args.ref)?.deref();
    if (!el?.isConnected) throw new Error('stale_ref');
    if (el.matches('input[type="password"],input[type="hidden"]') ||
        /password|one-time-code|cc-/.test(el.getAttribute('autocomplete') || '')) throw new Error('sensitive_input');
    el.scrollIntoView({block: 'center', inline: 'center', behavior: 'instant'});
    const rect = el.getBoundingClientRect();
    if (!rect.width || !rect.height || el.disabled) throw new Error('element_unavailable');
    el.focus({preventScroll: true});
  } else {
    el = document.activeElement;
    while (el) {
      if (el.shadowRoot?.activeElement) { el = el.shadowRoot.activeElement; continue; }
      if (el.tagName === 'IFRAME' || el.tagName === 'FRAME') {
        let inner = null;
        try { inner = el.contentDocument; } catch {}
        if (!inner) {
          if (args.text) throw new Error('focused_element_unverified');
          break;
        }
        el = inner.activeElement;
        continue;
      }
      break;
    }
    const hasFocused = el && el !== el.ownerDocument.body && el !== el.ownerDocument.documentElement;
    if (!hasFocused) {
      if (args.text) throw new Error('no_focused_element');
      el = document.body || document.documentElement;
    } else if (args.text && (el.matches('input[type="password"],input[type="hidden"]') ||
        /password|one-time-code|cc-/.test(el.getAttribute('autocomplete') || ''))) {
      throw new Error('sensitive_input');
    }
  }
  const doc = el.ownerDocument || document;
  const view = doc.defaultView || window;
  const m = args.modifiers || 0;
  const init = {
    key: args.key, code: args.code || '', keyCode: args.keyCode || 0, which: args.keyCode || 0,
    altKey: !!(m & 1), ctrlKey: !!(m & 2), metaKey: !!(m & 4), shiftKey: !!(m & 8),
    bubbles: true, cancelable: true, composed: true, view
  };
  const down = new view.KeyboardEvent('keydown', init);
  const notPrevented = el.dispatchEvent(down);
  const isValueField = el.tagName === 'INPUT' || el.tagName === 'TEXTAREA';
  const editable = el.isContentEditable || el.tagName === 'TEXTAREA' ||
    (el.tagName === 'INPUT' && !['checkbox', 'radio', 'file', 'submit', 'button', 'reset', 'image', 'range', 'color'].includes((el.type || '').toLowerCase()));
  const richText = el.isContentEditable && !isValueField;
  if (notPrevented) {
    if (args.command === 'selectAll' || ((init.metaKey || init.ctrlKey) && args.key.toLowerCase() === 'a')) {
      if (typeof el.select === 'function') el.select();
      else if (richText) view.getSelection().selectAllChildren(el);
      else try { doc.execCommand?.('selectAll'); } catch {}
    } else if (args.key === 'Backspace' && richText) {
      editContent(el, 'deleteContentBackward');
    } else if (args.key === 'Backspace' && editable) {
      const before = isValueField ? el.value : null;
      let ok = false;
      try { ok = !!doc.execCommand?.('delete'); } catch {}
      if (isValueField && (!ok || (before.length > 0 && el.value === before))) {
        let start = before.length, end = before.length;
        try { start = el.selectionStart ?? before.length; end = el.selectionEnd ?? before.length; } catch {}
        if (start !== end) setFieldValue(el, before.slice(0, start) + before.slice(end), start, 'deleteContentBackward');
        else if (start > 0) setFieldValue(el, before.slice(0, start - 1) + before.slice(end), start - 1, 'deleteContentBackward');
      }
    } else if (args.key === 'Delete' && richText) {
      editContent(el, 'deleteContentForward');
    } else if (args.key === 'Delete' && editable) {
      const before = isValueField ? el.value : null;
      let ok = false;
      try { ok = !!doc.execCommand?.('forwardDelete'); } catch {}
      if (isValueField && (!ok || (before.length > 0 && el.value === before))) {
        let start = before.length, end = before.length;
        try { start = el.selectionStart ?? before.length; end = el.selectionEnd ?? before.length; } catch {}
        if (start !== end) setFieldValue(el, before.slice(0, start) + before.slice(end), start, 'deleteContentForward');
        else if (start < before.length) setFieldValue(el, before.slice(0, start) + before.slice(start + 1), start, 'deleteContentForward');
      }
    } else if (['Enter', ' '].includes(args.key) && (init.metaKey || init.ctrlKey || init.altKey)) {
      // A shortcut: the page's keydown handler was the whole action.
    } else if ((args.key === 'Enter' || args.key === ' ' || args.text) && !el.dispatchEvent(new view.KeyboardEvent('keypress', init))) {
      // The page cancelled the key.
    } else if (args.key === 'Enter') {
      const role = (el.getAttribute?.('role') || '').toLowerCase();
      if (richText) {
        editContent(el, init.shiftKey ? 'insertLineBreak' : 'insertParagraph');
      } else if (el.tagName === 'TEXTAREA') {
        insertFieldText(el, '\n', 'insertLineBreak');
      } else if (el.tagName === 'BUTTON' || el.tagName === 'A' || role === 'button' || role === 'link') {
        if (typeof el.click === 'function') el.click();
      } else if (el.tagName === 'INPUT' && el.form) {
        if (typeof el.form.requestSubmit === 'function') el.form.requestSubmit();
        else el.form.submit();
      }
    } else if (args.key === ' ') {
      const role = (el.getAttribute?.('role') || '').toLowerCase();
      const inputType = (el.type || '').toLowerCase();
      if (el.tagName === 'BUTTON' || el.tagName === 'A' || (el.tagName === 'INPUT' && ['checkbox', 'radio', 'submit', 'button'].includes(inputType)) ||
          ['button', 'checkbox', 'radio', 'switch', 'link'].includes(role)) {
        if (typeof el.click === 'function') el.click();
      } else if (richText) {
        editContent(el, 'insertText', ' ');
      } else if (editable) {
        insertFieldText(el, ' ');
      }
    } else if (args.text) {
      if (richText) {
        editContent(el, 'insertText', args.text);
      } else if (editable) {
        insertFieldText(el, args.text);
      }
    } else if (args.key === 'Tab') {
      const focusable = [...doc.querySelectorAll('a[href],button:not([disabled]),input:not([disabled]):not([type="hidden"]),select:not([disabled]),textarea:not([disabled]),[tabindex]:not([tabindex="-1"])')]
        .filter(node => { const r = node.getBoundingClientRect(); return r.width > 0 && r.height > 0; });
      const idx = focusable.indexOf(el);
      if (focusable.length) {
        const next = focusable[(idx + (init.shiftKey ? -1 : 1) + focusable.length) % focusable.length];
        next?.focus({preventScroll: true});
      }
    }
  }
  el.dispatchEvent(new view.KeyboardEvent('keyup', init));
  return {key: args.key};
}

// Background DOM scroll in the isolated world without activating the tab or Chrome window.
export function domScroll(args) {
  let el = null;
  let x = args.x ?? 0, y = args.y ?? 0;
  if (args.ref) {
    const state = globalThis.__switchboard_page_v1__;
    if (!state || state.token !== args.documentToken) throw new Error('stale_document');
    el = state.refs.get(args.ref)?.deref();
    if (!el?.isConnected) throw new Error('stale_ref');
    const rect = el.getBoundingClientRect();
    x = rect.x + rect.width / 2;
    y = rect.y + rect.height / 2;
  } else if (args.x !== undefined && args.y !== undefined) {
    el = document.elementFromPoint(args.x, args.y);
  }
  const doc = el?.ownerDocument || document;
  const view = doc.defaultView || window;
  const dx = args.deltaX || 0, dy = args.deltaY || 0;
  let scroller = el;
  while (scroller && scroller !== doc.body && scroller !== doc.documentElement) {
    const style = view.getComputedStyle(scroller);
    const canY = dy !== 0 && /(auto|scroll|overlay)/.test(style.overflowY) && scroller.scrollHeight > scroller.clientHeight;
    const canX = dx !== 0 && /(auto|scroll|overlay)/.test(style.overflowX) && scroller.scrollWidth > scroller.clientWidth;
    if (canY || canX) break;
    scroller = scroller.parentElement;
  }
  if (!scroller || scroller === doc.body || scroller === doc.documentElement) {
    scroller = doc.scrollingElement || doc.documentElement;
  }
  const wheelTarget = el || scroller;
  const WheelCtor = view.WheelEvent || view.Event;
  const wheel = new WheelCtor('wheel', {deltaX: dx, deltaY: dy, clientX: x, clientY: y, bubbles: true, cancelable: true, composed: true, view});
  if (wheelTarget.dispatchEvent(wheel)) {
    if (scroller === doc.scrollingElement || scroller === doc.documentElement) {
      view.scrollBy({left: dx, top: dy, behavior: 'instant'});
    } else {
      scroller.scrollBy({left: dx, top: dy, behavior: 'instant'});
    }
  }
  return {x, y};
}

// Return visible ARIA combobox/listbox options with live refs immediately after interacting with a combobox.
export function readComboboxOptions(args) {
  const state = globalThis.__switchboard_page_v1__;
  if (!state || state.token !== args.documentToken) return null;
  const target = (args.ref ? state.refs.get(args.ref)?.deref() : null) || document.activeElement;
  if (!target?.isConnected) return null;
  const role = (target.getAttribute('role') || '').toLowerCase();
  const isCombobox = role === 'combobox' || target.getAttribute('aria-haspopup') === 'listbox' ||
    target.getAttribute('aria-expanded') === 'true' || !!target.getAttribute('aria-autocomplete') ||
    !!target.closest?.('[role="combobox"]');
  if (!isCombobox) return null;
  const clip = (value, max) => String(value || '').replace(/\s+/g, ' ').trim().slice(0, max);
  const visible = el => {
    if (!el || el.closest('script,style,noscript,template,[hidden],[aria-hidden="true"]')) return false;
    const style = getComputedStyle(el);
    if (style.display === 'none' || style.visibility === 'hidden') return false;
    const rect = el.getBoundingClientRect();
    return rect.width > 0 && rect.height > 0;
  };
  const refOf = el => {
    let value = state.elements.get(el);
    if (!value) { value = `ref_${++state.next}`; state.elements.set(el, value); state.refs.set(value, new WeakRef(el)); }
    return value;
  };
  let candidates = [];
  const ids = `${target.getAttribute('aria-controls') || ''} ${target.getAttribute('aria-owns') || ''}`.split(/\s+/).filter(Boolean);
  for (const id of ids.slice(0, 4)) {
    const box = document.getElementById(id);
    if (box) candidates.push(...box.querySelectorAll('[role="option"]'));
  }
  if (!candidates.length) {
    candidates = [...document.querySelectorAll('[role="listbox"] [role="option"]')];
  }
  const seen = new Set();
  const visibleOptions = [];
  for (const opt of candidates) {
    if (seen.has(opt) || !visible(opt)) continue;
    seen.add(opt);
    visibleOptions.push(opt);
  }
  if (!visibleOptions.length) return null;
  const options = visibleOptions.slice(0, 15).map(opt => {
    const item = {ref: refOf(opt), name: clip(opt.getAttribute('aria-label') || opt.innerText || opt.textContent, 160)};
    if (opt.getAttribute('aria-selected') === 'true') item.selected = true;
    return item;
  });
  return {options, optionsCount: visibleOptions.length};
}

// Remember the file input that the page itself clicks. Chrome sends no fileChooserOpened event when it blocks the
// picker, but the click event still reaches the window for an input in the document.
export function watchFileInput(args) {
  const watch = globalThis.__switchboard_file_input_watch_v1__ = {input: null};
  const onClick = event => {
    const el = event.composedPath()[0];
    if (el?.tagName === 'INPUT' && el.type === 'file') watch.input = el;
  };
  addEventListener('click', onClick, true);
  setTimeout(() => removeEventListener('click', onClick, true), args.durationMs);
  return {watching: true};
}

// Resolve a file input directly behind a ref (the input itself, its label, or a unique nested input),
// or with `clicked` the input recorded by watchFileInput.
export function resolveFileInput(args) {
  const state = globalThis.__switchboard_page_v1__;
  if (!state || state.token !== args.documentToken) throw new Error('stale_document');
  const el = args.clicked ? globalThis.__switchboard_file_input_watch_v1__?.input : state.refs.get(args.ref)?.deref();
  if (args.clicked && !el?.isConnected) return {direct: false};
  if (!el?.isConnected) throw new Error('stale_ref');
  if (el.matches('input[type="password"],input[type="hidden"]') ||
      /password|one-time-code|cc-/.test(el.getAttribute('autocomplete') || '')) throw new Error('sensitive_input');
  const label = el.tagName === 'LABEL' ? el : el.closest?.('label');
  let input = el.matches('input[type="file"]') ? el
    : label?.control?.matches?.('input[type="file"]') ? label.control : null;
  if (!input && el.querySelectorAll) {
    const nested = el.querySelectorAll('input[type="file"]');
    if (nested.length === 1) input = nested[0];
  }
  if (!input) return {direct: false};
  if (input.disabled) throw new Error('element_unavailable');
  let inputRef = state.elements.get(input);
  if (!inputRef) {
    inputRef = `ref_${++state.next}`;
    state.elements.set(input, inputRef);
    state.refs.set(inputRef, new WeakRef(input));
  }
  return {direct: true, ref: inputRef, multiple: !!input.multiple};
}

// Stage decoded file chunks in the isolated world for one bounded upload, then clear on finish.
export function stageUploadChunk(args) {
  const key = '__switchboard_upload_stage_v1__';
  const stages = globalThis[key] ||= new Map();
  if (args.clear) { stages.delete(args.stageId); return {cleared: true}; }
  let files = stages.get(args.stageId);
  if (!files) {
    stages.clear();
    files = [];
    stages.set(args.stageId, files);
  }
  const bytes = args.base64 ? Uint8Array.from(atob(args.base64), char => char.charCodeAt(0)) : new Uint8Array(0);
  let entry = files[args.fileIndex];
  if (!entry) entry = files[args.fileIndex] = {name: args.name, mimeType: args.mimeType, chunks: []};
  entry.chunks.push(bytes);
  return {staged: true};
}

export function installUpload(args) {
  const stageKey = '__switchboard_upload_stage_v1__';
  try {
    const state = globalThis.__switchboard_page_v1__;
    if (!state || state.token !== args.documentToken) throw new Error('stale_document');
    const el = state.refs.get(args.ref)?.deref();
    if (!el?.isConnected || !el.matches('input[type="file"]') || el.disabled) throw new Error('file_input_required');
    const files = args.stageId ? globalThis[stageKey]?.get(args.stageId) : args.files;
    if (!Array.isArray(files) || !files.length) throw new Error('upload_stage_missing');
    if (!el.multiple && files.length !== 1) throw new Error('single_file_required');
    const transfer = new DataTransfer();
    for (const file of files) {
      const parts = file.chunks
        ? file.chunks
        : [file.base64 ? Uint8Array.from(atob(file.base64), char => char.charCodeAt(0)) : new Uint8Array(0)];
      transfer.items.add(new File(parts, file.name, {type: file.mimeType}));
    }
    try { el.value = ''; } catch {}
    const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'files')?.set;
    if (setter) setter.call(el, transfer.files);
    else el.files = transfer.files;
    // Read before the events: a page can clear the input in its change handler, which also empties this FileList.
    const names = [...(el.files || [])].map(f => String(f.name || '').slice(0, 120));
    el.dispatchEvent(new Event('input', {bubbles: true, composed: true}));
    el.dispatchEvent(new Event('change', {bubbles: true, composed: true}));
    return {uploaded: names.length, names: names.slice(0, 10)};
  } finally {
    if (args.stageId) globalThis[stageKey]?.delete(args.stageId);
  }
}

// Run via Runtime.callFunctionOn on the file input resolved from Page.fileChooserOpened (may be detached).
export function installUploadNode(args) {
  const stageKey = '__switchboard_upload_stage_v1__';
  try {
    const el = this;
    if (!el || el.tagName !== 'INPUT' || (el.type || '').toLowerCase() !== 'file' || el.disabled) {
      throw new Error('file_input_required');
    }
    const files = args.stageId ? globalThis[stageKey]?.get(args.stageId) : args.files;
    if (!Array.isArray(files) || !files.length) throw new Error('upload_stage_missing');
    if (!el.multiple && files.length !== 1) throw new Error('single_file_required');
    const transfer = new DataTransfer();
    for (const file of files) {
      const parts = file.chunks
        ? file.chunks
        : [file.base64 ? Uint8Array.from(atob(file.base64), char => char.charCodeAt(0)) : new Uint8Array(0)];
      transfer.items.add(new File(parts, file.name, {type: file.mimeType}));
    }
    try { el.value = ''; } catch {}
    const setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'files')?.set;
    if (setter) setter.call(el, transfer.files);
    else el.files = transfer.files;
    // Read before the events: a page can clear the input in its change handler, which also empties this FileList.
    const names = [...(el.files || [])].map(f => String(f.name || '').slice(0, 120));
    el.dispatchEvent(new Event('input', {bubbles: true, composed: true}));
    el.dispatchEvent(new Event('change', {bubbles: true, composed: true}));
    return {uploaded: names.length, names: names.slice(0, 10)};
  } finally {
    if (args.stageId) globalThis[stageKey]?.delete(args.stageId);
  }
}

// Render only in the leased top document. The closed shadow tree keeps its copy out of page reads.
export function renderTabOverlay({active, label, point, remove = false}) {
  const key = '__switchboard_tab_overlay_v1__';
  let state = globalThis[key];
  if (remove) {
    state?.dispose();
    return;
  }
  if (window !== top || !['http:', 'https:'].includes(location.protocol) || !document.documentElement) return;

  if (!state) {
    const host = document.createElement('div');
    host.setAttribute('aria-hidden', 'true');
    host.inert = true;
    host.style.cssText = 'all:initial!important;position:fixed!important;inset:0!important;display:block!important;' +
      'z-index:2147483647!important;pointer-events:none!important;contain:strict!important;direction:ltr!important';
    const root = host.attachShadow({mode: 'closed'});
    const css = new CSSStyleSheet();
    css.replaceSync(`
      * { pointer-events: none; box-sizing: border-box; }
      .outline { position: absolute; inset: 0; border: 1px solid rgb(227 118 57 / .88);
        box-shadow: inset 0 0 9px rgb(239 127 51 / .30); }
      .outline.active { border-color: #ff9757; box-shadow: inset 0 0 13px rgb(255 136 55 / .55); }
      .badge { position: absolute; top: 0; left: 50%; transform: translateX(-50%); display: flex;
        align-items: center; justify-content: center; gap: 8px; width: max-content; max-width: 100%;
        min-height: 30px; padding: 5px 13px; border-radius: 0 0 9px 9px;
        background: #a34724; color: #fff; box-shadow: 0 5px 8px rgb(156 63 29 / .27);
        font: 600 12px/1.2 system-ui; text-align: center; }
      .badge::before { content: ""; flex: 0 0 7px; height: 7px; border: 1px solid currentColor;
        border-radius: 2px; transform: rotate(45deg); }
      .active + .badge { background: #ae411a; }
      .active + .badge::before { background: currentColor; }
      svg { position: absolute; width: 21px; height: 25px; overflow: visible;
        filter: drop-shadow(0 1px 2px #29170e); }
    `);
    root.adoptedStyleSheets = [css];
    const outline = document.createElement('div');
    outline.className = 'outline';
    const badge = document.createElement('div');
    badge.className = 'badge';
    const svgNamespace = 'http://www.w3.org/2000/svg';
    const cursor = document.createElementNS(svgNamespace, 'svg');
    cursor.setAttribute('viewBox', '0 0 21 25');
    const arrow = document.createElementNS(svgNamespace, 'path');
    arrow.setAttribute('d', 'M0 0L18 12L10 14L7 23Z');
    arrow.setAttribute('fill', '#ff9f5a');
    arrow.setAttribute('stroke', '#fff6ef');
    arrow.setAttribute('stroke-width', '1.5');
    arrow.setAttribute('stroke-linejoin', 'round');
    cursor.append(arrow);
    root.append(outline, badge, cursor);
    const checkExpiry = () => { if (Date.now() >= state.expires) state.dispose(); };
    const dispose = () => {
      clearTimeout(state.expiryTimer);
      clearTimeout(state.pointerTimer);
      document.removeEventListener('visibilitychange', checkExpiry);
      window.removeEventListener('pagehide', dispose);
      host.remove();
      delete globalThis[key];
    };
    state = globalThis[key] = {host, outline, badge, cursor, dispose};
    document.addEventListener('visibilitychange', checkExpiry);
    window.addEventListener('pagehide', dispose, {once: true});
  }
  if (!state.host.isConnected) document.documentElement.append(state.host);
  state.outline.classList.toggle('active', active);
  if (state.badge.textContent !== label) state.badge.textContent = label;
  clearTimeout(state.expiryTimer);
  state.expires = Date.now() + 18000;
  state.expiryTimer = setTimeout(state.dispose, 18000);

  // CDP sends CSS pixels in the main viewport. Render only a fresh point in that same document.
  clearTimeout(state.pointerTimer);
  state.cursor.style.display = 'none';
  if (point && point.expires > Date.now() && globalThis.__switchboard_page_v1__?.token === point.documentToken &&
      point.x >= 0 && point.y >= 0 && point.x < innerWidth && point.y < innerHeight &&
      (!visualViewport || (visualViewport.scale === 1 && visualViewport.offsetLeft === 0 && visualViewport.offsetTop === 0))) {
    const rect = state.host.getBoundingClientRect();
    if (rect.left !== 0 || rect.top !== 0 || rect.width !== document.documentElement.clientWidth ||
        rect.height !== document.documentElement.clientHeight) return;
    state.cursor.style.left = point.x + 'px';
    state.cursor.style.top = point.y + 'px';
    state.cursor.style.display = 'block';
    state.pointerTimer = setTimeout(() => { state.cursor.style.display = 'none'; }, point.expires - Date.now());
  }
}
