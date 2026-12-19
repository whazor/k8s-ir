(() => {
  const sprite = document.querySelector('#fixture-graph use').getAttribute('href').split('#')[0];
  const svgIcon = name => `<svg class="icon" aria-hidden="true"><use href="${sprite}#${name}"/></svg>`;
  const {files, rules} = JSON.parse(document.querySelector('#fixture-sources').textContent);
  const panel = document.createElement('dialog');
  panel.className = 'fixture-source';
  panel.id = 'fixture-source';
  panel.setAttribute('aria-label', 'Fixture source');
  panel.innerHTML = `<button class="source-close" aria-label="Close source">${svgIcon('close')}</button>
    <div class="source-stack" tabindex="0"></div>`;
  document.body.append(panel);
  const stack = panel.querySelector('.source-stack');
  const close = panel.querySelector('.source-close');
  let active, timer;

  function dismiss() {
    clearTimeout(timer);
    if (active) active.setAttribute('aria-expanded', 'false');
    active = null;
    panel.close();
  }

  function sourceSection(names) {
    const section = document.createElement('section');
    section.innerHTML = `<div class="source-bar"><span></span><button>${svgIcon('copy')}</button></div>
      <pre><code></code></pre>`;
    const header = section.querySelector('span');
    const code = section.querySelector('code');
    const copy = section.querySelector('button');

    function select(name) {
      const file = name in files;
      const label = file || name.startsWith('//') ? name : 'BUILD.bazel · :' + name;
      if (names.length === 1) header.textContent = label;
      for (const button of header.children) {
        button.setAttribute('aria-pressed', button.dataset.name === name);
      }
      code.textContent = file ? files[name] : rules[name];
      highlightCode(code, file ? name.split('.').pop() : 'starlark');
      code.parentElement.scrollLeft = 0;
      copy.setAttribute('aria-label', 'Copy ' + label);
      copy.innerHTML = svgIcon('copy');
    }

    if (names.length > 1) {
      for (const name of names) {
        const button = document.createElement('button');
        button.dataset.name = name;
        button.textContent = name in files ? name : ':' + name;
        button.onclick = () => {
          select(name);
          stack.scrollTop = section.offsetTop - stack.offsetTop;
        };
        header.append(button);
      }
    }
    select(names[0]);
    copy.onclick = async () => {
      try {
        await navigator.clipboard.writeText(code.textContent);
        copy.innerHTML = svgIcon('check');
        setTimeout(() => { copy.innerHTML = svgIcon('copy'); }, 1500);
      } catch {
        getSelection().selectAllChildren(code);
      }
    };
    return section;
  }

  function show(button, pin) {
    clearTimeout(timer);
    if (panel.matches(':modal')) return;
    dismiss();
    active = button;
    active.setAttribute('aria-expanded', 'true');
    const [primary, ...related] = button.dataset.source.split(' ');
    stack.replaceChildren(sourceSection([primary]));
    if (related.length) stack.append(sourceSection(related));
    stack.scrollTop = 0;
    panel.style.removeProperty('left');
    panel.style.removeProperty('top');
    panel.style.removeProperty('max-height');
    if (pin) {
      panel.showModal();
      return;
    }
    // A hover preview must never steal keyboard focus from the document.
    panel.open = true;
    const rect = button.getBoundingClientRect();
    const width = panel.offsetWidth;
    const above = rect.top;
    const below = innerHeight - rect.bottom;
    const x = rect.right + width + 20 < innerWidth ? rect.right + 10 :
      rect.left > width + 20 ? rect.left - width - 10 : (innerWidth - width) / 2;
    const beside = x > rect.right || x + width < rect.left;
    if (!beside) panel.style.maxHeight = Math.max(0, Math.max(above, below) - 16) + 'px';
    const height = panel.offsetHeight;
    const y = beside ? rect.top : above > below ? rect.top - height - 8 : rect.bottom + 8;
    panel.style.left = x + 'px';
    panel.style.top = Math.max(8, Math.min(y, innerHeight - height - 8)) + 'px';
  }

  function leave() {
    clearTimeout(timer);
    if (!panel.matches(':modal')) timer = setTimeout(dismiss, 180);
  }

  for (const button of document.querySelectorAll('.fixture-flow [data-source]')) {
    button.setAttribute('aria-controls', panel.id);
    button.setAttribute('aria-haspopup', 'dialog');
    button.setAttribute('aria-expanded', 'false');
    button.onpointerenter = event => {
      if (event.pointerType !== 'mouse') return;
      clearTimeout(timer);
      timer = setTimeout(() => show(button, false), 230);
    };
    button.onpointerleave = leave;
    button.onclick = () => show(button, true);
  }
  panel.onpointerenter = () => clearTimeout(timer);
  panel.onpointerleave = leave;
  panel.oncancel = close.onclick = dismiss;
  panel.onclick = event => { if (event.target === panel) dismiss(); };
  function hidePreview() {
    if (!panel.matches(':modal')) dismiss();
  }
  addEventListener('scroll', hidePreview, {passive: true});
  addEventListener('resize', hidePreview);
  document.addEventListener('keydown', event => {
    if (event.key === 'Escape') hidePreview();
  });
})();
