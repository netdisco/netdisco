// Guards the Copy button of the API token dialog in netdisco-admin.js. It called
// navigator.clipboard, which browsers leave undefined on a page served over
// plain HTTP, so there it threw and copied nothing. Over HTTPS it said "Copied"
// without waiting to hear whether the browser had allowed it. The token is shown
// once, so an admin who believed it lost the token.

const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');

const ROOT = path.join(__dirname, '..', '..');
const adminSource = fs.readFileSync(
  path.join(ROOT, 'share', 'public', 'javascripts', 'netdisco-admin.js'), 'utf8');

class FakeElement {
  focus() { this.focused = true; }
  closest(selector) { return selector === '#nd_token-copy' ? this : null; }
}

class FakeInput {
  constructor(value) { this.value = value; this.calls = []; }
  focus() { this.calls.push('focus'); }
  select() { this.calls.push('select'); }
}

// Presses Copy with the token "secret" showing. `clipboard` is the page's
// navigator.clipboard, and `command` what execCommand('copy') answers. Gives
// back the button's label, what was copied and how, and the toasts shown.
async function pressCopy({ clipboard, command }) {
  const clicks = [];
  const copies = [];
  const toasts = [];
  const input = new FakeInput('secret');
  const button = new FakeElement();
  button.innerHTML = '<i class="fas fa-copy"></i> Copy';

  const documentMock = {
    body: { addEventListener: () => {} },
    addEventListener: (name, fn) => { if (name === 'click') clicks.push(fn); },
    getElementById: (id) => (id === 'nd_token-value' ? input : null),
    execCommand: (name) => {
      // it copies what is selected, so nothing unless the field is
      const selected = input.calls.join() === 'focus,select';
      if (name === 'copy' && command && selected) copies.push(['command', input.value]);
      return command && selected;
    },
  };
  const navigatorMock = clipboard ? {
    clipboard: {
      writeText: (text) => clipboard().then(() => { copies.push(['clipboard', text]); }),
    },
  } : {};
  const ndToast = { error: (text) => toasts.push(text) };

  new Function(
    'document', 'window', 'navigator', 'ndPages', 'ndToast',
    'Element', 'HTMLElement', 'HTMLInputElement', adminSource,
  )(
    documentMock, {}, navigatorMock, {}, ndToast,
    FakeElement, FakeElement, FakeInput,
  );

  clicks.forEach((fn) => fn({ target: button }));
  const before = button.innerHTML;
  await new Promise((resolve) => setImmediate(resolve));
  return { before, label: button.innerHTML, focused: button.focused, copies, toasts };
}

const allows = () => Promise.resolve();
const refuses = () => Promise.reject(new Error('NotAllowedError'));

test('tokenCopy__https__copies_and_then_says_so', async () => {
  const { before, label, copies, toasts } = await pressCopy({ clipboard: allows, command: true });
  assert.deepStrictEqual(copies, [['clipboard', 'secret']]);
  assert.doesNotMatch(before, /Copied/, 'not until the browser has answered');
  assert.match(label, /Copied/);
  assert.deepStrictEqual(toasts, []);
});

test('tokenCopy__plain_http__copies_the_selected_token', async () => {
  const { label, focused, copies, toasts } = await pressCopy({ clipboard: null, command: true });
  assert.deepStrictEqual(copies, [['command', 'secret']]);
  assert.match(label, /Copied/);
  assert.ok(focused, 'the button keeps the focus');
  assert.deepStrictEqual(toasts, []);
});

test('tokenCopy__clipboard_refused__copies_the_selected_token', async () => {
  const { label, copies, toasts } = await pressCopy({ clipboard: refuses, command: true });
  assert.deepStrictEqual(copies, [['command', 'secret']]);
  assert.match(label, /Copied/);
  assert.deepStrictEqual(toasts, []);
});

for (const [page, clipboard] of [['https', refuses], ['plain_http', null]]) {
  test(`tokenCopy__${page}_and_nothing_may_copy__says_so_and_not_copied`, async () => {
    const { label, copies, toasts } = await pressCopy({ clipboard, command: false });
    assert.deepStrictEqual(copies, []);
    assert.doesNotMatch(label, /Copied/);
    assert.strictEqual(toasts.length, 1);
    assert.match(toasts[0], /Could not copy/);
  });
}
