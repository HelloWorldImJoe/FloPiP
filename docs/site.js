(() => {
  // 自定义域名时在这里填写完整的 GitHub 仓库地址，例如 https://github.com/OWNER/REPO。
  const customRepository = 'https://github.com/HelloWorldImJoe/FloPiP';
  const { hostname, pathname } = window.location;
  const owner = /^([a-z0-9-]+)\.github\.io$/i.exec(hostname)?.[1];
  const project = pathname.split('/').filter(Boolean)[0];
  const repo = !project || project === 'index.html' ? hostname : project;
  const repositoryURL = customRepository || (owner && /^[a-z0-9_.-]+$/i.test(repo)
    ? `https://github.com/${owner}/${repo}` : '');

  if (repositoryURL) {
    document.querySelectorAll('[data-repo]').forEach(link => {
      link.href = repositoryURL;
      link.hidden = false;
    });
    document.querySelectorAll('[data-repo-file]').forEach(link => {
      const file = link.getAttribute('data-repo-file');
      if (!file) return;
      link.href = `${repositoryURL}/blob/master/${file}`;
      link.hidden = false;
    });
  }

  document.querySelectorAll('[data-year]').forEach(node => {
    node.textContent = new Date().getFullYear();
  });

  const header = document.querySelector('.site-header');
  if (header) {
    const updateHeader = () => header.classList.toggle('scrolled', window.scrollY > 8);
    updateHeader();
    window.addEventListener('scroll', updateHeader, { passive: true });
  }

  const copy = document.getElementById('copy');
  const status = document.getElementById('copy-status');
  const commands = document.getElementById('commands');
  if (copy && status && commands && navigator.clipboard?.writeText) {
    copy.hidden = false;
    copy.addEventListener('click', async () => {
      status.textContent = '';
      try {
        await navigator.clipboard.writeText(commands.textContent);
        status.textContent = '命令已复制。';
      } catch {
        status.textContent = '请选中上方命令，按 ⌘C 手动复制。';
      }
    });
  }
})();
