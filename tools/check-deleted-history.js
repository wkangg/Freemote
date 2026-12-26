// bun tools/check-deleted-history.js
import assert from 'node:assert/strict';
import React from 'react@19.1.1';
import {act, create} from 'react-test-renderer@19.1.1';

const patch = await Bun.file(new URL('../src/Emotes/FMReactNativePatch.js', import.meta.url)).text();
globalThis.IS_REACT_ACT_ENVIRONMENT = true;
let root;
function test(name, run) {
  run();
  act(() => { root.unmount(); });
  console.log('PASS', name);
}

function chat(keep = true) {
  let api, updates = 0;
  const runtime = {
    freemoteKeepDeletedMessages: keep,
    RN$registerCallableModule(name, factory) { api = factory(); }
  };
  new Function('globalThis', patch)(runtime);
  runtime.__d = factory => factory(null, null, null, null, {});
  const install = exports => runtime.__d((g, r, i, a, module) => { module.exports = exports; });
  install({
    ...React,
    useReducer(...args) {
      // Count dispatches even if React batches them or drops an update after unmount.
      const [state, dispatch] = React.useReducer(...args);
      return [state, React.useCallback(() => { updates++; dispatch(); }, [dispatch])];
    }
  });
  install({get View() { return 'view'; }, get AppRegistry() { return {}; }});
  const rows = {ChatMessageRow: React.memo(({message}) => React.createElement('msg', message))};
  install(rows);
  act(() => { root = create(null); });
  return {
    row(key, id, channelID = '42', deleted = false) {
      return React.createElement(rows.ChatMessageRow, {key, message: {id, deleted, body: 'K1'}, channelID});
    },
    show(...children) { act(() => { root.update(children); }); },
    send(ids) {
      updates = 0;
      act(() => { api.setDeletedHistoryMessages(ids); });
      return updates;
    },
    dimmed() {
      return root.root.findAllByType('view').map(view => view.findByType('msg').props.id);
    },
    beforeEffects(ids, table) {
      function Send() {
        React.useLayoutEffect(() => {
          api.setDeletedHistoryMessages(ids);
          if (table)
            api.setEmotes('42', table);
        }, []);
        return null;
      }
      return React.createElement(Send, {key: 'send'});
    }
  };
}

test('late history only redraws matching rows, once per view', () => {
  const {row, show, send, dimmed} = chat();
  show(...Array.from({length: 150}, (_, i) => row(i, i)), row('second', '7', 'other'));
  assert.equal(send(null), 0);
  assert.equal(send([]), 0);
  assert.equal(send(['missing']), 0);
  assert.equal(send([7, '7', 7]), 2);
  assert.deepEqual(dimmed(), [7, '7']);
  assert.equal(send(['7']), 0);
  assert.equal(send([0]), 1);
  assert.deepEqual(dimmed(), [0, 7, '7']);
});

test('recycled rows follow their new IDs and release subscriptions on unmount', () => {
  const {row, show, send, dimmed} = chat();
  show(row('a', 'old'), row('b', 'new'));
  show(row('a', 'new'), row('b', 'new', 'other'));
  assert.equal(send(['old']), 0);
  show(row('a', 'new', 'other'));
  assert.equal(send(['new']), 1);
  assert.deepEqual(dimmed(), ['new']);
  show(row('a', 'channel-less', null));
  assert.deepEqual(dimmed(), []);
  assert.equal(send(['channel-less']), 1);
  show(row('a', 'last'));
  show();
  assert.equal(send(['last']), 0);
  show(row('a', 'last'));
  assert.deepEqual(dimmed(), ['last']);
});

test('a deletion or reset between render and subscription is picked up', () => {
  const {row, show, send, dimmed, beforeEffects} = chat();
  show(row('a', 'first'), beforeEffects(['first'], {K1: 'one'}));
  assert.deepEqual(dimmed(), ['first']);
  assert.equal(root.root.findByType('msg').props.emotes[0].id, 'one');
  show(row('a', 'second'));
  send(Array.from({length: 5001}, (_, i) => i));
  show(row('a', 'first'), beforeEffects([]));
  assert.deepEqual(dimmed(), []);
});

test('clear only on the next valid batch above 5000, and redraw only changes', () => {
  const {row, show, send, dimmed} = chat();
  send(Array.from({length: 5000}, (_, i) => i));
  show(row('a', 0), row('b', 1), row('c', 5000), row('d', 5001), row('e', -1));
  assert.deepEqual(dimmed(), [0, 1]);
  assert.equal(send([5000]), 1);
  assert.equal(send('dropped'), 0);
  assert.deepEqual(dimmed(), [0, 1, 5000]);
  assert.equal(send([1, 5001, -1]), 4);
  assert.deepEqual(dimmed(), [1, 5001, -1]);
  assert.equal(send(Array.from({length: 100000}, (_, i) => i)), 2);
  assert.deepEqual(dimmed(), [0, 1, 5000, 5001, -1]);
  assert.equal(send([]), 5);
  assert.deepEqual(dimmed(), []);
});

test('live deletions and missing IDs need no history updates', () => {
  const {row, show, send, dimmed} = chat();
  show(row('a', 1, '42', true), row('b', null));
  assert.equal(send([1, 'null']), 0);
  assert.deepEqual(dimmed(), [1]);
});

test('the disabled setting keeps rows unchanged', () => {
  const {row, show, send, dimmed} = chat(false);
  show(row('a', 1));
  assert.equal(send([1]), 0);
  assert.deepEqual(dimmed(), []);
});
