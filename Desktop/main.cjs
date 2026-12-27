'use strict';
const {app, BrowserWindow, Menu, shell, ipcMain, dialog, safeStorage, nativeTheme, session} = require('electron');
const path = require('node:path');
const {pathToFileURL} = require('node:url');
const {Workspace} = require('./lib/workspace.cjs');
const {Phone} = require('./lib/phone.cjs');
const {search} = require('./lib/search.cjs');
const official = require('./lib/official.cjs');

const page=path.join(__dirname,'renderer','index.html');
let window,ws,phone,pending,fetching,searching,previewing,closing=false;
function changed() {
  if (pending) return;
  pending=setTimeout(()=>{
    pending=undefined;
    if (window && !window.isDestroyed()) window.webContents.send('update');
  },60);
}

async function dispatch(command, arg = {}) {
  switch(command) {
    case 'state': {
      const result=ws.desktopState(arg);
      if (result.partial) return result;
      return {...result,phone:phone.info(),version:app.getVersion(),platform:process.platform};
    }
    case 'search': {
      searching?.abort();
      if (!arg.term) return [];
      const job=new AbortController();
      searching=job;
      try { return await search(ws.data.sessions,arg.term,job.signal); }
      catch (e) { if (job.signal.aborted) return []; throw e; }
      finally { if (searching===job) searching=null; }
    }
    case 'select': return ws.select(arg.id);
    case 'session': return ws.updateSession(arg.id,arg.change);
    case 'project': {
      const result=await dialog.showOpenDialog(window,{title:'打开项目文件夹',properties:['openDirectory']});
      if (result.canceled || !result.filePaths.length) return null;
      return ws.addProject(result.filePaths[0]);
    }
    case 'showProject': {
      const project=ws.data.projects.find(p=>p.id===arg.id);
      if (project) await shell.openPath(await ws.files.project(project.folder));
      return;
    }
    case 'refresh': { void ws.refresh(); return; }
    case 'toggle': return ws.toggle(arg.id,!!arg.enabled);
    case 'save': return ws.put(arg.source,arg.id);
    case 'remove': return ws.remove(arg.id);
    case 'models': {
      fetching?.abort();
      fetching=new AbortController();
      return ws.directory(arg.source,arg.id,fetching.signal);
    }
    case 'cancelModels': fetching?.abort();return;
    case 'send': return ws.submit(arg);
    case 'action': return ws.action(arg.id,arg.action);
    case 'diff': {
      previewing?.abort();
      const job=new AbortController();
      previewing=job;
      try { return await ws.files.diff(ws.findTurn(arg.id).turn,arg.path,job.signal); }
      catch (e) { if (job.signal.aborted) return ''; throw e; }
      finally { if (previewing===job) previewing=null; }
    }
    case 'cancelDiff': previewing?.abort();return;
    case 'theme':
      ws.setTheme(arg.choice);
      nativeTheme.themeSource=ws.data.theme;
      return;
    case 'showData': await shell.openPath(ws.store.root);return;
    case 'phoneConfigure': return phone.configure(arg);
    case 'phoneRelay': return phone.setupRelay(arg.token,arg.address);
    case 'pair': return phone.pair();
    case 'pairCancel': return phone.clearPair();
    case 'revoke': return phone.revoke(arg.id);
    default: throw new Error('未知操作。');
  }
}

function openWindow() {
  window=new BrowserWindow({
    title:'Liny',width:1240,height:824,minWidth:360,minHeight:420,backgroundColor:nativeTheme.shouldUseDarkColors?'#1d1e20':'#ffffff',
    autoHideMenuBar:true,show:false,icon:path.join(__dirname,'renderer','liny.png'),
    webPreferences:{preload:path.join(__dirname,'preload.cjs'),contextIsolation:true,nodeIntegration:false,sandbox:true,webSecurity:true}
  });
  window.webContents.setWindowOpenHandler(()=>({action:'deny'}));
  window.webContents.on('will-navigate',event=>event.preventDefault());
  window.webContents.on('will-attach-webview',event=>event.preventDefault());
  window.once('ready-to-show',()=>window.show());
  window.on('closed',()=>{window=null;app.quit();});
  window.loadFile(page);
}
async function boot() {
  if (!app.requestSingleInstanceLock()) {app.quit();return;}
  app.on('second-instance',()=>{
    if (!window) return;
    if (window.isMinimized()) window.restore();
    window.focus();
  });
  await app.whenReady();
  if (process.platform==='win32') app.setAppUserModelId('cn.laolin.minicode');
  session.defaultSession.setPermissionRequestHandler((_webContents,permission,respond)=>{
    respond(permission==='clipboard-sanitized-write');
  });
  Menu.setApplicationMenu(null);
  ws=new Workspace({root:app.getPath('userData'),safeStorage,official,changed});
  await ws.store.ready;
  nativeTheme.themeSource=ws.data.theme;
  phone=new Phone(ws);
  ipcMain.handle('liny',async(event,command,arg)=>{
    try {
      if (event.sender !== window?.webContents || event.senderFrame!==window.webContents.mainFrame ||
          event.senderFrame.url !== pathToFileURL(page).href) throw Error('窗口已失效，请重试。');
      return {ok:true,value:await dispatch(command,arg)};
    } catch(e) {
      return {ok:false,error:e.code && /^E[A-Z_]+$/.test(e.code) ? '本地文件无法访问，请检查目录或系统权限。' : e.message};
    }
  });
  openWindow();
  void ws.refresh();
  void phone.start().catch(()=>{phone.error='请检查原连接地址和系统权限。';ws.emit(false);});
  app.on('before-quit',event=>{
    if (closing) return;
    event.preventDefault();
    closing=true;
    fetching?.abort();
    searching?.abort();
    previewing?.abort();
    phone.stop();
    ws.close().finally(()=>app.quit());
  });
}
boot().catch(error=>{dialog.showErrorBox('Liny 未能启动',error.message);app.quit();});
