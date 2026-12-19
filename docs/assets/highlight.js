// Use CodeMirror's tokenizer without turning read-only examples into editors.
function highlightCode(node, language) {
  const modes = {
    bash: 'shell', sh: 'shell', shell: 'shell', python: 'python', py: 'python',
    starlark: 'python', bazel: 'python', yaml: 'yaml', yml: 'yaml', sql: 'text/x-pgsql',
    json: 'application/json', javascript: 'javascript', js: 'javascript', cjs: 'javascript',
    c: 'text/x-csrc', html: 'text/html', css: 'text/css',
  };
  const mode = modes[language];
  if (!mode) return;
  const tokens = document.createDocumentFragment();
  const source = node.textContent;
  // Shell mode only recognizes a fixed set of commands. Include local
  // executables and tools such as bazel and kubectl in command position.
  const commands = mode === 'shell' ? source.split('\n').map(line =>
    line.match(/^[./\w-]+(?=\s|$)/)?.[0].length ?? 0) : [];
  CodeMirror.runMode(source, mode, (text, style, line, column) => {
    if (!style && column < commands[line]) style = 'builtin';
    if (mode === 'python' && /^(load|k8s_\w+)$/.test(text)) style = 'builtin';
    if (style) {
      const span = document.createElement('span');
      span.className = 'cm-' + style.replace(/ +/g, ' cm-');
      span.textContent = text;
      tokens.append(span);
    } else {
      tokens.append(text);
    }
  });
  node.replaceChildren(tokens);
  node.classList.add('cm-source');
}

for (const block of document.querySelectorAll('pre > code')) {
  const language = [...block.classList].find(name => name.startsWith('language-'));
  if (language) highlightCode(block, language.slice(9));
}
