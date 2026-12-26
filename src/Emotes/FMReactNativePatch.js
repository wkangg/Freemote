(function () {
  // Error level, since release builds drop anything lower. Native logs these as its own (see watchForReactNativeReady).
  function log(message) {
    try {
      globalThis.nativeLoggingHook('[Freemote] ' + message, 3);
    } catch (e) {}
  }

  // freemote_<emote ID>_<width per 100 of height>, for an emote that isn't square
  var emoteRatioPattern = /^freemote_[A-Za-z0-9]+_([0-9]+)$/;
  function aspectRatio(emoteID) {
    var match = typeof emoteID === 'string' && emoteRatioPattern.exec(emoteID);
    return match ? Number(match[1]) / 100 : 0;
  }

  function styleHeight(style) {
    if (Array.isArray(style)) {
      // The last numeric height wins, including in nested style arrays.
      for (var i = style.length - 1; i >= 0; i--) {
        var height = styleHeight(style[i]);
        if (height !== undefined)
          return height;
      }
      return undefined;
    }
    return style && typeof style === 'object' && typeof style.height === 'number' ? style.height : undefined;
  }

  // ReactNative: react-native's index, whose exports are getters (View is read when a row needs it)
  var React, ReactNative, patchedEmotePart = false, patchedChatMessageRow = false, loggedError = false;

  // EmotePart draws an emote as an image (chat-emote-<id>) in a box (chat-emote-wrapper-<id>), both a square of the
  // emote's height. Ours get their own width.
  function widen(element, ratio) {
    if (!element || typeof element !== 'object' || !element.props)
      return element;
    var props = element.props, changes = null;
    var testID = typeof props.testID === 'string' ? props.testID : '';
    var height = styleHeight(props.style);
    if (testID.indexOf('chat-emote-') === 0 && height !== undefined)
      changes = {style: [props.style, {width: Math.max(1, Math.round(height * ratio))}]};

    var children = props.children, newChildren = children, changed = false;
    if (Array.isArray(children)) {
      newChildren = children.map(function (child) {
        var newChild = widen(child, ratio);
        changed = changed || newChild !== child;
        return newChild;
      });
    } else {
      newChildren = widen(children, ratio);
      changed = newChildren !== children;
    }
    if (changed) {
      changes = changes || {};
      changes.children = newChildren;
    }
    return changes ? React.cloneElement(element, changes) : element;
  }

  function patchEmotePart(exports) {
    var EmotePart = exports.EmotePart;
    exports.EmotePart = function FreemoteEmotePart(props) {
      // Always called, since it uses hooks
      var element = EmotePart.apply(this, arguments);
      var ratio = aspectRatio(props && props.emoteId);
      if (!ratio)
        return element;
      try {
        return widen(element, ratio);
      } catch (e) {
        if (!loggedError)
          log("Couldn't size a React Native emote: " + e);
        loggedError = true;
        return element;
      }
    };
    log('Patched React Native emote sizes');
  }

  // Messages that came in before their channel's emotes loaded are drawn without them, so native sends each channel's
  // emote names here as they load (see sendEmoteTable in Tweak.x), and chat rows add the ones their message is missing.
  var emoteTables = new Map(); // channel ID -> names and messages matched against them
  var tableListeners = new Map(); // channel ID -> Set(listener)
  var loggedMissingTable = false;

  function setEmotes(channelID, names) {
    channelID = String(channelID);
    var table = emoteTables.get(channelID);
    if (!table)
      emoteTables.set(channelID, table = {messages: new WeakMap(), version: 0});
    // Native sends a fresh dictionary for every loaded channel, even ones with no rows on screen.
    table.names = names;
    table.ids = null;
    table.version++;
    var listeners = tableListeners.get(channelID);
    if (listeners)
      listeners.forEach(function (listener) {
        listener(table);
      });
  }

  // Build once on first use. Looking up arbitrary chat words as object keys interns them in Hermes.
  function emoteIDs(names) {
    var ids = new Map(), keys = Object.keys(names || {});
    for (var i = 0; i < keys.length; i++) {
      var name = keys[i], id = names[name];
      if (typeof id === 'string')
        ids.set(name, id);
    }
    return ids;
  }

  // Same as isInvisibleCharacter in FMEmoteMatching.m: these at either end of a word don't keep it from matching
  function isInvisible(c) {
    return c < 0x20 || (c >= 0x7F && c <= 0x9F) || c === 0xA0 || c === 0xAD || c === 0x034F || c === 0x115F || c === 0x1160 || c === 0x1680 || c === 0x180E
      || (c >= 0x2000 && c <= 0x200F) || c === 0x2028 || c === 0x2029 || c === 0x202F || (c >= 0x205F && c <= 0x2064)
      || c === 0x2800 || c === 0x3000 || c === 0x3164 || (c >= 0xFE00 && c <= 0xFE0F) || c === 0xFEFF || (c >= 0xE0000 && c <= 0xE007F);
  }

  function wordAt(chars, start, end) {
    var word = chars.slice(start, end);
    return typeof word === 'string' ? word : word.join('');
  }

  // A message's emotes are {id, start, end} in code points of its body, end included, like the IRC emotes tag.
  // Returns ours in words they don't cover yet.
  function matchingEmotes(body, emotes, table) {
    // String offsets already count code points unless the body contains a surrogate pair.
    var chars = /[\uD800-\uDBFF]/.test(body) ? Array.from(body) : body;
    var taken = [], added = [];
    if (emotes) {
      emotes.forEach(function (emote) {
        if (emote && typeof emote.start === 'number' && typeof emote.end === 'number')
          for (var i = Math.max(0, emote.start); i <= emote.end && i < chars.length; i++)
            taken[i] = true;
      });
    }
    for (var wordStart = 0; wordStart <= chars.length;) {
      var start = wordStart, end = chars.indexOf(' ', start);
      if (end === -1)
        end = chars.length;
      wordStart = end + 1;
      var id = table.get(wordAt(chars, start, end));
      if (id === undefined) {
        var trimmed = false;
        for (; start < end && isInvisible(chars[start].codePointAt(0)); start++)
          trimmed = true;
        for (; end > start && isInvisible(chars[end - 1].codePointAt(0)); end--)
          trimmed = true;
        if (trimmed && start < end)
          id = table.get(wordAt(chars, start, end));
      }
      if (id === undefined)
        continue;
      var free = true;
      for (var j = start; j < end && free; j++)
        free = !taken[j];
      if (free)
        added.push({id: id, start: start, end: end - 1});
    }
    return added;
  }

  function sameEmote(a, b) {
    return a === b || (a && b && a.id === b.id && a.start === b.start && a.end === b.end);
  }

  // The row gets a shallow copy. Even with the same matches, Twitch may have edited the message in place.
  function sameMessageFields(message, previous) {
    var keys = Object.keys(message), count = 1; // The copy always has emotes.
    for (var i = 0; i < keys.length; i++) {
      var key = keys[i];
      if (key === 'emotes')
        continue;
      if (!Object.prototype.hasOwnProperty.call(previous, key) || previous[key] !== message[key])
        return false;
      count++;
    }
    return count === Object.keys(previous).length;
  }

  function canReuseMessage(message, original, added, cached) {
    var previous = cached.message;
    if (previous === message)
      return !added.length;
    if (!added.length)
      return false;
    var offset = original ? original.length : 0;
    if (offset !== (cached.native ? cached.native.length : 0) || previous.emotes.length !== offset + added.length)
      return false;
    for (var i = 0; i < offset; i++)
      if (original[i] !== previous.emotes[i] || !sameEmote(original[i], cached.native[i]))
        return false;
    for (var i = 0; i < added.length; i++)
      if (!sameEmote(added[i], previous.emotes[offset + i]))
        return false;
    return sameMessageFields(message, previous);
  }

  // Check once per message per table update, reusing the row's message if the same emotes still match.
  function messageWithOurEmotes(message, table) {
    try {
      if (!table || !message || typeof message !== 'object' || typeof message.body !== 'string')
        return message;
      var cached = table.messages.get(message);
      if (cached && cached.version === table.version)
        return cached.message;
      var original = Array.isArray(message.emotes) ? message.emotes : null;
      if (!table.ids) {
        table.ids = emoteIDs(table.names);
        table.names = null;
      }
      var added = matchingEmotes(message.body, original, table.ids);
      if (cached && canReuseMessage(message, original, added, cached)) {
        cached.version = table.version;
        return cached.message;
      }
      var result = message, native = null;
      if (added.length) {
        result = Object.assign(Object.create(Object.getPrototypeOf(message)), message);
        result.emotes = original ? original.concat(added) : added;
        // concat retains native emote references, so remember their values too.
        if (original && original.length)
          native = original.map(function (e) { return e && {id: e.id, start: e.start, end: e.end}; });
      }
      table.messages.set(message, {version: table.version, message: result, native: native});
      return result;
    } catch (e) {
      if (!loggedError)
        log("Couldn't add emotes to a React Native chat row: " + e);
      loggedError = true;
      return message;
    }
  }

  // A message deleted by a moderator (CLEARMSG, or a timeout or ban of its sender) gets deleted: true, and the row
  // draws 'message deleted by a moderator.' instead of it. It's kept and dimmed instead, like Chatterino and 7TV.
  // A moderator's DETAILED view (deleted with a modActionType) already shows it, struck through, so that's only dimmed.
  // Native sets freemoteKeepDeletedMessages from Freemote's settings.
  var loggedDeleted = false, loggedNoView = false;

  // Messages in the chat history that were deleted before you opened chat. Native leaves them in the history as
  // ordinary messages (the chat drops the ones marked deleted) and sends their IDs here, so their rows are dimmed too.
  var deletedHistoryIDs = new Set();
  function setDeletedHistoryMessages(ids) {
    if (!Array.isArray(ids))
      return;
    var previousSize = deletedHistoryIDs.size, reset = previousSize > 5000;
    if (reset)
      deletedHistoryIDs.clear();
    ids.forEach(function (id) {
      deletedHistoryIDs.add(String(id));
    });
    if (!reset && previousSize === deletedHistoryIDs.size)
      return;
    // Rows that were drawn first, including ones that may need undimming after a clear
    tableListeners.forEach(function (listeners) {
      listeners.forEach(function (listener) {
        listener();
      });
    });
  }
  function deletedRowView() {
    var View = ReactNative && ReactNative.View;
    if (!View && !loggedNoView) {
      loggedNoView = true;
      log("No React Native View, deleted messages stay deleted");
    }
    return View;
  }

  function keptMessage(message) {
    if (message.modActionType)
      return message;
    var kept = Object.assign(Object.create(Object.getPrototypeOf(message)), message);
    kept.deleted = false;
    // At the end, so emote positions don't move
    var tag = typeof kept.body === 'string' ? removalTag(kept) : null;
    if (tag)
      kept.body = kept.body + ' ' + tag;
    return kept;
  }

  // ChatMessageRow is React.memo(ChatMessageRowComponent), with props {message: {body, emotes, ...}, channelID, ...}
  function patchChatMessageRow(exports) {
    var ChatMessageRow = exports.ChatMessageRow;
    function FreemoteChatMessageRow(props) {
      var channelID = props && props.channelID != null ? String(props.channelID) : null;
      var table = channelID ? emoteTables.get(channelID) : undefined;
      var version = table && table.version;
      var message = props && props.message, matched = messageWithOurEmotes(message, table);
      var forceUpdate = React.useReducer(function (n) {
        return n + 1;
      }, 0)[1];
      if (!table && emoteTables.size && !loggedMissingTable) {
        loggedMissingTable = true;
        log('Chat row for channel ' + channelID + " has no emote table (have " + Array.from(emoteTables.keys()).join(', ') + ')');
      }
      var newMessage = matched, DeletedView = null, historyID = null, deletedInHistory = false;
      try {
        var keepDeleted = newMessage && typeof newMessage === 'object' && globalThis.freemoteKeepDeletedMessages !== false;
        if (keepDeleted && !newMessage.deleted && newMessage.id != null) {
          historyID = String(newMessage.id);
          deletedInHistory = deletedHistoryIDs.has(historyID);
        }
        if (keepDeleted && (newMessage.deleted || deletedInHistory) && (DeletedView = deletedRowView())) {
          if (newMessage.deleted)
            newMessage = keptMessage(newMessage);
          if (!loggedDeleted)
            log('Kept a deleted message');
          loggedDeleted = true;
        }
      } catch (e) {
        DeletedView = null;
        if (!loggedError)
          log("Couldn't keep a deleted React Native chat message: " + e);
        loggedError = true;
      }

      React.useEffect(function () {
        if (!channelID && historyID === null)
          return undefined;
        var listeners = tableListeners.get(channelID);
        if (!listeners)
          tableListeners.set(channelID, listeners = new Set());
        function update(nextTable) {
          // History notifications have no table. Remember changes even before React flushes the update.
          if (historyID !== null && deletedHistoryIDs.has(historyID) !== deletedInHistory) {
            deletedInHistory = !deletedInHistory;
            forceUpdate();
          } else if (nextTable && messageWithOurEmotes(message, nextTable) !== matched)
            forceUpdate();
        }
        listeners.add(update);
        // History or the table may have changed between drawing the row and subscribing.
        var latest = emoteTables.get(channelID);
        update(latest && latest.version !== version ? latest : undefined);
        return function () {
          listeners.delete(update);
          if (!listeners.size)
            tableListeners.delete(channelID);
        };
      }, [channelID, message, matched, historyID]);

      var row = React.createElement(ChatMessageRow, newMessage === message ? props : Object.assign({}, props, {message: newMessage}));
      return DeletedView ? React.createElement(DeletedView, {style: {opacity: 0.45}, testID: 'freemote-deleted-message'}, row) : row;
    }
    exports.ChatMessageRow = React.memo(FreemoteChatMessageRow);
    log('Patched React Native chat rows');
  }

  // A /clear (CLEARCHAT without a user) gets the chat store to empty its lines, unless you're a moderator, and then add
  // Twitch's 'chat cleared' line. While the store handles one, the set call that empties the lines is left out, so chat
  // stays like it does for moderators, and Twitch's line is still added. The store gets these events through
  // LibraryTmiClient's onModeration, and its set from zustand's createStore.
  var patchedTmiClient = false, patchedStore = false, handlingClear = false, loggedClear = false;

  // Timeouts and bans by login, and messages deleted one at a time, so a kept message can say why it was removed
  var removals = new Map(), deletedIDs = new Set();

  function noteRemoval(event) {
    if (event.kind === 'delete' && event.targetMsgId) {
      if (deletedIDs.size > 5000)
        deletedIDs.clear();
      deletedIDs.add(String(event.targetMsgId));
    } else if ((event.kind === 'timeout' || event.kind === 'ban') && event.userLogin) {
      if (removals.size > 5000)
        removals.clear();
      // The server's time, like the messages' tmiSentTs, so the phone's clock doesn't matter
      removals.set(String(event.userLogin).toLowerCase(), {kind: event.kind, durationSeconds: Number(event.durationSeconds), at: Number(event.sentTs) || Date.now()});
    }
  }

  // Same as durationText in Tweak.x: '10 minutes', in the largest unit it's a whole number of
  function durationText(seconds) {
    var units = [[86400, 'day'], [3600, 'hour'], [60, 'minute'], [1, 'second']];
    for (var i = 0; i < units.length; i++) {
      if (seconds % units[i][0] === 0) {
        var count = seconds / units[i][0];
        return count + ' ' + units[i][1] + (count === 1 ? '' : 's');
      }
    }
    return seconds + ' seconds';
  }

  // '(timed out for 10 minutes)' or '(banned)' for a message its sender's timeout or ban removed
  function removalTag(message) {
    if (message.id != null && deletedIDs.has(String(message.id)))
      return null;
    var removal = typeof message.user === 'string' ? removals.get(message.user.toLowerCase()) : undefined;
    if (!removal || (typeof message.tmiSentTs === 'number' && message.tmiSentTs > removal.at + 5000))
      return null;
    if (removal.kind === 'ban')
      return '(banned)';
    return removal.durationSeconds > 0 ? '(timed out for ' + durationText(removal.durationSeconds) + ')' : '(timed out)';
  }

  function patchTmiClient(Client) {
    var onModeration = Client.prototype.onModeration;
    Client.prototype.onModeration = function (listener) {
      if (typeof listener !== 'function')
        return onModeration.apply(this, arguments);
      return onModeration.call(this, function (event) {
        // Before Twitch marks the messages, so their rows have it when they're drawn again
        try {
          if (event)
            noteRemoval(event);
        } catch (e) {}
        if (!event || event.kind !== 'clear' || globalThis.freemoteKeepDeletedMessages === false)
          return listener.apply(this, arguments);
        handlingClear = true;
        try {
          return listener.apply(this, arguments);
        } finally {
          handlingClear = false;
        }
      });
    };
    log('Patched React Native chat clears');
  }

  function setKeepingLines(set) {
    return function (partial) {
      if (!handlingClear || !partial || typeof partial !== 'object' || !Array.isArray(partial.lines) || partial.lines.length)
        return set.apply(this, arguments);
      if (!loggedClear)
        log('Kept chat through a /clear');
      loggedClear = true;
      var kept = Object.assign({}, partial);
      delete kept.lines;
      delete kept.pausedWindow;
      if (!Object.keys(kept).length)
        return undefined;
      var args = Array.prototype.slice.call(arguments);
      args[0] = kept;
      return set.apply(this, args);
    };
  }

  // Recent messages that come in after Twitch's chat history was handed over (see addLateRecentMessages in Tweak.x) go
  // in above the chat's lines through its own prependHistory, made into lines by Twitch's toHistoryLines like its own
  // history. prependHistory leaves out lines the chat already has, only fills it up to its limit and applies deletions,
  // but only runs once per chat (historyLoaded), so while they go in, the store's get says it hasn't.
  var toHistoryLines = null;
  var chatStores = []; // {get, set, prependHistory, adding, channel}, newest last
  var pendingHistory = new Map(); // channel -> {data, at}, for a chat that hasn't put in its own history yet

  function channelKey(channel) {
    return typeof channel === 'string' && channel ? channel.replace(/^#/, '').toLowerCase() : null;
  }

  // From its own history, or else any of its lines
  function storeChannel(store) {
    if (store.channel)
      return store.channel;
    var lines = (store.get() || {}).lines;
    for (var i = 0; Array.isArray(lines) && i < lines.length; i++) {
      var channel = lines[i] && lines[i].line ? channelKey(lines[i].line.channel) : null;
      if (channel)
        return channel;
    }
    return null;
  }

  function addHistoryToStore(store, channel, data) {
    var state = store.get(), count = state.historyMessageCount;
    var before = Array.isArray(state.lines) ? state.lines.length : 0;
    var lines = toHistoryLines(data, channel, false);
    store.adding = true;
    try {
      store.prependHistory(lines);
    } finally {
      store.adding = false;
    }
    var after = store.get().lines, added = Math.max(0, (Array.isArray(after) ? after.length : 0) - before);
    // It counts only the lines it just added
    store.set({historyMessageCount: (typeof count === 'number' ? count : 0) + added});
    log('Added ' + added + ' of ' + (Array.isArray(lines) ? lines.length : 0) + ' late recent messages to the chat history of ' + channel);
  }

  function addHistory(channel, data) {
    try {
      channel = channelKey(channel);
      if (!channel || !data)
        return;
      if (!toHistoryLines) {
        log('No toHistoryLines, late recent messages for ' + channel + ' are left out');
        return;
      }
      for (var i = chatStores.length - 1; i >= 0; i--) {
        var storeKey = storeChannel(chatStores[i]);
        // A newer chat whose channel isn't known yet is likely this one, not an older chat of the same channel
        if (!storeKey)
          break;
        if (storeKey !== channel)
          continue;
        if (chatStores[i].get().historyLoaded) {
          addHistoryToStore(chatStores[i], channel, data);
          return;
        }
        break;
      }
      // Its chat puts in its own history first
      if (pendingHistory.size > 10)
        pendingHistory.clear();
      // A chat with no history and no lines never says its channel, so it doesn't get them
      pendingHistory.set(channel, {data: data, at: Date.now()});
      log('Late recent messages for ' + channel + ' wait for its chat history');
    } catch (e) {
      log("Couldn't add late recent messages: " + e);
    }
  }

  // The chat store, whose state has prependHistory. holder is what its get looks at, and becomes the store.
  function wrapChatStore(state, set, get, holder) {
    var store = holder;
    store.get = get;
    store.set = set;
    store.prependHistory = state.prependHistory;
    store.channel = null;
    state.prependHistory = function (lines) {
      var result = store.prependHistory.apply(this, arguments);
      try {
        var channel = Array.isArray(lines) && lines.length && lines[0] ? channelKey(lines[0].channel) : null;
        if (channel)
          store.channel = channel;
        channel = storeChannel(store);
        var pending = channel && pendingHistory.get(channel);
        if (pending && get().historyLoaded) {
          pendingHistory.delete(channel);
          // Not from an earlier visit to the channel
          if (Date.now() - pending.at < 30000)
            addHistoryToStore(store, channel, pending.data);
          else
            log('Late recent messages for ' + channel + ' waited too long and are left out');
        }
      } catch (e) {
        log("Couldn't add late recent messages: " + e);
      }
      return result;
    };
    chatStores.push(store);
    if (chatStores.length > 8)
      chatStores.shift();
  }

  function patchCreateStore(exports) {
    var createStore = exports.createStore;
    exports.createStore = function (createState) {
      if (typeof createState !== 'function')
        return createStore.apply(this, arguments);
      var args = Array.prototype.slice.call(arguments);
      args[0] = function (set, get) {
        var stateArgs = Array.prototype.slice.call(arguments), holder = {adding: false};
        stateArgs[0] = typeof set === 'function' ? setKeepingLines(set) : set;
        if (typeof get === 'function') {
          stateArgs[1] = function () {
            var current = get.apply(this, arguments);
            return holder.adding && current && typeof current === 'object' ? Object.assign({}, current, {historyLoaded: false}) : current;
          };
        }
        var state = createState.apply(this, stateArgs);
        try {
          if (state && typeof state === 'object' && typeof state.prependHistory === 'function' && typeof set === 'function' && typeof get === 'function')
            wrapChatStore(state, set, get, holder);
        } catch (e) {
          log("Couldn't patch the chat's history: " + e);
        }
        return state;
      };
      return createStore.apply(this, args);
    };
    exports.createStore.freemotePatched = true;
    patchedStore = true;
  }

  // Native calls setEmotes through a callable module. Calling one that isn't registered is a fatal JS error, so native
  // waits for this log line first.
  try {
    if (typeof globalThis.RN$registerCallableModule === 'function') {
      globalThis.RN$registerCallableModule('Freemote', function () {
        return {setEmotes: setEmotes, setDeletedHistoryMessages: setDeletedHistoryMessages, addHistory: addHistory};
      });
      log('Ready for emote tables');
    } else {
      log("Can't take emote tables, messages from before emotes load stay as text");
    }
  } catch (e) {
    log("Couldn't register for emote tables: " + e);
  }

  // Set when patching throws: modules aren't looked at any more
  var gaveUp = false;

  function isPatched() {
    return gaveUp || (patchedEmotePart && patchedChatMessageRow && patchedTmiClient && patchedStore && toHistoryLines);
  }

  function inspectModule(exports) {
    if (!exports || (typeof exports !== 'object' && typeof exports !== 'function'))
      return;
    if (!React && typeof exports.cloneElement === 'function' && typeof exports.createElement === 'function' && typeof exports.useState === 'function')
      React = exports;
    // Looked at without calling the getters, which would require the modules behind them from here
    if (!ReactNative) {
      var appRegistry = Object.getOwnPropertyDescriptor(exports, 'AppRegistry'), view = Object.getOwnPropertyDescriptor(exports, 'View');
      if (appRegistry && typeof appRegistry.get === 'function' && view && typeof view.get === 'function')
        ReactNative = exports;
    }
    if (!patchedEmotePart && typeof exports.EmotePart === 'function' && typeof exports.makeEmoteURL === 'function') {
      patchedEmotePart = true;
      if (React)
        patchEmotePart(exports);
      else
        log("React wasn't loaded before EmotePart, React Native emotes stay square");
    }
    // Not through a getter: a module that re-exports it would require the original from here
    var row = !patchedChatMessageRow && Object.getOwnPropertyDescriptor(exports, 'ChatMessageRow');
    if (row && row.value && typeof row.value === 'object' && typeof row.value.$$typeof === 'symbol' && typeof row.value.type === 'function') {
      patchedChatMessageRow = true;
      if (React)
        patchChatMessageRow(exports);
      else
        log("React wasn't loaded before ChatMessageRow, messages from before emotes load stay as text");
    }
    // zustand's, not redux's (whose argument is a reducer). There can be more than one copy.
    var store = Object.getOwnPropertyDescriptor(exports, 'createStore');
    if (store && typeof store.value === 'function' && !store.value.freemotePatched && store.writable && !Object.getOwnPropertyDescriptor(exports, 'combineReducers'))
      patchCreateStore(exports);
    // Next to useChatHistoryLines, which makes the chat's own history the same way. Not through getters.
    var historyLines = !toHistoryLines && Object.getOwnPropertyDescriptor(exports, 'toHistoryLines');
    var historyHook = historyLines && Object.getOwnPropertyDescriptor(exports, 'useChatHistoryLines');
    if (historyLines && typeof historyLines.value === 'function' && historyHook && typeof historyHook.value === 'function')
      toHistoryLines = historyLines.value;
    var client = !patchedTmiClient && Object.getOwnPropertyDescriptor(exports, 'LibraryTmiClient');
    if (client && typeof client.value === 'function' && client.value.prototype && typeof client.value.prototype.onModeration === 'function') {
      patchedTmiClient = true;
      patchTmiClient(client.value);
    }
  }

  // Each module's factory runs the first time it's required, so the modules are looked at as they're defined
  function wrapFactory(factory) {
    return function (global, require, importDefault, importAll, module) {
      var result = factory.apply(this, arguments);
      if (!isPatched()) {
        try {
          inspectModule(module && module.exports);
        } catch (e) {
          gaveUp = true;
          log("Couldn't patch React Native chat: " + e);
        }
      }
      return result;
    };
  }

  // The bundle sets Metro's define as __d, then defines every module with it
  var define;
  Object.defineProperty(globalThis, '__d', {
    configurable: true,
    get: function () {
      return define;
    },
    set: function (metroDefine) {
      define = typeof metroDefine !== 'function' ? metroDefine : function (factory) {
        if (isPatched() || typeof factory !== 'function')
          return metroDefine.apply(this, arguments);
        var args = Array.prototype.slice.call(arguments);
        args[0] = wrapFactory(factory);
        return metroDefine.apply(this, args);
      };
    }
  });
})();
