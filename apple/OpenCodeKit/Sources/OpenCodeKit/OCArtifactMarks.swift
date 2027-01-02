import Foundation

/// What a page draws over itself while its owner comments on it. The page's own code can't read or change any of it.
struct OCPageMarks: Encodable, Equatable {
    struct Mark: Encodable, Equatable {
        let part: OCArtifactPart
        /// Missing for a part that is still being written about.
        var number: Int?
        var chosen = false
        var label = ""
        var key = ""
    }

    struct Visitor: Encodable, Equatable {
        let key: String
        let path: String
        let number: Int
        let name: String
        let label: String
        let nearby: String
        let chosen: Bool
        var anchor: OCVisitorComment.Anchor? = nil
    }

    var picking: Bool
    var marks: [Mark]
    var line: String
    var ink: String
    var hasComments = false
    var visitors: [Visitor] = []
    var visitorSurface: String?
    var visitorInk: String?
    var visitorReveal: Int?

    static let name = "unboundMarks"

    /// A page can lead to another one of its artifact, which has comments of its own.
    func on(_ path: String) -> Self {
        var page = self
        page.hasComments = !marks.isEmpty
        page.marks.removeAll { $0.part.path != path }
        page.visitors.removeAll { $0.path != path }
        return page
    }

    var call: String { "unboundMark(\(Self.json(self))); null" }

    static func json(_ value: some Encodable) -> String {
        (try? JSONEncoder().encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? "null"
    }

    static let script = #"""
    (() => {
      const root = document.documentElement;
      const send = (body) => webkit.messageHandlers.unboundMarks.postMessage(body);
      const host = document.createElement('unbound-marks');
      for (const [name, value] of Object.entries({ all: 'initial', position: 'absolute', left: '0', top: '0', width: '0',
        height: '0', 'z-index': '2147483647', 'pointer-events': 'none' })) host.style.setProperty(name, value, 'important');
      const layer = host.attachShadow({ mode: 'closed' });
      const looks = document.createElement('style');
      looks.textContent = `
        .box { position: absolute; box-sizing: border-box; border: 2px solid var(--line); border-radius: 12px; }
        .box.words { border: 0; border-radius: 3px; }
        .box::before { content: ''; position: absolute; inset: 0; background: var(--line); opacity: .12; border-radius: inherit; }
        .box.words::before { opacity: .32; }
        .spotlit { position: absolute; pointer-events: none; border-radius: 4px;
          background: color-mix(in srgb, var(--line) 23%, transparent);
          box-shadow: 0 0 0 3px color-mix(in srgb, var(--line) 23%, transparent); }
        .dot { position: absolute; width: 26px; height: 26px; margin: -13px; border-radius: 50%; }
        button { all: unset; position: absolute; width: 44px; height: 44px; margin: -22px 0 0 -22px; display: grid;
          place-items: center; pointer-events: auto; cursor: pointer; -webkit-tap-highlight-color: transparent; }
        button span { min-width: 26px; height: 26px; border-radius: 13px; background: var(--line); color: var(--ink);
          font: 600 14px/26px -apple-system, system-ui, sans-serif; text-align: center; box-shadow: 0 1px 5px rgb(0 0 0 / .3); }
        button:focus-visible span { outline: 3px solid var(--line); outline-offset: 2px; }
        button.visitor { width: auto; min-width: 44px; height: 44px; margin-left: 0; white-space: nowrap; }
        button.visitor strong { display: flex; align-items: center; gap: 6px; padding: 3px 9px 3px 3px;
          max-width: 136px; border-radius: 18px; background: var(--visitor-surface, Canvas);
          color: var(--visitor-ink, CanvasText); font: 600 13px system-ui;
          box-shadow: 0 1px 5px rgb(0 0 0 / .25); }
        button.visitor b { overflow: hidden; text-overflow: ellipsis; }
        button.visitor[aria-current=true] strong { outline: 2px solid var(--line); outline-offset: 2px; }
        button.pick { position: fixed; top: 8px; left: 8px; margin: 0; width: auto; height: auto; padding: 8px;
          background: var(--line); color: var(--ink); border-radius: 8px; font: 600 14px system-ui; }
        button.pick:not(:focus-visible) { width: 1px; height: 1px; padding: 0; clip-path: inset(50%); }`;
      const marks = document.createElement('div');
      const pins = document.createElement('div'), pinNodes = new Map();
      const pick = document.createElement('button');
      pick.className = 'pick';
      pick.textContent = 'Comment at the center of this view';
      pick.addEventListener('click', (event) => {
        if (event.isTrusted && state.picking) pickSpot(innerWidth / 2, innerHeight / 2);
      });
      layer.append(looks, marks, pins);
      // While a part is being chosen, a tap has to reach it. WebKit sends one only to things that look clickable.
      const picks = document.createElement('style');
      picks.textContent = '* { cursor: pointer !important; -webkit-tap-highlight-color: transparent !important; }';
      // On iPhone and iPad a listener on the window doesn't make a plain paragraph clickable, one on the document does.
      const heard = () => {};

      let state = { picking: false, marks: [], visitors: [] };

      const parts = 'h1,h2,h3,h4,h5,h6,p,li,dt,dd,td,th,blockquote,pre,figcaption,summary,img,picture,video,canvas,svg,'
        + 'button,input,select,textarea,label';
      const kinds = { p: 'paragraph', li: 'item', dt: 'term', dd: 'detail', td: 'cell', th: 'cell', blockquote: 'quote', pre: 'code',
        figcaption: 'caption', summary: 'heading', img: 'picture', picture: 'picture', video: 'video', canvas: 'drawing',
        svg: 'drawing', button: 'button', input: 'control', select: 'control', textarea: 'control', label: 'control' };
      const tag = (element) => element.localName.toLowerCase();
      const tidy = (text, limit = 160) => {
        const line = (text ?? '').replace(/\s+/g, ' ').trim();
        return line.length > limit ? line.slice(0, limit).trimEnd() + '…' : line;
      };
      const words = (element) => tidy(element.innerText ?? element.textContent);

      function part(element) {
        if (!(element instanceof Element) || element === host) return null;
        const drawing = element.closest('svg');
        if (drawing) { while (drawing.parentElement?.closest('svg')) return part(drawing.parentElement.closest('svg')); return drawing; }
        const known = element.closest(parts);
        if (known) return known;
        let found = element;
        while (found.parentElement && getComputedStyle(found).display.startsWith('inline')) found = found.parentElement;
        if (found === document.body || found === root) return null;
        const box = found.getBoundingClientRect();
        if (box.height > innerHeight * 0.75 && box.width > innerWidth * 0.75) return null;
        return words(found) ? found : null;
      }

      // The way to an element from the top of the page, with its tag, so a page that changed shows no mark in a wrong place.
      function anchor(element) {
        const way = [];
        for (let at = element; at !== root; at = at.parentElement) way.unshift([...at.parentElement.children].indexOf(at));
        return way.join('/') + ':' + tag(element);
      }
      function find(name) {
        const [way, kind] = name.split(':');
        let at = root;
        for (const place of way.split('/')) { at = at?.children[place]; if (!at) return null; }
        return tag(at) === kind ? at : null;
      }
      const reader = (element, seen) => document.createTreeWalker(element, NodeFilter.SHOW_TEXT, seen
        && ((text) => /^(script|style)$/.test(text.parentElement?.localName) ? NodeFilter.FILTER_REJECT : NodeFilter.FILTER_ACCEPT));
      function range(element, from, to, seen) {
        const result = document.createRange(), walk = reader(element, seen);
        let count = 0, started = false;
        while (walk.nextNode()) {
          const text = walk.currentNode, length = text.data.length;
          if (!started && from < count + length) { result.setStart(text, from - count); started = true; }
          if (started && to <= count + length) { result.setEnd(text, to - count); return result; }
          count += length;
        }
        return null;
      }

      // What the owner commented on is known by its words. Its old place can hold something else by now.
      const plain = (text) => String(text ?? '').replace(/\s+/g, '').toLowerCase();
      const cut = (quote) => quote.length > 160 && quote.endsWith('…');
      const says = (text, quote) => cut(quote) ? plain(text).startsWith(plain(quote.slice(0, -1))) : plain(text) === plain(quote);
      const tokens = (text) => new Set(tidy(text).toLowerCase().split(/[^\p{L}\p{N}]+/u).filter(Boolean));
      function alike(text, quote) {
        const now = tokens(text), then = tokens(quote);
        return then.size > 0 && [...then].filter((word) => now.has(word)).length * 2 >= Math.max(now.size, then.size);
      }
      function search(element, quote) {
        const walk = reader(element, true);
        let text = '';
        while (walk.nextNode()) text += walk.currentNode.data;
        const letters = [...(cut(quote) ? quote.slice(0, -1) : quote).replace(/\s+/g, '')];
        const pattern = letters.map((letter) => letter.replace(/[.*+?^${}()|[\]\\\/]/g, '\\$&')).join('\\s*');
        const places = [...text.matchAll(new RegExp(pattern, 'giu'))];
        return places.length === 1 ? range(element, places[0].index, places[0].index + places[0][0].length, true) : null;
      }
      function seek({ anchor, quote, place, kind, preview }) {
        const [way, from, to] = anchor.split('|'), candidate = find(way), context = view();
        const scope = /^(slide|tab):/.test(context.key) ? context.within : document.body;
        const old = scope.contains(candidate) && samePreview(candidate, preview) ? candidate : null;
        if (!quote) return old && { element: old };
        if (to !== undefined) {
          const text = old && range(old, +from, +to);
          if (text && says(text, quote)) return { element: old, text };
          const moved = (old && search(old, quote)) ?? search(scope, quote);
          if (moved) {
            const around = moved.commonAncestorContainer;
            const element = around instanceof Element ? around : around.parentElement;
            if (samePreview(element, preview)) return { element, text: moved };
          }
          return text && alike(text.toString(), quote) ? { element: old, text } : null;
        }
        // A slide that isn't showing has no visible words, only its text.
        const same = (element) => (says(said(element), quote) || says(element.textContent, quote))
          && (kind !== 'cell' || inRow(element, place)) && samePreview(element, preview);
        if (old && same(old)) return { element: old };
        const others = [...scope.querySelectorAll(kind === 'heading' ? 'h1,h2,h3,h4,h5,h6,summary' : way.split(':')[1])].filter(same);
        if (others.length === 1) return { element: others[0] };
        return old && (alike(said(old), quote) || alike(old.textContent, quote)) && (kind !== 'cell' || inRow(old, place)) ? { element: old } : null;
      }
      const slideOf = (element) => {
        const slides = [...document.querySelectorAll('section.slide')], slide = element.closest('section.slide');
        return slides.length > 1 && slide ? slides.indexOf(slide) : null;
      };
      function heading(element) {
        const place = element.closest('section.slide') ?? document;
        let last = null;
        for (const heading of place.querySelectorAll('h1,h2,h3,h4')) {
          if (heading === element || heading.contains(element)) return null;
          if (heading.compareDocumentPosition(element) & Node.DOCUMENT_POSITION_FOLLOWING) last = heading; else break;
        }
        return last && tidy(last.innerText, 80);
      }
      const kindOf = (element) => /^h[1-6]$/.test(tag(element)) ? 'heading' : kinds[tag(element)] ?? 'part';
      function said(element) {
        switch (kindOf(element)) {
          case 'picture': case 'video': return tidy(element.getAttribute('alt') ?? element.querySelector?.('img')?.alt);
          case 'drawing': return tidy(element.getAttribute('aria-label') ?? element.querySelector('title')?.textContent
            ?? element.closest('figure')?.querySelector('figcaption')?.innerText, 80);
          case 'control': return tidy(element.labels?.[0]?.innerText ?? element.getAttribute('aria-label') ?? element.placeholder ?? words(element), 80);
          default: return words(element);
        }
      }
      function cell(element) {
        const row = element.closest('tr'), names = element.closest('table')?.querySelector('tr'), about = {};
        if (!row) return about;
        const column = [...row.children].indexOf(element);
        if (column > 0) about.row = tidy(row.children[0].innerText, 80);
        if (names && names !== row) about.column = tidy(names.children[column]?.innerText, 80);
        return about;
      }
      // The same number can be in many rows.
      function inRow(element, place) {
        const { row } = cell(element);
        return !row || place.includes(`“${row}”`);
      }
      const rect = (box, origin) => ({ x: box.left - origin.left, y: box.top - origin.top, w: box.width, h: box.height });

      const visible = (element) => element.getClientRects().length && getComputedStyle(element).visibility !== 'hidden';
      let current;
      function view() {
        if (current) return current;
        const slide = document.querySelector('section.slide[data-unbound-current]');
        const tab = document.querySelector('[role=tab][aria-selected=true], [aria-current=page], [aria-current=step]');
        const panel = [...document.querySelectorAll('[role=tabpanel]')].find(visible);
        const within = slide ?? panel ?? document.querySelector('main,[role=main]') ?? document.body;
        const title = [...within.querySelectorAll('h1,h2,[role=heading]')].find(visible);
        const label = title ? tidy(title.innerText, 120) : '';
        const number = label.match(/^(\d+)[.)]\s/);
        let key = 'page', name = label;
        if (slide) { key = 'slide:' + slideOf(slide); name ||= `Slide ${slideOf(slide) + 1}`; }
        else if (tab) {
          name = tidy(tab.getAttribute('aria-label') ?? tab.innerText, 120) || label;
          key = 'tab:' + (tab.getAttribute('aria-controls') || tab.id || name);
        } else if (number && [...document.querySelectorAll('button,[role=button]')].some((button) =>
          /^(previous|next)\b/i.test(button.getAttribute('aria-label') ?? button.innerText))) key = 'number:' + number[1];
        else if (label) key = 'heading';
        // Pages can replace a panel without announcing a tab or a slide. Use its main copy and media as a second clue.
        const witness = [];
        const content = (key.startsWith('number:') && title?.closest('article,section')) || within;
        for (const element of content.querySelectorAll('h2,h3,p,figcaption,img,[role=img]')) {
          if (element === title || element.closest('nav,[hidden],[aria-hidden=true]')) continue;
          const clue = tidy(said(element) || element.getAttribute('src') || element.getAttribute('viewBox'), 70);
          if (clue && !witness.includes(clue)) witness.push(clue);
          if (witness.length === 6) break;
        }
        return current = { key, label: name, witness: witness.join(' / '), within };
      }
      const viewOf = () => { const { key, label, witness } = view(); return { key, label, ...(witness ? { witness } : {}) }; };
      const viewPlacement = (part) => {
        const now = view();
        if (part.view) {
          const then = part.view;
          const sameScope = then.key === now.key && (then.label === now.label || alike(now.label, then.label));
          const sameContent = !then.witness || (now.witness && alike(now.witness, then.witness));
          return sameScope ? (sameContent ? null : 'missing') : 'otherView';
        }
        if (now.key.startsWith('slide:')) {
          const slide = part.place.match(/(?:^| )on slide (\d+)$/);
          return slide && Number(slide[1]) !== Number(now.key.slice(6)) + 1 ? 'otherView' : slide ? null : 'unknownView';
        }
        if (!now.key.startsWith('number:') && !now.key.startsWith('tab:')) return null;
        // Old notes didn't save the view. A heading is evidence; a reused node path or a shared caption isn't.
        const title = part.place.match(/^under “(.+?)”/)?.[1];
        if (title && (says(now.label, title) || (title.endsWith('…') && now.label.startsWith(title.slice(0, -1))))) return null;
        return title?.match(/^\d+[.)]\s/) ? 'otherView' : 'unknownView';
      };

      function identity(element) {
        const title = kindOf(element) === 'part' ? element.querySelector('h1,h2,h3,h4,figcaption') : null;
        const label = tidy(element.getAttribute('aria-label') ?? title?.textContent ?? said(element));
        const source = element.getAttribute('src') ?? element.querySelector('img')?.getAttribute('src');
        const drawing = ['canvas', 'svg'].includes(tag(element));
        const table = kindOf(element) === 'cell' ? cell(element) : null;
        if (!label && !source && !element.id && !drawing) return '';
        return JSON.stringify([element.id, label, source, drawing && !label && !element.id ? tidy(element.outerHTML) : null, table]);
      }
      function matchesIdentity(element, fingerprint) {
        const key = identity(element);
        if (key === fingerprint) return true;
        if (!key || !element.id) return false;
        // A named card can keep its identity through small copy changes, but a reused ID alone isn't proof.
        try {
          const [id, title, media] = JSON.parse(fingerprint), [, currentTitle, currentMedia] = JSON.parse(key);
          return id === element.id && media === currentMedia && alike(currentTitle, title);
        } catch { return false; }
      }
      // Captions like "Before" and "After" get their meaning from the figure they label.
      function previewOf(element) {
        const figure = element?.closest('figure');
        if (!figure) return null;
        const bodies = [...figure.children].filter((child) => tag(child) !== 'figcaption');
        const copy = tidy(bodies.map((body) => body.innerText ?? body.textContent).join(' '), 260);
        const media = bodies.flatMap((body) => [body, ...body.querySelectorAll('img[src],video[src],image[href]')])
          .map((item) => item.getAttribute('src') ?? item.getAttribute('href')).filter(Boolean).slice(0, 8);
        return copy || media.length ? JSON.stringify({ copy, media }) : null;
      }
      function samePreview(element, then) {
        if (!then) return true;
        const now = previewOf(element);
        if (now === then) return true;
        if (!now) return false;
        try {
          const old = JSON.parse(then), current = JSON.parse(now);
          if (old.media.length && !old.media.some((source) => current.media.includes(source))) return false;
          return old.copy === current.copy || alike(old.copy, current.copy);
        } catch { return false; }
      }
      function matchingParts(element, fingerprint, scope) {
        const name = tag(element), matches = [];
        for (const part of [scope, ...scope.getElementsByTagName(name)]) {
          if (tag(part) === name && matchesIdentity(part, fingerprint) && visible(part)) matches.push(part);
        }
        return matches;
      }
      function layoutToken() {
        const context = view();
        if (context.layout) return context.layout;
        // Only points without a distinguishable element need this check. Never reuse their coordinates on different content.
        const html = (context.key.startsWith('slide:') ? context.within : document.body)
          .innerHTML.replace(/\s(?:class|style)="[^"]*"/g, '');
        let hash = 2166136261;
        for (let i = 0; i < html.length; i++) hash = Math.imul(hash ^ html.charCodeAt(i), 16777619);
        return context.layout = `${html.length}:${hash >>> 0}`;
      }
      const extent = () => {
        const { within, key } = view();
        const body = document.body.getBoundingClientRect();
        return key.startsWith('slide:') ? within.getBoundingClientRect() : {
          left: -scrollX, top: -scrollY, width: Math.max(root.clientWidth, body.left + scrollX + document.body.scrollWidth),
          height: Math.max(root.clientHeight, body.top + scrollY + document.body.scrollHeight)
        };
      };
      const fraction = (value) => Math.min(1, Math.max(0, value));
      const percentage = (value) => Math.round(fraction(value) * 100);
      const pointIn = (x, y) => `${percentage(x)}% from the left and ${percentage(y)}% from the top`;
      // Inside a part, scale with it. Outside it, keep the distance from its nearest edge in CSS pixels.
      const offset = (p, start, length) => p < start ? p - start : p > start + length ? 1 + p - start - length : (p - start) / length;
      const position = (p, start, length) => start + (p < 0 ? p : p > 1 ? length + p - 1 : p * length);

      function reference(x, y) {
        const hit = document.elementsFromPoint(x, y).find((element) => element !== host);
        const element = part(hit);
        const expanded = hit?.closest('svg,canvas,img,video,figure,article,section,aside,[role=img],div[id],div[aria-label]');
        const candidate = element ?? expanded;
        if (!candidate || !identity(candidate)) return null;
        const box = candidate.getBoundingClientRect();
        return box.width && box.height ? { element: candidate, box } : null;
      }

      function pickSpot(x, y) {
        let picked = reference(x, y);
        const nearby = [], layout = picked?.element;
        if (!picked || (kindOf(layout) === 'part' && layout.querySelector('article,section,figure,li'))) {
          for (const distance of [24, 56, 112, 224]) {
            for (const [dx, dy] of [[-1, 0], [1, 0], [0, -1], [0, 1], [-1, -1], [1, -1], [-1, 1], [1, 1]]) {
              const next = reference(x + dx * distance, y + dy * distance);
              if (next && next.element !== layout && !nearby.some((other) => other.element === next.element)) nearby.push(next);
            }
            if (nearby.length >= 2) break;
          }
          if (nearby.length >= 2) picked = null;
        }
        const target = picked ?? nearby[0], element = target?.element, page = extent(), box = target?.box ?? page;
        const pageX = fraction((x - page.left) / page.width), pageY = fraction((y - page.top) / page.height);
        const rx = offset(x, box.left, box.width), ry = offset(y, box.top, box.height);
        const name = (element) => tidy(element.querySelector('h1,h2,h3,h4,figcaption')?.textContent || said(element), 80);
        const quote = element ? name(element) : '', other = nearby[1] ? name(nearby[1].element) : '';
        const description = quote ? `“${quote}”` : element ? `the ${kindOf(element)}`
          : null;
        const position = picked ? `inside ${description}, ${pointIn(rx, ry)}`
          : description ? (other && other !== quote ? `in the empty space between ${description} and “${other}”`
            : `in the empty space ${y < box.top ? 'above' : y > box.bottom ? 'below' : x < box.left ? 'to the left of' : 'to the right of'} ${description}`)
          : `on the page, ${pointIn(pageX, pageY)}`;
        const { within } = view();
        const fingerprint = element ? identity(element) : 'page';
        const scope = within.contains(element) ? within : document.body;
        const conservative = !element || matchingParts(element, fingerprint, scope).length !== 1;
        send({ part: { kind: 'pageSpot', quote, position, view: viewOf(), preview: previewOf(element), slide: slideOf(within),
          under: element ? heading(element) : null, ...(element && kindOf(element) === 'cell' ? cell(element) : {}),
          anchor: `${element ? anchor(element) : 'page'}@${rx.toFixed(6)},${ry.toFixed(6)}`,
          location: { x: rx, y: ry, pageX, pageY, identity: fingerprint,
            ...(conservative ? { layout: layoutToken() } : {}), ...(!picked ? { background: layout ? identity(layout) : '' } : {}) } } });
      }

      function seekSpot(part) {
        const { identity: fingerprint, layout } = part.location;
        if (layout && layout !== layoutToken()) return null;
        if (fingerprint === 'page') return { fallback: true };
        const [way] = part.anchor.split('@'), old = find(way);
        if (old && matchesIdentity(old, fingerprint) && visible(old) && samePreview(old, part.preview)) return { element: old };
        // An indistinguishable copy at a different position isn't a replacement for the original.
        if (layout) return null;
        const kind = way.split(':')[1];
        if (!/^[a-z][a-z0-9-]*$/.test(kind)) return null;
        const { within } = view();
        const matches = [within, ...within.querySelectorAll(kind)]
          .filter((element) => tag(element) === kind && visible(element) && matchesIdentity(element, fingerprint) && samePreview(element, part.preview));
        return matches.length === 1 ? { element: matches[0] } : null;
      }
      let found = new Map();
      function spot(mark) {
        if (!found.has(mark)) {
          const status = viewPlacement(mark.part);
          found.set(mark, status ? { status } : (mark.part.location ? seekSpot(mark.part) : seek(mark.part)) ?? { status: 'missing' });
        }
        return found.get(mark);
      }
      function pinPoint(mark, element) {
        const { x, y, pageX, pageY } = mark.part.location;
        if (!element) {
          const page = extent();
          return { x: page.left + pageX * page.width, y: page.top + pageY * page.height };
        }
        const box = element.getBoundingClientRect();
        return { x: position(x, box.left, box.width), y: position(y, box.top, box.height) };
      }

      let waiting = false;
      let lastPlacement, movesOnScroll = false;
      const chosenVisitor = (layer) => layer.visitors.find((visitor) => visitor.chosen)?.key;
      const visitorLabel = (text) => String(text ?? '').replace(/\s+/g, ' ').trim();
      const visitorText = (element) => visitorLabel(element.innerText ?? element.textContent);
      let revealVisitor, resolvedVisitors, lastVisitorPlacement;
      let suppressReveal = false;
      // Keep in sync with guest-placement.mjs.
      const sharedText = (element) => {
        let text = '';
        const walk = (node) => {
          for (const child of node.childNodes) {
            if (child.nodeType === 3) text += child.data;
            else if (child.nodeType === 1 && !/^(script|style|template|noscript)$/.test(child.localName.toLowerCase())) walk(child);
          }
        };
        walk(element);
        return text;
      };
      const signature = (element) => {
        const tag = element.localName.toLowerCase();
        const clean = value => (value ?? '').replace(/\s+/g, ' ').trim();
        const media = /^(img|picture|video|canvas|svg)$/.test(tag);
        // Shares rewrite media URLs (data URIs), so fingerprint media by its
        // stable description and markup instead of its delivery URL.
        const label = clean(element.getAttribute('aria-label')) || clean(element.getAttribute('alt')) ||
          (media ? clean(element.querySelector?.('img')?.getAttribute('alt')) : '');
        const painting = tag === 'svg' && element.classList?.contains('painting');
        const shape = media ? [
          clean(element.getAttribute('width')), clean(element.getAttribute('height')),
          painting ? '' : clean(element.getAttribute('viewBox')),
          clean(element.getAttribute('title') ?? element.querySelector?.('title')?.textContent)
        ].join('|') : '';
        const text = media || /^(script|style|template|noscript)$/.test(tag) ? '' : clean(sharedText(element));
        const input = JSON.stringify([tag, label, shape, text]);
        let a = 2166136261, b = 0x9e3779b9;
        for (let i = 0; i < input.length; i++) {
          a = Math.imul(a ^ input.charCodeAt(i), 16777619) >>> 0;
          b = Math.imul(b ^ input.charCodeAt(i), 16777619) >>> 0;
        }
        return a.toString(16).padStart(8, '0') + b.toString(16).padStart(8, '0');
      };
      const shown = (element, css) => {
        if (!element?.isConnected) return false;
        for (let node = element; node; node = node.parentElement) {
          const style = css(node);
          if (node.hidden || style.display === 'none' || style.visibility === 'hidden' ||
              style.visibility === 'collapse' || Number(style.opacity) === 0) return false;
        }
        return true;
      };
      let visitorObserver, observedVisitors = new Map(), visitorVisibility = new Map(), visitorShown = new Map();
      function setupVisitorObserver(resolved) {
        visitorObserver?.disconnect();
        visitorObserver = undefined;
        observedVisitors = new Map();
        visitorVisibility = new Map();
        visitorShown = new Map();
        if (typeof IntersectionObserver !== 'undefined') {
          visitorObserver = new IntersectionObserver((entries) => {
            let changed = false;
            for (const entry of entries) {
              const record = observedVisitors.get(entry.target);
              if (!record || record.visible === entry.isIntersecting) continue;
              record.visible = entry.isIntersecting;
              changed = true;
              for (const key of record.keys) visitorVisibility.set(key, record.visible);
            }
            if (changed) later();
          });
        }
        for (const [key, target] of resolved) {
          const element = target.element;
          let record = observedVisitors.get(element);
          if (!record) {
            const box = element.getBoundingClientRect();
            record = { keys: new Set(), visible: box.bottom > 0 && box.top < innerHeight && box.right > 0 && box.left < innerWidth };
            observedVisitors.set(element, record);
            visitorObserver?.observe(element);
          }
          record.keys.add(key);
          visitorVisibility.set(key, record.visible);
        }
      }
      function pointInQuad(quad, x, y) {
        const points = [quad.p1, quad.p2, quad.p3, quad.p4];
        let side = 0;
        for (let i = 0; i < points.length; i++) {
          const a = points[i], b = points[(i + 1) % points.length];
          const cross = (b.x - a.x) * (y - a.y) - (b.y - a.y) * (x - a.x);
          if (!cross) continue;
          if (side && Math.sign(cross) !== side) return false;
          side = Math.sign(cross);
        }
        return true;
      }
      function pointInClips(element, x, y, css) {
        const rootStyle = css(root);
        for (let node = element.parentElement; node && node !== root; node = node.parentElement) {
          const style = css(node), clips = /^(auto|scroll|hidden|clip)$/;
          let across = clips.test(style.overflowX), down = clips.test(style.overflowY);
          // Body overflow propagates to the viewport when the root doesn't clip.
          if (node === document.body) {
            if (rootStyle.overflowX === 'visible') across = false;
            if (rootStyle.overflowY === 'visible') down = false;
          }
          if (!across && !down) continue;
          // Transformed ancestors rotate or scale the clipping box; use its real padding quad when available.
          const quads = across && down && typeof node.getBoxQuads === 'function' ? node.getBoxQuads({ box: 'padding' }) : null;
          if (quads && quads.length) {
            if (!pointInQuad(quads[0], x, y)) return false;
            continue;
          }
          const rect = node.getBoundingClientRect();
          const scaleX = node.offsetWidth > 0 ? rect.width / node.offsetWidth : 1;
          const scaleY = node.offsetHeight > 0 ? rect.height / node.offsetHeight : 1;
          if (across && (x < rect.left + node.clientLeft * scaleX ||
              x >= rect.left + (node.clientLeft + node.clientWidth) * scaleX)) return false;
          if (down && (y < rect.top + node.clientTop * scaleY ||
              y >= rect.top + (node.clientTop + node.clientHeight) * scaleY)) return false;
        }
        return true;
      }
      function boxInClips(element, box, css) {
        let left = box.left, right = box.right, top = box.top, bottom = box.bottom;
        const rootStyle = css(root);
        for (let node = element.parentElement; node && node !== root; node = node.parentElement) {
          const style = css(node), clips = /^(auto|scroll|hidden|clip)$/;
          let across = clips.test(style.overflowX), down = clips.test(style.overflowY);
          if (node === document.body) {
            if (rootStyle.overflowX === 'visible') across = false;
            if (rootStyle.overflowY === 'visible') down = false;
          }
          if (!across && !down) continue;
          const rect = node.getBoundingClientRect();
          const scaleX = node.offsetWidth > 0 ? rect.width / node.offsetWidth : 1;
          const scaleY = node.offsetHeight > 0 ? rect.height / node.offsetHeight : 1;
          if (across) {
            left = Math.max(left, rect.left + node.clientLeft * scaleX);
            right = Math.min(right, rect.left + (node.clientLeft + node.clientWidth) * scaleX);
          }
          if (down) {
            top = Math.max(top, rect.top + node.clientTop * scaleY);
            bottom = Math.min(bottom, rect.top + (node.clientTop + node.clientHeight) * scaleY);
          }
          if (right <= left || bottom <= top) return false;
        }
        return pointInClips(element, (left + right) / 2, (top + bottom) / 2, css);
      }
      function scrollMovement(element, css, watchers) {
        let moves = false;
        for (let node = element; node; node = node.parentElement) {
          const style = css(node);
          if (/^(sticky|fixed)$/.test(style.position)) moves = true;
          if (node !== root && node !== document.body && /(auto|scroll)/.test(style.overflowX + ' ' + style.overflowY)) watchers.add(node);
        }
        return moves;
      }
      let lineCache = new WeakMap(), scrollWatchers = new WeakSet();
      function blockOf(element) {
        for (let node = element; node && node !== root && node !== document.body; node = node.parentElement) {
          const display = getComputedStyle(node).display;
          if (!display.startsWith('inline') && display !== 'contents') return node;
        }
        return document.body;
      }
      const measureLines = (node, box) => {
        const range = document.createRange(), lines = [];
        range.selectNodeContents(node);
        for (const r of range.getClientRects()) if (r.width > 0 && r.height > 0)
          lines.push({ left: r.left - box.left, top: r.top - box.top, right: r.right - box.left, bottom: r.bottom - box.top });
        return lines;
      };
      function linesFor(element, box) {
        const cached = lineCache.get(element);
        if (cached) return cached;
        const block = blockOf(element);
        const own = block ? measureLines(block, box) : [];
        const entry = { block, own, all: own, expanded: false };
        lineCache.set(element, entry);
        return entry;
      }
      function expandLines(element, box, geometry) {
        if (geometry.expanded) return;
        geometry.expanded = true;
        const block = geometry.block, blocks = [];
        const parent = block?.parentElement;
        if (parent && parent !== root && block !== document.body) {
          const kids = [...parent.children].filter((kid) => kid !== host);
          if (kids.length <= 64) {
            for (const kid of kids) if (kid !== block) blocks.push(kid);
          } else {
            const at = kids.indexOf(block);
            if (at > 0) blocks.push(kids[at - 1]);
            if (at >= 0 && at + 1 < kids.length) blocks.push(kids[at + 1]);
          }
        }
        const extra = [];
        for (const node of blocks) if (node && node !== host) extra.push(...measureLines(node, box));
        if (extra.length) geometry.all = [...geometry.own, ...extra];
      }
      const visitorHalf = 16, visitorGap = 6;
      const visitorMetrics = (() => {
        const canvas = document.createElement('canvas');
        const context = canvas.getContext ? canvas.getContext('2d') : null;
        const widths = new Map();
        return (name) => {
          const key = String(name ?? '');
          if (widths.has(key)) return widths.get(key);
          if (context) context.font = '600 13px system-ui';
          const text = context ? context.measureText(key).width : [...key].reduce((sum, letter) =>
            sum + (letter.codePointAt(0) > 127 ? 13 : 7.5), 0);
          const width = Math.min(148, Math.ceil(44 + Math.min(136, text)) + 1);
          widths.set(key, width);
          return width;
        };
      })();
      const visitorFits = (left, y, maxLeft, inViewport = true) =>
        left >= 0 && left <= maxLeft && (!inViewport || (y >= visitorHalf && y <= innerHeight - visitorHalf));
      const visitorClear = (left, y, width, geometry, base) => {
        const top = y - visitorHalf, bottom = y + visitorHalf, right = left + width;
        for (const r of geometry.all) {
          if (base.left + r.left < right && base.left + r.right > left &&
              base.top + r.top < bottom && base.top + r.bottom > top) return false;
        }
        return true;
      };
      const visitorCrowded = (left, y, width, origin, visitors, taken) => {
        const x = left - origin.left, top = y - origin.top;
        return visitors.some(spot => Math.abs(spot.x - x) < width && Math.abs(spot.y - top) < 44)
          || taken.some(spot => spot.x > x - 44 && spot.x < x + width && Math.abs(spot.y - top) < 44);
      };
      function placeVisitor(target, box, targetBox, yPoint, origin, visitors, taken, name, inViewport = true) {
        const { element, precise } = target;
        const width = visitorMetrics(name);
        const base = precise ? box : element.getBoundingClientRect();
        const geometry = linesFor(element, base);
        const focusY = precise ? yPoint : box.top + box.height / 2;
        let picked = null, nearest = Infinity;
        for (const r of geometry.own) {
          const top = base.top + r.top, bottom = base.top + r.bottom;
          const distance = focusY < top ? top - focusY : focusY > bottom ? focusY - bottom : 0;
          if (distance < nearest) { nearest = distance; picked = r; }
        }
        let line = null;
        if (picked && nearest <= 12) {
          let left = Infinity, right = -Infinity, top = Infinity, bottom = -Infinity;
          for (const r of geometry.own) {
            if (r.top >= picked.bottom - 2 || r.bottom <= picked.top + 2) continue;
            left = Math.min(left, base.left + r.left); right = Math.max(right, base.left + r.right);
            top = Math.min(top, base.top + r.top); bottom = Math.max(bottom, base.top + r.bottom);
          }
          if (left < right && top < bottom) line = { left, right, top, bottom };
        }
        const maxLeft = Math.max(0, innerWidth - width);
        const clampX = (left) => Math.max(0, Math.min(maxLeft, left));
        // Legacy pins live in page coordinates and enter view with their target.
        // Keep an offscreen target's badge offscreen rather than clamping it onto
        // unrelated visible content.
        if (!precise && (base.right <= 0 || base.left >= innerWidth || base.bottom <= 0 || base.top >= innerHeight)) {
          const beside = base.left + base.width + 8 <= maxLeft;
          const left = beside ? base.left + base.width + 8 : base.left;
          let at = beside ? focusY : base.top + base.height + 26;
          while (visitorCrowded(left, at, width, origin, visitors, taken)) at += 44;
          return { x: left - origin.left, y: at - origin.top };
        }
        const lineLeft = line ? line.left : targetBox.left;
        const lineRight = line ? line.right : targetBox.left + targetBox.width;
        const lineTop = line ? line.top : targetBox.top;
        const lineBottom = line ? line.bottom : targetBox.top + targetBox.height;
        const lineCenter = line ? (line.top + line.bottom) / 2 : targetBox.top + targetBox.height / 2;
        const accept = (left, y) => {
          if (!visitorFits(left, y, maxLeft, inViewport) || !visitorClear(left, y, width, geometry, base)) return null;
          let at = y, blocked = visitorCrowded(left, at, width, origin, visitors, taken);
          while (blocked && (!inViewport || at + 44 <= innerHeight - visitorHalf)) {
            at += 44; blocked = visitorCrowded(left, at, width, origin, visitors, taken);
          }
          if (blocked || !visitorClear(left, at, width, geometry, base)) return null;
          return { x: left - origin.left, y: at - origin.top };
        };
        const after = accept(lineRight + 8, lineCenter);
        if (after) return after;
        expandLines(element, base, geometry);
        const centered = clampX(targetBox.left);
        const candidates = [
          { left: centered, y: lineTop - visitorGap - visitorHalf },
          { left: centered, y: lineBottom + visitorGap + visitorHalf },
          { left: lineLeft - 8 - width, y: lineCenter }
        ];
        const extremes = (list) => {
          let top = Infinity, bottom = -Infinity;
          for (const r of list) { top = Math.min(top, base.top + r.top); bottom = Math.max(bottom, base.top + r.bottom); }
          return top < bottom ? { top, bottom } : null;
        };
        const blockLines = extremes(geometry.own);
        if (blockLines) {
          candidates.push({ left: centered, y: blockLines.top - visitorGap - visitorHalf });
          candidates.push({ left: centered, y: blockLines.bottom + visitorGap + visitorHalf });
        }
        const around = extremes(geometry.all);
        if (around && (!blockLines || around.top !== blockLines.top || around.bottom !== blockLines.bottom)) {
          candidates.push({ left: centered, y: around.top - visitorGap - visitorHalf });
          candidates.push({ left: centered, y: around.bottom + visitorGap + visitorHalf });
        }
        for (const candidate of candidates) {
          const accepted = accept(candidate.left, candidate.y);
          if (accepted) return accepted;
        }
        // No clear patch beside or around the words. Keep the old fallback,
        // choosing the candidate that covers the least text.
        const right = targetBox.left + targetBox.width + 8;
        const beside = right <= maxLeft;
        const onLeft = precise && !beside && targetBox.left >= 160;
        const left = beside ? right : onLeft ? targetBox.left - 160 : Math.min(targetBox.left, maxLeft);
        let at = focusY;
        if (!beside && !onLeft) {
          const bottom = targetBox.top + targetBox.height;
          at = precise ? (!inViewport || bottom + 46 <= innerHeight ? bottom + 24 : targetBox.top - 24) : Math.max(22, bottom + 26);
        } else if (!precise) at = Math.max(22, at);
        candidates.push({ left, y: at });
        let best = null, overlap = Infinity;
        for (const candidate of candidates) {
          const testLeft = Math.max(0, Math.min(maxLeft, candidate.left));
          const testY = inViewport ? Math.max(visitorHalf, Math.min(innerHeight - visitorHalf, candidate.y)) : candidate.y;
          const top = testY - visitorHalf, bottom = testY + visitorHalf, testRight = testLeft + width;
          let area = 0;
          for (const r of geometry.all) {
            const across = Math.min(testRight, base.left + r.right) - Math.max(testLeft, base.left + r.left);
            const down = Math.min(bottom, base.top + r.bottom) - Math.max(top, base.top + r.top);
            if (across > 0 && down > 0) area += across * down;
          }
          if (area < overlap) { overlap = area; best = { left: testLeft, y: testY }; }
        }
        let x = best.left - origin.left, y = best.y - origin.top;
        while (visitors.some(spot => Math.abs(spot.x - x) < width && Math.abs(spot.y - y) < 44)
            || taken.some(spot => spot.x > x - 44 && spot.x < x + width && Math.abs(spot.y - y) < 44)) y += 44;
        return { x, y };
      }
      function resolveVisitors() {
        const labels = new Map(state.visitors.filter(v => !v.anchor?.path && !v.anchor?.signature)
          .map(v => [visitorLabel(v.nearby), []]));
        labels.delete('');
        const candidates = labels.size ? document.body?.querySelectorAll('*') ?? [] : [];
        if (candidates.length <= 4000) for (const element of candidates) {
          if (element.closest('script,style,template,title,noscript')) continue;
          const explicit = new Set([visitorLabel(element.getAttribute('aria-label')), visitorLabel(element.getAttribute('alt'))]);
          for (const name of new Set([...explicit, visitorText(element)]))
            if (labels.has(name)) labels.get(name).push({ element, explicit: explicit.has(name) });
        }
        const result = new Map();
        for (const visitor of state.visitors) {
          const anchor = visitor.anchor;
          let element, text;
          if (anchor?.path || anchor?.signature || anchor?.dx != null || anchor?.dy != null) {
            const match = typeof anchor.path === 'string' && anchor.path.match(/^((?:\d+(?:\/\d+)*)?):([a-z][a-z0-9-]*)$/);
            if (!match || !/^[0-9a-f]{16}$/.test(anchor.signature ?? '') ||
                !Number.isFinite(anchor.dx) || anchor.dx < 0 || anchor.dx > 1 ||
                !Number.isFinite(anchor.dy) || anchor.dy < 0 || anchor.dy > 1) continue;
            element = root;
            for (const index of match[1] ? match[1].split('/') : []) element = element?.children[Number(index)];
            if (!element || tag(element) !== match[2] || signature(element) !== anchor.signature) continue;
          } else {
            const label = visitorLabel(visitor.nearby), occurrences = labels.get(label);
            const matches = occurrences?.filter(match => match.explicit ||
              !occurrences.some(other => other !== match && match.element.contains(other.element)));
            if (matches?.length !== 1) continue;
            element = matches[0].element;
            if (visitorText(element) === label) {
              const range = document.createRange(); range.selectNodeContents(element);
              const bounds = range.getBoundingClientRect();
              if (bounds.width && bounds.height) text = range;
            }
          }
          result.set(visitor.key, { element, text, precise: anchor?.path != null, dx: anchor?.dx, dy: anchor?.dy });
        }
        return result;
      }
      function paperColor() {
        for (const element of [document.body, root]) {
          if (!element) continue;
          const color = getComputedStyle(element).backgroundColor;
          const m = color.match(/^rgba?\(\s*(\d+)\s*[, ]\s*(\d+)\s*[, ]\s*(\d+)(?:\s*[,/]\s*([\d.]+))?\s*\)$/);
          if (m && (m[4] === undefined || Number(m[4]) === 1))
            return '#' + m.slice(1, 4).map(n => Number(n).toString(16).padStart(2, '0')).join('');
          if (m && Number(m[4]) > 0) return;
        }
      }
      const pinKey = (mark) => mark.key || String(mark.number);
      function draw() {
        waiting = false;
        if (state.picking && pick.parentNode !== layer) layer.prepend(pick);
        else if (!state.picking) pick.remove();
        if (!state.marks.length && !state.visitors.length && !state.picking) host.remove();
        else if (!host.isConnected) root.append(host);
        const placements = {}, taken = [], drawn = new Set();
        let visitorTarget;
        movesOnScroll = false;
        if (state.marks.length || state.visitors.length || state.picking) {
          host.style.setProperty('--line', state.line);
          host.style.setProperty('--ink', state.ink);
        }
        const origin = host.getBoundingClientRect();
        const styles = new Map(), watchers = new WeakSet();
        scrollWatchers = watchers;
        const css = element => {
          if (!styles.has(element)) styles.set(element, getComputedStyle(element));
          return styles.get(element);
        };
        marks.replaceChildren();
        for (const mark of state.marks) {
          const { element, text, fallback, status } = spot(mark);
          if (status) { if (mark.key) placements[mark.key] = status; continue; }
          if (mark.part.location && (element || fallback)) {
            const point = pinPoint(mark, element), x = point.x - origin.left, y = point.y - origin.top;
            if (mark.part.location.background !== undefined) {
              // A note about empty space mustn't turn into a note about a new control, card, or drawing.
              movesOnScroll = true;
              if (point.x >= 0 && point.x < innerWidth && point.y >= 0 && point.y < innerHeight) {
                const now = reference(point.x, point.y);
                if ((now ? identity(now.element) : '') !== mark.part.location.background) {
                  if (mark.key) placements[mark.key] = 'missing';
                  continue;
                }
              }
            }
            if (scrollMovement(element, css, watchers)) movesOnScroll = true;
            if (mark.number) { addPin(mark, x, y); drawn.add(pinKey(mark)); taken.push({ x, y }); }
            else if (mark.chosen) {
              const dot = document.createElement('div');
              dot.className = 'box dot';
              dot.style.left = x + 'px'; dot.style.top = y + 'px';
              marks.append(dot);
            }
            continue;
          }
          if (!element) continue;
          movesOnScroll = true;
          scrollMovement(element, css, watchers);
          const slide = element.closest('section.slide');
          if (slide && getComputedStyle(slide).visibility === 'hidden') continue;
          const boxes = (text ? [...text.getClientRects()] : [element.getBoundingClientRect()]).filter((box) => box.width && box.height);
          if (!boxes.length) continue;
          if (mark.chosen) for (const box of boxes) {
            const at = rect(box, origin), gap = text ? 1 : 6, line = document.createElement('div');
            line.className = 'box' + (text ? ' words' : '');
            Object.assign(line.style, { left: at.x - gap + 'px', top: at.y - gap + 'px', width: at.w + gap * 2 + 'px', height: at.h + gap * 2 + 'px' });
            marks.append(line);
          }
          if (mark.number) {
            const last = rect(boxes.at(-1), origin);
            const edge = Math.max(root.clientWidth, innerWidth) - origin.left - 16;
            let x = Math.min(last.x + last.w + (text ? 8 : 2), edge), y = Math.max(rect(boxes[0], origin).y, 16 - origin.top - scrollY);
            while (taken.some((spot) => Math.abs(spot.x - x) < 24 && Math.abs(spot.y - y) < 24)) x -= 26;
            taken.push({ x, y });
            addPin(mark, x, y);
            drawn.add(pinKey(mark));
          }
        }
        if (!state.picking && state.visitors.length) {
          host.style.setProperty('--visitor-surface', state.visitorSurface || 'Canvas');
          host.style.setProperty('--visitor-ink', state.visitorInk || 'CanvasText');
          if (!resolvedVisitors) {
            resolvedVisitors = resolveVisitors();
            setupVisitorObserver(resolvedVisitors);
          }
          const visitorPlacements = {}, visitors = [];
          const currentSlide = document.querySelector('section.slide[data-unbound-current]');
          // Read the target geometry before updating any badges. Mixing reads
          // with writes forces a new page layout for each pin during scrolling.
          for (const visitor of state.visitors) {
            const target = resolvedVisitors.get(visitor.key);
            const revealing = revealVisitor === visitor.key;
            const slide = target?.element.closest?.('section.slide');
            // A comment on another slide is not unavailable; reveal asks for its slide.
            if (slide && currentSlide && slide !== currentSlide) {
              if (revealing) {
                const slides = [...document.querySelectorAll('section.slide')];
                const index = slides.indexOf(slide);
                if (index >= 0) send({ showSlide: index });
              }
              continue;
            }
            const onScreen = !!target && (revealing || visitor.chosen || visitorVisibility.get(visitor.key) === true);
            let placed;
            if (onScreen) {
              placed = shown(target.element, css);
              visitorShown.set(visitor.key, placed);
            } else {
              placed = !!target && (visitorShown.get(visitor.key) ?? target.element.getClientRects().length > 0);
            }
            visitorPlacements[visitor.key] = placed;
            if (!placed && !revealing) continue;
            if (!target) continue;
            const { element, text, precise, dx, dy } = target;
            if (!onScreen) continue;
            const box = (text ?? element).getBoundingClientRect();
            if (!box.width || !box.height) { visitorPlacements[visitor.key] = false; continue; }
            const xPoint = precise ? box.left + box.width * dx : box.left + box.width / 2;
            const yPoint = precise ? box.top + box.height * dy : box.top + box.height / 2;
            if (scrollMovement(element, css, watchers)) movesOnScroll = true;
            const inView = xPoint >= 0 && xPoint < innerWidth && yPoint >= 0 && yPoint < innerHeight;
            if (revealing) {
              revealVisitor = undefined;
              visitorTarget = target;
            }
            if (!placed) continue;
            // A clipped place is still found; it keeps its page position and
            // appears when its own scroll container shows it. A legacy label
            // anchor has no tapped point, so test whatever part of its box
            // survives clipping rather than its exclusive right edge.
            if (precise ? !pointInClips(element, xPoint, yPoint, css)
                : !boxInClips(element, box, css)) continue;
            // A precise badge belongs next to the highlighted spot, not on
            // top of it. Use the tap itself only for a page-sized target.
            const targetBox = precise && (box.width > innerWidth * .9 || box.height > innerHeight * .6)
              ? { left: xPoint - 9, top: yPoint - 9, width: 18, height: 18 } : box;
            const { x, y } = placeVisitor(target, box, targetBox, yPoint, origin, visitors, taken, visitor.name, !precise || inView);
            const spot = visitor.chosen ? rect(targetBox, origin) : null;
            visitors.push({ visitor, x, y, spot });
          }
          const paper = paperColor(), summary = JSON.stringify({ visitorPlacements, paper });
          for (const { visitor, x, y, spot } of visitors) {
            if (spot) {
              // A tap in a tall container marks its point, not the whole page.
              const mark = document.createElement('div');
              mark.className = 'spotlit';
              Object.assign(mark.style, { left: spot.x + 'px', top: spot.y + 'px', width: spot.w + 'px', height: spot.h + 'px' });
              marks.append(mark);
            }
            const key = 'visitor:' + visitor.key;
            addVisitorPin(key, visitor, x, y);
            drawn.add(key);
          }
          revealVisitor = undefined;
          if (summary !== lastVisitorPlacement) { lastVisitorPlacement = summary; send({ visitorPlacements, ...(paper && { paper }) }); }
        } else if (lastVisitorPlacement !== undefined) {
          lastVisitorPlacement = undefined;
          if (visitorObserver) {
            visitorObserver.disconnect();
            visitorObserver = undefined;
          }
          observedVisitors = new Map();
          visitorVisibility = new Map();
          visitorShown = new Map();
          send({ visitorPlacements: {} });
        }
        for (const [key, pin] of pinNodes) if (!drawn.has(key)) { pin.remove(); pinNodes.delete(key); }
        if (visitorTarget) {
          showVisitorLabel(visitorTarget);
          // The jump can bring a pin into the viewport for the first time. Draw
          // that state now; WebKit can suspend animation frames in a hosted view.
          draw();
          return;
        }
        const summary = JSON.stringify(placements);
        if (lastPlacement !== summary && (state.hasComments || state.marks.length || lastPlacement !== undefined)) {
          lastPlacement = summary;
          send({ placements });
        }
      }
      function showVisitorLabel({ element, text, precise, dx, dy }) {
        const point = () => {
          const rect = (text ?? element).getBoundingClientRect();
          return precise ? { x: rect.left + rect.width * dx, y: rect.top + rect.height * dy }
            : { x: rect.left + rect.width / 2, y: rect.top + rect.height / 2 };
        };
        const offset = (value, start, length) => {
          const gap = Math.min(26, length / 2);
          return value < start + gap ? value - start - gap : value > start + length - gap ? value - start - length + gap : 0;
        };
        for (let box = element.parentElement; box && box !== root; box = box.parentElement) {
          const style = getComputedStyle(box), rect = box.getBoundingClientRect(), p = point();
          const scaleX = box.offsetWidth > 0 ? rect.width / box.offsetWidth : 1;
          const scaleY = box.offsetHeight > 0 ? rect.height / box.offsetHeight : 1;
          const left = /^(auto|scroll)$/.test(style.overflowX) && box.scrollWidth > box.clientWidth
            ? offset(p.x, rect.left + box.clientLeft * scaleX, box.clientWidth * scaleX) / scaleX : 0;
          const top = /^(auto|scroll)$/.test(style.overflowY) && box.scrollHeight > box.clientHeight
            ? offset(p.y, rect.top + box.clientTop * scaleY, box.clientHeight * scaleY) / scaleY : 0;
          if (left || top) box.scrollBy({ left, top, behavior: 'instant' });
        }
        const p = point(), left = offset(p.x, 0, innerWidth);
        const b = (text ?? element).getBoundingClientRect();
        const gap = Math.min(26, innerHeight / 2);
        // Keep the whole small label in view; center a tall target so a reveal threshold can fire.
        const tall = b.height > innerHeight - gap * 2;
        const y = tall ? p.y : b.top < gap ? b.top : b.bottom;
        const top = tall ? Math.round(y - innerHeight / 2) : offset(y, 0, innerHeight);
        if (left || top) scrollBy({ left, top, behavior: 'instant' });
      }
      function addPin(mark, x, y) {
        const key = pinKey(mark);
        let pin = pinNodes.get(key);
        if (!pin) {
          pin = document.createElement('button');
          pin.append(document.createElement('span'));
          pin.addEventListener('click', (event) => {
            event.stopPropagation();
            if (!event.isTrusted) return;
            const current = state.marks.find((mark) => pinKey(mark) === key);
            if (!current || spot(current).status) return;
            const box = pin.getBoundingClientRect();
            if (state.picking && event.detail && Math.hypot(event.clientX - box.left - box.width / 2,
              event.clientY - box.top - box.height / 2) > 13) pickSpot(event.clientX, event.clientY);
            else send(current.key ? { openPin: current.key } : { open: current.number });
          });
          pinNodes.set(key, pin);
          pins.append(pin);
        }
        pin.style.left = x + 'px'; pin.style.top = y + 'px';
        pin.setAttribute('aria-label', mark.label);
        if (pin.firstElementChild.textContent !== String(mark.number)) pin.firstElementChild.textContent = mark.number;
      }
      function addVisitorPin(key, visitor, x, y) {
        let pin = pinNodes.get(key);
        if (!pin) {
          pin = document.createElement('button');
          pin.className = 'visitor';
          const badge = document.createElement('strong');
          badge.append(document.createElement('span'), document.createElement('b'));
          pin.append(badge);
          pin.addEventListener('click', (event) => {
            event.stopPropagation();
            if (event.isTrusted && !state.picking) send({ openVisitor: visitor.key });
          });
          pinNodes.set(key, pin);
          pins.append(pin);
        }
        if (pin.style.left !== x + 'px') pin.style.left = x + 'px';
        if (pin.style.top !== y + 'px') pin.style.top = y + 'px';
        if (pin.getAttribute('aria-label') !== visitor.label) pin.setAttribute('aria-label', visitor.label);
        const chosen = String(visitor.chosen), number = String(visitor.number);
        if (pin.getAttribute('aria-current') !== chosen) pin.setAttribute('aria-current', chosen);
        if (pin.firstChild.firstChild.textContent !== number) pin.firstChild.firstChild.textContent = number;
        if (pin.firstChild.lastChild.textContent !== visitor.name) pin.firstChild.lastChild.textContent = visitor.name;
      }
      const later = () => {
        if (!waiting && (state.marks.length || state.visitors.length)) { waiting = true; requestAnimationFrame(draw); }
      };
      const refresh = () => { current = null; resolvedVisitors = null; lineCache = new WeakMap(); found.clear(); later(); };
      const changes = new MutationObserver((changes) => {
        if (changes.some((change) => change.target !== host &&
          (change.target !== root || change.type !== 'childList' || [...change.addedNodes, ...change.removedNodes].some((node) => node !== host)))) refresh();
      });
      for (const name of ['change', 'hashchange', 'popstate']) addEventListener(name, refresh);
      for (const name of ['animationend', 'transitionend', 'animationcancel', 'transitioncancel'])
        addEventListener(name, refresh, true);
      addEventListener('resize', () => {
        current = null;
        lineCache = new WeakMap();
        found.clear();
        resolvedVisitors = null;
        if (revealVisitor) draw();
        else later();
      });
      // The box for a comment and the keyboard make the page shorter. What the comment is about moves above them.
      let tall = innerHeight, settled;
      addEventListener('resize', () => {
        const shorter = innerHeight < tall;
        tall = innerHeight;
        if (!shorter) return;
        clearTimeout(settled);
        settled = setTimeout(() => {
          const mark = state.marks.find((mark) => mark.chosen), { element, text, fallback } = (mark && spot(mark)) ?? {};
          if ((!element && !fallback) || view().key.startsWith('slide:')) return;
          const point = mark.part.location && pinPoint(mark, element);
          const box = point ? { top: point.y, bottom: point.y, height: 0 } : (text ?? element).getBoundingClientRect(), gap = 16;
          if (box.top >= gap && box.bottom <= innerHeight - gap) return;
          const fits = box.height <= innerHeight - gap * 2;
          scrollBy({ top: fits && box.bottom > innerHeight - gap ? box.bottom - innerHeight + gap : box.top - gap,
            behavior: matchMedia('(prefers-reduced-motion: reduce)').matches ? 'instant' : 'smooth' });
        }, 120);
      });
      addEventListener('scroll', (event) => {
        if (event.target === document || event.target === root || event.target === document.body) {
          if (movesOnScroll) later();
        } else if (scrollWatchers.has(event.target)) later();
      }, { capture: true, passive: true });
      new ResizeObserver(later).observe(root);
      addEventListener('load', refresh, true);

      const mine = (event) => state.picking && event.isTrusted && event.target !== host;
      addEventListener('click', (event) => {
        if (!mine(event)) return;
        event.preventDefault();
        event.stopImmediatePropagation();
        if (!getSelection().isCollapsed) return;
        const box = event.detail === 0 && event.target.getBoundingClientRect?.();
        if (box?.width && box.height) pickSpot(box.left + box.width / 2, box.top + box.height / 2);
        else pickSpot(event.clientX, event.clientY);
      }, true);
      // A selection counts only when the owner's hand made it. The page's own scripts can select text too.
      let touched = -Infinity, chose = false;
      for (const name of ['pointerdown', 'pointerup', 'touchstart', 'touchend', 'keydown']) {
        addEventListener(name, (event) => { if (event.isTrusted) touched = performance.now(); }, { capture: true, passive: true });
      }
      // The page's own controls rest while a part is being chosen.
      for (const name of ['mousedown', 'mouseup', 'pointerdown', 'pointerup', 'touchstart', 'touchend', 'dblclick', 'submit']) {
        addEventListener(name, (event) => {
          if (!mine(event)) return;
          event.stopImmediatePropagation();
          if (name === 'submit' || (name === 'mousedown' && event.target.closest?.('button,input,select,textarea,summary,video,label'))) event.preventDefault();
        }, { capture: true, passive: false });
      }

      let settle;
      document.addEventListener('selectionchange', () => {
        clearTimeout(settle);
        if (!state.picking || getSelection().isCollapsed) { chose = false; return; }
        chose ||= performance.now() - touched < 1500;
        if (!chose) return;
        settle = setTimeout(() => {
          const chosen = getSelection();
          if (!state.picking || chosen.isCollapsed || !chosen.rangeCount) return;
          const picked = chosen.getRangeAt(0), quote = tidy(chosen.toString());
          if (!quote) return;
          const around = picked.commonAncestorContainer, element = around instanceof Element ? around : around.parentElement;
          const before = document.createRange();
          before.selectNodeContents(element);
          before.setEnd(picked.startContainer, picked.startOffset);
          const from = before.toString().length;
          send({ part: { kind: 'words', quote, under: heading(element), slide: slideOf(element),
            view: viewOf(), preview: previewOf(element),
            anchor: `${anchor(element)}|${from}|${from + picked.toString().length}` } });
        }, 350);
      });

      let moved;
      addEventListener('scroll', () => { clearTimeout(moved); moved = setTimeout(() => send({ scroll: scrollY }), 150); }, { passive: true });

      globalThis.unboundMark = (next) => {
        const chosen = chosenVisitor(next), priorChosen = chosenVisitor(state);
        if (next.visitorReveal !== state.visitorReveal) revealVisitor = chosen;
        else if (next.visitors.length === 0) {
          if (state.visitors.length > 0) { suppressReveal = true; revealVisitor = undefined; }
        } else if (suppressReveal) suppressReveal = false;
        else if (chosen !== priorChosen) revealVisitor = chosen;
        if (next.visitors.length !== state.visitors.length || next.visitors.some((pin, i) => {
          const old = state.visitors[i];
          return pin.key !== old.key || pin.nearby !== old.nearby || JSON.stringify(pin.anchor) !== JSON.stringify(old.anchor);
        })) resolvedVisitors = null;
        if (next.picking !== state.picking) {
          if (next.picking) { document.head.append(picks); document.addEventListener('click', heard, true); }
          else { picks.remove(); document.removeEventListener('click', heard, true); getSelection().removeAllRanges(); }
        }
        const observing = state.picking || state.marks.length > 0 || state.visitors.length > 0;
        const observe = next.picking || next.marks.length > 0 || next.visitors.length > 0;
        if (observing !== observe) {
          current = null;
          if (observe) changes.observe(root, { childList: true, characterData: true, subtree: true, attributes: true,
            attributeFilter: ['hidden', 'class', 'style', 'id', 'src', 'alt', 'aria-selected', 'aria-current', 'aria-hidden', 'aria-label', 'data-unbound-current'] });
          else changes.disconnect();
        }
        state = next;
        found.clear();
        draw();
      };

      const blocks = 'h1,h2,h3,h4,h5,h6,p,li,dt,dd,tr,figcaption,blockquote,pre,summary,svg,img';
      const key = (element) => tag(element) + ' ' + (tag(element) === 'svg' ? element.innerHTML : tag(element) === 'img'
        ? element.getAttribute('src') : element.textContent).replace(/\s+/g, ' ').trim();
      // Goes back to where the reader was and shows for a moment what is new.
      globalThis.unboundResume = ({ scroll, before, after, tint }) => {
        if (scroll != null) scrollTo({ top: scroll, behavior: 'instant' });
        const chosen = chosenVisitor(state);
        if (chosen) { revealVisitor = chosen; draw(); }
        if (before == null) return;
        const read = (html) => [...new DOMParser().parseFromString(html, 'text/html').querySelectorAll(blocks)].map(key);
        const old = new Set(read(before)), all = read(after), fresh = new Set(all.filter((name) => !old.has(name)));
        if (!fresh.size || (all.length > 5 && all.filter((name) => fresh.has(name)).length > all.length * 0.6)) return;
        const changed = [...document.body.querySelectorAll(blocks)].filter((element) => fresh.has(key(element)));
        for (const element of changed) {
          if (changed.some((other) => other !== element && element.contains(other))) continue;
          const look = { backgroundColor: tint, boxShadow: `0 0 0 6px ${tint}`, borderRadius: '8px' };
          element.animate([look, { ...look, offset: 0.8 }, {}], { duration: 7000, easing: 'ease-out' });
        }
        if (!chosen && scroll == null && !changed[0]?.closest('section.slide')) changed[0]?.scrollIntoView({ block: 'center', behavior: 'instant' });
      };
    })();
    """#
}

/// Where the reader was before a page changed, and what it said then.
struct OCPageResume: Encodable, Equatable {
    var scroll: Double?
    var before: String?
    var after: String?
    var tint: String

    var call: String { "unboundResume(\(OCPageMarks.json(self))); null" }
}

/// Kept while an artifact is open, so an update by the agent doesn't lose the reader's place.
@MainActor final class OCPagePlace {
    var scroll: Double?
    var webPath: String?
    var readWebScroll: (() -> Double?)?
    var nativeScroll: Double?
    var markdown: OCMarkdownPlace?
    var readMarkdown: (() -> OCMarkdownPlace?)?
    var sourceScroll: Double?
    var activeSourceReader: UUID?
    var slide = 0
    var pdf: OCArtifactReturn.Reading.PDFPlace?
    var readPDF: (() -> OCArtifactReturn.Reading.PDFPlace?)?
    /// The text of the page before it changed, to show what is new.
    var before: String?
}

/// What the owner did in a page.
enum OCPageMark {
    enum Placement: String {
        case missing, otherView, unknownView

        var explanation: String {
            switch self {
            case .missing: String(localized: "Can’t find this spot in this revision.")
            case .otherView: String(localized: "This comment is on another view.")
            case .unknownView: String(localized: "The original view wasn’t recorded. Your comment is kept here.")
            }
        }
    }

    case part(OCValue)
    case open(Int)
    case openPin(UUID)
    case openVisitor(String)
    case scroll(Double)
    case showSlide(Int)
    case placements([String: Placement])
    case visitorPlacements([String: Bool], paper: String?)

    init?(_ body: Any) {
        guard JSONSerialization.isValidJSONObject(body), let data = try? JSONSerialization.data(withJSONObject: body),
              let value = try? JSONDecoder().decode(OCValue.self, from: data) else { return nil }
        if value["part"] != .null { self = .part(value["part"]) }
        else if let number = value["open"].int { self = .open(number) }
        else if let id = value["openPin"].string.flatMap(UUID.init(uuidString:)) { self = .openPin(id) }
        else if let key = value["openVisitor"].string, !key.isEmpty, key.utf8.count <= 1024 { self = .openVisitor(key) }
        else if let scroll = (body as? [String: Any])?["scroll"] as? Double, scroll.isFinite { self = .scroll(max(scroll, 0)) }
        else if let index = value["showSlide"].int, (0...10_000).contains(index) { self = .showSlide(index) }
        else if let values = (body as? [String: Any])?["visitorPlacements"] as? [String: Bool] {
            let paper = (body as? [String: Any])?["paper"] as? String
            self = .visitorPlacements(values, paper: paper?.range(of: #"^#[0-9a-fA-F]{6}$"#, options: .regularExpression) != nil ? paper : nil)
        }
        else if value["placements"] != .null {
            self = .placements(value["placements"].object.compactMapValues { $0.string.flatMap(Placement.init(rawValue:)) })
        }
        else { return nil }
    }
}
