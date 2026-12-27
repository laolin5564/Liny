'use strict';
const path = require('node:path');
const {Worker, workerData, parentPort} = require('node:worker_threads');
const {createTwoFilesPatch, diffLines} = require('diff');

function lines(text, stop = Infinity) {
  let count = 0, at = 0;
  while (at < text.length && count < stop) {
    count++;
    const lf = text.indexOf('\n',at);
    if (lf < 0) break;
    at = lf + 1;
  }
  return count;
}

function calculate({before,after,labels}) {
  if (labels) return createTwoFilesPatch(...labels,before,after,'','',{context:4});
  if (!before || !after) return {plus:lines(after),minus:lines(before)};
  let plus = 0, minus = 0;
  for (const item of diffLines(before,after)) {
    if (item.added) plus += item.count;
    if (item.removed) minus += item.count;
  }
  return {plus,minus};
}

// A short file with reordered lines can still be expensive. Keep the exact
// same diff algorithm in workers so previews and line counts always agree.
const workerName = 'liny-line-diff';
if (parentPort && workerData === workerName)
  parentPort.on('message', data => parentPort.postMessage(calculate(data)));

const waiting = new Set(), idle = [];
let workers = 0;
function pump() {
  while (waiting.size && (idle.length || workers < 2)) {
    const job = waiting.values().next().value;
    waiting.delete(job);
    try {
      let slot = idle.pop();
      if (!slot) {
        const thread = new Worker(path.join(__dirname,'line-diff.cjs'), {workerData:workerName});
        workers++;
        slot = {thread};
        thread.on('message', result => {
          const {job} = slot;
          slot.job = null;
          job.signal?.removeEventListener('abort',job.abort);
          job.resolve(result);
          if (slot.stopping) return;
          idle.push(slot);
          thread.unref();
          // A user inspecting a single change does not need to keep a second
          // JS heap for the rest of the desktop session.
          slot.retire = setTimeout(() => {
            const i = idle.indexOf(slot);
            if (i < 0) return;
            idle.splice(i,1);
            thread.terminate();
          },15000).unref();
          pump();
        });
        thread.on('error', error => { slot.error = error; });
        thread.on('exit', () => {
          workers--;
          clearTimeout(slot.retire);
          const index = idle.indexOf(slot);
          if (index >= 0) idle.splice(index,1);
          if (slot.job) {
            slot.job.signal?.removeEventListener('abort',slot.job.abort);
            slot.job.reject(slot.error || Error('计算文件变更时中断，请重试。'));
          }
          pump();
        });
      }
      clearTimeout(slot.retire);
      job.slot = slot;
      slot.job = job;
      slot.thread.ref();
      slot.thread.postMessage(job.data);
    } catch (error) {
      job.slot?.thread.terminate();
      job.signal?.removeEventListener('abort',job.abort);
      job.reject(error);
    }
  }
}

async function compareLines(before, after, labels, signal) {
  signal?.throwIfAborted();
  const data = {before,after,labels};
  if (before.length + after.length < 256 * 1024 &&
      ((!labels && (!before || !after)) || (lines(before,512) < 512 && lines(after,512) < 512)))
    return calculate(data);
  return new Promise((resolve,reject) => {
    const job = {data,signal,resolve,reject};
    job.abort = () => {
      if (!waiting.delete(job)) {
        job.slot.stopping = true;
        job.slot.thread.terminate();
      }
      reject(signal.reason);
    };
    signal?.addEventListener('abort',job.abort,{once:true});
    waiting.add(job);
    pump();
  });
}
module.exports = {compareLines};
