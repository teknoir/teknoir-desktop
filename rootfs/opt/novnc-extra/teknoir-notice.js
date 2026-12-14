/*
 * The shared-desktop notice and live agent status banner (README "Notice banner").
 *
 * desktop-entrypoint writes /run/desktop/notice.json and the image symlinks it
 * to teknoir-notice.json next to this file, so the page fetches it from the
 * same origin. In shared-desktop mode the desk agent also writes
 * /run/desktop/agent.json, symlinked to teknoir-agent.json, so the page can
 * show when TeknoirBot is acting on the desktop or when privacy pause is on.
 *
 * It is a plain deferred script: no top-level await, no document.write and no
 * globals (everything lives in this IIFE), so noVNC's own start-up is never
 * delayed or blocked, and the VNC canvas keeps keyboard focus. Text is set
 * with textContent, so markup is shown literally. Anything odd about either
 * file (missing, an error, not JSON, no text) means no banner and nothing
 * logged by this script.
 */
(function () {
  "use strict";

  var SOURCE = "teknoir-notice.json";
  var AGENT_SOURCE = "teknoir-agent.json";
  var ID = "teknoir_notice";
  var AGENT_ID = "teknoir_agent_status";
  var BAR_HEIGHT = 24;
  var AGENT_POLL_MS = 2000;

  var room = null;
  var noticeBar = null;
  var agentBar = null;
  var agentLabel = null;
  var lastAgentKey = "";
  var lastLayoutKey = "";

  function updateLayout() {
    var hasNotice = !!(noticeBar && noticeBar.parentNode);
    var hasAgent = !!(agentBar && agentBar.parentNode);
    var layoutKey = (hasNotice ? "1" : "0") + (hasAgent ? "1" : "0");
    if (layoutKey === lastLayoutKey) {
      return;
    }
    lastLayoutKey = layoutKey;
    var offset = (hasNotice ? BAR_HEIGHT : 0) + (hasAgent ? BAR_HEIGHT : 0);

    if (hasNotice) {
      noticeBar.style.top = "0";
    }
    if (hasAgent) {
      agentBar.style.top = (hasNotice ? BAR_HEIGHT : 0) + "px";
    }

    if (offset === 0) {
      if (room && room.parentNode) {
        room.parentNode.removeChild(room);
      }
      room = null;
      return;
    }

    if (!room) {
      room = document.createElement("style");
      document.head.appendChild(room);
    }
    room.textContent =
      "#noVNC_container{position:relative;top:" +
      offset +
      "px;height:calc(100% - " +
      offset +
      "px)}" +
      "#noVNC_status{top:" +
      offset +
      "px}" +
      ".noVNC_center:not(.noVNC_connect_layer){z-index:1}";
  }

  function build(text) {
    var bar = document.createElement("div");
    bar.id = ID;
    bar.setAttribute("role", "status");
    bar.title = text;
    // z-index 99: above noVNC's canvas, control bar (10), transition screen
    // (50) and the connect dialog - which the room rule lifts to 1, above the
    // moved container - but below its status line (#noVNC_status, 100) and
    // fatal-error box (#noVNC_fallback_error, 1000). Text on #141414 is 16.31:1.
    bar.style.cssText =
      "position:fixed;top:0;left:0;right:0;z-index:99;" +
      "box-sizing:border-box;display:flex;align-items:center;" +
      "height:24px;padding:0 0.6em 0 12px;background:#141414;color:#F2F1EE;" +
      "box-shadow:inset 3px 0 0 #F5B02E,inset 0 -1px 0 #2A2A2A;" +
      "font-family:'Hanken Grotesk',system-ui,-apple-system,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;" +
      "font-size:13px;line-height:24px;text-align:left;cursor:default";

    var label = document.createElement("span");
    label.id = ID + "_text";
    label.style.cssText =
      "flex:1 1 auto;overflow:hidden;text-overflow:ellipsis;white-space:nowrap";
    label.textContent = text;
    bar.appendChild(label);

    var close = document.createElement("button");
    close.type = "button";
    close.setAttribute("aria-label", "Hide notice");
    close.setAttribute("tabindex", "-1");
    close.textContent = "\u00d7";
    close.style.cssText =
      "flex:0 0 auto;min-width:0;width:24px;height:24px;margin:0 0 0 0.6em;" +
      "padding:0;border:0;border-radius:0;" +
      "background:transparent;color:#C7C5BF;font-family:inherit;" +
      "font-size:16px;font-weight:normal;line-height:24px;cursor:pointer";
    close.addEventListener("click", function () {
      if (bar.parentNode) {
        bar.parentNode.removeChild(bar);
      }
      noticeBar = null;
      updateLayout();
    });
    bar.addEventListener("mousedown", function (event) {
      event.preventDefault();
    });
    close.addEventListener("mousedown", function (event) {
      event.preventDefault();
    });
    bar.appendChild(close);

    return bar;
  }

  function setAgentBanner(text, edgeColor) {
    var key = text ? edgeColor + "\n" + text : "";
    if (key === lastAgentKey) {
      return;
    }
    if (!text) {
      lastAgentKey = "";
      if (agentBar && agentBar.parentNode) {
        agentBar.parentNode.removeChild(agentBar);
      }
      agentBar = null;
      agentLabel = null;
      updateLayout();
      return;
    }
    if (!document.body) {
      return;
    }
    lastAgentKey = key;
    if (!agentBar) {
      agentBar = document.createElement("div");
      agentBar.id = AGENT_ID;
      agentBar.setAttribute("role", "status");
      agentBar.style.cssText =
        "position:fixed;top:0;left:0;right:0;z-index:99;" +
        "box-sizing:border-box;display:flex;align-items:center;" +
        "height:24px;padding:0 12px;background:#141414;color:#F2F1EE;" +
        "box-shadow:inset 3px 0 0 " +
        edgeColor +
        ",inset 0 -1px 0 #2A2A2A;" +
        "font-family:'Hanken Grotesk',system-ui,-apple-system,'Segoe UI',Roboto,Helvetica,Arial,sans-serif;" +
        "font-size:13px;line-height:24px;text-align:left;cursor:default";
      agentLabel = document.createElement("span");
      agentLabel.id = AGENT_ID + "_text";
      agentLabel.style.cssText =
        "flex:1 1 auto;overflow:hidden;text-overflow:ellipsis;white-space:nowrap";
      agentBar.appendChild(agentLabel);
      agentBar.addEventListener("mousedown", function (event) {
        event.preventDefault();
      });
      document.body.insertBefore(agentBar, document.body.firstChild);
    } else {
      agentBar.style.boxShadow =
        "inset 3px 0 0 " + edgeColor + ",inset 0 -1px 0 #2A2A2A";
    }
    agentBar.title = text;
    agentLabel.textContent = text;
    updateLayout();
  }

  // Set once a notice banner has been shown in this page load, closed or not:
  // no further notice fetches after that.
  var shown = false;

  function show(data) {
    if (!data || typeof data.text !== "string") {
      return;
    }
    var text = data.text.trim();
    if (!text || shown || !document.body || document.getElementById(ID)) {
      return;
    }
    shown = true;
    // Insert inside an animation frame so noVNC's ResizeObserver callback runs
    // first and sees the height delta cleanly.
    var insert = function () {
      noticeBar = build(text);
      document.body.insertBefore(noticeBar, document.body.firstChild);
      updateLayout();
    };
    if (typeof requestAnimationFrame === "function") {
      requestAnimationFrame(insert);
    } else {
      insert();
    }
  }

  function load() {
    if (shown) {
      return;
    }
    var request;
    try {
      request = fetch(SOURCE, { cache: "no-store", credentials: "same-origin" });
    } catch (e) {
      return;
    }
    request
      .then(function (response) {
        if (!response || !response.ok) {
          return null;
        }
        return response.json();
      })
      .then(show)
      .catch(function () {
        // No notice is not an error.
      });
  }

  var agentTimer = null;
  var agentUnavailable = false;
  var agentInFlight = false;
  var agentPollGen = 0;

  function stopAgentPoll() {
    agentPollGen += 1;
    agentInFlight = false;
    if (agentTimer !== null && typeof clearInterval === "function") {
      clearInterval(agentTimer);
    }
    agentTimer = null;
  }

  function applyAgentStatus(data) {
    if (!data || typeof data !== "object") {
      setAgentBanner("", "#3B61BF");
      return;
    }
    if (data.paused === true) {
      setAgentBanner(
        "Privacy pause is on \u2014 TeknoirBot cannot see or use this desktop.",
        "#F5B02E"
      );
      return;
    }
    if (data.acting === true) {
      var detail = typeof data.label === "string" ? data.label.trim() : "";
      var msg = detail
        ? "TeknoirBot is using this desktop (" +
          detail +
          "): move the mouse to take over"
        : "TeknoirBot is using this desktop: move the mouse to take over";
      setAgentBanner(msg, "#3B61BF");
      return;
    }
    setAgentBanner("", "#3B61BF");
  }

  function pollAgent() {
    if (agentUnavailable || agentInFlight) {
      return;
    }
    var gen = agentPollGen;
    var request;
    try {
      agentInFlight = true;
      request = fetch(AGENT_SOURCE, {
        cache: "no-store",
        credentials: "same-origin",
      });
    } catch (e) {
      agentInFlight = false;
      return;
    }
    request
      .then(function (response) {
        if (gen !== agentPollGen) {
          return null;
        }
        if (!response) {
          return null;
        }
        if (response.status === 404) {
          agentUnavailable = true;
          stopAgentPoll();
          setAgentBanner("", "#3B61BF");
          return null;
        }
        if (!response.ok) {
          return null;
        }
        return response.json();
      })
      .then(function (data) {
        if (gen !== agentPollGen) {
          return;
        }
        if (data !== null) {
          applyAgentStatus(data);
        }
      })
      .catch(function () {
        // Ignore transient poll errors while connected.
      })
      .then(function () {
        if (gen === agentPollGen) {
          agentInFlight = false;
        }
      });
  }

  function startAgentPoll() {
    if (agentUnavailable || typeof setInterval !== "function") {
      return;
    }
    if (agentTimer !== null) {
      return;
    }
    pollAgent();
    agentTimer = setInterval(pollAgent, AGENT_POLL_MS);
  }

  load();

  var root = document.documentElement;
  if (root && root.classList && typeof MutationObserver === "function") {
    var connected = root.classList.contains("noVNC_connected");
    if (connected) {
      startAgentPoll();
    }
    new MutationObserver(function () {
      var now = root.classList.contains("noVNC_connected");
      if (now && !connected) {
        load();
        agentUnavailable = false;
        startAgentPoll();
      } else if (!now && connected) {
        stopAgentPoll();
        setAgentBanner("", "#3B61BF");
      }
      connected = now;
    }).observe(root, { attributes: true, attributeFilter: ["class"] });
  }
})();
