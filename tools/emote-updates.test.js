// bun test tools/emote-updates.test.js
import {expect, test} from 'bun:test';

const source = await Bun.file(new URL('../src/Emotes/FMReactNativePatch.js', import.meta.url)).text();

// Load the actual patch through its Metro hook. Delay effects until after render so a table can arrive in between.
function chat() {
  let api, current;
  const runtime = {RN$registerCallableModule: (_, factory) => api = factory()};
  new Function('globalThis', source)(runtime);
  runtime.__d = factory => factory(null, null, null, null, {});
  const install = exports => runtime.__d((g, r, i, a, module) => module.exports = exports);
  const memo = type => ({$$typeof: Symbol.for('react.memo'), type});
  install({
    memo, cloneElement() {}, useState() {},
    createElement: (type, props, child) => ({type, props, child}),
    useReducer: () => [0, current.update],
    useEffect(effect, deps) {
      if (!current.deps || deps.some((value, i) => value !== current.deps[i])) {
        current.deps = deps;
        current.effect = effect;
      }
    }
  });
  install({get AppRegistry() {}, get View() { return 'view'; }});
  const rows = {ChatMessageRow: memo(() => {})};
  install(rows);
  function row() {
    const state = {
      updates: 0,
      update: () => state.updates++,
      render(message, channelID = '42', beforeEffects) {
        current = state;
        const element = rows.ChatMessageRow.type({channelID, message});
        beforeEffects?.();
        if (state.effect) {
          state.cleanup?.();
          state.cleanup = state.effect();
          state.effect = null;
        }
        state.dimmed = element.type === 'view';
        return (element.child || element).props.message;
      }
    };
    return state;
  }
  return {...api, row};
}

test('unused tables can be replaced or dropped without indexing, and rows share the first lookup', () => {
  const {row, setEmotes} = chat();
  let reads = 0;
  const names = id => Object.freeze({get K1() { reads++; return id; }});
  setEmotes(42, names('old'));
  setEmotes(43, names('dropped'));
  setEmotes(43, undefined);
  setEmotes(42, names('current'));
  expect(reads).toBe(0);
  const message = {body: 'K1'};
  expect(row().render(message, '43')).toBe(message);
  expect(row().render(message).emotes[0].id).toBe('current');
  expect(row().render({body: 'K1'}).emotes[0].id).toBe('current');
  expect(reads).toBe(1);
});

test('only own enumerable string IDs match, including special keys and distinct Unicode spellings', () => {
  const {row, setEmotes} = chat();
  const names = Object.create({inherited: 'ignore'});
  Object.defineProperty(names, 'hidden', {value: 'ignore'});
  Object.defineProperty(names, '__proto__', {value: 'proto', enumerable: true});
  Object.assign(names, {
    hasOwnProperty: 'own', constructor: 'ctor', 0: 'zero', bad: 123, nil: null, boxed: new String('x'),
    '\u00e9': 'composed', 'e\u0301': 'decomposed', '😀': 'emoji'
  });
  setEmotes(42, Object.freeze(names));
  const body = 'inherited hidden toString bad nil boxed __proto__ hasOwnProperty constructor 0 \u00e9 e\u0301 😀';
  expect(row().render({body}).emotes.map(e => e.id)).toEqual([
    'proto', 'own', 'ctor', 'zero', 'composed', 'decomposed', 'emoji'
  ]);
});

test('only actual matches trigger updates, including the first table, replacements and removals', () => {
  const {row, setEmotes, setDeletedHistoryMessages} = chat();
  const a = row(), b = row(), text = row();
  const first = Object.freeze({id: 'a', body: 'K1'}), second = {body: 'K2'};
  expect(a.render(first)).toBe(first);
  b.render(second);
  text.render({body: 'plain'});
  setEmotes(42, {K1: 'one', K2: 'two'});
  expect([a.updates, b.updates, text.updates]).toEqual([1, 1, 0]);
  const matched = a.render(first);
  b.render(second);
  setEmotes(42, {K1: 'one', K2: 'two', unused: 'three'});
  setEmotes(42, {K1: 'one', K2: 'new'});
  expect([a.updates, b.updates, text.updates]).toEqual([1, 2, 0]);
  expect(a.render(first)).toBe(matched);
  expect(b.render(second).emotes[0].id).toBe('new');
  setEmotes(42, {K2: 'new'});
  expect([a.updates, b.updates, text.updates]).toEqual([2, 2, 0]);
  expect(a.render(first)).toBe(first);
  setDeletedHistoryMessages(['a']);
  expect(a.updates).toBe(3);
});

test('native emotes win and exact matches can replace trimmed ones with the same ID', () => {
  const {row, setEmotes} = chat(), a = row();
  const native = {start: 2, end: 3, id: 'native'};
  const message = {body: '😀 K1 \u200bK2\uFE0F', emotes: [native]};
  setEmotes(42, {K2: 'two'});
  const matched = a.render(message);
  expect(matched.emotes).toEqual([native, {start: 6, end: 7, id: 'two'}]);
  setEmotes(42, {K1: 'one', K2: 'two'});
  expect(a.updates).toBe(0);
  setEmotes(42, {K1: 'one', K2: 'two', '\u200bK2\uFE0F': 'two'});
  expect(a.updates).toBe(1);
  expect(a.render(message).emotes).toEqual([native, {start: 5, end: 8, id: 'two'}]);
  setEmotes(42, {K1: 'one'});
  expect(a.render(message)).toBe(message);
});

test('matching keeps code point offsets across repeated spaces, invisible edges and native overlaps', () => {
  const {row, setEmotes} = chat(), a = row();
  setEmotes(42, {K1: 'one', K2: 'two'});
  for (const prefix of ['é', '😀']) {
    const native = {start: 9, end: 9, id: 'native'};
    const message = {body: prefix + '  \u200bK1\uFE0F K2 K1 ', emotes: [native]};
    expect(a.render(message).emotes).toEqual([
      native, {start: 4, end: 5, id: 'one'}, {start: 11, end: 12, id: 'one'}
    ]);
  }
});

test('recycled rows catch updates between render and subscription and detach on unmount', () => {
  const {row, setEmotes} = chat(), a = row();
  const first = {body: 'K1'}, second = {body: 'K2'};
  a.render(first, '42', () => setEmotes(42, {K2: 'two'}));
  expect(a.updates).toBe(0);
  a.render(second, '42', () => setEmotes(42, {K2: 'new'}));
  expect(a.updates).toBe(1);
  expect(a.render(second).emotes[0].id).toBe('new');
  a.render(second, '43', () => setEmotes(43, {K2: 'other'}));
  expect(a.updates).toBe(2);
  expect(a.render(second, '43').emotes[0].id).toBe('other');
  setEmotes(42, {});
  a.cleanup();
  setEmotes(43, {});
  expect(a.updates).toBe(2);
});

test('a shared message keeps separate channel matches through dropped and restored tables', () => {
  const {row, setEmotes} = chat(), a = row(), b = row();
  const message = {body: 'K1 K1'};
  setEmotes(42, {K1: 'one'});
  setEmotes(43, {K1: 'other'});
  const first = a.render(message), other = b.render(message, '43');
  expect(first.emotes.map(e => e.id)).toEqual(['one', 'one']);
  expect(other.emotes[0].id).toBe('other');
  setEmotes(42, {K1: 'one', K2: 'two'});
  expect(a.render(message)).toBe(first);
  setEmotes(42, undefined);
  expect(a.updates).toBe(1);
  expect(a.render(message)).toBe(message);
  setEmotes(42, {K1: 'one'});
  expect(a.updates).toBe(2);
  // The old subscription sees no change when the match disappears again before effects run.
  expect(a.render(message, '42', () => setEmotes(42, {})).emotes[0].id).toBe('one');
  expect(a.updates).toBe(3);
  expect(a.render(message)).toBe(message);
  expect(b.updates).toBe(0);
  expect(b.render(message, '43')).toBe(other);
});

test('a new table refreshes changed message fields even when the match stays put', () => {
  const {row, setEmotes} = chat(), a = row();
  const message = {body: 'K1 hello', user: 'first', deleted: false};
  const refresh = () => setEmotes(42, {K1: 'one'});
  refresh();
  const first = a.render(message);
  message.body = 'K1 edited';
  refresh();
  expect(a.updates).toBe(1);
  expect(a.render(message).body).toBe('K1 edited');
  expect(first.body).toBe('K1 hello');
  message.deleted = true;
  refresh();
  expect(a.updates).toBe(2);
  expect(a.render(message).deleted).toBe(false);
  expect(a.dimmed).toBe(true);
  message.deleted = false;
  refresh();
  a.render(message);
  expect(a.dimmed).toBe(false);
  message.user = 'second';
  refresh();
  expect(a.render(message).user).toBe('second');
  delete message.user;
  refresh();
  expect(a.render(message)).not.toHaveProperty('user');
  message.badges = [];
  refresh();
  const latest = a.render(message);
  expect(latest).not.toHaveProperty('user');
  expect(latest.badges).toBe(message.badges);
  refresh();
  expect(a.updates).toBe(6);
  expect(a.render(message)).toBe(latest);
});

test('native emotes can change or take over a previously added match', () => {
  const {row, setEmotes} = chat(), a = row();
  const message = {body: 'K1 K2', emotes: [{id: 'native', start: 0, end: 1}]};
  const refresh = () => setEmotes(42, {K1: 'one', K2: 'two'});
  refresh();
  const first = a.render(message);
  message.emotes[0] = {id: 'replacement', start: 0, end: 1};
  refresh();
  expect(a.updates).toBe(1);
  const second = a.render(message);
  expect(second.emotes[0]).toBe(message.emotes[0]);
  expect(first.emotes[0].id).toBe('native');
  message.emotes[0].id = 'edited';
  refresh();
  expect(a.updates).toBe(2);
  expect(a.render(message)).not.toBe(second);
  message.emotes.push({id: 'native2', start: 3, end: 4});
  refresh();
  expect(a.updates).toBe(3);
  expect(a.render(message)).toBe(message);
});

test('rapid changes follow the last table through recycling and stop on unmount', () => {
  const {row, setEmotes} = chat(), a = row(), b = row();
  const first = {body: 'K1'}, second = {body: 'K2'};
  setEmotes(42, {K1: 'one'});
  a.render(first);
  b.render(first);
  setEmotes(42, {});
  setEmotes(42, {K1: 'again'});
  setEmotes(42, {K1: 'last'});
  expect(a.updates).toBeGreaterThan(0);
  expect(b.updates).toBeGreaterThan(0);
  const last = a.render(first);
  expect(last.emotes[0].id).toBe('last');
  expect(b.render(first)).toBe(last);
  a.render(second);
  b.cleanup();
  const counts = [a.updates, b.updates];
  setEmotes(42, {K1: 'different'});
  expect([a.updates, b.updates]).toEqual(counts);
  setEmotes(42, {K2: 'two'});
  expect(a.updates).toBe(counts[0] + 1);
  expect(a.render(second).emotes[0].id).toBe('two');
  a.cleanup();
  setEmotes(42, {});
  expect([a.updates, b.updates]).toEqual([counts[0] + 1, counts[1]]);
});
