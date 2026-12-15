defmodule WallabyLightpanda.JS do
  @moduledoc false
  # JavaScript function declarations run through `Runtime.callFunctionOn`.
  #
  # Every element function is called with `this` bound to the element and
  # throws `@stale` when the element is no longer attached to its document,
  # which the driver maps to `{:error, :stale_reference}`.

  @stale "__wallaby_lightpanda_stale__"
  @invalid_selector "__wallaby_lightpanda_invalid_selector__"

  def stale_marker, do: @stale
  def invalid_selector_marker, do: @invalid_selector

  @check_stale """
  if (!this.isConnected) { throw new Error("#{@stale}"); }
  """

  # Visibility, loosely following the Selenium "isDisplayed" atom.
  @displayed_fn """
  function __wallabyDisplayed(el) {
    var tag = el.tagName ? el.tagName.toUpperCase() : "";
    if (tag === "OPTION" || tag === "OPTGROUP") {
      var select = el.closest("select, datalist");
      return select ? __wallabyDisplayed(select) : true;
    }
    if (tag === "INPUT" && (el.type || "").toLowerCase() === "hidden") { return false; }
    if (tag === "NOSCRIPT" || tag === "SCRIPT" || tag === "STYLE" || tag === "TEMPLATE") { return false; }
    if (el.closest && el.closest("head")) { return false; }
    if (el.hidden) { return false; }
    if (el.getBoundingClientRect) {
      var box = el.getBoundingClientRect();
      var sx = window.scrollX || 0, sy = window.scrollY || 0;
      if (box.bottom + sy <= 0 || box.right + sx <= 0) {
        if (box.width > 0 || box.height > 0) { return false; }
      }
    }
    var style = window.getComputedStyle ? window.getComputedStyle(el) : null;
    if (style) {
      if (style.visibility === "hidden" || style.visibility === "collapse") { return false; }
    }
    for (var node = el; node && node.nodeType === 1; node = node.parentElement) {
      if (node.hidden && node !== document.documentElement) { return false; }
      var s = window.getComputedStyle ? window.getComputedStyle(node) : null;
      if (s) {
        if (s.display === "none") { return false; }
        if (s.opacity !== undefined && s.opacity !== "" && Number(s.opacity) === 0) { return false; }
      }
      if (node.tagName && node.tagName.toUpperCase() === "DETAILS" && node !== el && !node.open) {
        var summary = el.closest("summary");
        if (!summary || summary.parentElement !== node) { return false; }
      }
    }
    return true;
  }
  """

  def displayed_fn, do: @displayed_fn

  @doc "Finds elements below `this` (a document or an element)."
  def find_elements do
    """
    function(using, selector) {
      var root = this;
      if (root.nodeType === 1 && !root.isConnected) { throw new Error("#{@stale}"); }
      var result = [];
      try {
        if (using === "css") {
          var nodes = root.querySelectorAll(selector);
          for (var i = 0; i < nodes.length; i++) { result.push(nodes[i]); }
        } else {
          var doc = root.nodeType === 9 ? root : root.ownerDocument;
          var snapshot = doc.evaluate(selector, root, null, 7, null);
          for (var j = 0; j < snapshot.snapshotLength; j++) {
            var n = snapshot.snapshotItem(j);
            if (n && n.nodeType === 1) { result.push(n); }
          }
        }
      } catch (e) {
        throw new Error("#{@invalid_selector}: " + e.message);
      }
      return result;
    }
    """
  end

  def displayed do
    """
    function() {
      #{@check_stale}
      #{@displayed_fn}
      return __wallabyDisplayed(this);
    }
    """
  end

  def text do
    """
    function() {
      #{@check_stale}
      #{@displayed_fn}
      if (!__wallabyDisplayed(this)) { return ""; }
      var text = this.innerText;
      if (text === undefined || text === null) { text = this.textContent || ""; }
      return text
        .replace(/\\u00a0/g, " ")
        .split("\\n")
        .map(function(line) { return line.replace(/[ \\t\\r\\f\\v]+/g, " ").trim(); })
        .filter(function(line) { return line.length > 0; })
        .join("\\n");
    }
    """
  end

  # Properties first (live state such as `value`, `checked`, `outerHTML`),
  # then HTML attributes, mirroring Selenium's getAttribute.
  def attribute do
    """
    function(name) {
      #{@check_stale}
      var lower = name.toLowerCase();
      var booleans = ["async","autofocus","autoplay","checked","compact","complete","controls",
        "declare","defaultchecked","defaultselected","defer","disabled","draggable","ended",
        "formnovalidate","hidden","indeterminate","iscontenteditable","ismap","itemscope","loop",
        "multiple","muted","nohref","noresize","noshade","novalidate","nowrap","open","paused",
        "pubdate","readonly","required","reversed","scoped","seamless","seeking","selected",
        "spellcheck","truespeed","willvalidate"];
      if (lower === "style") {
        return this.getAttribute("style");
      }
      if (lower === "class") {
        return this.getAttribute("class");
      }
      if (booleans.indexOf(lower) !== -1) {
        var prop = this[name];
        if (prop === undefined) { prop = this.hasAttribute(name); }
        return prop ? "true" : null;
      }
      var value = this[name];
      if (value === undefined && lower === "outerhtml") { value = this.outerHTML; }
      if (value !== undefined && value !== null &&
          (typeof value === "string" || typeof value === "number" || typeof value === "boolean")) {
        return String(value);
      }
      return this.getAttribute(name);
    }
    """
  end

  def select_option do
    """
    function() {
      #{@check_stale}
      var select = this.closest("select");
      if (!select) { this.click(); return true; }
      if (this.disabled || select.disabled) { return false; }
      if (select.multiple) {
        this.selected = !this.selected;
      } else {
        if (this.selected) { return true; }
        this.selected = true;
      }
      select.dispatchEvent(new Event("input", {bubbles: true}));
      select.dispatchEvent(new Event("change", {bubbles: true}));
      return true;
    }
    """
  end

  def selected do
    """
    function() {
      #{@check_stale}
      var tag = this.tagName.toUpperCase();
      if (tag === "OPTION") { return !!this.selected; }
      if (tag === "INPUT") {
        var type = (this.type || "").toLowerCase();
        if (type === "checkbox" || type === "radio") { return !!this.checked; }
      }
      return false;
    }
    """
  end

  def clear do
    """
    function() {
      #{@check_stale}
      if (this.isContentEditable) {
        this.innerHTML = "";
      } else if ("value" in this) {
        if (this.readOnly || this.disabled) { return "not_interactable"; }
        if (this.value === "") { return "ok"; }
        this.focus && this.focus();
        this.value = "";
        this.dispatchEvent(new Event("input", {bubbles: true}));
        this.dispatchEvent(new Event("change", {bubbles: true}));
      }
      return "ok";
    }
    """
  end

  # Focuses the element and moves the caret to the end of its value.
  def focus do
    """
    function() {
      #{@check_stale}
      if (document.activeElement !== this && this.focus) { this.focus(); }
      try {
        if (typeof this.value === "string" && this.setSelectionRange) {
          var len = this.value.length;
          this.setSelectionRange(len, len);
        }
      } catch (e) {}
      return true;
    }
    """
  end

  def input_type do
    """
    function() {
      #{@check_stale}
      var tag = this.tagName.toUpperCase();
      return tag === "INPUT" ? (this.type || "text").toLowerCase() : tag.toLowerCase();
    }
    """
  end

  def rect do
    """
    function() {
      #{@check_stale}
      if (this.scrollIntoView) { try { this.scrollIntoView({block: "center", inline: "center"}); } catch (e) {} }
      var r = this.getBoundingClientRect();
      return {x: r.left, y: r.top, width: r.width, height: r.height};
    }
    """
  end

  # Returns the element itself (used to check staleness and to resolve
  # objects).
  def identity do
    """
    function() {
      #{@check_stale}
      return this;
    }
    """
  end

  def content_document do
    """
    function() {
      #{@check_stale}
      var doc = this.contentDocument;
      if (!doc) { throw new Error("no such frame"); }
      return doc;
    }
    """
  end

  @popup_binding "__wallabyLightpandaOpen"

  def popup_binding, do: @popup_binding

  @doc """
  Injected into every page. Lightpanda does not expose popups over CDP, so
  `window.open` and links with a `target` are reported to the driver, which
  opens them as new pages.
  """
  def popup_shim do
    """
    (function() {
      if (window.__wallabyLightpandaPopups) { return; }
      window.__wallabyLightpandaPopups = true;
      var report = function(url, name) {
        var binding = window["#{@popup_binding}"];
        if (typeof binding !== "function") { return false; }
        var href = url || "about:blank";
        try { href = new URL(href, document.baseURI).href; } catch (e) {}
        binding(JSON.stringify({url: href, name: name || ""}));
        return true;
      };
      var sameContext = function(target) {
        var t = (target || "").toLowerCase();
        return t === "" || t === "_self" || t === "_parent" || t === "_top";
      };
      var originalOpen = window.open;
      window.open = function(url, target, features) {
        if (sameContext(target) && target !== undefined && target !== "") {
          return originalOpen.apply(window, arguments);
        }
        report(url, target);
        return null;
      };
      document.addEventListener("click", function(event) {
        if (event.defaultPrevented) { return; }
        var link = event.target && event.target.closest && event.target.closest("a[href][target]");
        if (!link || sameContext(link.getAttribute("target"))) { return; }
        if (report(link.href, link.getAttribute("target"))) { event.preventDefault(); }
      }, false);
    })();
    """
  end

  # Both wrappers are called on a document, with the script source as the
  # first argument. The script is compiled with that document's own
  # `Function`, so its globals (`document`, `window`) are the focused
  # frame's, not the top page's.

  @doc "Runs a synchronous Wallaby script with `arguments`."
  def execute do
    """
    function(script) {
      var args = Array.prototype.slice.call(arguments, 1);
      var win = (this && this.defaultView) || window;
      return new win.Function(script).apply(win, args);
    }
    """
  end

  @doc "Runs an asynchronous Wallaby script; the last argument is the callback."
  def execute_async do
    """
    function(script) {
      var args = Array.prototype.slice.call(arguments, 1);
      var win = (this && this.defaultView) || window;
      var fn = new win.Function(script);
      return new Promise(function(resolve, reject) {
        args.push(resolve);
        try {
          fn.apply(win, args);
        } catch (e) {
          reject(e);
        }
      });
    }
    """
  end
end
