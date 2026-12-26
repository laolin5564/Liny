'use strict';
const {contextBridge,ipcRenderer} = require('electron');
contextBridge.exposeInMainWorld('liny',{
  call: (command, value)=>ipcRenderer.invoke('liny',command,value),
  subscribe: fn=>{ipcRenderer.on('update',()=>fn());}
});
