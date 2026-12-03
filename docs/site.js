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
  }

  const copy = document.getElementById('copy');
  if (navigator.clipboard?.writeText) {
    copy.hidden = false;
    copy.addEventListener('click', async () => {
      const status = document.getElementById('copy-status');
      status.textContent = '';
      try {
        await navigator.clipboard.writeText(document.getElementById('commands').textContent);
        status.textContent = '命令已复制。';
      } catch {
        status.textContent = '请选中上方命令，按 ⌘C 手动复制。';
      }
    });
  }
})();
