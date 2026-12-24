// 正文已在 HTML 中完整输出；脚本负责目录高亮、安装方式切换和一键复制 AI 提示词。
const guide = document.querySelector('.guide');
if (guide) {
  const sections = [...guide.querySelectorAll('.guide-section')];
  const links = [...guide.querySelectorAll('.steps a')];
  let scheduled = false;
  const update = () => {
    scheduled = false;
    const boundary = guide.querySelector('.steps').getBoundingClientRect().top + 100;
    let current = 0;
    sections.forEach((section, i) => {
      if (section.getBoundingClientRect().top <= boundary) current = i;
    });
    links.forEach((link, i) => {
      link.parentElement.classList.toggle('now', i === current);
      link.parentElement.classList.toggle('done', i < current);
      if (i === current) link.setAttribute('aria-current', 'step');
      else link.removeAttribute('aria-current');
    });
  };
  const schedule = () => {
    if (!scheduled) { scheduled = true; requestAnimationFrame(update); }
  };
  addEventListener('scroll', schedule, { passive: true });
  addEventListener('resize', schedule, { passive: true });
  addEventListener('hashchange', schedule);
  addEventListener('load', schedule);
  update();
}

// 安装方式 Tab 切换（AI 安装提示词 / 手动安装，及 iOS / Android 子切页）
document.querySelectorAll('[data-tabs]').forEach(group => {
  const buttons = [...group.querySelectorAll(':scope > .tab-bar [data-tab]')];
  const panels = [...group.querySelectorAll(':scope > [data-tab-panel]')];
  const activate = key => {
    buttons.forEach(btn => {
      const on = btn.dataset.tab === key;
      btn.classList.toggle('is-active', on);
      btn.setAttribute('aria-selected', on ? 'true' : 'false');
    });
    panels.forEach(panel => {
      panel.hidden = panel.dataset.tabPanel !== key;
    });
  };
  buttons.forEach(btn => {
    btn.addEventListener('click', () => activate(btn.dataset.tab));
  });
});

// 一键复制 AI 安装提示词或命令
document.addEventListener('click', async event => {
  const button = event.target.closest('[data-copy-target]');
  if (!button) return;
  const target = document.getElementById(button.dataset.copyTarget);
  if (!target) return;
  const text = target.textContent.trim();
  let ok = false;
  try {
    if (navigator.clipboard?.writeText) {
      await navigator.clipboard.writeText(text);
      ok = true;
    }
  } catch (_) {}
  if (!ok) {
    try {
      const ta = document.createElement('textarea');
      ta.value = text;
      ta.setAttribute('readonly', '');
      ta.style.position = 'fixed';
      ta.style.opacity = '0';
      document.body.appendChild(ta);
      ta.select();
      ok = document.execCommand('copy');
      ta.remove();
    } catch (_) {}
  }
  const orig = button.dataset.origText || button.textContent;
  button.dataset.origText = orig;
  button.textContent = ok ? '已复制提示词 ✓' : '复制失败，请手动选中复制';
  button.classList.toggle('is-copied', ok);
  clearTimeout(button._copyTimer);
  button._copyTimer = setTimeout(() => {
    button.textContent = orig;
    button.classList.remove('is-copied');
  }, 2200);
});
