// Guards two things in netdisco-admin.js around a token's ACL.
// nd_token_fields disables and empties the token_acl select of a row whose
// login method is not Permanent Token; a select marked data-nd-held shows a
// name the user holds, and must stay as it is so that it is posted.
// A save answered 409 carries the reason, which is shown in place of the
// general failure text.

const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');

const ROOT = path.join(__dirname, '..', '..');
const adminSource = fs.readFileSync(
  path.join(ROOT, 'share', 'public', 'javascripts', 'netdisco-admin.js'), 'utf8');

class FakeElement {
  constructor(name, row) { this.name = name; this.row = row; }
  getAttribute(attr) { return attr === 'name' ? this.name : null; }
  closest(selector) {
    if (selector === '.nd_adminbutton') return this;
    if (selector === 'tr') return this.row;
    return null;
  }
}

// Loads the script and hands back nd_token_fields, the content pane's click
// listener, and the toasts shown. Every post is answered with `response`.
function loadAdmin(response) {
  const toasts = [];
  let contentClick;
  const content = {
    addEventListener: (name, fn) => { if (name === 'click') contentClick = fn; },
    contains: () => true,
  };
  const documentMock = {
    body: { addEventListener: () => {} },
    addEventListener: () => {},
    getElementById: () => null,
    querySelector: (sel) => (sel === '.content' ? content : null),
  };
  const ndRequest = {
    post: () => Promise.resolve(response),
    fields: () => new URLSearchParams(),
  };
  const ndToast = {
    error: (text) => toasts.push(['error', text]),
    success: (text) => toasts.push(['success', text]),
  };
  const ndPages = {};

  const tokenFields = new Function(
    'document', 'window', 'ndPages', 'Element', 'ndRequest', 'ndToast', 'htmx',
    'bootstrap', 'uri_base', 'nd_active_tab', 'nd_active_target', 'activeForm',
    adminSource + '\nreturn nd_token_fields;',
  )(
    documentMock, {}, ndPages, FakeElement, ndRequest, ndToast, { trigger: () => {} },
    { Popover: function () {} }, '', 'aclmanager', '#aclmanager_pane', null,
  );
  ndPages.admin.ready();

  const click = (button) => contentClick({ target: button, preventDefault: () => {} });
  return { tokenFields, click, toasts };
}

// a row holding only the token_acl select, and the login method select of it
function rowWithAclSelect(method, held) {
  const ips = {
    disabled: false,
    value: 'office',
    hasAttribute: (name) => held && name === 'data-nd-held',
  };
  const row = { querySelector: (sel) => (sel === '.nd_allowed_ips_field' ? ips : null) };
  return { ips, select: { value: method, closest: () => row } };
}

test('tokenFields__password_method_and_no_held_name__disables_and_empties_the_select', () => {
  const { tokenFields } = loadAdmin({ ok: true });
  const { ips, select } = rowWithAclSelect('', false);
  tokenFields(select);
  assert.strictEqual(ips.disabled, true);
  assert.strictEqual(ips.value, '');
});

test('tokenFields__password_method_and_held_name__leaves_the_select', () => {
  const { tokenFields } = loadAdmin({ ok: true });
  const { ips, select } = rowWithAclSelect('', true);
  tokenFields(select);
  assert.strictEqual(ips.disabled, false, 'a disabled select is not posted');
  assert.strictEqual(ips.value, 'office', 'and the held name must be what is posted');
});

test('tokenFields__permanent_token_method__enables_the_select', () => {
  const { tokenFields } = loadAdmin({ ok: true });
  const { ips, select } = rowWithAclSelect('permanent_token', false);
  ips.disabled = true;
  tokenFields(select);
  assert.strictEqual(ips.disabled, false);
  assert.strictEqual(ips.value, 'office');
});

test('adminButton__update_answered_409__shows_the_reason_sent', async () => {
  const { click, toasts } = loadAdmin({
    ok: false, status: 409, text: () => Promise.resolve('Not renamed: the reason'),
  });
  click(new FakeElement('update', {}));
  await new Promise((resolve) => setImmediate(resolve));
  assert.deepStrictEqual(toasts, [['error', 'Not renamed: the reason']]);
});

test('adminButton__update_answered_500__shows_the_general_text', async () => {
  const { click, toasts } = loadAdmin({ ok: false, status: 500 });
  click(new FakeElement('update', {}));
  await new Promise((resolve) => setImmediate(resolve));
  assert.deepStrictEqual(toasts, [['error', 'Failed to update record']]);
});
