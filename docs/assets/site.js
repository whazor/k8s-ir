const one = (selector) => document.querySelector(selector);
const all = (selector) => [...document.querySelectorAll(selector)];
const svgIcon = (name) => '<svg class="icon" aria-hidden="true"><use href="assets/icons.svg#' + name + '"/></svg>';
const root = document.documentElement;
const theme = one('#theme');
function themeButton() {
  const dark = root.dataset.theme === 'dark';
  theme.innerHTML = svgIcon(dark ? 'sun' : 'moon');
  theme.setAttribute('aria-label', dark ? 'Use light theme' : 'Use dark theme');
}
themeButton();
theme.onclick = () => {
  root.dataset.theme = root.dataset.theme === 'dark' ? 'light' : 'dark';
  try { localStorage.setItem('theme', root.dataset.theme); } catch {}
  themeButton();
};

function wrap(node, className) {
  const div = document.createElement('div');
  div.className = className;
  node.before(div);
  div.append(node);
  return div;
}
all('article table').forEach(table => wrap(table, 'table'));
let toast;
all('pre').forEach(pre => {
  const box = wrap(pre, 'snippet');
  const code = pre.querySelector('code');
  const command = code.innerText.trimEnd();
  if (code.classList.contains('language-bash') && !command.includes('\n')) code.classList.add('shell');
  const button = document.createElement('button');
  button.innerHTML = svgIcon('copy');
  button.setAttribute('aria-label', 'Copy code');
  box.append(button);
  button.onclick = async () => {
    try {
      await navigator.clipboard.writeText(command);
      button.innerHTML = svgIcon('check');
      button.classList.add('done');
      one('.status').textContent = 'Copied to clipboard';
    } catch {
      const selection = window.getSelection();
      selection.selectAllChildren(code);
      one('.status').textContent = 'Code selected. Press Ctrl+C or ⌘C to copy.';
    }
    clearTimeout(toast);
    toast = setTimeout(() => one('.status').textContent = '', 2000);
    setTimeout(() => {
      button.innerHTML = svgIcon('copy');
      button.classList.remove('done');
    }, 1700);
  };
});

const sections = all('article h2');
const links = all('.outline nav a');
function trackSection() {
  const atEnd = window.scrollY > 0 && window.innerHeight + window.scrollY >= root.scrollHeight - 3;
  const current = atEnd ? sections.length - 1 : Math.max(0, sections.findLastIndex(h => h.getBoundingClientRect().top <= 124));
  links.forEach((link, i) => {
    if (i === current) link.setAttribute('aria-current', 'location');
    else link.removeAttribute('aria-current');
  });
}
addEventListener('scroll', trackSection, {passive:true});
addEventListener('resize', trackSection);
trackSection();

const navigation = one('#navigation');
const toggle = one('#open-nav');
function showNav(visible) {
  navigation.classList.toggle('visible', visible);
  one('.shade').hidden = !visible;
  document.body.classList.toggle('nav-open', visible);
  toggle.setAttribute('aria-expanded', visible);
  toggle.setAttribute('aria-label', visible ? 'Close navigation' : 'Open navigation');
  toggle.innerHTML = svgIcon(visible ? 'close' : 'menu');
  one('main').inert = visible;
  if (visible) navigation.querySelector('[aria-current]').focus();
}
toggle.onclick = () => showNav(one('.shade').hidden);
one('.shade').onclick = () => showNav(false);
matchMedia('(max-width:780px)').onchange = () => showNav(false);

const dialog = one('dialog');
const input = one('dialog input');
const results = one('#results');
if (!/Mac|iPhone|iPad/.test(navigator.platform)) one('#find kbd').textContent = 'Ctrl K';
function search() {
  const query = input.value.toLowerCase().trim();
  const words = query.split(/\s+/);
  const hits = [];
  for (const [url, page, title, body] of searchIndex) {
    if (!query && url.includes('#')) continue;
    const full = (page + ' ' + body).toLowerCase();
    if (!words.every(word => full.includes(word))) continue;
    const heading = title.toLowerCase();
    const weight = Number(heading === query) * 10 + Number(heading.includes(query)) * 4
      + words.filter(word => heading.includes(word)).length;
    hits.push({url, page, title, body, weight});
  }
  results.replaceChildren();
  for (const {url, page, title, body} of hits.sort((a,b) => b.weight - a.weight).slice(0, 15)) {
    const link = document.createElement('a');
    link.href = url;
    link.textContent = page === title ? page : page + ' / ' + title;
    const preview = document.createElement('small');
    const content = body.slice(title.length).trim();
    const start = Math.max(0, content.toLowerCase().indexOf(words[0]) - 34);
    preview.textContent = (start ? '…' : '') + content.slice(start, start + 136);
    link.append(preview);
    link.onclick = () => dialog.close();
    results.append(link);
  }
  if (!hits.length) results.innerHTML = '<p>No matching pages. Try a command or a shorter phrase.</p>';
  results.scrollTop = 0;
}
function openSearch() {
  showNav(false);
  input.value = '';
  search();
  dialog.showModal();
  input.focus();
}
one('#find').onclick = openSearch;
one('dialog button').onclick = () => dialog.close();
dialog.onclick = e => { if (e.target === dialog) dialog.close(); };
input.oninput = search;
document.addEventListener('keydown', e => {
  if (!dialog.open && document.querySelector('dialog:modal')) return;
  if ((e.key.toLowerCase() === 'k' && (e.ctrlKey || e.metaKey)) || (e.key === '/' && !dialog.open)) {
    e.preventDefault();
    openSearch();
  } else if (dialog.open) {
    const items = [input, ...all('#results a')];
    const i = items.indexOf(document.activeElement);
    if (e.key === 'Enter' && i === 0) items[1]?.click();
    if (e.key === 'ArrowDown' || e.key === 'ArrowUp') {
      e.preventDefault();
      items[(i + (e.key === 'ArrowDown' ? 1 : -1) + items.length) % items.length].focus();
    }
  } else if (e.key === 'Escape' && !one('.shade').hidden) {
    showNav(false);
    toggle.focus();
  }
});
