import { api } from './api.js';
import { t } from './i18n.js';
import { collectDroppedItems } from './transfer.js';
import { formatBytes } from './transfer-queue.js';

const $ = (id) => document.getElementById(id);

function svgEl(paths, size = 15) {
  const ns = 'http://www.w3.org/2000/svg';
  const svg = document.createElementNS(ns, 'svg');
  svg.setAttribute('viewBox', '0 0 16 16');
  svg.setAttribute('width', String(size));
  svg.setAttribute('height', String(size));
  svg.setAttribute('fill', 'none');
  svg.setAttribute('stroke', 'currentColor');
  svg.setAttribute('stroke-width', '1.5');
  svg.setAttribute('stroke-linecap', 'round');
  svg.setAttribute('stroke-linejoin', 'round');
  svg.setAttribute('aria-hidden', 'true');
  for (const d of paths) {
    const p = document.createElementNS(ns, 'path');
    p.setAttribute('d', d);
    svg.append(p);
  }
  return svg;
}

const ICONS = {
  folder: () => svgEl(['M2 4.5A1.5 1.5 0 0 1 3.5 3h2.7l1.3 1.5h5A1.5 1.5 0 0 1 14 6v5.5a1.5 1.5 0 0 1-1.5 1.5h-9A1.5 1.5 0 0 1 2 11.5z']),
  file: () => svgEl(['M4 2.5h5l3 3v8a1 1 0 0 1-1 1H4a1 1 0 0 1-1-1v-10a1 1 0 0 1 1-1z', 'M9 2.5v3h3']),
  drive: () => svgEl(['M2.5 5.5A1.5 1.5 0 0 1 4 4h8a1.5 1.5 0 0 1 1.5 1.5v5A1.5 1.5 0 0 1 12 12H4a1.5 1.5 0 0 1-1.5-1.5z', 'M10.5 8h.01']),
  download: () => svgEl(['M8 2.5v7.5', 'M5.25 7.25 8 10l2.75-2.75', 'M3 12.5h10']),
  upload: () => svgEl(['M8 10V2.5', 'M5.25 5.25 8 2.5l2.75 2.75', 'M3 12.5h10']),
  newFolder: () => svgEl(['M2 4.5A1.5 1.5 0 0 1 3.5 3h2.7l1.3 1.5h5A1.5 1.5 0 0 1 14 6v5.5a1.5 1.5 0 0 1-1.5 1.5h-9A1.5 1.5 0 0 1 2 11.5z', 'M8 7v3.5', 'M6.25 8.75h3.5']),
  up: () => svgEl(['M8 12.5v-9', 'M4.5 7 8 3.5 11.5 7']),
  refresh: () => svgEl(['M13 8a5 5 0 1 1-1.2-3.25', 'M13 2.75v2.75h-2.75']),
  rename: () => svgEl(['M3 13h2.5l6.75-6.75a1.4 1.4 0 0 0-2-2L3.5 11v2z', 'M8.75 5.25l2 2']),
  trash: () => svgEl(['M3 4.5h10', 'M6 4.5V3h4v1.5', 'M4.5 4.5l.6 8.2a1 1 0 0 0 1 .8h3.8a1 1 0 0 0 1-.8l.6-8.2']),
  close: () => svgEl(['M4 4l8 8', 'M12 4l-8 8']),
};

function formatDate(unixSec) {
  const n = Number(unixSec) || 0;
  if (n <= 0) return '—';
  const d = new Date(n * 1000);
  const pad = (v) => String(v).padStart(2, '0');
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${pad(d.getHours())}:${pad(d.getMinutes())}`;
}

function triggerDownloadUrl(url) {
  const a = document.createElement('a');
  a.href = url;
  a.rel = 'noopener';
  a.style.display = 'none';
  document.body.appendChild(a);
  a.click();
  setTimeout(() => a.remove(), 1000);
}

function buildBreadcrumbs(path, separator) {
  if (!path) return [];
  if (separator === '\\') {
    const clean = path.replace(/[\\/]+$/, '');
    if (/^[a-zA-Z]:$/.test(clean)) {
      return [{ label: clean + '\\', path: clean + '\\' }];
    }
    const parts = clean.split('\\').filter(Boolean);
    const out = [];
    let acc = '';
    for (let i = 0; i < parts.length; i++) {
      if (i === 0 && /^[a-zA-Z]:$/.test(parts[0])) {
        acc = parts[0] + '\\';
        out.push({ label: acc, path: acc });
      } else {
        acc = acc.endsWith('\\') ? acc + parts[i] : acc + '\\' + parts[i];
        out.push({ label: parts[i], path: acc });
      }
    }
    return out;
  }
  const out = [{ label: '/', path: '/' }];
  const parts = path.split('/').filter(Boolean);
  let acc = '';
  for (const part of parts) {
    acc += '/' + part;
    out.push({ label: part, path: acc });
  }
  return out;
}

function localizedRootLabel(root) {
  if (root.kind === 'downloads') return t('files.rootDownloads');
  if (root.kind === 'desktop') return t('files.rootDesktop');
  if (root.kind === 'documents') return t('files.rootDocuments');
  if (root.kind === 'home') return t('files.rootHome');
  return root.label;
}

export function installFileBrowser({
  dialog,
  triggerButton,
  getHost,
  enqueueUpload,
  showToast,
  closeOtherPanels,
  clearHideTimer,
  scheduleHide,
  restoreStageFocus,
}) {
  let roots = [];
  let separator = '/';
  let currentPath = '';
  let parentPath = '';
  let entries = [];
  let truncated = false;
  let showHidden = false;
  let filterText = '';
  let loading = false;
  let errorText = '';
  let selected = new Set();
  let lastClickedIndex = -1;
  let inlinePrompt = null; // { type: 'mkdir' | 'rename' | 'delete', target?, value? }
  let loadSeq = 0;
  let dragOverCount = 0;
  let built = false;

  let els = {};

  function getVisibleEntries() {
    const q = filterText.trim().toLowerCase();
    if (!q) return entries;
    return entries.filter((e) => e.name.toLowerCase().includes(q));
  }

  function folderDisplayName(p) {
    if (!p) return '';
    if (p === '/') return '/';
    const trimmed = p.replace(/[\\/]+$/, '');
    const idx = Math.max(trimmed.lastIndexOf('/'), trimmed.lastIndexOf('\\'));
    return idx >= 0 ? trimmed.slice(idx + 1) || trimmed : trimmed;
  }

  function buildDOM() {
    if (built) return;
    built = true;
    dialog.className = 'fileDialog';

    const shell = document.createElement('div');
    shell.className = 'fbShell';

    // Header
    const header = document.createElement('div');
    header.className = 'fbHeader';
    const titleWrap = document.createElement('div');
    titleWrap.className = 'fbTitleWrap';
    const titleEl = document.createElement('h2');
    titleEl.className = 'fbTitle';
    const hostBadge = document.createElement('span');
    hostBadge.className = 'fbHostBadge';
    titleWrap.append(titleEl, hostBadge);

    const closeBtn = document.createElement('button');
    closeBtn.type = 'button';
    closeBtn.className = 'fbIconBtn fbCloseBtn';
    closeBtn.append(ICONS.close());
    closeBtn.onclick = () => close();
    header.append(titleWrap, closeBtn);

    // Navigation bar
    const navBar = document.createElement('div');
    navBar.className = 'fbNavBar';
    const upBtn = document.createElement('button');
    upBtn.type = 'button';
    upBtn.className = 'fbIconBtn';
    upBtn.append(ICONS.up());
    upBtn.onclick = () => {
      if (parentPath) void loadDirectory(parentPath);
    };

    const refreshBtn = document.createElement('button');
    refreshBtn.type = 'button';
    refreshBtn.className = 'fbIconBtn';
    refreshBtn.append(ICONS.refresh());
    refreshBtn.onclick = () => {
      if (currentPath) void loadDirectory(currentPath);
      else void initAndLoad();
    };

    const crumbsWrap = document.createElement('div');
    crumbsWrap.className = 'fbCrumbs';

    const pathInput = document.createElement('input');
    pathInput.type = 'text';
    pathInput.className = 'fbPathInput';
    pathInput.hidden = true;
    pathInput.spellcheck = false;
    pathInput.autocomplete = 'off';
    const commitPathInput = () => {
      const next = pathInput.value.trim();
      pathInput.hidden = true;
      crumbsWrap.hidden = false;
      if (next && next !== currentPath) void loadDirectory(next);
    };
    pathInput.addEventListener('keydown', (e) => {
      if (e.key === 'Enter') {
        e.preventDefault();
        commitPathInput();
      } else if (e.key === 'Escape') {
        e.preventDefault();
        e.stopPropagation();
        pathInput.hidden = true;
        crumbsWrap.hidden = false;
      }
    });
    pathInput.addEventListener('blur', () => {
      pathInput.hidden = true;
      crumbsWrap.hidden = false;
    });

    crumbsWrap.addEventListener('dblclick', (e) => {
      if (e.target.closest('button')) return;
      pathInput.value = currentPath;
      crumbsWrap.hidden = true;
      pathInput.hidden = false;
      pathInput.focus();
      pathInput.select();
    });

    const filterInput = document.createElement('input');
    filterInput.type = 'search';
    filterInput.className = 'fbFilterInput';
    filterInput.addEventListener('input', () => {
      filterText = filterInput.value;
      renderList();
    });
    filterInput.addEventListener('keydown', (e) => {
      if (e.key === 'Escape' && filterInput.value) {
        e.preventDefault();
        e.stopPropagation();
        filterInput.value = '';
        filterText = '';
        renderList();
      }
    });

    const hiddenBtn = document.createElement('button');
    hiddenBtn.type = 'button';
    hiddenBtn.className = 'fbChipBtn';
    hiddenBtn.setAttribute('aria-pressed', 'false');
    hiddenBtn.onclick = () => {
      showHidden = !showHidden;
      hiddenBtn.setAttribute('aria-pressed', String(showHidden));
      if (currentPath) void loadDirectory(currentPath);
    };

    navBar.append(upBtn, refreshBtn, crumbsWrap, pathInput, filterInput, hiddenBtn);

    // Action bar
    const actionBar = document.createElement('div');
    actionBar.className = 'fbActionBar';

    const fileInput = document.createElement('input');
    fileInput.type = 'file';
    fileInput.multiple = true;
    fileInput.hidden = true;
    fileInput.onchange = () => {
      const files = Array.from(fileInput.files || []);
      fileInput.value = '';
      if (files.length > 0) void uploadLocalFiles(files);
    };

    const folderInput = document.createElement('input');
    folderInput.type = 'file';
    folderInput.multiple = true;
    folderInput.setAttribute('webkitdirectory', '');
    folderInput.hidden = true;
    folderInput.onchange = () => {
      const files = Array.from(folderInput.files || []);
      folderInput.value = '';
      if (files.length > 0) void uploadLocalFiles(files);
    };

    const uploadFilesBtn = document.createElement('button');
    uploadFilesBtn.type = 'button';
    uploadFilesBtn.className = 'fbBtn fbPrimary';
    uploadFilesBtn.append(ICONS.upload(), document.createElement('span'));
    uploadFilesBtn.onclick = () => fileInput.click();

    const uploadFolderBtn = document.createElement('button');
    uploadFolderBtn.type = 'button';
    uploadFolderBtn.className = 'fbBtn';
    uploadFolderBtn.append(ICONS.folder(), document.createElement('span'));
    uploadFolderBtn.onclick = () => folderInput.click();

    const newFolderBtn = document.createElement('button');
    newFolderBtn.type = 'button';
    newFolderBtn.className = 'fbBtn';
    newFolderBtn.append(ICONS.newFolder(), document.createElement('span'));
    newFolderBtn.onclick = () => openInlinePrompt({ type: 'mkdir', value: '' });

    const sep = document.createElement('span');
    sep.className = 'fbSep';

    const downloadSelBtn = document.createElement('button');
    downloadSelBtn.type = 'button';
    downloadSelBtn.className = 'fbBtn';
    downloadSelBtn.append(ICONS.download(), document.createElement('span'));
    downloadSelBtn.onclick = () => void downloadSelected();

    const renameSelBtn = document.createElement('button');
    renameSelBtn.type = 'button';
    renameSelBtn.className = 'fbBtn';
    renameSelBtn.append(ICONS.rename(), document.createElement('span'));
    renameSelBtn.onclick = () => {
      const target = getSingleSelectedEntry();
      if (target) openInlinePrompt({ type: 'rename', target, value: target.name });
    };

    const trashSelBtn = document.createElement('button');
    trashSelBtn.type = 'button';
    trashSelBtn.className = 'fbBtn fbDanger';
    trashSelBtn.append(ICONS.trash(), document.createElement('span'));
    trashSelBtn.onclick = () => {
      if (selected.size > 0) openInlinePrompt({ type: 'delete', targets: Array.from(selected) });
    };

    actionBar.append(
      fileInput, folderInput,
      uploadFilesBtn, uploadFolderBtn, newFolderBtn,
      sep,
      downloadSelBtn, renameSelBtn, trashSelBtn
    );

    // Inline prompt bar (for mkdir / rename / confirm trash)
    const promptBar = document.createElement('form');
    promptBar.className = 'fbPromptBar';
    promptBar.hidden = true;
    const promptLabel = document.createElement('span');
    promptLabel.className = 'fbPromptLabel';
    const promptInput = document.createElement('input');
    promptInput.type = 'text';
    promptInput.className = 'fbPromptInput';
    const promptConfirm = document.createElement('button');
    promptConfirm.type = 'submit';
    promptConfirm.className = 'fbBtn fbPrimary';
    const promptCancel = document.createElement('button');
    promptCancel.type = 'button';
    promptCancel.className = 'fbBtn';
    promptCancel.onclick = () => closeInlinePrompt();
    promptBar.append(promptLabel, promptInput, promptConfirm, promptCancel);
    promptBar.addEventListener('submit', (e) => {
      e.preventDefault();
      void submitInlinePrompt();
    });
    promptBar.addEventListener('keydown', (e) => {
      if (e.key === 'Escape') {
        e.preventDefault();
        e.stopPropagation();
        closeInlinePrompt();
      }
    });

    // Main split body
    const body = document.createElement('div');
    body.className = 'fbBody';

    const sidebar = document.createElement('aside');
    sidebar.className = 'fbSidebar';

    const mainPane = document.createElement('div');
    mainPane.className = 'fbMain';

    const listHeader = document.createElement('div');
    listHeader.className = 'fbListHead';
    const selectAllCb = document.createElement('input');
    selectAllCb.type = 'checkbox';
    selectAllCb.className = 'fbCheck';
    selectAllCb.onchange = () => {
      const visible = getVisibleEntries();
      if (selectAllCb.checked) {
        for (const item of visible) selected.add(item.path);
      } else {
        for (const item of visible) selected.delete(item.path);
      }
      renderList();
    };
    const headName = document.createElement('span');
    headName.className = 'fbColName';
    const headSize = document.createElement('span');
    headSize.className = 'fbColSize';
    const headDate = document.createElement('span');
    headDate.className = 'fbColDate';
    const headAct = document.createElement('span');
    headAct.className = 'fbColAct';
    listHeader.append(selectAllCb, headName, headSize, headDate, headAct);

    const listBody = document.createElement('div');
    listBody.className = 'fbListBody';

    const dropOverlay = document.createElement('div');
    dropOverlay.className = 'fbDropOverlay';
    dropOverlay.hidden = true;
    const dropOverlayText = document.createElement('div');
    dropOverlayText.className = 'fbDropOverlayText';
    dropOverlay.append(dropOverlayText);

    mainPane.append(listHeader, listBody, dropOverlay);
    body.append(sidebar, mainPane);

    // Drag-and-drop directly onto file browser pane
    mainPane.addEventListener('dragenter', (e) => {
      if (!Array.from(e.dataTransfer?.types || []).includes('Files')) return;
      e.preventDefault();
      e.stopPropagation();
      dragOverCount++;
      dropOverlayText.textContent = t('files.dropHere', { name: folderDisplayName(currentPath) || '/' });
      dropOverlay.hidden = false;
    });
    mainPane.addEventListener('dragover', (e) => {
      if (!Array.from(e.dataTransfer?.types || []).includes('Files')) return;
      e.preventDefault();
      e.stopPropagation();
      e.dataTransfer.dropEffect = 'copy';
    });
    mainPane.addEventListener('dragleave', (e) => {
      if (!Array.from(e.dataTransfer?.types || []).includes('Files')) return;
      e.stopPropagation();
      dragOverCount = Math.max(0, dragOverCount - 1);
      if (dragOverCount === 0) dropOverlay.hidden = true;
    });
    mainPane.addEventListener('drop', async (e) => {
      if (!Array.from(e.dataTransfer?.types || []).includes('Files')) return;
      e.preventDefault();
      e.stopPropagation();
      dragOverCount = 0;
      dropOverlay.hidden = true;
      if (!currentPath) return;
      const dt = e.dataTransfer;
      const rawItems = Array.from(dt?.items || []);
      const droppedEntries = rawItems.map((it) => it.webkitGetAsEntry?.()).filter(Boolean);
      const fallbackFiles = Array.from(dt?.files || []);
      try {
        const { items, topLevelNames } = await collectDroppedItems(droppedEntries, fallbackFiles);
        if (items.length === 0) {
          showToast(t('transfer.emptyFolder'), 3000);
          return;
        }
        enqueueBrowseUpload(items, topLevelNames);
      } catch {
        showToast(t('transfer.uploadFailed'), 3000);
      }
    });

    // Footer
    const footer = document.createElement('div');
    footer.className = 'fbFooter';
    const footerStats = document.createElement('span');
    footerStats.className = 'fbFooterStats';
    const footerHint = document.createElement('span');
    footerHint.className = 'fbFooterHint';
    footer.append(footerStats, footerHint);

    shell.append(header, navBar, actionBar, promptBar, body, footer);
    dialog.replaceChildren(shell);

    // Click backdrop to close & Escape key to close
    dialog.addEventListener('click', (e) => {
      if (e.target === dialog) close();
    });
    window.addEventListener('keydown', (e) => {
      if (e.key === 'Escape' && dialog.open && !e.defaultPrevented) {
        e.preventDefault();
        close();
      }
    });
    dialog.addEventListener('close', () => {
      closeInlinePrompt();
      triggerButton?.setAttribute('aria-expanded', 'false');
      scheduleHide?.();
      restoreStageFocus?.(dialog);
    });

    els = {
      titleEl, hostBadge, closeBtn,
      upBtn, refreshBtn, crumbsWrap, pathInput, filterInput, hiddenBtn,
      uploadFilesBtn, uploadFolderBtn, newFolderBtn,
      downloadSelBtn, renameSelBtn, trashSelBtn,
      promptBar, promptLabel, promptInput, promptConfirm, promptCancel,
      sidebar, listBody, selectAllCb,
      headName, headSize, headDate,
      footerStats, footerHint,
    };
    applyLabels();
  }

  function applyLabels() {
    if (!built) return;
    els.titleEl.textContent = t('files.title');
    els.hostBadge.textContent = getHost?.()?.name || '';
    els.closeBtn.setAttribute('aria-label', t('conn.cancel'));
    els.upBtn.title = t('files.up');
    els.upBtn.setAttribute('aria-label', t('files.up'));
    els.refreshBtn.title = t('files.refresh');
    els.refreshBtn.setAttribute('aria-label', t('files.refresh'));
    els.filterInput.placeholder = t('files.filterPlaceholder');
    els.hiddenBtn.textContent = t('files.hidden');
    els.uploadFilesBtn.querySelector('span').textContent = t('files.uploadFiles');
    els.uploadFolderBtn.querySelector('span').textContent = t('files.uploadFolder');
    els.newFolderBtn.querySelector('span').textContent = t('files.newFolder');
    els.downloadSelBtn.querySelector('span').textContent = t('files.download');
    els.renameSelBtn.querySelector('span').textContent = t('files.rename');
    els.trashSelBtn.querySelector('span').textContent = t('files.trash');
    els.headName.textContent = t('files.colName');
    els.headSize.textContent = t('files.colSize');
    els.headDate.textContent = t('files.colModified');
    els.promptCancel.textContent = t('conn.cancel');
    els.footerHint.textContent = t('files.dropHint');
    renderRoots();
    renderFooter();
  }

  function getSingleSelectedEntry() {
    if (selected.size !== 1) return null;
    const targetPath = Array.from(selected)[0];
    return entries.find((e) => e.path === targetPath) || null;
  }

  function enqueueBrowseUpload(items, topLevelNames) {
    const dest = currentPath;
    if (!dest) return;
    enqueueUpload(items, topLevelNames, 'browse', {
      destPath: dest,
      targetLabel: folderDisplayName(dest) || dest,
      onComplete: () => {
        if (dialog.open && currentPath === dest) {
          void loadDirectory(dest, { keepSelection: true });
        }
      },
    });
  }

  async function uploadLocalFiles(files) {
    const { items, topLevelNames } = await collectDroppedItems([], files);
    if (items.length === 0) return;
    enqueueBrowseUpload(items, topLevelNames);
  }

  async function downloadSingleFile(entry) {
    const url = `/api/files/download?path=${encodeURIComponent(entry.path)}`;
    triggerDownloadUrl(url);
  }

  async function downloadAsZip(paths, name = '') {
    try {
      showToast(t('files.preparingZip'), 4000);
      const res = await api('/api/files/zip-token', 'POST', { paths, name });
      if (res?.token) {
        triggerDownloadUrl(`/api/files/download-zip?token=${encodeURIComponent(res.token)}`);
        showToast(t('files.zipStarted', { name: res.name || 'archive.zip', size: formatBytes(res.size || 0) }), 3500);
      }
    } catch (err) {
      showToast(err?.message || t('files.zipFailed'), 4500);
    }
  }

  async function downloadSelected() {
    const paths = Array.from(selected);
    if (paths.length === 0) return;
    if (paths.length === 1) {
      const entry = entries.find((e) => e.path === paths[0]);
      if (entry && !entry.isDir) {
        await downloadSingleFile(entry);
        return;
      }
      await downloadAsZip(paths, entry?.name || '');
      return;
    }
    const baseName = folderDisplayName(currentPath) || 'tailremote-files';
    await downloadAsZip(paths, baseName);
  }

  function openInlinePrompt(cfg) {
    inlinePrompt = cfg;
    els.promptBar.hidden = false;
    els.promptConfirm.disabled = false;
    if (cfg.type === 'mkdir') {
      els.promptLabel.textContent = t('files.newFolderPrompt');
      els.promptInput.hidden = false;
      els.promptInput.value = cfg.value || '';
      els.promptInput.placeholder = t('files.newFolderPlaceholder');
      els.promptConfirm.textContent = t('files.create');
      els.promptConfirm.className = 'fbBtn fbPrimary';
      els.promptInput.focus();
    } else if (cfg.type === 'rename') {
      els.promptLabel.textContent = t('files.renamePrompt');
      els.promptInput.hidden = false;
      els.promptInput.value = cfg.value || '';
      els.promptInput.placeholder = '';
      els.promptConfirm.textContent = t('files.rename');
      els.promptConfirm.className = 'fbBtn fbPrimary';
      els.promptInput.focus();
      const dot = els.promptInput.value.lastIndexOf('.');
      if (!cfg.target?.isDir && dot > 0) {
        els.promptInput.setSelectionRange(0, dot);
      } else {
        els.promptInput.select();
      }
    } else if (cfg.type === 'delete') {
      const count = cfg.targets.length;
      els.promptLabel.textContent = count === 1
        ? t('files.confirmTrashOne', { name: folderDisplayName(cfg.targets[0]) })
        : t('files.confirmTrashMany', { count });
      els.promptInput.hidden = true;
      els.promptConfirm.textContent = t('files.trash');
      els.promptConfirm.className = 'fbBtn fbDanger';
      els.promptConfirm.focus();
    }
  }

  function closeInlinePrompt() {
    inlinePrompt = null;
    if (els.promptBar) els.promptBar.hidden = true;
  }

  async function submitInlinePrompt() {
    if (!inlinePrompt) return;
    const cfg = inlinePrompt;
    els.promptConfirm.disabled = true;
    try {
      if (cfg.type === 'mkdir') {
        const name = els.promptInput.value.trim();
        if (!name) {
          els.promptConfirm.disabled = false;
          return;
        }
        await api('/api/files/mkdir', 'POST', { parent: currentPath, name });
        closeInlinePrompt();
        await loadDirectory(currentPath);
      } else if (cfg.type === 'rename') {
        const newName = els.promptInput.value.trim();
        if (!newName || newName === cfg.target.name) {
          closeInlinePrompt();
          return;
        }
        await api('/api/files/rename', 'POST', { path: cfg.target.path, newName });
        closeInlinePrompt();
        await loadDirectory(currentPath);
      } else if (cfg.type === 'delete') {
        await api('/api/files/delete', 'POST', { paths: cfg.targets });
        for (const p of cfg.targets) selected.delete(p);
        closeInlinePrompt();
        showToast(t('files.trashed', { count: cfg.targets.length }), 2500);
        await loadDirectory(currentPath);
      }
    } catch (err) {
      showToast(err?.message || t('files.actionFailed'), 4000);
      els.promptConfirm.disabled = false;
    }
  }

  function renderRoots() {
    if (!built) return;
    els.sidebar.replaceChildren();
    for (const root of roots) {
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = 'fbRootItem';
      const active = currentPath && (
        currentPath === root.path ||
        (root.path !== '/' && currentPath.toLowerCase() === root.path.toLowerCase())
      );
      if (active) btn.classList.add('active');
      btn.append(root.kind === 'drive' ? ICONS.drive() : ICONS.folder());
      const lbl = document.createElement('span');
      lbl.textContent = localizedRootLabel(root);
      btn.append(lbl);
      btn.title = root.path;
      btn.onclick = () => void loadDirectory(root.path);
      els.sidebar.append(btn);
    }
  }

  function renderCrumbs() {
    els.crumbsWrap.replaceChildren();
    const crumbs = buildBreadcrumbs(currentPath, separator);
    crumbs.forEach((c, idx) => {
      if (idx > 0) {
        const slash = document.createElement('span');
        slash.className = 'fbCrumbSep';
        slash.textContent = separator === '\\' ? '›' : '/';
        els.crumbsWrap.append(slash);
      }
      const btn = document.createElement('button');
      btn.type = 'button';
      btn.className = 'fbCrumbBtn';
      if (idx === crumbs.length - 1) btn.classList.add('current');
      btn.textContent = c.label;
      btn.onclick = () => void loadDirectory(c.path);
      els.crumbsWrap.append(btn);
    });
    els.crumbsWrap.scrollLeft = els.crumbsWrap.scrollWidth;
    els.upBtn.disabled = !parentPath;
  }

  function syncActionButtons() {
    const hasDir = Boolean(currentPath) && !loading;
    els.uploadFilesBtn.disabled = !hasDir;
    els.uploadFolderBtn.disabled = !hasDir;
    els.newFolderBtn.disabled = !hasDir;
    els.downloadSelBtn.disabled = selected.size === 0;
    els.renameSelBtn.disabled = selected.size !== 1;
    els.trashSelBtn.disabled = selected.size === 0;
  }

  function renderFooter() {
    if (!built) return;
    const visible = getVisibleEntries();
    let stats = t('files.itemCount', { count: visible.length });
    if (truncated) stats += ` · ${t('files.truncated')}`;
    if (selected.size > 0) {
      let bytes = 0;
      for (const e of entries) {
        if (selected.has(e.path) && !e.isDir) bytes += Number(e.size) || 0;
      }
      const sizeStr = bytes > 0 ? ` (${formatBytes(bytes)})` : '';
      stats += ` · ${t('files.selectedCount', { count: selected.size })}${sizeStr}`;
    }
    els.footerStats.textContent = stats;
  }

  function renderList() {
    if (!built) return;
    els.listBody.replaceChildren();
    syncActionButtons();

    if (loading) {
      const msg = document.createElement('div');
      msg.className = 'fbEmpty';
      msg.textContent = t('files.loading');
      els.listBody.append(msg);
      els.selectAllCb.checked = false;
      els.selectAllCb.indeterminate = false;
      renderFooter();
      return;
    }

    if (errorText) {
      const box = document.createElement('div');
      box.className = 'fbEmpty fbError';
      box.textContent = errorText;
      els.listBody.append(box);
      els.selectAllCb.checked = false;
      els.selectAllCb.indeterminate = false;
      renderFooter();
      return;
    }

    const visible = getVisibleEntries();
    if (visible.length === 0) {
      const msg = document.createElement('div');
      msg.className = 'fbEmpty';
      msg.textContent = filterText.trim() ? t('files.noMatches') : t('files.emptyDir');
      els.listBody.append(msg);
      els.selectAllCb.checked = false;
      els.selectAllCb.indeterminate = false;
      renderFooter();
      return;
    }

    let selVisible = 0;
    visible.forEach((entry, idx) => {
      const isSelected = selected.has(entry.path);
      if (isSelected) selVisible++;

      const row = document.createElement('div');
      row.className = 'fbRow';
      if (isSelected) row.classList.add('selected');
      if (entry.hidden) row.classList.add('is-hidden');

      const cb = document.createElement('input');
      cb.type = 'checkbox';
      cb.className = 'fbCheck';
      cb.checked = isSelected;
      cb.onclick = (e) => {
        e.stopPropagation();
        if (e.shiftKey && lastClickedIndex >= 0) {
          const [lo, hi] = [Math.min(lastClickedIndex, idx), Math.max(lastClickedIndex, idx)];
          for (let i = lo; i <= hi; i++) {
            if (cb.checked) selected.add(visible[i].path);
            else selected.delete(visible[i].path);
          }
        } else {
          if (cb.checked) selected.add(entry.path);
          else selected.delete(entry.path);
        }
        lastClickedIndex = idx;
        renderList();
      };

      const nameCell = document.createElement('button');
      nameCell.type = 'button';
      nameCell.className = 'fbColName fbNameBtn';
      nameCell.append(entry.isDir ? ICONS.folder() : ICONS.file());
      const nameSpan = document.createElement('span');
      nameSpan.textContent = entry.name;
      nameCell.append(nameSpan);
      nameCell.title = entry.name;
      nameCell.onclick = (e) => {
        e.stopPropagation();
        if (entry.isDir) {
          void loadDirectory(entry.path);
        } else {
          if (selected.has(entry.path)) selected.delete(entry.path);
          else selected.add(entry.path);
          lastClickedIndex = idx;
          renderList();
        }
      };

      const sizeCell = document.createElement('span');
      sizeCell.className = 'fbColSize';
      sizeCell.textContent = entry.isDir ? '—' : formatBytes(entry.size);

      const dateCell = document.createElement('span');
      dateCell.className = 'fbColDate';
      dateCell.textContent = formatDate(entry.modifiedAt);

      const actCell = document.createElement('span');
      actCell.className = 'fbColAct';

      const dlBtn = document.createElement('button');
      dlBtn.type = 'button';
      dlBtn.className = 'fbRowAct';
      dlBtn.title = entry.isDir ? t('files.downloadZip') : t('files.download');
      dlBtn.setAttribute('aria-label', dlBtn.title);
      dlBtn.append(ICONS.download());
      dlBtn.onclick = (e) => {
        e.stopPropagation();
        if (entry.isDir) void downloadAsZip([entry.path], entry.name);
        else void downloadSingleFile(entry);
      };

      const rnBtn = document.createElement('button');
      rnBtn.type = 'button';
      rnBtn.className = 'fbRowAct';
      rnBtn.title = t('files.rename');
      rnBtn.setAttribute('aria-label', t('files.rename'));
      rnBtn.append(ICONS.rename());
      rnBtn.onclick = (e) => {
        e.stopPropagation();
        openInlinePrompt({ type: 'rename', target: entry, value: entry.name });
      };

      const delBtn = document.createElement('button');
      delBtn.type = 'button';
      delBtn.className = 'fbRowAct fbRowDanger';
      delBtn.title = t('files.trash');
      delBtn.setAttribute('aria-label', t('files.trash'));
      delBtn.append(ICONS.trash());
      delBtn.onclick = (e) => {
        e.stopPropagation();
        openInlinePrompt({ type: 'delete', targets: [entry.path] });
      };

      actCell.append(dlBtn, rnBtn, delBtn);
      row.append(cb, nameCell, sizeCell, dateCell, actCell);
      row.addEventListener('dblclick', () => {
        if (entry.isDir) void loadDirectory(entry.path);
        else void downloadSingleFile(entry);
      });
      els.listBody.append(row);
    });

    els.selectAllCb.checked = selVisible === visible.length;
    els.selectAllCb.indeterminate = selVisible > 0 && selVisible < visible.length;
    renderFooter();
  }

  async function loadDirectory(path, { keepSelection = false } = {}) {
    const seq = ++loadSeq;
    loading = true;
    errorText = '';
    if (!keepSelection) {
      selected.clear();
      lastClickedIndex = -1;
    }
    closeInlinePrompt();
    renderList();
    try {
      const res = await api(`/api/files/list?path=${encodeURIComponent(path)}&hidden=${showHidden ? '1' : '0'}`);
      if (seq !== loadSeq) return;
      currentPath = res.path || path;
      parentPath = res.parent || '';
      if (res.separator) separator = res.separator;
      entries = Array.isArray(res.entries) ? res.entries : [];
      truncated = Boolean(res.truncated);
      if (keepSelection) {
        const valid = new Set(entries.map((e) => e.path));
        for (const p of Array.from(selected)) {
          if (!valid.has(p)) selected.delete(p);
        }
      }
      loading = false;
      renderRoots();
      renderCrumbs();
      renderList();
    } catch (err) {
      if (seq !== loadSeq) return;
      loading = false;
      errorText = err?.message || t('files.loadFailed');
      renderList();
    }
  }

  async function initAndLoad() {
    loading = true;
    errorText = '';
    renderList();
    try {
      const res = await api('/api/files/roots');
      roots = Array.isArray(res.roots) ? res.roots : [];
      separator = res.separator || (res.platform === 'windows' ? '\\' : '/');
      renderRoots();
      const target = currentPath || roots[0]?.path || (separator === '\\' ? 'C:\\' : '/');
      await loadDirectory(target);
    } catch (err) {
      loading = false;
      errorText = err?.message || t('files.loadFailed');
      renderList();
    }
  }

  function open() {
    buildDOM();
    closeOtherPanels?.();
    clearHideTimer?.();
    els.hostBadge.textContent = getHost?.()?.name || '';
    if (!dialog.open) {
      dialog.show();
      triggerButton?.setAttribute('aria-expanded', 'true');
      els.closeBtn?.focus({ preventScroll: true });
    }
    if (roots.length === 0 || !currentPath) {
      void initAndLoad();
    } else {
      void loadDirectory(currentPath);
    }
  }

  function close() {
    if (dialog.open) dialog.close();
  }

  function toggle() {
    if (dialog.open) close();
    else open();
  }

  if (triggerButton) {
    triggerButton.onclick = () => toggle();
  }

  return {
    open,
    close,
    toggle,
    isOpen: () => dialog.open,
    refreshLabels: applyLabels,
  };
}
