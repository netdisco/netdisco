// What Enter does in the two "Find Anything" boxes, in the navbar and on the
// home page. Both search everything, so the suggested device names are an
// offer, not the answer: the names come back for any device whose location,
// address or serial matches too. The first one used to open already picked, so
// typing a site's name or a subnet and pressing Enter replaced it with the name
// of some device there, and a second Enter opened that device.
//
// The fields' attributes are read from the shipped templates, and the shipped
// script runs against just enough of a document to hear its events. CI has no
// DOM, so a real browser is still the check for focus, composition and layout.
const test = require('node:test');
const assert = require('node:assert');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');

const ROOT = path.join(__dirname, '..', '..');
const read = (...parts) => fs.readFileSync(path.join(ROOT, ...parts), 'utf8');
const source = read('share', 'public', 'javascripts', 'netdisco-typeahead.js');

const BOXES = [
  { name: 'navbar', id: 'nq', template: ['share', 'views', 'layouts', 'main.tt'] },
  { name: 'home page', id: 'nqbody', template: ['share', 'views', 'index.tt'] },
];

// The data-nd-typeahead attributes of the input with this id.
function typeaheadAttributes(template, id) {
  const tag = (read(...template).match(/<input\b[^>]*>/g) || [])
    .find((input) => input.includes(`id="${id}"`));
  assert.ok(tag, `no input with id ${id} in ${template.join('/')}`);
  const attrs = {};
  for (const [, name, value] of tag.matchAll(/(data-nd-typeahead[\w-]*)(?:="([^"]*)")?/g)) {
    attrs[name] = value || '';
  }
  assert.ok(attrs['data-nd-typeahead'], `${id} asks for no suggestions`);
  return attrs;
}

function fakeElement(attrs = {}) {
  return {
    attrs: { ...attrs },
    style: {},
    dataset: {},
    children: [],
    hidden: false,
    classList: { add() {} },
    get firstChild() { return this.children[0]; },
    getAttribute(name) { return name in this.attrs ? this.attrs[name] : null; },
    hasAttribute(name) { return name in this.attrs; },
    setAttribute(name, value) { this.attrs[name] = value; },
    removeAttribute(name) { delete this.attrs[name]; },
    appendChild(child) { this.children.push(child); return child; },
    removeChild(child) { this.children.splice(this.children.indexOf(child), 1); },
    addEventListener() {},
    dispatchEvent() { return true; },
    getBoundingClientRect() { return { left: 0, bottom: 0, width: 0 }; },
  };
}

// Types into a field carrying these attributes and waits for the suggestions.
async function typeInto(attrs, text, suggestions) {
  const listeners = {};
  const document = {
    body: fakeElement(),
    createElement: () => Object.assign(fakeElement(), { ownerDocument: document }),
    createTextNode: (value) => ({ textContent: value }),
    addEventListener: (type, fn) => { (listeners[type] = listeners[type] || []).push(fn); },
  };
  const window = { scrollX: 0, scrollY: 0, addEventListener() {} };
  vm.runInNewContext(source, {
    window,
    document,
    URLSearchParams,
    Event: class { constructor(type) { this.type = type; } },
    uri_base: '',
    ndRequest: { get: async () => ({ ok: true, json: async () => suggestions }) },
    setTimeout: (fn) => { fn(); return 1; },
    clearTimeout() {},
  });

  const field = fakeElement(attrs);
  field.value = text;
  field.closest = () => field;
  const fire = (type, init = {}) => {
    const event = {
      type,
      target: field,
      defaultPrevented: false,
      preventDefault() { this.defaultPrevented = true; },
      ...init,
    };
    (listeners[type] || []).forEach((fn) => fn(event));
    return event;
  };
  fire('input');
  await new Promise((resolve) => setImmediate(resolve));
  assert.equal(field.getAttribute('aria-expanded'), 'true', 'the suggestions did not open');
  return { field, press: (key) => fire('keydown', { key }) };
}

const DEVICES = ['switch1.example.com', 'switch2.example.com'];

for (const box of BOXES) {
  for (const typed of ['riverside', '192.0.2.0/24']) {
    test(`${box.name}__Enter_after_typing_${typed}__searches_for_what_was_typed`, async () => {
      const { field, press } = await typeInto(typeaheadAttributes(box.template, box.id), typed, DEVICES);
      assert.equal(field.getAttribute('aria-activedescendant'), null,
        'a suggestion is picked before the person has chosen one');
      const enter = press('Enter');
      assert.equal(field.value, typed, 'Enter replaced the text with a suggestion');
      assert.equal(enter.defaultPrevented, false, 'Enter was kept from submitting the search');
    });
  }

  test(`${box.name}__Enter_on_a_suggestion_reached_with_an_arrow__takes_it`, async () => {
    const { field, press } = await typeInto(typeaheadAttributes(box.template, box.id), 'switch', DEVICES);
    press('ArrowDown');
    const enter = press('Enter');
    assert.equal(field.value, DEVICES[0]);
    assert.equal(enter.defaultPrevented, true, 'choosing a suggestion also submitted the form');
  });
}

// checksitelocal offers -first to sites writing their own fields, so the script
// has to go on honouring it although no shipped field asks for it.
test('aFieldAskingForTheFirstRow__Enter_after_typing__takes_the_first_suggestion', async () => {
  const { field, press } = await typeInto({
    'data-nd-typeahead': '/ajax/data/devicename/typeahead',
    'data-nd-typeahead-first': '',
  }, 'switch', DEVICES);
  const enter = press('Enter');
  assert.equal(field.value, DEVICES[0]);
  assert.equal(enter.defaultPrevented, true);
});
