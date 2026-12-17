// DOM device. Goose selects the tree, attributes, focus and allowed actions.
// Listeners hold only copied IDs and are retired before changing focus.
export function accessibility(memory, canvas, enqueue, signal) {
  const decoder = new TextDecoder();
  const text = (p, n) => decoder.decode(new Uint8Array(memory().buffer, Number(p), Number(n)).slice());
  let root, captions, bindings, fragment, current, tools = false, replacing = false;
  const elements = new Map();
  function ensureRoot() {
    if (root) return root;
    root = document.createElement('div');
    root.style.cssText = 'position:absolute;inset:0 auto auto 0;width:1px;height:1px;overflow:hidden;clip-path:inset(50%)';
    root.setAttribute('aria-label', 'Game interface');
    document.body.append(root);
    return root;
  }
  signal.addEventListener('abort', () => {
    bindings?.abort();
    root?.remove();
    captions?.remove();
    canvas.style.cursor = '';
  }, {once: true});
  return {
    pen_ui_begin(nextTools) {
      const focused = document.activeElement;
      const restore = tools === !!nextTools && ensureRoot().contains(focused) ? focused.penId : undefined;
      tools = !!nextTools;
      bindings?.abort();
      bindings = new AbortController();
      fragment = document.createDocumentFragment();
      elements.clear();
      return restore ?? -1;
    },
    pen_ui_node(id, parent) {
      current = document.createElement('div');
      current.penId = id;
      current.id = 'pen-ui-' + id;
      (elements.get(parent) ?? fragment).append(current);
      elements.set(id, current);
    },
    pen_ui_attr(k, m, p, n) { current.setAttribute(text(k, m), text(p, n)); },
    pen_ui_listen(p, n, action) {
      const el = current, owner = +tools, name = text(p, n);
      const arrow = name.startsWith('Arrow');
      el.addEventListener(arrow ? 'keydown' : name, event => {
        if (replacing || (arrow && event.key !== name) ||
            !event.target.isConnected || event.target.closest('[inert], [aria-disabled=true]')) return;
        if (arrow) event.preventDefault();
        event.stopPropagation();
        enqueue(11, action, el.penId, owner);
      }, { signal: bindings.signal });
    },
    pen_ui_end(focus) {
      replacing = true;
      // Removing a focused dialog otherwise leaves keys targeting the
      // document body when the console replaces the game's controls.
      const tree = ensureRoot();
      const ownedFocus = tree.contains(document.activeElement);
      tree.replaceChildren(fragment);
      const target = elements.get(focus) ?? (ownedFocus ? canvas : null);
      target?.focus({ preventScroll: true });
      replacing = false;
    },
    pen_ui_language(p, n, rtl) {
      ensureRoot().lang = text(p, n);
      root.dir = rtl ? 'rtl' : 'ltr';
    },
    pen_ui_caption(p, n) {
      if (!Number(n)) {
        captions?.remove();
        captions = undefined;
        return;
      }
      if (!captions) {
        captions = document.createElement('div');
        captions.setAttribute('role', 'status');
        captions.setAttribute('aria-live', 'polite');
        captions.setAttribute('aria-label', 'Captions');
        captions.style.cssText = 'position:absolute;bottom:5%;white-space:pre-line;background:#000d;color:white;padding:.5rem 1rem;pointer-events:none';
        ensureRoot().after(captions);
      }
      captions.textContent = text(p, n);
    },
    pen_ui_cursor(hide) { canvas.style.cursor = hide ? 'none' : ''; },
  };
}
