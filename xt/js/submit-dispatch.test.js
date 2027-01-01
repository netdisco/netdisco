// Guards the handover of the sidebar form submit to htmx.
//
// A tab pane is loaded by submitting its sidebar form, and everything that
// reloads a pane without a person clicking Search does it that way: the tab
// switch, the Ports column and filter controls, the jobqueue countdown, and
// every admin table button. That used to go through an nd_submit() helper
// which built a SubmitEvent by hand. htmx.trigger() replaces it.
//
// Two facts make the substitute work, both read from the vendored htmx.min.js:
// its form listener reads only the event type and the element, never the
// event's class, trust or submitter, and htmx.trigger dispatches a bubbling
// CustomEvent, so the delegated document listener in netdisco.js that updates
// the csv link, the reset link and the sidebar still sees it.
//
// jQuery's .trigger('submit') is not a substitute and is banned below. It runs
// only handlers jQuery itself bound, so htmx's native listener never sees it,
// and it then calls form.submit(), which navigates the whole page. The plain
// .submit() calls left in netdisco.js are deliberate: the navbar search boxes
// really do navigate, and one call binds a handler rather than firing one.
//
// The tab a page opens on is taken from the address bar, so its form is looked
// up by id and handed to htmx.trigger as an element, never as a selector.
//
// A SOURCE ASSERTION, except for the opening tab, whose lookup is run against a
// stand-in document. Whether a submit reaches the pane is a browser question
// and is checked by the Playwright harness; these checks only stop the
// mechanism being reintroduced by an edit that looks harmless.

'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const ROOT = path.join(__dirname, '..', '..');
const JS_DIR = path.join(ROOT, 'share', 'public', 'javascripts');

const ourFiles = fs.readdirSync(JS_DIR).filter((file) => file.startsWith('netdisco'));

test('netdiscoJs__now_htmx_dispatches_the_submit__builds_no_event_by_hand', () => {
  for (const file of ourFiles) {
    const source = fs.readFileSync(path.join(JS_DIR, file), 'utf8');
    assert.ok(!/\bnew SubmitEvent\b/.test(source),
      file + " builds a SubmitEvent by hand; call htmx.trigger(form, 'submit')"
      + ' and let the library dispatch it');
    assert.ok(!/\.trigger\(\s*['"]submit['"]/.test(source),
      file + " calls jQuery's .trigger('submit'), which htmx's native listener"
      + ' never sees and which ends in a full page navigation');
  }
});

// A global, so a site-local template may be calling it. Its removal is
// reported by checksitelocal rather than by anything the browser shows.
test('netdiscoJs__after_the_handover__ships_no_ndSubmit_helper', () => {
  for (const file of ourFiles) {
    assert.ok(!fs.readFileSync(path.join(JS_DIR, file), 'utf8').includes('nd_submit'),
      file + " still names nd_submit; use htmx.trigger('#<tab>_form', 'submit')");
  }
});

// The bans above are satisfied by a file that reloads no pane at all, so both
// files are also checked to still be asking the library for the submit.
test('netdiscoJs__with_the_helper_gone__still_reloads_a_pane_through_htmx_trigger', () => {
  for (const file of ['netdisco.js', 'netdisco-admin.js']) {
    const source = fs.readFileSync(path.join(JS_DIR, file), 'utf8');
    assert.match(source, /htmx\.trigger\([^)]*,\s*['"]submit['"]\)/,
      file + ' reloads a pane by some other means than htmx.trigger');
  }
});

const netdiscoSource = fs.readFileSync(path.join(JS_DIR, 'netdisco.js'), 'utf8');

function extract(name) {
  const from = netdiscoSource.indexOf('function ' + name);
  assert.notEqual(from, -1, 'netdisco.js still defines ' + name);
  let depth = 0;
  for (let j = netdiscoSource.indexOf('{', from); j < netdiscoSource.length; j += 1) {
    if (netdiscoSource[j] === '{') depth += 1;
    if (netdiscoSource[j] === '}') {
      depth -= 1;
      if (depth === 0) return netdiscoSource.slice(from, j + 1);
    }
  }
  throw new Error('unbalanced braces in ' + name);
}

// Opens a page holding one form per id and hands back what was submitted. The
// stand-in document offers no selector lookup, so using one throws.
function openTab(tab, formIds) {
  const forms = new Map(formIds.map((id) => [id, { id }]));
  const submitted = [];
  const loadOpeningTab = new Function('document', 'htmx',
    extract('nd_load_opening_tab') + '; return nd_load_opening_tab;')(
    { getElementById: (id) => forms.get(id) || null },
    { trigger: (target, eventName) => { submitted.push({ target, eventName }); } });
  loadOpeningTab(tab);
  return { submitted, forms };
}

test('openingTab__naming_a_tab_on_the_page__submits_that_tabs_own_form', () => {
  const { submitted, forms } = openTab('ports', ['details_form', 'ports_form']);
  assert.equal(submitted.length, 1);
  assert.equal(submitted[0].target, forms.get('ports_form'),
    'htmx.trigger must be handed the element, not a string to select with');
  assert.equal(submitted[0].eventName, 'submit');
});

test('openingTab__naming_no_tab_on_the_page__submits_nothing', () => {
  for (const tab of ['nosuchtab', 'x,form,y', 'x,.container,y', 'ports_form,x', '*', '"']) {
    assert.deepEqual(openTab(tab, ['details_form', 'ports_form']).submitted, [],
      'a tab of ' + tab + ' must not submit anything');
  }
});

// A ticked box whose click unticks it, as a browser's does.
class TickedBox {
  constructor() { this.checked = true; this.clicks = 0; }
  click() { this.checked = !this.checked; this.clicks += 1; }
}

// Runs the device page's setup against a Ports form with the given fields,
// clicks a port name in the pane, and hands back the form as it was submitted.
function clickPortName(port, fields) {
  class Element {
    closest(selector) { return selector === '.nd_this-port-only' ? this : null; }
  }
  const link = Object.assign(new Element(), { textContent: ' ' + port + ' ' });
  const clicked = [];
  const pane = {
    addEventListener: (type, handler) => clicked.push(handler),
    contains: (element) => element === link,
  };
  const prefer = { setAttribute: (name, value) => { fields.prefer.value = value; } };
  const ids = { 'ports_pane': pane, 'nd_ports-form-prefer-field': prefer };
  const inForm = (selector) => selector.split(', ')
    .map((part) => /^#ports_form input\[name=(\w+)\]$/.exec(part))
    .filter(Boolean).map((match) => fields[match[1]]);
  const document = {
    getElementById: (id) => ids[id] || null,
    querySelector: (selector) => inForm(selector)[0] || null,
    querySelectorAll: inForm,
  };
  const submitted = [];
  new Function('document', 'htmx', 'Element', 'device_form_state', 'form_inputs',
    extract('nd_setup_device_sidebar') + '; nd_setup_device_sidebar();')(
    document,
    { trigger: (target) => { submitted.push({ target, fields: structuredClone(fields) }); } },
    Element, () => {}, []);
  clicked.forEach((handler) => handler({ target: link, preventDefault() {} }));
  return submitted;
}

// The click fills in the filter and submits the form in place of following the
// link. With "Not" still ticked that showed every port but the one clicked.
// The boxes have to be clicked: only that takes their green away.
test('portName__clicked_with_not_and_partial_ticked__submits_that_port_without_them', () => {
  const submitted = clickPortName('Gi1/0/1', {
    f: { value: '' }, prefer: { value: '' }, invert: new TickedBox(), partial: new TickedBox(),
  });
  assert.deepEqual(submitted, [{
    target: '#ports_form',
    fields: {
      f: { value: 'Gi1/0/1' }, prefer: { value: 'port' },
      invert: { checked: false, clicks: 1 }, partial: { checked: false, clicks: 1 },
    },
  }]);
});

test('netdiscoJs__loading_the_opening_tab__goes_through_the_id_lookup', () => {
  const from = netdiscoSource.indexOf('document.body.dataset.ndActiveTab');
  assert.notEqual(from, -1, 'netdisco.js still reads the opening tab from the layout');
  const block = netdiscoSource.slice(from, netdiscoSource.indexOf('// tenant change', from));
  assert.match(block, /nd_load_opening_tab\(active\)/);
  assert.ok(!/htmx\.trigger|querySelector/.test(block),
    'the opening tab is used as a selector again');
});

// Runs the block that loads the opening tab on a stand-in page, and hands back
// the headers of the request it makes and of one made after it. The stand-in
// fires htmx:config:request before the submit returns, as the vendored
// htmx.min.js does for these forms.
function openPage(tab) {
  const from = netdiscoSource.indexOf('var active = document.body.dataset.ndActiveTab');
  const block = netdiscoSource.slice(from, netdiscoSource.indexOf('// tenant change', from));
  const body = Object.assign(new EventTarget(), { dataset: { ndActiveTab: tab } });
  const request = () => {
    const headers = {};
    body.dispatchEvent(Object.assign(new Event('htmx:config:request'),
      { detail: { ctx: { request: { headers } } } }));
    return headers;
  };
  let opening;
  const submit = () => { opening = request(); };
  new Function('document', 'nd_load_opening_tab', block)(
    { body, getElementById: (id) => (id === tab + '_submit' ? { click: submit } : null) },
    submit);
  return { opening, later: request() };
}

// The server cannot tell this submit from a person's any other way, and adding
// a history entry for it traps Back on a report (xt/60-pane-history-header.t).
test('openingTab__submitted_by_the_page_itself__says_so_on_that_request_alone', () => {
  for (const tab of ['portutilization', 'ipinventory', 'subnets']) {
    const { opening, later } = openPage(tab);
    assert.deepEqual(opening, { 'X-Netdisco-Opening-Tab': 'true' }, tab);
    assert.deepEqual(later, {}, tab + ': a later submit is a person\'s');
  }
});
