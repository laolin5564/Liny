// 联合工作区界面（W6 第一步：本地多仓）。
// 数据与本地 git 操作都在 lib/repos.cjs，经 workspace.repos 分派；这里只做展示与入口。

const wording = {
  workspace: '联合工作区',
  partial: '部分完成',
  retry: '单仓重试',
  undo: '单仓撤回',
};

export function bindRepos(ctx) {
  const button = ctx.$('repos');
  if (button) button.onclick = () => Promise.resolve().then(() => openRepos(ctx)).catch(ctx.notify);
}

export async function openRepos(ctx) {
  const {call, el, btn, field, input, select, open, header, notify} = ctx;
  const api = (method, payload = {}) => call('repos', {method, ...payload});
  const state = {list: [], selected: '', query: '', results: null, busy: false};

  function workspace() {
    return state.list.find(item => item.id === state.selected) || null;
  }

  function run(action) {
    if (state.busy) return;
    state.busy = true;
    Promise.resolve().then(action).catch(notify).finally(() => {
      state.busy = false;
    });
  }

  async function reload() {
    state.list = await api('list');
    if (!state.list.some(item => item.id === state.selected)) state.selected = state.list[0]?.id || '';
    draw();
  }

  function draw() {
    open('subdialog', ...views());
  }

  function pickWorkspace(id) {
    state.selected = id;
    state.results = null;
    draw();
  }

  function createWorkspace() {
    const name = input('', '例如：前后端联合工作区');
    const submit = () => run(async () => {
      const created = await api('create', {name: name.value});
      state.selected = created.id;
      await reload();
    });
    name.onkeydown = event => {
      if (event.key === 'Enter') submit();
    };
    return el('div', 'block',
      el('strong', '', '新建' + wording.workspace),
      field('名称', name),
      btn('soft', '新建', submit, '新建'));
  }

  function workspaceBar() {
    if (!state.list.length) return el('p', 'muted', '还没有' + wording.workspace + '。旧资料仍按原来的单仓项目打开。');
    const picker = select(state.list.map(item => [item.id, item.name]), state.selected);
    picker.setAttribute('aria-label', wording.workspace);
    picker.onchange = () => pickWorkspace(picker.value);
    const current = workspace();
    const rename = btn('soft', '重命名', () => {
      const name = input(current.name, '名称');
      open('subdialog', header(wording.workspace), el('div', 'block',
        field('名称', name),
        btn('primary', '保存', () => run(async () => {
          await api('rename', {id: current.id, name: name.value});
          await reload();
        }), '保存')));
      name.focus();
    }, '重命名');
    const remove = btn('soft', '删除', () => run(async () => {
      await api('remove', {id: current.id});
      state.selected = '';
      state.results = null;
      await reload();
    }), '删除');
    return el('div', 'block', el('strong', '', wording.workspace), picker, el('div', 'row', rename, remove));
  }

  function repoRow(ws, repo) {
    const owner = input(repo.owner || '', '负责人');
    owner.setAttribute('aria-label', repo.name + ' 负责人');
    owner.onchange = () => run(async () => {
      await api('setOwner', {id: ws.id, key: repo.key, owner: owner.value});
      await reload();
    });
    return el('div', 'block',
      el('strong', '', repo.name),
      el('small', 'muted', '分支 ' + repo.branch + ' · 基线 ' + (repo.baseline?.short || '无') + (repo.baseline?.subject ? ' ' + repo.baseline.subject : '')),
      field('负责人', owner),
      el('div', 'row',
        btn('soft', '移除', () => run(async () => {
          await api('removeRepo', {id: ws.id, key: repo.key});
          await reload();
        }), '移除')),
      el('small', 'muted', repo.root));
  }

  function reposSection(ws) {
    const add = btn('soft', '加入仓库', () => run(async () => {
      const folder = await call('repoFolder');
      if (!folder) return;
      await api('addRepo', {id: ws.id, folder});
      await reload();
    }), '加入仓库');
    return el('div', 'block',
      el('strong', '', '仓库'),
      ...ws.repos.map(repo => repoRow(ws, repo)),
      ws.repos.length ? el('div', 'row', add) : el('div', '', el('p', 'muted', '还没有仓库。加入本地 git 仓库后，按仓记录分支、基线提交和负责人。'), add));
  }

  function searchSection(ws) {
    const query = input(state.query, '搜索文件名或正文，前后端同名文件按仓库区分');
    query.setAttribute('aria-label', '跨仓搜索');
    const submit = () => run(async () => {
      state.query = query.value.trim();
      state.results = state.query ? await api('search', {id: ws.id, query: state.query}) : null;
      draw();
    });
    query.onkeydown = event => {
      if (event.key === 'Enter') submit();
    };
    const nodes = [el('strong', '', '跨仓搜索'), field('关键词', query), el('div', 'row', btn('soft', '搜索', submit, '搜索'))];
    const results = state.results;
    if (results) {
      if (!results.total) nodes.push(el('p', 'muted', '没有找到匹配的文件。'));
      for (const row of results.repos) {
        if (!row.matches.length && row.ok) continue;
        nodes.push(el('div', 'block',
          el('strong', '', row.name),
          row.ok ? null : el('small', 'muted', '这个仓库暂时无法读取：' + row.error),
          ...row.matches.map(match => el('div', '',
            el('small', 'muted', match.label + (match.kind === 'content' ? '（正文）' : '')),
            ...(match.lines || []).map(line => el('small', 'muted', '第 ' + line.line + ' 行：' + line.text))))));
      }
    }
    return el('div', 'block', ...nodes);
  }

  function repoSummaryRow(ws, task, repo) {
    const tests = repo.tests || {};
    const diff = repo.diff || {files: [], additions: 0, deletions: 0};
    const counts = [tests.passed ? tests.passed + ' 通过' : '', tests.failed ? tests.failed + ' 失败' : '', tests.skipped ? tests.skipped + ' 跳过' : '']
      .filter(Boolean).join(' / ');
    const buttons = [];
    if (repo.status === 'delivered') buttons.push(btn('soft', '写回', () => run(async () => {
      await api('apply', {task: task.id, key: repo.key});
      await reload();
    }), '写回'));
    if (repo.retryAvailable) buttons.push(btn('soft', wording.retry, () => run(async () => {
      await api('retry', {task: task.id, key: repo.key});
      await reload();
    }), wording.retry));
    if (repo.undoAvailable) buttons.push(btn('soft', wording.undo, () => run(async () => {
      await api('undo', {task: task.id, key: repo.key});
      await reload();
    }), wording.undo));
    return el('div', 'block',
      el('strong', '', repo.name + ' · ' + repo.statusLabel),
      el('small', 'muted', '负责人 ' + (repo.owner || '未指定') + ' · 分支 ' + repo.branch + ' · 基线 ' + (repo.baseline?.short || '无')),
      el('small', 'muted', '测试：' + (tests.label || '未运行') + (counts ? '（' + counts + '）' : '')),
      el('small', 'muted', '差异：' + diff.files.length + ' 个文件，+' + diff.additions + ' −' + diff.deletions),
      el('small', 'muted', '写回：' + repo.writeback.label + ' · 撤回：' + (repo.undoAvailable ? '可撤回' : repo.writeback.status === 'undone' ? '已撤回' : '未撤回')),
      repo.error ? el('small', 'muted', repo.error) : null,
      buttons.length ? el('div', 'row', ...buttons) : null);
  }

  function tasksSection(ws) {
    const prompt = input('', '这次要做什么');
    prompt.setAttribute('aria-label', '任务说明');
    const create = btn('soft', '新建任务', () => run(async () => {
      await api('createTask', {id: ws.id, prompt: prompt.value});
      await reload();
    }), '新建任务');
    const nodes = [el('strong', '', '任务汇总'), el('div', 'row', prompt, create)];
    if (!ws.tasks?.length) nodes.push(el('p', 'muted', '还没有任务。'));
    for (const task of ws.tasks || []) {
      nodes.push(el('div', 'block',
        el('strong', '', (task.prompt || '未命名任务') + ' · ' + task.statusLabel),
        ...task.repos.map(repo => repoSummaryRow(ws, task, repo))));
    }
    return el('div', 'block', ...nodes);
  }

  function views() {
    const current = workspace();
    const nodes = [header(wording.workspace), workspaceBar()];
    if (current) nodes.push(reposSection(current), searchSection(current), tasksSection(current));
    nodes.push(createWorkspace());
    return nodes;
  }

  await reload();
  return {
    close: () => ctx.close?.(),
    reload,
  };
}

export {wording as repoWording};
