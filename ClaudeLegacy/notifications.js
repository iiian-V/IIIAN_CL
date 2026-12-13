// Notifications for IIIANCLI.
//
// claude.ai's own notifications arrive by web push (Firebase Cloud Messaging:
// a service worker plus PushManager), which WKWebView does not have. Instead:
//
//  1. Replies are watched on their way in: the /completion response streams
//     server-sent events, and a copy of that stream tells the app when a reply
//     starts and when it ends (with the beginning of its text), so the app can
//     post a local notification while it is in the background.
//  2. window.Notification, missing from WKWebView, is provided and backed by
//     iOS notifications, for the alerts claude.ai raises from the page itself.
//
// Must run before legacy-transpiler.js, which locks window.fetch.
(function () {
  var handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.notify;
  if (!handler || window.__iiianNotifications) return;
  window.__iiianNotifications = true;

  var post = function (message) {
    try {
      handler.postMessage(message);
    } catch (e) {}
  };

  var conversationTitle = function () {
    return String(document.title || '').replace(/\s*[-–|]\s*Claude\s*$/, '').trim();
  };

  // --- 1. Replies -----------------------------------------------------------

  var COMPLETION = /\/api\/organizations\/[^/]+\/chat_conversations\/([^/?#]+)\/(?:retry_)?completion(?:[?#]|$)/;
  var MAX_TEXT = 300;

  // Reads the copy of the event stream to its end.
  var watch = function (stream, conversation) {
    var reader = stream.getReader();
    var decoder = new TextDecoder();
    var buffer = '';
    var text = '';
    var stopped = false;
    var finish = function (error) {
      post({
        event: 'reply-finished',
        conversation: conversation,
        ok: stopped && !error,
        text: text.slice(0, MAX_TEXT),
        title: conversationTitle(),
        error: error ? String(error) : undefined
      });
    };
    var pump = function () {
      return reader.read().then(function (chunk) {
        if (chunk.done) {
          finish();
          return;
        }
        buffer += decoder.decode(chunk.value, { stream: true });
        var lines = buffer.split('\n');
        buffer = lines.pop();
        for (var i = 0; i < lines.length; i++) {
          var line = lines[i];
          if (line.indexOf('data:') !== 0) continue;
          var event;
          try {
            event = JSON.parse(line.slice(5));
          } catch (e) {
            continue;
          }
          if (!event) continue;
          if (event.type === 'content_block_delta' && event.delta &&
              typeof event.delta.text === 'string' && text.length < MAX_TEXT) {
            text += event.delta.text;
          } else if (event.type === 'message_stop') {
            stopped = true;
          }
        }
        return pump();
      });
    };
    pump().catch(finish);
  };

  var nativeFetch = window.fetch;
  if (typeof nativeFetch === 'function') {
    window.fetch = function (input) {
      var url = typeof input === 'string' ? input : (input && input.url) || '';
      var match = COMPLETION.exec(url);
      var request = nativeFetch.apply(this, arguments);
      if (!match) return request;

      var conversation = match[1];
      post({ event: 'reply-started', conversation: conversation });
      return request.then(function (response) {
        try {
          var type = (response.headers && response.headers.get('content-type')) || '';
          if (response.ok && response.body && /event-stream/.test(type) &&
              typeof response.body.tee === 'function') {
            // The page keeps reading `body`; the second branch is ours.
            var branches = response.body.tee();
            Object.defineProperty(response, 'body', { value: branches[0], configurable: true });
            watch(branches[1], conversation);
          } else {
            post({ event: 'reply-finished', conversation: conversation, ok: false, status: response.status });
          }
        } catch (e) {
          post({ event: 'reply-finished', conversation: conversation, ok: false, error: String(e) });
        }
        return response;
      }, function (error) {
        post({ event: 'reply-finished', conversation: conversation, ok: false, error: String(error) });
        throw error;
      });
    };
  }

  // --- 2. window.Notification ----------------------------------------------

  if (typeof window.Notification !== 'function') {
    var permission = window.__iiianNotificationPermission || 'default';
    var waiting = [];
    var shown = {};
    var nextId = 1;

    var IIIANNotification = function (title, options) {
      options = options || {};
      this.title = String(title);
      this.body = options.body ? String(options.body) : '';
      this.tag = options.tag ? String(options.tag) : '';
      this.data = options.data;
      this.icon = options.icon;
      this.onclick = null;
      this.onclose = null;
      this.onerror = null;
      this.onshow = null;
      this._id = nextId++;
      if (permission !== 'granted') return;
      shown[this._id] = this;
      post({ event: 'show', id: this._id, title: this.title, body: this.body, tag: this.tag, path: location.pathname });
    };
    IIIANNotification.prototype.close = function () {
      delete shown[this._id];
      post({ event: 'close', id: this._id });
    };
    IIIANNotification.prototype.addEventListener = function (type, listener) {
      if (type === 'click') this.onclick = listener;
      else if (type === 'close') this.onclose = listener;
    };
    IIIANNotification.prototype.removeEventListener = function () {};
    Object.defineProperty(IIIANNotification, 'permission', {
      get: function () {
        return permission;
      }
    });
    IIIANNotification.maxActions = 0;
    IIIANNotification.requestPermission = function (callback) {
      return new Promise(function (resolve) {
        waiting.push(function (state) {
          if (typeof callback === 'function') callback(state);
          resolve(state);
        });
        post({ event: 'request-permission' });
      });
    };
    window.Notification = IIIANNotification;

    // Called by the app.
    window.__iiianNotificationPermissionChanged = function (state) {
      permission = state;
      waiting.splice(0).forEach(function (resolve) {
        resolve(state);
      });
    };
    window.__iiianNotificationClicked = function (id) {
      var notification = shown[id];
      if (notification && typeof notification.onclick === 'function') {
        try {
          notification.onclick({ type: 'click', target: notification });
        } catch (e) {}
      }
    };
  }
})();
